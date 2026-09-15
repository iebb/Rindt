package arcl

import (
	"bytes"
	"encoding/binary"
	"math"
	"os/exec"
	"testing"
	"time"
)

func testSpeechPCM(frame int) []byte {
	pcm := make([]byte, 320)
	for i := range 160 {
		x := float64(frame*160+i) / 8000
		v := (math.Sin(2*math.Pi*220*x) + 0.3*math.Sin(2*math.Pi*660*x)) * 6000 * (0.7 + 0.3*math.Sin(2*math.Pi*3*x))
		binary.LittleEndian.PutUint16(pcm[i*2:], uint16(int16(v)))
	}
	return pcm
}

func TestG729ContentDirectAndFFmpeg(t *testing.T) {
	packetizer := &RTPPacketizer{Codec: CodecG729, Sequence: 65500, SSRC: 42, Timestamp: 1000}
	stream := &VirtualStream{localRoute: 7, conn: &TLSConn{pendingRouted: map[uint16][]routedDatagram{}}}
	var encoded, decoded bytes.Buffer
	for frame := range 100 {
		packet, err := packetizer.contentDirectPCM(testSpeechPCM(frame), time.Now())
		if err != nil {
			t.Fatal(err)
		}
		// Exactly the 37-byte ContentDirect shape seen on the silent live call:
		// Mpath 5 + RTP 12 + two G.729 frames 20.
		if len(packet) != 37 || packet[6]&0x7f != 18 || binary.BigEndian.Uint32(packet[9:]) != uint32(1000+160*frame) {
			t.Fatalf("incorrect G729 packet size=%d", len(packet))
		}
		encoded.Write(packet[17:])
		stream.conn.pendingRouted[7] = []routedDatagram{{data: packet}}
		audio, err := stream.ReadContentDirectPCM(time.Second)
		if err != nil || audio.Codec != CodecG729 || len(audio.PCM) != 320 {
			t.Fatalf("G729 audio was discarded: codec=%s PCM=%d error=%v", audio.Codec, len(audio.PCM), err)
		}
		decoded.Write(audio.PCM)
	}
	stats := stream.MediaStats()
	if stats.RX.Frames != 100 || stats.RX.SignalFrames < 90 || stats.RX.RMS() < 100 || stats.Unsupported[18] != 0 || stats.SequenceGaps != 0 {
		t.Fatalf("missing decoded speech: %s", stats)
	}
	ffmpeg, err := exec.LookPath("ffmpeg")
	if err != nil {
		t.Log("FFmpeg interoperability check unavailable; RTP decoding above passed")
		return
	}
	cmd := exec.Command(ffmpeg, "-hide_banner", "-loglevel", "error", "-f", "g729", "-i", "pipe:0", "-f", "s16le", "-acodec", "pcm_s16le", "pipe:1")
	cmd.Stdin = bytes.NewReader(encoded.Bytes())
	var stderr bytes.Buffer
	cmd.Stderr = &stderr
	reference, err := cmd.Output()
	if err != nil {
		t.Fatalf("FFmpeg could not decode outgoing G729: %v %s", err, stderr.String())
	}
	if len(reference) != decoded.Len() {
		t.Fatalf("FFmpeg sample count=%d, bridge=%d", len(reference)/2, decoded.Len()/2)
	}
	// An independent decoder must recover the same signal. A round trip
	// through only our codec would miss a mutually incompatible encoder/decoder.
	var dot, aa, bb float64
	for i := 1600; i < len(reference); i += 2 {
		a := float64(int16(binary.LittleEndian.Uint16(reference[i:])))
		b := float64(int16(binary.LittleEndian.Uint16(decoded.Bytes()[i:])))
		dot, aa, bb = dot+a*b, aa+a*a, bb+b*b
	}
	correlation := dot / math.Sqrt(aa*bb)
	t.Logf("FFmpeg interoperability: samples=%d correlation=%.5f rms=%d", len(reference)/2, correlation, stats.RX.RMS())
	if aa == 0 || bb == 0 || correlation < 0.95 {
		t.Fatalf("G729 differs from independent decoder: correlation=%f", correlation)
	}
}

func TestG729PacketBoundariesAndState(t *testing.T) {
	p := &RTPPacketizer{Codec: CodecG729}
	packet, err := p.contentDirectPCM(testSpeechPCM(0), time.Now())
	if err != nil {
		t.Fatal(err)
	}
	for _, size := range []int{10, 20, 2, 12, 22} {
		payload := append([]byte(nil), packet[17:]...)
		payload = append(payload, 0, 0)
		var d audioDecoder
		pcm, sid, stale, err := d.decodeG729(payload[:size], 1, 65535)
		if err != nil || stale || sid != (size%10 == 2) || len(pcm) != (size/10+boolInt(sid))*160 {
			t.Fatalf("length=%d pcm=%d sid=%v stale=%v error=%v", size, len(pcm), sid, stale, err)
		}
		_, _, stale, _ = d.decodeG729(payload[:size], 1, 65535)
		if !stale {
			t.Fatal("duplicate entered predictive decoder")
		}
		_, _, stale, err = d.decodeG729(payload[:size], 1, 0)
		if stale || err != nil {
			t.Fatal("RTP sequence wrap rejected")
		}
		_, _, stale, err = d.decodeG729(payload[:size], 2, 65500)
		if stale || err != nil {
			t.Fatal("new SSRC did not reset decoder")
		}
	}
	for _, size := range []int{0, 1, 9, 11, 13, 19, 21} {
		var d audioDecoder
		if _, _, _, err := d.decodeG729(make([]byte, size), 1, 1); err == nil {
			t.Fatalf("invalid G729 payload length accepted: %d", size)
		}
	}
}

func boolInt(v bool) int {
	if v {
		return 1
	}
	return 0
}
