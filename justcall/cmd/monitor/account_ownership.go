package main

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sync"
	"time"
)

// accountPaused is returned only from the account worker's own command loop,
// where checking for an existing call and stopping new work are serialized.
type accountPaused struct{ requestID string }

func (e *accountPaused) Error() string { return "account paused for mobile ownership" }

func accountControlEvent(index int, state, requestID, code string) monitorEvent {
	return monitorEvent{Type: "account_control", AccountIndex: index, State: state, RequestID: requestID, ErrorCode: code}
}

func loadPausedAccounts(path string) (map[string]json.RawMessage, error) {
	if path == "" {
		return nil, nil
	}
	body, err := os.ReadFile(path)
	if errors.Is(err, os.ErrNotExist) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("read account ownership state: %w", err)
	}
	var state struct {
		Accounts map[string]json.RawMessage `json:"accounts"`
	}
	if err := json.Unmarshal(body, &state); err != nil {
		return nil, fmt.Errorf("decode account ownership state: %w", err)
	}
	return state.Accounts, nil
}

type accountWorkerRun func(context.Context, chan monitorCommand, func()) error

// accountWorker separates startup cancellation from a pause request made once
// calls can exist. The mutex closes the race between onReady and suspension.
type accountWorker struct {
	mu       sync.Mutex
	ready    bool
	cancel   context.CancelFunc
	commands chan monitorCommand
	done     chan error
	pauseID  string
	pausing  bool
}

func startAccountWorker(ctx context.Context, run accountWorkerRun) *accountWorker {
	ctx, cancel := context.WithCancel(ctx)
	worker := &accountWorker{cancel: cancel, commands: make(chan monitorCommand, 128), done: make(chan error, 1)}
	go func() {
		defer cancel()
		worker.done <- run(ctx, worker.commands, func() {
			worker.mu.Lock()
			defer worker.mu.Unlock()
			if ctx.Err() == nil {
				worker.ready = true
			}
		})
	}()
	return worker
}

func (worker *accountWorker) suspend(command monitorCommand) (monitorCommand, bool) {
	worker.mu.Lock()
	defer worker.mu.Unlock()
	worker.pausing = true
	worker.pauseID = command.RequestID
	if worker.ready {
		command.pauseRejected = func() {
			worker.mu.Lock()
			defer worker.mu.Unlock()
			worker.pausing = false
			worker.pauseID = ""
		}
		return command, false
	}
	worker.cancel()
	return command, true
}

// runAccountOwnership does not acknowledge a pause until run has returned.
// Its runner must close every account, media and AccountAlive connection before
// returning. A paused account never restarts on a timer or a process reconnect.
func runAccountOwnership(ctx context.Context, index int, initiallyPaused, yieldOnDisconnect bool, commands <-chan monitorCommand, run accountWorkerRun, emit func(monitorEvent), verify ...func(context.Context) error) {
	paused := initiallyPaused
	var worker *accountWorker
	var result <-chan error
	var retry <-chan time.Time
	var timer *time.Timer
	backoff := time.Second
	start := func() {
		worker = startAccountWorker(ctx, run)
		result = worker.done
		retry = nil
	}
	if paused {
		emit(accountControlEvent(index, "paused", "", ""))
	} else {
		start()
	}
	defer func() {
		if timer != nil {
			timer.Stop()
		}
		if worker != nil {
			worker.cancel()
			<-worker.done
		}
	}()
	for {
		select {
		case <-ctx.Done():
			return
		case command, ok := <-commands:
			if !ok {
				return
			}
			switch command.Type {
			case "account_suspend":
				if paused {
					emit(accountControlEvent(index, "paused", command.RequestID, ""))
				} else if worker == nil {
					paused, retry = true, nil
					if timer != nil {
						timer.Stop()
					}
					emit(accountControlEvent(index, "paused", command.RequestID, ""))
				} else {
					worker.mu.Lock()
					alreadyPausing := worker.pausing
					worker.mu.Unlock()
					if alreadyPausing {
						emit(accountControlEvent(index, "rejected", command.RequestID, "pause_in_progress"))
						continue
					}
					prepared, handled := worker.suspend(command)
					if handled {
						continue
					}
					// The worker decides whether its current call allows suspension.
					select {
					case worker.commands <- prepared:
					default:
						prepared.pauseRejected()
						emit(accountControlEvent(index, "rejected", command.RequestID, "command_queue_full"))
					}
				}
			case "account_resume":
				if worker != nil {
					worker.mu.Lock()
					pausing := worker.pausing
					worker.mu.Unlock()
					if pausing {
						emit(accountControlEvent(index, "rejected", command.RequestID, "pause_in_progress"))
						continue
					}
				}
				if command.ValidateCredentials && worker == nil {
					verificationCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
					var err error
					if len(verify) == 0 {
						err = errors.New("credential verification unavailable")
					} else {
						err = verify[0](verificationCtx)
					}
					cancel()
					if err != nil {
						paused, retry = true, nil
						if timer != nil {
							timer.Stop()
						}
						code := terminalAccountLoginCode(err)
						if code == "" {
							code = "credential_check_failed"
						}
						emit(accountControlEvent(index, "rejected", command.RequestID, code))
						continue
					}
				}
				paused = false
				emit(accountControlEvent(index, "resuming", command.RequestID, ""))
				if worker == nil {
					if timer != nil {
						timer.Stop()
					}
					start()
				}
			default:
				if worker == nil || paused {
					if command.Type == "dial_call" {
						emit(monitorEvent{Type: "call", AccountIndex: index, State: "dial_rejected", RequestID: command.RequestID, ErrorCode: "account_paused"})
					}
					continue
				}
				// Do not let a full PCM queue block account ownership commands.
				select {
				case worker.commands <- command:
				default:
					if command.Type != "call_audio" {
						emit(monitorEvent{Type: "status", AccountIndex: index, ErrorCode: "command_queue_full"})
					}
				}
			}
		case err := <-result:
			worker.mu.Lock()
			ready, wasPausing, pauseID := worker.ready, worker.pausing, worker.pauseID
			worker.mu.Unlock()
			worker, result = nil, nil
			var requested *accountPaused
			code := ""
			if errors.As(err, &requested) {
				wasPausing, pauseID = true, requested.requestID
			} else if terminal := terminalAccountLoginCode(err); terminal == "authentication_expired" || (terminal == "session_replaced" && yieldOnDisconnect) {
				wasPausing, code = true, terminal
			}
			if wasPausing {
				paused = true
				emit(accountControlEvent(index, "paused", pauseID, code))
				continue
			}
			if err != nil && ctx.Err() == nil {
				emit(connectionFailureEvent(index, err))
			}
			if ready {
				backoff = time.Second
			}
			timer = time.NewTimer(backoff)
			retry = timer.C
			if !ready {
				backoff = minDuration(backoff*2, 5*time.Second)
			}
		case <-retry:
			start()
		}
	}
}
