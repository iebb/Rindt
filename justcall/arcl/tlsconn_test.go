package arcl

import (
	"bytes"
	"io"
	"os"
	"testing"
)

type interruptedRead struct {
	data []byte
	err  error
}
type interruptedReader struct{ reads []interruptedRead }

func (r *interruptedReader) Read(target []byte) (int, error) {
	if len(r.reads) == 0 {
		return 0, io.EOF
	}
	next := &r.reads[0]
	n := copy(target, next.data)
	next.data = next.data[n:]
	if len(next.data) != 0 {
		return n, nil
	}
	err := next.err
	r.reads = r.reads[1:]
	return n, err
}

func TestRouterFrameSurvivesHeaderAndBodyTimeouts(t *testing.T) {
	first := PrefixLength([]byte("first audio frame"))
	second := PrefixLength([]byte("second audio frame"))
	reader := &interruptedReader{reads: []interruptedRead{
		{data: first[:2], err: os.ErrDeadlineExceeded},
		{data: first[2:4]},
		{data: first[4:9], err: os.ErrDeadlineExceeded},
		{data: first[9:]},
		{data: second},
	}}
	conn := &TLSConn{}
	for range 2 {
		if _, err := conn.readFrameFrom(reader); !os.IsTimeout(err) {
			t.Fatalf("expected interrupted poll: %v", err)
		}
	}
	for _, want := range [][]byte{[]byte("first audio frame"), []byte("second audio frame")} {
		got, err := conn.readFrameFrom(reader)
		if err != nil || !bytes.Equal(got, want) {
			t.Fatalf("frame=%q want=%q err=%v", got, want, err)
		}
	}
}
