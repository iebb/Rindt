package main

import (
	"context"
	"errors"
	"time"
)

var errAccountStopped = errors.New("local account stopped")

const accountStopGracePeriod = 5 * time.Second

// A ready local account gets a bounded opportunity to release its provider
// call before its transports close. Ownership may be returned only after done.
func stopAccountSession(cancel context.CancelFunc, commands chan<- monitorCommand, done <-chan struct{}, ready bool, grace time.Duration) {
	if ready {
		timer := time.NewTimer(grace)
		defer timer.Stop()
		select {
		case <-done:
			return
		case commands <- monitorCommand{Type: "stop_account"}:
			select {
			case <-done:
				return
			case <-timer.C:
			}
		case <-timer.C:
		}
	}
	cancel()
	<-done
}
