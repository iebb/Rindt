package main

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/iebb/justcall/arcl"
)

func identityFixture() arcl.OnlineMessage {
	return arcl.OnlineMessage{Body: "hello", Metadata: map[string]string{
		"Sip.Message.From": "sip:+85260000001@example.test", "provider-id": "message-42",
	}}
}

func TestStableMessageKeySurvivesPhoneAndServerAccountIndexChanges(t *testing.T) {
	message := identityFixture()
	phone := smsMonitorEvent(0, message).withAccount("+85261234567")
	server := smsMonitorEvent(3, message).withAccount("+85261234567")
	if phone.MessageKey == "" || phone.MessageKey != server.MessageKey {
		t.Fatalf("phone/server stable keys differ: %q %q", phone.MessageKey, server.MessageKey)
	}
	if phone.EventID == server.EventID {
		t.Fatal("legacy IDs must retain their existing account-index behavior")
	}
	if server.EventID != "94dab1360ec77ff077ea29fed04bc5a5e126c7fc9883ae9aa2975aa215c6f3c6" {
		t.Fatalf("existing event ID changed: %s", server.EventID)
	}
	other := smsMonitorEvent(0, message).withAccount("+85361234567")
	if other.MessageKey == phone.MessageKey {
		t.Fatal("same payload on distinct full numbers must not share a stable key")
	}
}

func TestStableMessageKeyRetainsProviderMetadataAndOfflineIdentity(t *testing.T) {
	message := identityFixture()
	online := smsMonitorEvent(0, message).withAccount("+85261234567")
	var offline monitorEvent
	emitOfflineMessages(7, []arcl.OfflineMessage{{Message: message}}, func(event monitorEvent) {
		offline = event.withAccount("+85261234567")
	})
	if offline.MessageKey != online.MessageKey {
		t.Fatal("natural offline replay must retain the same stable key")
	}
	message.Metadata["provider-id"] = "message-43"
	if smsMonitorEvent(0, message).withAccount("+85261234567").MessageKey == online.MessageKey {
		t.Fatal("distinct provider messages with equal text must remain distinct")
	}
	encoded, err := json.Marshal(online)
	if err != nil {
		t.Fatal(err)
	}
	text := string(encoded)
	if !strings.Contains(text, `"message_key":"v1:`) || !strings.Contains(text, `"event_id":`) || strings.Contains(text, "messageFingerprint") {
		t.Fatalf("unexpected event wire fields: %s", text)
	}
}
