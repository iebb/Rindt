package main

import (
	"fmt"
	"time"

	"github.com/iebb/justcall/arcl"
)

type routerHealthTransport interface {
	WriteRPC(string, string, []byte) (uint32, error)
	ReadRPC(uint32, time.Duration) ([]byte, error)
}

// This is the same request and three-second schedule used by
// callController.maintainSecondary. Short reads leave media packets buffered
// in TLSConn and allow the phone's audio loop to run while the reply is pending.
type mobileRouterHealth struct {
	lastProbe time.Time
	sentAt    time.Time
	pendingID uint32
	waiting   bool
}

func (health *mobileRouterHealth) poll(conn routerHealthTransport, now time.Time) error {
	if !health.waiting {
		if now.Sub(health.lastProbe) < 3*time.Second {
			return nil
		}
		id, err := conn.WriteRPC("clientResolveHosts.RouterClient.Common", "Router", arcl.EncodeResolveHosts("AccountEntry"))
		if err != nil {
			return fmt.Errorf("health request: %w", err)
		}
		health.pendingID, health.waiting, health.sentAt = id, true, now
	}
	body, err := conn.ReadRPC(health.pendingID, time.Millisecond)
	if err != nil {
		if isTimeout(err) && now.Sub(health.sentAt) < time.Second {
			return nil
		}
		return fmt.Errorf("health response: %w", err)
	}
	if _, err := arcl.DecodeResolveHosts(body); err != nil {
		return fmt.Errorf("health response: %w", err)
	}
	health.waiting = false
	health.lastProbe = now
	return nil
}
