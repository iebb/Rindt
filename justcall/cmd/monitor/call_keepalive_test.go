package main

import (
	"bytes"
	"encoding/hex"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

func TestCallKeepAliveSurvivesThreeMinuteLeaseSimulation(t *testing.T) {
	for _, direction := range []string{"incoming", "outgoing"} {
		t.Run(direction, func(t *testing.T) {
			start := time.Unix(1700000000, 0)
			session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
			call := &activeCall{callID: 42, direction: direction, mode: "bridge", accepted: true, serverOID: "#CallServerEx@test", keepAliveNext: start}
			controller := &callController{active: call, session: session}
			wire, _ := hex.DecodeString("0000010000000000000000002a00000001000000096b656570416c697665000000053330303030")
			expires := start.Add(90 * time.Second)
			processed := 0
			// A deterministic server model: only a correctly addressed and
			// encoded call renewal extends the observed 90-second lease.
			for second := 0; second <= 185; second++ {
				now := start.Add(time.Duration(second) * time.Second)
				if !now.Before(expires) {
					t.Fatalf("call lease expired after %d seconds", second)
				}
				controller.maintainCall(now)
				for _, request := range session.queued[processed:] {
					if request.Command != "inform.CallServerEx.CallEx" || request.Metadata["id"] != call.serverOID || !bytes.Equal(request.Arguments, wire) {
						t.Fatal("renewal does not match the native RPC contract")
					}
					expires = now.Add(90 * time.Second)
					session.completed[request.ID] = arcl.SwapResponse{ID: request.ID, Body: []byte{0, 1, 0, 0, 0, 0}}
					processed++
				}
			}
			if processed != 7 || call.keepAliveAcks != 7 || controller.active != call || controller.err() != nil {
				t.Fatalf("renewals=%d acknowledgements=%d; call did not remain healthy", processed, call.keepAliveAcks)
			}
		})
	}
}

func TestCallKeepAliveDoesNotBlockMediaOrResetOnLateReply(t *testing.T) {
	now := time.Now()
	session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
	peer := &waitingMediaPeer{}
	call := &activeCall{callID: 42, direction: "incoming", mode: "bridge", accepted: true, startedAt: now, mediaConnectedAt: now, keepAliveNext: now, media: callMedia{stream: peer}}
	controller := &callController{active: call, session: session, emit: func(monitorEvent) {}}
	controller.poll()
	if len(session.queued) != 1 || len(peer.writes) != 1 || call.audioFrames != 1 {
		t.Fatal("waiting for renewal reply blocked bidirectional media")
	}
	for _, elapsed := range []time.Duration{25 * time.Second, 31 * time.Second, time.Minute} {
		controller.maintainCall(now.Add(elapsed))
		if len(session.queued) != 1 || controller.active != call || controller.err() != nil {
			t.Fatal("late renewal flooded requests or reset the audio call")
		}
	}
	id := call.keepAlivePending
	session.completed[id] = arcl.SwapResponse{ID: id, Body: []byte{0, 1, 0, 0, 0, 0}}
	controller.maintainCall(now.Add(61 * time.Second))
	if call.keepAliveAcks != 1 || len(session.queued) != 2 {
		t.Fatal("late acknowledgement did not resume bounded renewal")
	}
}

func TestCallKeepAliveRejectsFailedRepliesWithoutClaimingHealth(t *testing.T) {
	for name, reply := range map[string]arcl.SwapResponse{
		"status":    {Status: 1},
		"rejected":  {Body: []byte{0, 0, 0, 0, 0, 0}},
		"truncated": {Body: []byte{0, 1}},
	} {
		t.Run(name, func(t *testing.T) {
			now := time.Now()
			session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
			call := &activeCall{callID: 42, mode: "bridge", keepAliveNext: now}
			controller := &callController{active: call, session: session}
			controller.maintainCall(now)
			session.completed[call.keepAlivePending] = reply
			controller.maintainCall(now.Add(time.Second))
			if call.keepAliveAcks != 0 || !call.keepAliveAck.IsZero() || controller.active != call || controller.err() != nil {
				t.Fatal("failed renewal was treated as success or reset the call")
			}
			controller.maintainCall(now.Add(30 * time.Second))
			if len(session.queued) != 2 {
				t.Fatal("failed renewal was not retried at the normal interval")
			}
		})
	}
}

func TestCallKeepAliveStartsOnCreateAndImmediatelyOnAcceptance(t *testing.T) {
	now := time.Now()
	session := &fakeCallSession{queued: []arcl.SwapRequest{{ID: 1}}, completed: make(map[uint32]arcl.SwapResponse)}
	var created arcl.Encoder
	created.Write([]byte{0, 1})
	created.Uint64(42)
	created.Uint32(0)
	session.completed[1] = arcl.SwapResponse{ID: 1, Body: created.Bytes()}
	call := &activeCall{createRequestID: 1, direction: "outgoing", mode: "bridge"}
	controller := &callController{active: call, session: session, emit: func(monitorEvent) {}}
	controller.checkCreateResponse()
	if call.keepAliveNext.Before(now.Add(arcl.CallKeepAliveInterval)) {
		t.Fatal("outgoing setup did not arm the session timer")
	}
	controller.maintainCall(call.keepAliveNext.Add(-time.Millisecond))
	if len(session.queued) != 1 {
		t.Fatal("renewal ran before the setup timer")
	}
	controller.markAccepted()
	controller.maintainCall(time.Now())
	if len(session.queued) != 2 || session.queued[1].Metadata["id"] != "#CallServerEx" {
		t.Fatal("acceptance did not send immediate renewal through the default route")
	}
}

func TestIncomingAnswerUsesReturnedCallServerForImmediateRenewal(t *testing.T) {
	session := &fakeCallSession{queued: []arcl.SwapRequest{{ID: 1}}, completed: make(map[uint32]arcl.SwapResponse)}
	call := &activeCall{callID: 42, direction: "incoming", mode: "voicemail", acceptRequestID: 1}
	controller := &callController{active: call, session: session, emit: func(monitorEvent) {}}
	session.completed[1] = arcl.SwapResponse{Body: answerResponse(t, map[string]string{
		"endpoint": "#callee:sarc -h 3110 -p 19058;", "content": "#audio@test", "callServerEx.oid": "#CallServerEx@answer",
	})}
	controller.checkAcceptResponse()
	controller.maintainCall(time.Now())
	if len(session.queued) != 2 || session.queued[1].Metadata["id"] != "#CallServerEx@answer" {
		t.Fatal("incoming renewal lost the answer's call-server route")
	}
}

func TestCallKeepAliveStopsAtReleaseAndDoesNotRenewUnansweredCalls(t *testing.T) {
	now := time.Now()
	session := &fakeCallSession{}
	call := &activeCall{callID: 42, direction: "incoming", keepAliveNext: now}
	controller := &callController{active: call, session: session, emit: func(monitorEvent) {}}
	controller.maintainCall(now)
	if len(session.queued) != 0 {
		t.Fatal("unanswered incoming call was renewed")
	}
	call.mode = "bridge"
	controller.releaseCall("telegram_hangup")
	controller.maintainCall(now.Add(time.Minute))
	if len(session.queued) != 1 || session.queued[0].Command != arcl.CmdReleaseCall {
		t.Fatal("call was renewed after hangup started")
	}
	controller.finishCall("remote_hangup", false)
	controller.maintainCall(now.Add(2 * time.Minute))
	if len(session.queued) != 1 || controller.active != nil {
		t.Fatal("renewal outlived the call")
	}
}

func TestLateKeepAliveReplyDoesNotConfirmANewCall(t *testing.T) {
	now := time.Now()
	session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
	controller := &callController{
		active:  &activeCall{callID: 42, mode: "bridge", keepAliveNext: now},
		session: session, emit: func(monitorEvent) {},
	}
	controller.maintainCall(now)
	oldID := controller.active.keepAlivePending
	controller.finishCall("remote_hangup", false)
	controller.active = &activeCall{callID: 43, mode: "bridge", keepAliveNext: now}
	controller.maintainCall(now)
	session.completed[oldID] = arcl.SwapResponse{ID: oldID, Body: []byte{0, 1, 0, 0, 0, 0}}
	controller.maintainCall(now.Add(time.Second))
	if controller.active.keepAliveAcks != 0 || controller.active.keepAlivePending == oldID {
		t.Fatal("a previous call's response confirmed the new call's renewal")
	}
}
