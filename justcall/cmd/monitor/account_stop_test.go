package main

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

func TestLocalStopSendsReleaseAndWaitsForProviderReply(t *testing.T) {
	session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
	controller := &callController{active: &activeCall{callID: 42, accepted: true, mode: "bridge"}, session: session, emit: func(monitorEvent) {}}
	controller.processCommand(monitorCommand{Type: "stop_account"})
	if controller.err() != nil || controller.active == nil || len(session.queued) != 1 || session.queued[0].Command != arcl.CmdReleaseCall {
		t.Fatalf("stop did not await release: err=%v requests=%+v", controller.err(), session.queued)
	}
	session.completed[controller.active.releaseRequestID] = arcl.SwapResponse{Status: 0}
	controller.checkReleaseResponse()
	controller.poll()
	if !errors.Is(controller.err(), errAccountStopped) || controller.active != nil {
		t.Fatal("account did not stop after provider released call")
	}
}

func TestHangupBeforeCreateReplyReleasesCreatedCall(t *testing.T) {
	session := &fakeCallSession{queued: []arcl.SwapRequest{{ID: 1}}, completed: make(map[uint32]arcl.SwapResponse)}
	call := &activeCall{createRequestID: 1, requestID: "outgoing-1", direction: "outgoing", mode: "bridge"}
	controller := &callController{active: call, session: session, emit: func(monitorEvent) {}}
	controller.processCommand(monitorCommand{Type: "hangup_call", RequestID: "outgoing-1"})
	controller.processCommand(monitorCommand{Type: "stop_account"})
	if controller.active != call || controller.err() != nil || call.releaseReason == "" {
		t.Fatal("pending create was forgotten during hangup")
	}
	var created arcl.Encoder
	created.Write([]byte{0, 1})
	created.Uint64(42)
	created.Uint32(0)
	session.completed[1] = arcl.SwapResponse{ID: 1, Body: created.Bytes()}
	controller.checkCreateResponse()
	if len(session.queued) != 2 || session.queued[1].Command != arcl.CmdReleaseCall || call.callID != 42 || call.releaseRequestID == 0 {
		t.Fatal("created call was not immediately released")
	}
}

func TestStoppingAccountDoesNotStartAnotherCall(t *testing.T) {
	session := &fakeCallSession{}
	controller := &callController{stopping: true, session: session, emit: func(monitorEvent) {}}
	controller.processCommand(monitorCommand{Type: "dial_call", RequestID: "late", Number: "+8613800000001"})
	controller.handleRequest(arcl.SwapRequest{ID: 7, Command: arcl.CmdCallInvited})
	if controller.active != nil || len(session.queued) != 0 || len(session.replies) != 1 {
		t.Fatal("stopping account accepted new work")
	}
}

func TestPauseStopsProcessingRemainderOfCallCommandBatch(t *testing.T) {
	commands := make(chan monitorCommand, 2)
	commands <- monitorCommand{Type: "account_suspend", RequestID: "takeover"}
	commands <- monitorCommand{Type: "dial_call", RequestID: "late", Number: "+8613800000001"}
	session := &fakeCallSession{}
	controller := &callController{commands: commands, session: session, emit: func(monitorEvent) {}}
	controller.poll()
	controller.handleRequest(arcl.SwapRequest{ID: 7, Command: arcl.CmdCallInvited})
	var paused *accountPaused
	if !errors.As(controller.err(), &paused) || controller.active != nil || len(session.queued) != 0 {
		t.Fatal("paused worker continued creating calls")
	}
}

func TestStopAccountWaitsForGracefulWorkerClose(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	commands, closed, finished := make(chan monitorCommand), make(chan struct{}), make(chan struct{})
	go func() { stopAccountSession(cancel, commands, closed, true, time.Second); close(finished) }()
	select {
	case command := <-commands:
		if command.Type != "stop_account" {
			t.Fatalf("unexpected stop command: %+v", command)
		}
	case <-time.After(time.Second):
		t.Fatal("stop request not sent")
	}
	if ctx.Err() != nil {
		t.Fatal("cancelled before release could be sent")
	}
	close(closed)
	select {
	case <-finished:
	case <-time.After(time.Second):
		t.Fatal("stop did not finish after closing")
	}
}

func TestStopAccountTimeoutStillWaitsForTransportClose(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	commands, closed, finished := make(chan monitorCommand, 1), make(chan struct{}), make(chan struct{})
	go func() { stopAccountSession(cancel, commands, closed, true, time.Millisecond); close(finished) }()
	select {
	case <-ctx.Done():
	case <-time.After(time.Second):
		t.Fatal("release timeout did not cancel")
	}
	select {
	case <-finished:
		t.Fatal("stop returned before transports closed")
	default:
	}
	close(closed)
	select {
	case <-finished:
	case <-time.After(time.Second):
		t.Fatal("stop did not finish after closing")
	}
}
