package main

import (
	"bytes"
	"encoding/base64"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

type fakeCallSession struct {
	queued    []arcl.SwapRequest
	replies   []arcl.SwapResponse
	completed map[uint32]arcl.SwapResponse
}

func (s *fakeCallSession) Queue(command string, body []byte, metadata map[string]string, order []string) uint32 {
	id := uint32(len(s.queued) + 1)
	s.queued = append(s.queued, arcl.SwapRequest{ID: id, Command: command, Arguments: body, Metadata: metadata, MetadataOrder: order})
	return id
}

func (s *fakeCallSession) Respond(id, status uint32, body []byte) {
	s.replies = append(s.replies, arcl.SwapResponse{ID: id, Status: status, Body: body})
}

func (s *fakeCallSession) TakeResponse(id uint32) (arcl.SwapResponse, bool) {
	response, ok := s.completed[id]
	delete(s.completed, id)
	return response, ok
}

func answerResponse(t *testing.T, fields map[string]string) []byte {
	t.Helper()
	var e arcl.Encoder
	e.Write([]byte{0, 1})
	if err := e.StringMap(fields, nil); err != nil {
		t.Fatal(err)
	}
	e.Uint32(0)
	return e.Bytes()
}

func TestIncomingAnswerConnectsWithoutOnAcceptedEvent(t *testing.T) {
	for _, mode := range []string{"bridge", "voicemail"} {
		t.Run(mode, func(t *testing.T) {
			session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
			var events []monitorEvent
			controller := &callController{session: session, emit: func(e monitorEvent) { events = append(events, e) }}
			var invite arcl.Encoder
			invite.Write(arcl.RequestPreamble[:])
			invite.Uint64(42)
			_ = invite.String("[username:caller@example.invalid]")
			_ = invite.StringMap(map[string]string{"callServerEx.oid": "#incoming-server", "RseEx.SDP": "offer"}, nil)
			controller.handleRequest(arcl.SwapRequest{ID: 10, Command: arcl.CmdCallInvited, Arguments: invite.Bytes()})
			if controller.active.startedAt.IsZero() || controller.active.accepted {
				t.Fatal("invitation did not initialize a ringing call")
			}
			if len(session.replies) != 1 || !bytes.Equal(session.replies[0].Body, arcl.EncodeCallInviteResponse(true)) {
				t.Fatal("invitation was not acknowledged")
			}
			controller.processCommand(monitorCommand{Type: "answer_call", CallID: "42", Mode: mode})
			if len(session.queued) != 1 || session.queued[0].Command != arcl.CmdAcceptCall || session.queued[0].Metadata["id"] != "#incoming-server" {
				t.Fatal("answer was not sent to the invitation's call server")
			}
			fields := map[string]string{"endpoint": "#callee:sarc -h 3110 -p 19058;", "content": "#incoming-audio"}
			id := controller.active.acceptRequestID
			session.completed[id] = arcl.SwapResponse{ID: id, Body: answerResponse(t, fields)}
			controller.checkAcceptResponse()
			call := controller.active
			if call == nil || !call.accepted || !call.mediaAcknowledged || call.mediaFields["content"] != fields["content"] {
				t.Fatal("incoming answer did not release its media route without onAccepted")
			}
			if len(events) != 3 || events[2].State != "connected" || events[2].Direction != "incoming" || events[2].Mode != mode {
				t.Fatalf("incoming connection was not reported: %#v", events)
			}
			controller.checkAcceptResponse()
			var accepted arcl.Encoder
			accepted.Write(arcl.RequestPreamble[:])
			accepted.Uint64(42)
			_ = accepted.StringMap(nil, nil)
			controller.handleRequest(arcl.SwapRequest{ID: 11, Command: "onAccepted.CallClientEx.CallEx", Arguments: accepted.Bytes()})
			if len(events) != 3 {
				t.Fatal("late onAccepted duplicated the connected event")
			}
			if mode == "bridge" {
				controller.processCommand(monitorCommand{Type: "call_audio", CallID: "42", Audio: base64.StdEncoding.EncodeToString(make([]byte, 320))})
				if len(call.txPCM) != 320 {
					t.Fatal("microphone audio was still dropped after the incoming answer")
				}
			}
		})
	}
}

func TestIncomingAnswerRejectsInvalidResults(t *testing.T) {
	for name, response := range map[string]arcl.SwapResponse{
		"rpc failure":   {Status: 1},
		"rejected":      {Body: []byte{0, 0, 0, 0, 0, 0, 0, 0, 0, 0}},
		"truncated":     {Body: []byte{0, 1}},
		"missing route": {Body: answerResponse(t, nil)},
		"partial route": {Body: answerResponse(t, map[string]string{"endpoint": "#callee:sarc -h 3110 -p 19058;"})},
	} {
		t.Run(name, func(t *testing.T) {
			session := &fakeCallSession{completed: map[uint32]arcl.SwapResponse{1: response}}
			var events []monitorEvent
			controller := &callController{
				session: session, emit: func(e monitorEvent) { events = append(events, e) },
				active: &activeCall{direction: "incoming", callID: 42, mode: "bridge", acceptRequestID: 1},
			}
			controller.checkAcceptResponse()
			if controller.active != nil || controller.restartErr == nil || events[len(events)-1].State != "ended" {
				t.Fatal("invalid answer left a silent call active")
			}
			for _, event := range events {
				if event.State == "connected" {
					t.Fatal("invalid answer was reported as connected")
				}
			}
		})
	}
}

func TestE164Validation(t *testing.T) {
	valid := []string{"+442071234567", "+12025550123"}
	invalid := []string{"442071234567", "+01234567", "+123-456", "+12"}
	for _, number := range valid {
		if !isE164(number) {
			t.Fatal("valid E.164 number was rejected")
		}
	}
	for _, number := range invalid {
		if isE164(number) {
			t.Fatal("invalid E.164 number was accepted")
		}
	}
}

func TestExchangeTimeoutPrioritizesCallSetup(t *testing.T) {
	controller := &callController{}
	if got := controller.exchangeTimeout(); got != 250*time.Millisecond {
		t.Fatalf("idle exchange timeout = %v", got)
	}
	controller.active = &activeCall{createRequestID: 1}
	if got := controller.exchangeTimeout(); got != activeCallInterval {
		t.Fatalf("call setup exchange timeout = %v", got)
	}
	controller.active.createRequestID = 0
	if got := controller.exchangeTimeout(); got != activeCallInterval {
		t.Fatalf("established call exchange timeout = %v", got)
	}
	controller.active.releaseRequestID = 2
	if got := controller.exchangeTimeout(); got != activeCallInterval {
		t.Fatalf("call release exchange timeout = %v", got)
	}
}

func TestOutgoingCallSetupTimesOut(t *testing.T) {
	controller := &callController{
		active: &activeCall{
			direction: "outgoing",
			startedAt: time.Now().Add(-outgoingSetupLimit),
		},
		emit: func(monitorEvent) {},
	}
	controller.poll()
	if controller.active != nil || controller.restartErr == nil {
		t.Fatalf("timed-out call was not closed: active=%v err=%v", controller.active != nil, controller.restartErr)
	}
}

func TestMediaWaitsUntilCallEventResponseIsFlushed(t *testing.T) {
	controller := &callController{active: &activeCall{mediaFields: map[string]string{}}}
	if controller.active.mediaAcknowledged {
		t.Fatal("new media route was treated as acknowledged")
	}
	controller.markMediaAcknowledged()
	if !controller.active.mediaAcknowledged {
		t.Fatal("media route was not released after the next exchange")
	}
}

func TestBridgeDropsMicrophoneAudioBeforeCallAcceptance(t *testing.T) {
	pcm := make([]byte, 320)
	command := monitorCommand{
		Type:   "call_audio",
		CallID: "42",
		Audio:  base64.StdEncoding.EncodeToString(pcm),
	}
	controller := &callController{active: &activeCall{callID: 42, mode: "bridge"}}

	controller.processCommand(command)
	if len(controller.active.txPCM) != 0 {
		t.Fatalf("queued %d bytes of pre-acceptance microphone audio", len(controller.active.txPCM))
	}

	controller.active.accepted = true
	controller.processCommand(command)
	if len(controller.active.txPCM) != len(pcm) {
		t.Fatalf("queued %d bytes after acceptance, want %d", len(controller.active.txPCM), len(pcm))
	}
}
