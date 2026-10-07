//go:build ios

package main

/*
#include <stdlib.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"sync"
	"sync/atomic"
	"time"
	"unsafe"

	"github.com/iebb/justcall/arcl"
)

type mobileSession struct {
	cancel         context.CancelFunc
	commands       chan monitorCommand
	events         chan monitorEvent
	mediaDone      <-chan struct{}
	accountSession bool
	ready          atomic.Bool
	stopping       atomic.Bool
}

var mobileSessions sync.Map
var mobileSequence atomic.Int64
var mobileMediaSessions mobileMediaCoordinator

// RindtStart starts a cancellable instance of the same Router used by Jochen.
// The account credentials and pinned CA path are supplied by the iOS app.
//
//export RindtStart
func RindtStart(configuration *C.char) C.longlong {
	var config struct {
		Account         arcl.Account `json:"account"`
		CAPath          string       `json:"ca_path"`
		RegisterGateway bool         `json:"register_gateway"`
	}
	if json.Unmarshal([]byte(C.GoString(configuration)), &config) != nil || config.Account.PhoneLoginToken == "" || config.CAPath == "" {
		return 0
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	session := &mobileSession{cancel: cancel, commands: make(chan monitorCommand, 128), events: make(chan monitorEvent, 256), mediaDone: done, accountSession: true}
	handle := mobileSequence.Add(1)
	mobileSessions.Store(handle, session)
	emit := func(event monitorEvent) {
		if session.stopping.Load() {
			return
		}
		event = event.withAccount(accountNumber(config.Account))
		if event.Type == "call_audio" {
			select {
			case session.events <- event:
			default:
			}
		} else {
			select {
			case session.events <- event:
			case <-ctx.Done():
			}
		}
	}
	go func() {
		defer close(done)
		reconnecting := false
		for ctx.Err() == nil && !session.stopping.Load() {
			session.ready.Store(false)
			emit(connectionAttemptEvent(0, reconnecting))
			reconnecting = true
			err := monitorAccountContext(ctx, config.RegisterGateway, 0, config.Account, config.CAPath, arcl.DefaultRouterEndpoints[0], arcl.DefaultRouterID, 30*time.Second, 15*time.Second, session.commands, func() { session.ready.Store(true) }, emit)
			session.ready.Store(false)
			if ctx.Err() != nil || session.stopping.Load() {
				return
			}
			if code := terminalAccountLoginCode(err); code != "" {
				// Keep this final event pollable until Swift closes the handle.
				emit(accountControlEvent(0, "paused", "", code))
				return
			}
			if err != nil {
				emit(connectionFailureEvent(0, err))
			}
			select {
			case <-ctx.Done():
				return
			case <-time.After(3 * time.Second):
			}
		}
	}()
	return C.longlong(handle)
}

// RindtStartMedia opens media without a second account login. Failed sessions
// remain pollable until RindtStop so the final event cannot disappear before
// Swift consumes it.
//
//export RindtStartMedia
func RindtStartMedia(configuration *C.char) C.longlong {
	var config mobileMediaConfig
	if json.Unmarshal([]byte(C.GoString(configuration)), &config) != nil || config.validate() != nil {
		return 0
	}
	lease, err := mobileMediaSessions.acquire(context.Background(), config)
	if err != nil {
		return 0
	}
	session := &mobileSession{
		cancel:    lease.cancel,
		commands:  make(chan monitorCommand, 128),
		events:    make(chan monitorEvent, 256),
		mediaDone: lease.done,
	}
	handle := mobileSequence.Add(1)
	mobileSessions.Store(handle, session)
	emit := func(event monitorEvent) {
		if event.Type == "call_audio" {
			select {
			case session.events <- event:
			default:
			}
		} else {
			select {
			case session.events <- event:
			case <-lease.ctx.Done():
			}
		}
	}
	go mobileMediaSessions.run(config, lease, session.commands, emit, connectMobileMedia)
	return C.longlong(handle)
}

//export RindtCommand
func RindtCommand(handle C.longlong, body *C.char) C.int {
	value, ok := mobileSessions.Load(int64(handle))
	if !ok {
		return 0
	}
	var command monitorCommand
	if json.Unmarshal([]byte(C.GoString(body)), &command) != nil {
		return 0
	}
	select {
	case value.(*mobileSession).commands <- command:
		return 1
	default:
		return 0
	}
}

//export RindtPoll
func RindtPoll(handle C.longlong) *C.char {
	value, ok := mobileSessions.Load(int64(handle))
	if !ok {
		return nil
	}
	select {
	case event := <-value.(*mobileSession).events:
		raw, err := json.Marshal(event)
		if err != nil {
			return nil
		}
		return C.CString(string(raw))
	default:
		return nil
	}
}

//export RindtStop
func RindtStop(handle C.longlong) {
	if value, ok := mobileSessions.LoadAndDelete(int64(handle)); ok {
		session := value.(*mobileSession)
		session.stopping.Store(true)
		if session.accountSession {
			stopAccountSession(session.cancel, session.commands, session.mediaDone, session.ready.Load(), accountStopGracePeriod)
		} else {
			session.cancel()
			if session.mediaDone != nil {
				<-session.mediaDone
			}
		}
	}
}

//export RindtFree
func RindtFree(value *C.char) { C.free(unsafe.Pointer(value)) }
