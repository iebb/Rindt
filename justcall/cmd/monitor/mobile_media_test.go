package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"errors"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

func testMobileMediaConfig() mobileMediaConfig {
	return mobileMediaConfig{
		CAPath: "test-ca.pem", Account: "+8613800000000", CallID: "42", MediaRevision: 1,
		MediaFields:      map[string]string{"endpoint": "#endpoint:sarc -h 3051 -p 19178;", "content": "#content@RtpGateway"},
		CodecPayloadType: 8,
	}
}

func TestMobileMediaOfferWaitsForAcknowledgementAndHasOneOwnerMode(t *testing.T) {
	config := testMobileMediaConfig()
	var events []monitorEvent
	call := &activeCall{
		callID: 42, requestID: "dial-1", mode: "bridge", mediaMode: directMobileMediaMode,
		mediaFields: map[string]string{
			"calleeEp": config.MediaFields["endpoint"], "rtpGateway.cp": config.MediaFields["content"],
			"private_field": "must not cross the API",
		},
	}
	controller := &callController{active: call, emit: func(event monitorEvent) { events = append(events, event) }}
	controller.connectSavedMedia()
	if len(events) != 0 {
		t.Fatal("media offered before the provider's control request was acknowledged")
	}
	controller.markMediaAcknowledged()
	controller.connectSavedMedia()
	controller.connectSavedMedia()
	if len(events) != 1 || events[0].Type != "call_media" || events[0].State != "offer" || events[0].MediaRevision != 1 || events[0].CodecPayloadType != 8 || len(events[0].MediaFields) != 2 || call.media.stream != nil {
		t.Fatalf("direct route offer must replace opening a server media transport: %#v", events)
	}
	controller.processCommand(monitorCommand{Type: "call_media_ready", CallID: "42", MediaRevision: 1})
	if !call.mediaReady {
		t.Fatal("the current media owner could not acknowledge its route")
	}
	call.audioCodec = arcl.CodecG729
	controller.connectSavedMedia()
	if call.mediaRevision != 2 || call.mediaReady || len(events) != 2 || events[1].CodecPayloadType != 18 {
		t.Fatal("a changed route or codec must receive a fresh revision")
	}
	for _, command := range []monitorCommand{
		{Type: "call_media_fallback", CallID: "42", MediaRevision: 1},
		{Type: "call_media_fallback", CallID: "41", RequestID: "dial-1", MediaRevision: 2},
		{Type: "call_media_fallback", CallID: "42", MediaRevision: 0},
	} {
		controller.processCommand(command)
	}
	if call.mediaMode != directMobileMediaMode || len(events) != 2 {
		t.Fatal("an old transport changed the active media owner")
	}
	controller.processCommand(monitorCommand{Type: "call_media_fallback", CallID: "42", MediaRevision: 2})
	if call.mediaMode != "relay" || len(events) != 3 || events[2].State != "relay" || events[2].MediaRevision != 2 {
		t.Fatal("current-owner fallback did not revoke the direct offer")
	}
	controller.processCommand(monitorCommand{Type: "call_media_ready", CallID: "42", MediaRevision: 2})
	if call.mediaReady {
		t.Fatal("late ready reactivated a transport that already fell back")
	}
}

func TestDirectMobileSelectionAppliesToIncomingAndOutgoingSignaling(t *testing.T) {
	for _, direction := range []string{"incoming", "outgoing"} {
		t.Run(direction, func(t *testing.T) {
			session := &fakeCallSession{}
			var events []monitorEvent
			controller := &callController{session: session, emit: func(event monitorEvent) { events = append(events, event) }}
			if direction == "incoming" {
				controller.active = &activeCall{callID: 42, direction: direction, invite: &arcl.CallInvite{}}
				controller.processCommand(monitorCommand{Type: "answer_call", CallID: "42", Mode: "bridge", MediaMode: directMobileMediaMode})
			} else {
				controller.processCommand(monitorCommand{Type: "dial_call", Number: "+8613800000000", RequestID: "dial-1", MediaMode: directMobileMediaMode})
				controller.emitCall("dialing", "")
			}
			if controller.active == nil || controller.active.mediaMode != directMobileMediaMode || len(session.queued) != 1 || len(events) == 0 || events[len(events)-1].MediaMode != directMobileMediaMode {
				t.Fatal("dial/answer did not retain local media while queuing provider signaling")
			}
			controller.processCommand(monitorCommand{Type: "call_audio", CallID: "42", Audio: base64.StdEncoding.EncodeToString(make([]byte, 320))})
			if len(controller.active.txPCM) != 0 {
				t.Fatal("direct media microphone was queued on the server")
			}
		})
	}
}

func TestMobileMediaCommandsRequireCallRevisionAndAcceptance(t *testing.T) {
	config := testMobileMediaConfig()
	peer := &waitingMediaPeer{}
	call := &activeCall{callID: 42, mode: "bridge", media: callMedia{stream: peer}}
	controller := &callController{active: call}
	audio := base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{0x20, 0x03}, 160))
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "call_media_accept", CallID: "43", MediaRevision: 1})
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "call_media_accept", CallID: "42", MediaRevision: 2})
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "call_audio", CallID: "42", MediaRevision: 1, Audio: audio})
	if call.accepted || len(peer.writes) != 0 {
		t.Fatal("a stale callback accepted the call or transmitted early microphone audio")
	}
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "call_media_accept", CallID: "42", MediaRevision: 1})
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "call_audio", CallID: "42", MediaRevision: 2, Audio: audio})
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "hangup_call", CallID: "42", MediaRevision: 1})
	if len(peer.writes) != 0 || controller.active == nil {
		t.Fatal("media-only session consumed stale PCM or sent CallEx signaling")
	}
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "call_dtmf", CallID: "42", MediaRevision: 1, Digit: "1"})
	applyMobileMediaCommand(controller, config, monitorCommand{Type: "call_audio", CallID: "42", MediaRevision: 1, Audio: audio})
	if len(peer.writes) != 1 || arcl.Energy(peer.writes[0]) == 0 || len(call.dtmfPCM) == 0 {
		t.Fatal("accepted media-only call did not send audio and paced DTMF")
	}
}

func TestMobileMediaFailureIsReportedAfterTransportClose(t *testing.T) {
	for _, running := range []bool{false, true} {
		t.Run(map[bool]string{false: "setup", true: "running"}[running], func(t *testing.T) {
			config := testMobileMediaConfig()
			config.Accepted = true
			var coordinator mobileMediaCoordinator
			lease, err := coordinator.acquire(context.Background(), config)
			if err != nil {
				t.Fatal(err)
			}
			var closed atomic.Bool
			var failureAfterClose atomic.Bool
			events := make(chan monitorEvent, 8)
			connect := func(context.Context, mobileMediaConfig) (callMedia, func(), error) {
				cleanup := func() { closed.Store(true) }
				if !running {
					return callMedia{}, cleanup, errors.New("simulated setup rejection")
				}
				return callMedia{stream: &waitingMediaPeer{writeErr: errors.New("simulated media write failure")}}, cleanup, nil
			}
			go coordinator.run(config, lease, make(chan monitorCommand), func(event monitorEvent) {
				if event.State == "failed" {
					failureAfterClose.Store(closed.Load())
				}
				events <- event
			}, connect)
			waitMediaDone(t, lease.done)
			if !failureAfterClose.Load() || !closed.Load() {
				t.Fatal("fallback became possible before the old media transport closed")
			}
			close(events)
			failed := 0
			for event := range events {
				if event.State == "failed" {
					failed++
					if event.CallID != config.CallID || event.MediaRevision != config.MediaRevision || event.Account != config.Account {
						t.Fatal("failure lost its media generation")
					}
				}
				if event.Type == "call" {
					t.Fatal("media failure incorrectly ended provider signaling")
				}
			}
			if failed != 1 {
				t.Fatalf("failure events=%d", failed)
			}
		})
	}
}

func TestMediaReplacementsWaitForAllPreviousTransportsToClose(t *testing.T) {
	config := testMobileMediaConfig()
	var coordinator mobileMediaCoordinator
	first, err := coordinator.acquire(context.Background(), config)
	if err != nil {
		t.Fatal(err)
	}
	started := make(chan struct{})
	closing := make(chan struct{})
	permitClose := make(chan struct{})
	var firstClosed atomic.Bool
	var failures atomic.Int32
	go coordinator.run(config, first, make(chan monitorCommand), func(event monitorEvent) {
		if event.State == "ready" {
			close(started)
		}
		if event.State == "failed" {
			failures.Add(1)
		}
	}, func(context.Context, mobileMediaConfig) (callMedia, func(), error) {
		var once sync.Once
		return callMedia{stream: &waitingMediaPeer{}}, func() {
			once.Do(func() { close(closing); <-permitClose; firstClosed.Store(true) })
		}, nil
	})
	waitMediaDone(t, started)
	config.MediaRevision = 2
	second, err := coordinator.acquire(context.Background(), config)
	if err != nil {
		t.Fatal(err)
	}
	waitMediaDone(t, closing)
	var secondStarted atomic.Bool
	go coordinator.run(config, second, make(chan monitorCommand), func(monitorEvent) {}, func(context.Context, mobileMediaConfig) (callMedia, func(), error) {
		secondStarted.Store(true)
		return callMedia{}, func() {}, errors.New("superseded revision must not connect")
	})
	config.MediaRevision = 3
	third, err := coordinator.acquire(context.Background(), config)
	if err != nil {
		t.Fatal(err)
	}
	var thirdStartedAfterClose atomic.Bool
	go coordinator.run(config, third, make(chan monitorCommand), func(monitorEvent) {}, func(context.Context, mobileMediaConfig) (callMedia, func(), error) {
		thirdStartedAfterClose.Store(firstClosed.Load())
		return callMedia{}, func() {}, errors.New("fixture complete")
	})
	close(permitClose)
	waitMediaDone(t, third.done)
	if secondStarted.Load() || !thirdStartedAfterClose.Load() || failures.Load() != 0 {
		t.Fatal("replacement overtook close, or cancellation incorrectly triggered fallback")
	}
}

func waitMediaDone(t *testing.T, done <-chan struct{}) {
	t.Helper()
	select {
	case <-done:
	case <-time.After(3 * time.Second):
		t.Fatal("media worker did not finish")
	}
}
