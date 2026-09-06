package main

import (
	"testing"

	"github.com/iebb/justcall/arcl"
)

func TestSMSContentFromNativePayload(t *testing.T) {
	message := arcl.OnlineMessage{Body: `{"MtcSmgwMessageFromKey":"<sip:+15551234567@example.test>","MtcSmgwMessageKey":"hello"}`}
	sender, text := smsContent(message)
	if sender != "+15551234567" || text != "hello" {
		t.Fatalf("sender=%q text=%q", sender, text)
	}
}

func TestSMSContentFromMetadataPayload(t *testing.T) {
	message := arcl.OnlineMessage{Metadata: map[string]string{
		"notification": `{"MtcSmgwMessageFromKey":"tel:+819012345678","MtcSmgwMessageKey":"hello"}`,
	}}
	sender, text := smsContent(message)
	if sender != "+819012345678" || text != "hello" {
		t.Fatalf("sender=%q text=%q", sender, text)
	}
}

func TestSMSContentFromNativeMetadata(t *testing.T) {
	message := arcl.OnlineMessage{
		Metadata: map[string]string{"Sip.Message.From": "sip:+447700900123@example.test"},
		Body:     "hello",
	}
	sender, text := smsContent(message)
	if sender != "+447700900123" || text != "hello" {
		t.Fatalf("sender=%q text=%q", sender, text)
	}
}

func TestAccountNumber(t *testing.T) {
	if got := accountNumber(arcl.Account{E164: "15551234567"}); got != "+15551234567" {
		t.Fatalf("account number = %q", got)
	}
	if got := accountNumber(arcl.Account{CountryCode: "+81", Mobile: "9012345678"}); got != "+819012345678" {
		t.Fatalf("fallback account number = %q", got)
	}
}
