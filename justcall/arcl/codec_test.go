package arcl

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"reflect"
	"testing"
)

func TestStringMapRoundTrip(t *testing.T) {
	values := map[string]string{"second": "two", "first": "one"}
	order := []string{"first", "second"}
	var e Encoder
	if err := e.StringMap(values, order); err != nil {
		t.Fatal(err)
	}
	decoded, decodedOrder, err := NewDecoder(e.Bytes()).StringMap()
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(decoded, values) || !reflect.DeepEqual(decodedOrder, order) {
		t.Fatalf("round trip mismatch: %#v %#v", decoded, decodedOrder)
	}
}

func TestStringRejectsTruncatedInput(t *testing.T) {
	d := NewDecoder([]byte{0, 0, 0, 4, 'a'})
	if _, err := d.String(); !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("got %v, want unexpected EOF", err)
	}
}

func TestConnect2Arguments(t *testing.T) {
	request := Connect2Request{
		ClientID:    0x01020304,
		RefClientID: 0x05060708,
		RouterID:    30682,
		RefRouterID: 30692,
	}
	data := request.MarshalArguments()
	if len(data) != 25 {
		t.Fatalf("got %d bytes, want 25", len(data))
	}
	if !bytes.Equal(data[:5], RequestPreamble[:]) {
		t.Fatal("request preamble mismatch")
	}
}

func TestDecodeCapturedConnect2ResponseShape(t *testing.T) {
	// Sanitized from a successful capture; client ID is replaced.
	data := []byte{
		0, 1, 1, 2, 3, 4,
		0, 84, 0, 64, 0, 44, 0, 24,
		0, 0, 0, 0, 0, 0, 0, 0,
		0, 0, 0, 0,
		0, 0, 0, 0,
	}
	response, err := DecodeConnect2Response(data)
	if err != nil {
		t.Fatal(err)
	}
	if !response.Success || response.SelectedClientID != 0x01020304 {
		t.Fatalf("unexpected response: %#v", response)
	}
	want := LevelCost{Cost0: 84, Cost1: 64, Cost2: 44, Cost3: 24}
	if response.PrimaryCost != want || response.SecondaryCost != (LevelCost{}) {
		t.Fatalf("unexpected costs: %#v %#v", response.PrimaryCost, response.SecondaryCost)
	}
}

func TestDecodeCapturedConnect1Response(t *testing.T) {
	selected, ok, err := DecodeConnect1Response([]byte{
		0x00, 0x01, 0x52, 0x20, 0xd9, 0xe8, 0x00, 0x00, 0x00, 0x00,
	})
	if err != nil {
		t.Fatal(err)
	}
	if !ok || selected != 0x5220d9e8 {
		t.Fatalf("got selected=%08x ok=%v", selected, ok)
	}
}

func TestDecodeRouterHint(t *testing.T) {
	hint, ok := DecodeRouterHint([]byte("RouterNodeI.cpp\x00Router.30692\x00RouterClient"))
	if !ok || hint != 30692 {
		t.Fatalf("hint=%d ok=%v", hint, ok)
	}
}

func TestDecodeCapturedResolveHosts(t *testing.T) {
	ports, err := DecodeResolveHosts([]byte{
		0x00, 0x01, 0x00, 0x00, 0x00, 0x02,
		0x00, 0x00, 0x00, 0x04, '3', '0', '3', '0',
		0x00, 0x00, 0x00, 0x04, '3', '0', '3', '1',
		0x00, 0x00, 0x00, 0x00,
	})
	if err != nil {
		t.Fatal(err)
	}
	if fmt.Sprint(ports) != "[3030 3031]" {
		t.Fatalf("got ports %v", ports)
	}
}

func TestSipGatewayRegistrationRoundTrip(t *testing.T) {
	want := SipGatewayRegistration{
		AccountURI:     "[username:user@example.invalid]",
		SIPPassword:    "sample",
		SIPNumber:      "+10000000000",
		SIPFlag:        "4",
		ChannelID:      "kcc",
		DeleteIntCode:  "1",
		AuthnamePrefix: "CMIJEGOM",
	}
	data, err := want.MarshalArguments()
	if err != nil {
		t.Fatal(err)
	}
	got, err := DecodeSipGatewayRegistration(data)
	if err != nil {
		t.Fatal(err)
	}
	if got != want {
		t.Fatalf("got %#v, want %#v", got, want)
	}
}

func TestDirectAgentCallMetadata(t *testing.T) {
	var magic [16]byte
	data, err := encodeDirectAgentCall(0x01020304, CmdLoginSession, "AccountEntry", []byte{1, 2}, "pwd", "credential", magic)
	if err != nil {
		t.Fatal(err)
	}
	d := NewDecoder(data)
	kind, err := d.Byte()
	if err != nil || kind != 0 {
		t.Fatalf("kind=%d err=%v", kind, err)
	}
	callID, err := d.Uint32()
	if err != nil || callID != 0x01020304 {
		t.Fatalf("call ID=%08x err=%v", callID, err)
	}
	metadata, order, err := d.StringMap()
	if err != nil {
		t.Fatal(err)
	}
	wantOrder := []string{"domain", "id", "pwd", "__magic", "__locate"}
	if !reflect.DeepEqual(order, wantOrder) || metadata["__locate"] != "direct" {
		t.Fatalf("metadata order=%v values=%v", order, metadata)
	}
}

func TestCapturedLoginSessionShape(t *testing.T) {
	data := EncodeLoginSession(
		"[username:+8521234567890@102286.cloud.justalk.com]",
		"com.rinkx.rinkx3420b67f-7efd-43be-a767-ab3a9176de75",
		"3420b67f-7efd-43be-a767-ab3a9176de75",
		"852",
	)
	if len(data) != 527 {
		t.Fatalf("got %d bytes, want captured length 527", len(data))
	}
}

func TestDecodeLoginSessionResponse(t *testing.T) {
	var e Encoder
	_ = e.WriteByte(0)
	_ = e.WriteByte(1)
	_ = e.String("102286_1234567")
	_ = e.String("sanitized-session-token")
	_ = e.StringMap(map[string]string{
		"mainAccount":       "Account.HK.HK0001",
		"mainAccountServer": "server.invalid",
		"publicHost":        "host.invalid",
	}, []string{"mainAccount", "mainAccountServer", "publicHost"})
	e.Uint32(0)
	_ = e.StringMap(map[string]string{"__server": "server.invalid"}, []string{"__server"})
	response, err := DecodeLoginSessionResponse(e.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if response.AccountSession != "102286_1234567" || response.Token != "sanitized-session-token" {
		t.Fatalf("unexpected login response: %#v", response)
	}
}
