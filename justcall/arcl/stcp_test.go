package arcl

import (
	"bytes"
	"encoding/binary"
	"strings"
	"testing"
	"time"
)

func TestAccountAliveFirstRecordMatchesCapturedShape(t *testing.T) {
	magic := [16]byte{}
	call, err := encodeAccountAliveAgentCall(
		1,
		EncodeRegisterAlive(strings.Repeat("s", 14), time.UnixMilli(1788121905437).UnixMilli()),
		strings.Repeat("t", 64),
		strings.Repeat("a", 17),
		magic,
	)
	if err != nil {
		t.Fatal(err)
	}

	const seed = 0x2b93e9c4
	record, err := newSTCPRecordEncoder(seed).Encode(append([]byte{0}, call...))
	if err != nil {
		t.Fatal(err)
	}
	if len(record) != 325 {
		t.Fatalf("first AccountAlive record length = %d, want captured length 325", len(record))
	}
	if binary.BigEndian.Uint32(record[:4]) != 321 {
		t.Fatalf("record payload length = %d, want 321", binary.BigEndian.Uint32(record[:4]))
	}
	if record[4] != 0xff || record[5] != 0xff || record[6] != 0 || binary.BigEndian.Uint32(record[7:11]) != seed {
		t.Fatalf("unexpected first AccountAlive record header %x", record[:11])
	}

	decrypted := append([]byte(nil), record[11:]...)
	cipher := newSTCPCipher(seed)
	cipher.XORKeyStream(decrypted)
	if !bytes.Equal(decrypted, call) {
		t.Fatal("first AccountAlive record does not decrypt to the encoded call")
	}

	d := NewDecoder(decrypted)
	if version, err := d.Byte(); err != nil || version != 0 {
		t.Fatalf("AgentCall version = %d, %v", version, err)
	}
	if _, err := d.Uint32(); err != nil {
		t.Fatal(err)
	}
	metadata, order, err := d.StringMap()
	if err != nil {
		t.Fatal(err)
	}
	wantOrder := []string{"domain", "id", "token", "__magic", "__locate", "mainAccount"}
	if !slicesEqual(order, wantOrder) {
		t.Fatalf("metadata order = %q, want %q", order, wantOrder)
	}
	if len(metadata["domain"]) != 6 || len(metadata["id"]) != 12 || len(metadata["token"]) != 64 ||
		len(metadata["__magic"]) != 16 || len(metadata["__locate"]) != 6 || len(metadata["mainAccount"]) != 17 {
		t.Fatal("AccountAlive metadata lengths do not match the native request")
	}
}

func TestSTCPRPCResponseBody(t *testing.T) {
	body := []byte{0, 1, 0, 0, 0, 0}
	payload := make([]byte, 13+len(body))
	payload[0] = 0
	binary.BigEndian.PutUint32(payload[1:5], 42)
	binary.BigEndian.PutUint32(payload[9:13], uint32(len(body)))
	copy(payload[13:], body)

	callID, status, decoded, err := parseSTCPRPCResponse(payload)
	if err != nil {
		t.Fatal(err)
	}
	if callID != 42 || status != 0 || !bytes.Equal(decoded, body) {
		t.Fatalf("response = (%d, %d, %x), want (42, 0, %x)", callID, status, decoded, body)
	}
}

func slicesEqual(a, b []string) bool {
	if len(a) != len(b) {
		return false
	}
	for i := range a {
		if a[i] != b[i] {
			return false
		}
	}
	return true
}
