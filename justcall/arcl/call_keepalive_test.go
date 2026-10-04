package arcl

import (
	"bytes"
	"encoding/hex"
	"testing"
	"time"
)

func TestCallKeepAliveNativeWireLayout(t *testing.T) {
	// The 2026-10-05 Android capture contains this 39-byte periodic payload;
	// replace only its redacted call ID with int64(42).
	// Keep this independent of Encoder/Decoder to catch framing or unit errors.
	want, err := hex.DecodeString("0000010000000000000000002a00000001000000096b656570416c697665000000053330303030")
	if err != nil {
		t.Fatal(err)
	}
	got, err := EncodeCallKeepAlive(42)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, want) {
		t.Fatalf("keepalive wire = %x, want %x", got, want)
	}
	for _, id := range []uint64{0, 1 << 63, ^uint64(0)} {
		if _, err := EncodeCallKeepAlive(id); err == nil {
			t.Fatalf("accepted invalid call ID %d", id)
		}
	}
}

func TestCallSetupAdvertisesTheActualRenewalInterval(t *testing.T) {
	if CallKeepAliveInterval != 30*time.Second {
		t.Fatal("renewal interval differs from native default")
	}
	create, _, err := CallExtrasOnPort("caller", "callee", 12345)
	if err != nil {
		t.Fatal(err)
	}
	accept, _, err := AnswerExtrasOnPort("caller", 12345)
	if err != nil {
		t.Fatal(err)
	}
	if create["keepAlive"] != "30000" || accept["keepAlive"] != "30000" {
		t.Fatal("call setup must advertise the same millisecond interval as renewal")
	}
}
