package main

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

func ownershipEvent(t *testing.T, events <-chan monitorEvent) monitorEvent {
	t.Helper()
	select {
	case event := <-events:
		return event
	case <-time.After(time.Second):
		t.Fatal("account ownership event did not arrive")
		return monitorEvent{}
	}
}

func ownershipHarness(t *testing.T, paused, yield bool, run accountWorkerRun) (chan monitorCommand, <-chan monitorEvent) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	commands := make(chan monitorCommand, 16)
	events := make(chan monitorEvent, 32)
	done := make(chan struct{})
	go func() {
		defer close(done)
		runAccountOwnership(ctx, 0, paused, yield, commands, run, func(event monitorEvent) { events <- event })
	}()
	t.Cleanup(func() {
		cancel()
		select {
		case <-done:
		case <-time.After(time.Second):
			t.Error("account owner did not close its worker")
		}
	})
	return commands, events
}

func TestAccountSuspendWaitsForAllWorkerTransports(t *testing.T) {
	started := make(chan struct{})
	closed := make(chan struct{})
	cancelled := make(chan struct{})
	commands, events := ownershipHarness(t, false, true, func(ctx context.Context, _ chan monitorCommand, _ func()) error {
		close(started)
		<-ctx.Done()
		close(cancelled)
		<-closed
		return ctx.Err()
	})
	<-started
	commands <- monitorCommand{Type: "account_suspend", RequestID: "takeover-1"}
	<-cancelled
	select {
	case event := <-events:
		t.Fatalf("pause acknowledged before transports closed: %+v", event)
	default:
	}
	close(closed)
	event := ownershipEvent(t, events)
	if event.Type != "account_control" || event.State != "paused" || event.RequestID != "takeover-1" {
		t.Fatalf("unexpected pause result: %+v", event)
	}
}

func TestInitiallyPausedAccountDoesNotLoginUntilResume(t *testing.T) {
	var starts atomic.Int32
	commands, events := ownershipHarness(t, true, true, func(ctx context.Context, _ chan monitorCommand, ready func()) error {
		starts.Add(1)
		ready()
		<-ctx.Done()
		return ctx.Err()
	})
	if event := ownershipEvent(t, events); event.State != "paused" || starts.Load() != 0 {
		t.Fatalf("persisted ownership started account: event=%+v starts=%d", event, starts.Load())
	}
	commands <- monitorCommand{Type: "account_resume", RequestID: "return-1"}
	if event := ownershipEvent(t, events); event.State != "resuming" || event.RequestID != "return-1" {
		t.Fatalf("unexpected resume: %+v", event)
	}
	deadline := time.Now().Add(time.Second)
	for starts.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(time.Millisecond)
	}
	if starts.Load() != 1 {
		t.Fatalf("resume started %d workers", starts.Load())
	}
}

func TestReadyAccountPausesInItsOwnCommandLoop(t *testing.T) {
	readySignal := make(chan struct{})
	commands, events := ownershipHarness(t, false, true, func(ctx context.Context, commands chan monitorCommand, ready func()) error {
		ready()
		close(readySignal)
		select {
		case <-ctx.Done():
			return errors.New("ready session was cancelled without checking active call")
		case command := <-commands:
			controller := &callController{emit: func(monitorEvent) {}}
			controller.processCommand(command)
			return controller.err()
		}
	})
	<-readySignal
	commands <- monitorCommand{Type: "account_suspend", RequestID: "takeover-ready"}
	if event := ownershipEvent(t, events); event.State != "paused" || event.RequestID != "takeover-ready" {
		t.Fatalf("unexpected pause: %+v", event)
	}
}

func TestSuspendDoesNotInterruptExistingCall(t *testing.T) {
	var event monitorEvent
	rejected := false
	call := &activeCall{callID: 7, accepted: true}
	controller := &callController{active: call, emit: func(e monitorEvent) { event = e }}
	controller.processCommand(monitorCommand{Type: "account_suspend", RequestID: "takeover", pauseRejected: func() { rejected = true }})
	if controller.err() != nil || controller.active != call || !rejected || event.State != "rejected" || event.ErrorCode != "call_in_progress" {
		t.Fatalf("suspend interrupted call: event=%+v err=%v", event, controller.err())
	}
}

func TestOnlyConfirmedSessionReplacementYields(t *testing.T) {
	for _, tt := range []struct {
		name  string
		yield bool
		err   error
		state string
	}{
		{"known replacement", true, fmt.Errorf("AccountAlive ended: %w", arcl.ErrAccountAliveDisconnected), "paused"},
		{"ordinary connection failure", true, errors.New("socket closed"), "failed"},
		{"legacy server mode", false, arcl.ErrAccountAliveDisconnected, "failed"},
	} {
		t.Run(tt.name, func(t *testing.T) {
			_, events := ownershipHarness(t, false, tt.yield, func(context.Context, chan monitorCommand, func()) error { return tt.err })
			event := ownershipEvent(t, events)
			if event.State != tt.state {
				t.Fatalf("unexpected state: %+v", event)
			}
			if tt.state == "paused" && event.ErrorCode != "session_replaced" {
				t.Fatalf("missing replacement code: %+v", event)
			}
		})
	}
}

func TestLoadPausedAccountsUsesStableNumbersAndFailsOnCorruptState(t *testing.T) {
	path := filepath.Join(t.TempDir(), "ownership.json")
	if err := os.WriteFile(path, []byte(`{"accounts":{"+8613800000001":{"owner":"phone"}}}`), 0600); err != nil {
		t.Fatal(err)
	}
	accounts, err := loadPausedAccounts(path)
	if err != nil || accounts["+8613800000001"] == nil {
		t.Fatalf("read state: %v, %v", accounts, err)
	}
	if err := os.WriteFile(path, []byte(`{"accounts":`), 0600); err != nil {
		t.Fatal(err)
	}
	if _, err := loadPausedAccounts(path); err == nil {
		t.Fatal("corrupt ownership state silently resumed account")
	}
}

func TestReturnCannotRaceAheadOfClosingLocalOwner(t *testing.T) {
	started, closing, finish := make(chan struct{}), make(chan struct{}), make(chan struct{})
	commands, events := ownershipHarness(t, false, true, func(ctx context.Context, _ chan monitorCommand, _ func()) error {
		close(started)
		<-ctx.Done()
		close(closing)
		<-finish
		return ctx.Err()
	})
	<-started
	commands <- monitorCommand{Type: "account_suspend", RequestID: "take"}
	<-closing
	commands <- monitorCommand{Type: "account_resume", RequestID: "too-early"}
	if event := ownershipEvent(t, events); event.State != "rejected" || event.ErrorCode != "pause_in_progress" || event.RequestID != "too-early" {
		t.Fatalf("resumed before closing prior owner: %+v", event)
	}
	close(finish)
	if event := ownershipEvent(t, events); event.State != "paused" || event.RequestID != "take" {
		t.Fatalf("pending suspension did not complete: %+v", event)
	}
}

func TestRejectedSuspendAllowsLaterReturnAndSuspension(t *testing.T) {
	readySignal := make(chan struct{})
	var commands chan monitorCommand
	var events <-chan monitorEvent
	eventSink := make(chan monitorEvent, 8)
	commands, events = ownershipHarness(t, false, true, func(ctx context.Context, commands chan monitorCommand, ready func()) error {
		controller := &callController{active: &activeCall{callID: 7}, emit: func(event monitorEvent) { eventSink <- event }}
		ready()
		close(readySignal)
		for {
			select {
			case <-ctx.Done():
				return ctx.Err()
			case command := <-commands:
				controller.processCommand(command)
				controller.active = nil // The existing call finishes after the first rejection.
				if err := controller.err(); err != nil {
					return err
				}
			}
		}
	})
	<-readySignal
	commands <- monitorCommand{Type: "account_suspend", RequestID: "busy"}
	if event := ownershipEvent(t, eventSink); event.ErrorCode != "call_in_progress" {
		t.Fatalf("expected busy call: %+v", event)
	}
	commands <- monitorCommand{Type: "account_suspend", RequestID: "idle"}
	if event := ownershipEvent(t, events); event.State != "paused" || event.RequestID != "idle" {
		t.Fatalf("rejected request left ownership stuck: %+v", event)
	}
}

func TestExpiredCloudAuthenticationPausesEvenWithoutReplacementFlag(t *testing.T) {
	var starts atomic.Int32
	commands, events := ownershipHarness(t, false, false, func(ctx context.Context, _ chan monitorCommand, ready func()) error {
		if starts.Add(1) == 1 {
			return fmt.Errorf("refresh: %w", arcl.ErrCloudAuthenticationExpired)
		}
		ready()
		<-ctx.Done()
		return ctx.Err()
	})
	if event := ownershipEvent(t, events); event.State != "paused" || event.ErrorCode != "authentication_expired" {
		t.Fatalf("expired credentials did not pause: %+v", event)
	}
	time.Sleep(1100 * time.Millisecond)
	if starts.Load() != 1 {
		t.Fatalf("expired credentials restarted automatically %d times", starts.Load())
	}
	commands <- monitorCommand{Type: "account_resume", RequestID: "explicit-retry"}
	if event := ownershipEvent(t, events); event.State != "resuming" {
		t.Fatalf("explicit resume rejected: %+v", event)
	}
}

func TestAutomaticResumeVerifiesBeforeAcknowledgingOrStarting(t *testing.T) {
	for _, failure := range []error{arcl.ErrCloudAuthenticationExpired, errors.New("temporary HTTP outage"), nil} {
		t.Run(fmt.Sprint(failure), func(t *testing.T) {
			ctx, cancel := context.WithCancel(context.Background())
			defer cancel()
			commands := make(chan monitorCommand, 1)
			events := make(chan monitorEvent, 8)
			var starts, checks atomic.Int32
			done := make(chan struct{})
			go func() {
				defer close(done)
				runAccountOwnership(ctx, 0, true, true, commands, func(ctx context.Context, _ chan monitorCommand, _ func()) error {
					starts.Add(1)
					<-ctx.Done()
					return ctx.Err()
				}, func(event monitorEvent) { events <- event }, func(context.Context) error { checks.Add(1); return failure })
			}()
			ownershipEvent(t, events)
			commands <- monitorCommand{Type: "account_resume", RequestID: "watchdog", ValidateCredentials: true}
			event := ownershipEvent(t, events)
			if checks.Load() != 1 {
				t.Fatal("automatic return skipped fresh validation")
			}
			if failure != nil {
				expected := "credential_check_failed"
				if errors.Is(failure, arcl.ErrCloudAuthenticationExpired) {
					expected = "authentication_expired"
				}
				if event.State != "rejected" || event.ErrorCode != expected || starts.Load() != 0 {
					t.Fatalf("invalid automatic return: %+v starts=%d", event, starts.Load())
				}
			} else if event.State != "resuming" {
				t.Fatalf("verified return was not acknowledged: %+v", event)
			}
			cancel()
			<-done
		})
	}
}
