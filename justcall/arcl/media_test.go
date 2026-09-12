package arcl

import (
	"bytes"
	"reflect"
	"testing"
)

func TestDecodeCallEvent(t *testing.T) {
	var e Encoder
	e.Write(RequestPreamble[:])
	e.Uint64(42)
	fields := map[string]string{
		"content":  "#content@RtpGateway.HK.H3.Main",
		"endpoint": "#endpoint:sarc -h 3110 -p 19058;",
	}
	if err := e.StringMap(fields, []string{"content", "endpoint"}); err != nil {
		t.Fatal(err)
	}
	event, err := DecodeCallEvent(e.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if event.CallID != 42 || event.Fields["endpoint"] != fields["endpoint"] {
		t.Fatalf("unexpected event: %#v", event)
	}
}

func TestCallInviteCodecs(t *testing.T) {
	var e Encoder
	e.Write(RequestPreamble[:])
	e.Uint64(42)
	if err := e.String("[username:peer@example.invalid]"); err != nil {
		t.Fatal(err)
	}
	fields := map[string]string{"RseEx.SDP": "redacted", "mediaType": "audio"}
	order := []string{"RseEx.SDP", "mediaType"}
	if err := e.StringMap(fields, order); err != nil {
		t.Fatal(err)
	}

	invite, err := DecodeCallInvite(e.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if invite.CallID != 42 || invite.Peer != "[username:peer@example.invalid]" || invite.Fields["mediaType"] != "audio" {
		t.Fatalf("unexpected invite: %#v", invite)
	}
	if len(invite.FieldOrder) != 2 || invite.FieldOrder[0] != "RseEx.SDP" || invite.FieldOrder[1] != "mediaType" {
		t.Fatalf("unexpected field order: %v", invite.FieldOrder)
	}
	if _, err := DecodeCallInvite(append(e.Bytes(), 0)); err == nil {
		t.Fatal("DecodeCallInvite accepted a trailing byte")
	}

	if got, want := EncodeCallInviteResponse(true), []byte{0, 1, 0, 0, 0, 1}; !bytes.Equal(got, want) {
		t.Fatalf("handled response got %x, want %x", got, want)
	}
	if got, want := EncodeCallInviteResponse(false), []byte{0, 1, 0, 0, 0, 0}; !bytes.Equal(got, want) {
		t.Fatalf("unhandled response got %x, want %x", got, want)
	}
}

func TestEncodeAcceptCall(t *testing.T) {
	fields := map[string]string{"RseEx.SDP": "redacted", "mediaType": "audio"}
	arguments, err := EncodeAcceptCall(42, fields, []string{"RseEx.SDP", "mediaType"})
	if err != nil {
		t.Fatal(err)
	}
	d := NewDecoder(arguments)
	if err := DecodeRequestPreamble(d); err != nil {
		t.Fatal(err)
	}
	callID, err := d.Uint64()
	if err != nil {
		t.Fatal(err)
	}
	gotFields, order, err := d.StringMap()
	if err != nil {
		t.Fatal(err)
	}
	if callID != 42 || gotFields["mediaType"] != "audio" || len(order) != 2 || d.Remaining() != 0 {
		t.Fatalf("unexpected accept arguments: callID=%d fields=%v order=%v trailing=%d", callID, gotFields, order, d.Remaining())
	}
	if _, err := EncodeAcceptCall(1<<63, nil, nil); err == nil {
		t.Fatal("EncodeAcceptCall accepted a negative signed call ID")
	}
}

func TestDecodeAcceptCallResponse(t *testing.T) {
	fields := map[string]string{
		"endpoint": "#callee:sarc -h 3110 -p 19058;",
		"content":  "#audio@RtpGateway.HK.H3.Main",
	}
	var response Encoder
	response.Write([]byte{0, 1})
	if err := response.StringMap(fields, []string{"endpoint", "content"}); err != nil {
		t.Fatal(err)
	}
	response.Uint32(0)
	decoded, err := DecodeAcceptCallResponse(response.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if !reflect.DeepEqual(decoded.Fields, fields) || !reflect.DeepEqual(decoded.FieldOrder, []string{"endpoint", "content"}) {
		t.Fatalf("answer route was not preserved: %#v", decoded)
	}
	for size := 0; size < response.Len(); size++ {
		if _, err := DecodeAcceptCallResponse(response.Bytes()[:size]); err == nil {
			t.Fatalf("accepted truncated answer of %d bytes", size)
		}
	}
	for name, mutate := range map[string]func([]byte){
		"version":  func(b []byte) { b[0] = 1 },
		"rejected": func(b []byte) { b[1] = 0 },
		"bool":     func(b []byte) { b[1] = 2 },
		"trailer":  func(b []byte) { b[len(b)-1] = 1 },
	} {
		t.Run(name, func(t *testing.T) {
			body := append([]byte(nil), response.Bytes()...)
			mutate(body)
			if _, err := DecodeAcceptCallResponse(body); err == nil {
				t.Fatal("accepted invalid answer")
			}
		})
	}
	if _, err := DecodeAcceptCallResponse(append(response.Bytes(), 0)); err == nil {
		t.Fatal("accepted trailing data")
	}
}

func TestEncodeReleaseCall(t *testing.T) {
	arguments, err := EncodeReleaseCall(42)
	if err != nil {
		t.Fatal(err)
	}
	d := NewDecoder(arguments)
	if err := DecodeRequestPreamble(d); err != nil {
		t.Fatal(err)
	}
	callID, err := d.Uint64()
	if err != nil {
		t.Fatal(err)
	}
	fields, order, err := d.StringMap()
	if err != nil {
		t.Fatal(err)
	}
	wantOrder := []string{"RseEx.Reason", "RseEx.Description"}
	if callID != 42 || fields["RseEx.Reason"] != "1000" || fields["RseEx.Description"] != "" || !reflect.DeepEqual(order, wantOrder) || d.Remaining() != 0 {
		t.Fatalf("release arguments: callID=%d fields=%v order=%v trailing=%d", callID, fields, order, d.Remaining())
	}
}

func TestDecodeCreateCallResponse(t *testing.T) {
	var response Encoder
	response.Write([]byte{0, 1})
	response.Uint64(42)
	response.Uint32(0)
	callID, err := DecodeCreateCallResponse(response.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if callID != 42 {
		t.Fatalf("call ID = %d, want 42", callID)
	}
}

func TestAnswerExtrasMatchNativeFieldSet(t *testing.T) {
	fields, order, err := AnswerExtrasOnPort("caller", 37324)
	if err != nil {
		t.Fatal(err)
	}
	wantOrder := []string{"RseEx.SDP", "mediaType", "keepAlive"}
	if !reflect.DeepEqual(order, wantOrder) {
		t.Fatalf("answer field order = %v, want %v", order, wantOrder)
	}
	if len(fields) != len(wantOrder) {
		t.Fatalf("answer fields = %v", fields)
	}
	for _, key := range wantOrder {
		if fields[key] == "" {
			t.Fatalf("answer field %q is empty", key)
		}
	}
}

func TestEndpointConnectCodecs(t *testing.T) {
	request, err := EncodeEndpointConnect("#0123456789abcdef@RtpGateway.HK.H3.Main", 46619)
	if err != nil {
		t.Fatal(err)
	}
	if len(request) != 83 {
		t.Fatalf("Endpoint request length=%d, want 83", len(request))
	}

	var e Encoder
	e.WriteByte(0)
	e.WriteByte(1)
	e.Uint32(0)
	values := map[string]string{
		"out.mpathFactor":   "1.0,1.5,1.5,2.0",
		"out.directContent": "#fedcba9876543210:sarc -h 3051 -p 19178;",
	}
	if err := e.StringMap(values, []string{"out.mpathFactor", "out.directContent"}); err != nil {
		t.Fatal(err)
	}
	e.Uint32(0)
	response, err := DecodeEndpointConnectResponse(e.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if response.DirectContent.Host != 3051 || response.DirectContent.Peer != 19178 {
		t.Fatalf("unexpected direct route: %#v", response.DirectContent)
	}
}

func TestContentDirectConnectCodecs(t *testing.T) {
	request, err := EncodeContentDirectConnect("#0123456789abcdef:sarc -h 3110 -p 19058;")
	if err != nil {
		t.Fatal(err)
	}
	if len(request) != 53 {
		t.Fatalf("ContentDirect request length=%d, want 53", len(request))
	}
	if err := DecodeContentDirectConnectResponse([]byte{0, 1, 0, 0, 0, 0}); err != nil {
		t.Fatal(err)
	}
}
