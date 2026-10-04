package main

import (
	"context"
	"errors"
	"fmt"
	"io"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

func TestConnectionAndAuthenticationStatesStaySeparate(t *testing.T) {
	first := connectionAttemptEvent(2, false)
	retry := connectionAttemptEvent(2, true)
	failed := connectionFailureEvent(2, io.EOF)
	if first.Type != "status" || first.State != "connecting" || retry.State != "reconnecting" || first.AccountIndex != 2 || retry.AccountIndex != 2 {
		t.Fatal("connection attempts do not distinguish initial connection from retry")
	}
	if failed.Type != "status" || failed.State != "failed" || failed.ErrorCode != "connection_failed" || failed.Error == "" {
		t.Fatal("connection failure lost its structured state or diagnostic detail")
	}
	for _, test := range []struct {
		name  string
		err   error
		state string
		code  string
	}{
		{"valid", nil, "valid", ""},
		{"expired", arcl.ErrCloudAuthenticationExpired, "expired", "authentication_expired"},
		{"wrapped_expired", fmt.Errorf("Router credential refresh: %w", arcl.ErrCloudAuthenticationExpired), "expired", "authentication_expired"},
		{"network", io.EOF, "unknown", ""},
		{"timeout", context.DeadlineExceeded, "unknown", ""},
		{"rpc", errors.New("RPC status 393216"), "unknown", ""},
		{"text_only", errors.New("token expired"), "unknown", ""},
	} {
		t.Run(test.name, func(t *testing.T) {
			event := authenticationEvent(2, test.err)
			if event.Type != "auth" || event.AccountIndex != 2 || event.State != test.state || event.ErrorCode != test.code {
				t.Fatalf("incorrect authentication evidence classification: %#v", event)
			}
		})
	}
}

func TestExpiredHTTPAuthenticationDoesNotInterruptCallRenewal(t *testing.T) {
	now := time.Now()
	session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
	call := &activeCall{callID: 42, mode: "bridge", accepted: true, keepAliveNext: now}
	controller := &callController{active: call, session: session}
	controller.maintainCall(now)
	firstRenewal := call.keepAlivePending
	if firstRenewal == 0 {
		t.Fatal("fixture did not start call renewal")
	}
	// HTTP authentication may expire independently while the established
	// Router and CallEx session continue acknowledging their own keepalives.
	event := authenticationEvent(0, arcl.ErrCloudAuthenticationExpired)
	if event.Type != "auth" || event.State != "expired" {
		t.Fatal("HTTP expiry was incorrectly presented as Router disconnection")
	}
	session.completed[firstRenewal] = arcl.SwapResponse{Body: []byte{0, 1, 0, 0, 0, 0}}
	controller.maintainCall(now.Add(arcl.CallKeepAliveInterval))
	if controller.active != call || controller.restartErr != nil || call.releaseRequestID != 0 || call.keepAliveAcks != 1 || call.keepAlivePending == 0 || call.keepAlivePending == firstRenewal || len(session.queued) != 2 {
		t.Fatal("authentication status interfered with the established call's renewal")
	}
}
