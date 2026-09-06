package arcl

import "testing"

func TestHelloRoundTrip(t *testing.T) {
	want := Hello{ID: 0x01020304, Type: HelloType, Router: DefaultHelloRouter, Flag: HelloFlagClient}
	got, err := ParseHello(want.Marshal())
	if err != nil {
		t.Fatal(err)
	}
	if got.ID != want.ID || got.Type != want.Type || got.Flag != want.Flag {
		t.Fatalf("got %#v want %#v", got, want)
	}
}

func TestPrefixLength(t *testing.T) {
	body := []byte{1, 2, 3}
	framed := PrefixLength(body)
	got, err := ParseLengthPrefixed(framed)
	if err != nil {
		t.Fatal(err)
	}
	if string(got) != string(body) {
		t.Fatalf("got %v", got)
	}
}
