package main

import (
	"context"
	"errors"
	"fmt"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

func TestInitialConnectionAndReconnectRefreshRouterCredential(t *testing.T) {
	start := time.Now()
	account := arcl.Account{HTTPToken: "synthetic-http"}
	count := 0
	c := routerCredentials{fetch: func(context.Context, arcl.Account) (string, error) {
		count++
		if count == 1 {
			return "first-login", nil
		}
		return "renewed-login", nil
	}}
	if updated, err := c.refresh(context.Background(), &account, start); err != nil || !updated || account.PhoneLoginToken != "first-login" {
		t.Fatal("initial login token was not refreshed")
	}
	if updated, _ := c.refresh(context.Background(), &account, start.Add(time.Second)); updated || count != 1 {
		t.Fatal("transient reconnect flooded credential endpoint")
	}
	if updated, err := c.refresh(context.Background(), &account, start.Add(15*24*time.Hour)); err != nil || !updated || account.PhoneLoginToken != "renewed-login" {
		t.Fatal("long-running process reused expired startup token")
	}
}

func TestCredentialRefreshRetriesWithoutDestroyingCachedToken(t *testing.T) {
	start := time.Now()
	account := arcl.Account{PhoneLoginToken: "cached"}
	count := 0
	c := routerCredentials{fetch: func(context.Context, arcl.Account) (string, error) {
		count++
		if count == 1 {
			return "", errors.New("temporary outage")
		}
		return "recovered", nil
	}}
	if _, err := c.refresh(context.Background(), &account, start); err == nil || account.PhoneLoginToken != "cached" {
		t.Fatal("temporary refresh failure destroyed credential")
	}
	if updated, err := c.refresh(context.Background(), &account, start.Add(30*time.Second)); err != nil || !updated || account.PhoneLoginToken != "recovered" {
		t.Fatal("credential refresh did not recover automatically")
	}
}

func TestAccountHeartbeatRequiresAnAcknowledgedRPC(t *testing.T) {
	start := time.Now()
	session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
	h := accountHeartbeat{interval: 30 * time.Second, timeout: 15 * time.Second, next: start}
	if healthy, err := h.poll(session, start, true); healthy || err != nil || len(session.queued) != 1 {
		t.Fatal("heartbeat incorrectly treats sending as healthy")
	}
	if session.queued[0].Command != "getRelations.User.User" {
		t.Fatal("heartbeat is not read-only")
	}
	if _, err := h.poll(session, start.Add(14*time.Second), true); err != nil || len(session.queued) != 1 {
		t.Fatal("duplicate heartbeat or premature timeout")
	}
	session.completed[h.pending] = arcl.SwapResponse{Status: 0}
	if healthy, err := h.poll(session, start.Add(14*time.Second), true); !healthy || err != nil {
		t.Fatal("acknowledged heartbeat did not mark the account healthy")
	}
	if _, err := h.poll(session, start.Add(43*time.Second), true); err != nil || len(session.queued) != 1 {
		t.Fatal("heartbeat interval ignored")
	}
	_, _ = h.poll(session, start.Add(44*time.Second), true)
	if _, err := h.poll(session, start.Add(59*time.Second), true); err == nil {
		t.Fatal("stalled account never triggered reconnect")
	}
}

func TestAccountHeartbeatRejectsInvalidSession(t *testing.T) {
	session := &fakeCallSession{completed: make(map[uint32]arcl.SwapResponse)}
	start := time.Now()
	h := accountHeartbeat{interval: 30 * time.Second, timeout: 15 * time.Second}
	_, _ = h.poll(session, start, true)
	session.completed[h.pending] = arcl.SwapResponse{Status: 393216}
	if _, err := h.poll(session, start.Add(time.Second), true); err == nil {
		t.Fatal("rejected session was reported healthy")
	}
}

func TestAccountAliveOutageTriggersReconnect(t *testing.T) {
	start := time.Now()
	session := &fakeCallSession{}
	h := accountHeartbeat{interval: 30 * time.Second, timeout: 15 * time.Second, next: start.Add(time.Minute)}
	_, _ = h.poll(session, start, false)
	if _, err := h.poll(session, start.Add(14*time.Second), true); err != nil {
		t.Fatal("short AccountAlive failover was fatal")
	}
	_, _ = h.poll(session, start.Add(20*time.Second), false)
	if _, err := h.poll(session, start.Add(35*time.Second), false); err == nil {
		t.Fatal("dead AccountAlive client left the account online forever")
	}
}

func TestAccountAliveStartupRejectsInvalidatedSessionImmediately(t *testing.T) {
	client := arcl.NewAccountAliveClient("synthetic-ca")
	failures := make(chan error, 1)
	failures <- arcl.ErrAccountAliveDisconnected
	ctx, cancel := context.WithTimeout(context.Background(), time.Second)
	defer cancel()
	if err := waitForAccountAlive(ctx, client, failures, time.Minute); !errors.Is(err, arcl.ErrAccountAliveDisconnected) {
		t.Fatalf("startup ignored invalidated account session: %v", err)
	}
}

func TestExpiredRefreshCannotFallBackToCachedCredentialsDuringThrottle(t *testing.T) {
	start := time.Now()
	account := arcl.Account{PhoneLoginToken: "cached"}
	calls := 0
	credentials := routerCredentials{fetch: func(context.Context, arcl.Account) (string, error) {
		calls++
		return "", arcl.ErrCloudAuthenticationExpired
	}}
	for _, now := range []time.Time{start, start.Add(time.Second), start.Add(20 * time.Second)} {
		_, err := credentials.refresh(context.Background(), &account, now)
		if !errors.Is(err, arcl.ErrCloudAuthenticationExpired) {
			t.Fatalf("expired authentication became retryable: %v", err)
		}
	}
	if calls != 1 {
		t.Fatalf("throttled expiry made %d requests", calls)
	}
}

func TestTerminalAccountLoginCodesDoNotClassifyNetworkOrUnknownRPCFailures(t *testing.T) {
	for _, test := range []struct {
		err  error
		code string
	}{
		{fmt.Errorf("provider: %w", arcl.ErrAccountAliveDisconnected), "session_replaced"},
		{fmt.Errorf("cloud: %w", arcl.ErrCloudAuthenticationExpired), "authentication_expired"},
		{errors.New("socket EOF"), ""}, {errors.New("inner RPC status 393216"), ""}, {nil, ""},
	} {
		if actual := terminalAccountLoginCode(test.err); actual != test.code {
			t.Fatalf("%v classified as %q", test.err, actual)
		}
	}
}
