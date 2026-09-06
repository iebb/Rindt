package arcl

import "testing"

func TestDecodeOnlineMessage(t *testing.T) {
	var e Encoder
	e.Write(RequestPreamble[:])
	metadata := map[string]string{"from": "sender", "time": "123"}
	if err := e.StringMap(metadata, []string{"from", "time"}); err != nil {
		t.Fatal(err)
	}
	if err := e.String("hello"); err != nil {
		t.Fatal(err)
	}
	e.Uint32(2)
	e.Write([]byte{1, 2})

	message, err := DecodeOnlineMessage(e.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if message.Body != "hello" || message.Metadata["from"] != "sender" || len(message.Stream) != 2 {
		t.Fatalf("unexpected message: %#v", message)
	}
}

func TestHandledAndAliveResponses(t *testing.T) {
	if got := EncodeHandledResponse(true); len(got) != 6 || got[5] != 1 {
		t.Fatalf("handled response=%x", got)
	}
	if got := EncodeCheckAliveResponse(); len(got) != 10 || got[5] != 180 {
		t.Fatalf("check-alive response=%x", got)
	}
}

func TestDecodeOfflineMessages(t *testing.T) {
	var stream Encoder
	if err := stream.StringMap(map[string]string{"from": "sender"}, []string{"from"}); err != nil {
		t.Fatal(err)
	}
	if err := stream.String("hello"); err != nil {
		t.Fatal(err)
	}
	stream.Uint32(2)
	stream.Write([]byte{1, 2})

	var response Encoder
	_ = response.WriteByte(0)
	_ = response.WriteByte(1)
	response.Uint32(1)
	response.Uint64(7)
	response.Uint32(uint32(stream.Len()))
	response.Write(stream.Bytes())
	response.Uint64(7)
	if err := response.StringMap(map[string]string{}, []string{}); err != nil {
		t.Fatal(err)
	}
	if err := response.StringMap(map[string]string{"__server": "synthetic"}, []string{"__server"}); err != nil {
		t.Fatal(err)
	}

	batch, err := DecodeOfflineMessages(response.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if batch.HighWatermark != 7 || len(batch.Messages) != 1 || batch.Messages[0].Position != 7 || batch.Messages[0].Message.Body != "hello" {
		t.Fatalf("unexpected offline batch: %#v", batch)
	}
}

func TestDecodeVersionedOfflineMessage(t *testing.T) {
	var stream Encoder
	_ = stream.WriteByte(0)
	if err := stream.StringMap(map[string]string{"from": "sender"}, []string{"from"}); err != nil {
		t.Fatal(err)
	}
	if err := stream.String("hello"); err != nil {
		t.Fatal(err)
	}
	stream.Uint32(0)

	message, err := decodeOfflineMessageStream(stream.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if message.Body != "hello" || message.Metadata["from"] != "sender" {
		t.Fatalf("unexpected message: %#v", message)
	}
}

func TestDecodeTaggedOfflineMessage(t *testing.T) {
	var stream Encoder
	_ = stream.WriteByte(0)
	if err := stream.String("MessageType"); err != nil {
		t.Fatal(err)
	}
	if err := stream.StringMap(map[string]string{"from": "sender"}, []string{"from"}); err != nil {
		t.Fatal(err)
	}
	if err := stream.String("hello"); err != nil {
		t.Fatal(err)
	}

	message, err := decodeOfflineMessageStream(stream.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if message.Body != "hello" || message.Metadata["from"] != "sender" {
		t.Fatalf("unexpected message: %#v", message)
	}
}

func TestDecodeMoreOfflineMessages(t *testing.T) {
	var arguments Encoder
	arguments.Write(RequestPreamble[:])
	arguments.Uint64(42)
	position, err := DecodeMoreOfflineMessages(arguments.Bytes())
	if err != nil {
		t.Fatal(err)
	}
	if position != 42 {
		t.Fatalf("high watermark = %d, want 42", position)
	}
}
