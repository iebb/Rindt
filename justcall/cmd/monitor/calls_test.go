package main

import (
	"encoding/base64"
	"testing"
	"time"

	"github.com/iebb/justcall/arcl"
)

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
	controller := &callController{active: &activeCall{mediaRequest: &arcl.SwapRequest{}}}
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
