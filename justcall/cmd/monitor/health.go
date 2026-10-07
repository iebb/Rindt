package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"time"

	"github.com/iebb/justcall/arcl"
)

// Each reconnect loop owns its credentials. A running session has its own
// token, but a new login must not reuse an expired phone-login token forever.
type routerCredentials struct {
	nextRefresh time.Time
	expired     error
	fetch       func(context.Context, arcl.Account) (string, error)
}

func (c *routerCredentials) refresh(ctx context.Context, account *arcl.Account, now time.Time) (bool, error) {
	if now.Before(c.nextRefresh) {
		return false, c.expired
	}
	// Bound cloud requests during a Router outage; retain a cached credential
	// on temporary HTTP failures, then retry the refresh in 30 seconds.
	c.nextRefresh = now.Add(30 * time.Second)
	token, err := c.fetch(ctx, *account)
	if err != nil {
		if errors.Is(err, arcl.ErrCloudAuthenticationExpired) {
			c.expired = err
		}
		return false, err
	}
	c.expired = nil
	if token == "" {
		return false, fmt.Errorf("Router credential refresh returned an empty token")
	}
	account.PhoneLoginToken = token
	return true, nil
}

// A transport write or a live process is not proof that the account session
// still works. Keep one read-only RPC in flight and require its response.
type accountHeartbeat struct {
	index       int
	interval    time.Duration
	timeout     time.Duration
	next        time.Time
	pending     uint32
	sent        time.Time
	aliveLostAt time.Time
}

func (h *accountHeartbeat) poll(session callSession, now time.Time, alive bool) (bool, error) {
	if alive {
		if !h.aliveLostAt.IsZero() {
			log.Printf("account %d: AccountAlive recovered after %s", h.index, now.Sub(h.aliveLostAt).Round(time.Millisecond))
		}
		h.aliveLostAt = time.Time{}
	} else if h.aliveLostAt.IsZero() {
		h.aliveLostAt = now
		log.Printf("account %d: AccountAlive unavailable; waiting up to %s for recovery", h.index, h.timeout)
	} else if now.Sub(h.aliveLostAt) >= h.timeout {
		return false, fmt.Errorf("AccountAlive unavailable for %s; reconnecting account", h.timeout)
	}
	if h.pending != 0 {
		if response, ok := session.TakeResponse(h.pending); ok {
			if response.Status != 0 {
				return false, fmt.Errorf("account keepalive rejected with status %d", response.Status)
			}
			h.pending = 0
			h.next = now.Add(h.interval)
			log.Printf("account %d: keepalive ok elapsed=%s account_alive=%v", h.index, now.Sub(h.sent).Round(time.Millisecond), alive)
			return alive, nil
		}
		if now.Sub(h.sent) >= h.timeout {
			return false, fmt.Errorf("account keepalive timed out after %s; reconnecting account", h.timeout)
		}
		return false, nil
	}
	if !now.Before(h.next) {
		h.pending = session.Queue("getRelations.User.User", arcl.RequestPreamble[:], map[string]string{"id": "#User"}, []string{"id"})
		h.sent = now
	}
	return false, nil
}
