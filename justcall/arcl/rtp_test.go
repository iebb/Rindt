package arcl

import (
	"bytes"
	"context"
	"encoding/binary"
	"net"
	"testing"
	"time"
)

func TestALawRoundTrip(t *testing.T) {
	for _, sample := range []int16{-30000, -1000, -8, 8, 1000, 30000} {
		decoded := alawToLinear(linearToALaw(sample))
		difference := int(decoded) - int(sample)
		if difference < 0 {
			difference = -difference
		}
		if difference > 1024 {
			t.Fatalf("sample %d decoded as %d", sample, decoded)
		}
	}
}

func TestRTPPacketizerState(t *testing.T) {
	start := time.Now()
	packetizer := &RTPPacketizer{Sequence: 65535, Timestamp: 0xffffffa0, SSRC: 0x12345678, MediaSequence: 16383, startedAt: start, first: true}
	packet, err := packetizer.contentDirectPCM(make([]byte, 320), start.Add(12*time.Millisecond))
	if err != nil {
		t.Fatal(err)
	}
	// Golden header from the native encoder's bit layout: unfragmented,
	// ContentDirect path 2, sequence 16383, tick 3, audio channel 0.
	wantHeader := []byte{0x2f, 0xff, 0xc0, 0x03, 0, 0x80, 0x88, 0xff, 0xff, 0xff, 0xff, 0xff, 0xa0, 0x12, 0x34, 0x56, 0x78}
	if !bytes.Equal(packet[:17], wantHeader) || !bytes.Equal(packet[17:], bytes.Repeat([]byte{0xd5}, 160)) {
		t.Fatalf("first packet header=%x size=%d", packet[:17], len(packet))
	}
	second, err := packetizer.contentDirectPCM(make([]byte, 320), start.Add(32*time.Millisecond))
	if err != nil {
		t.Fatal(err)
	}
	wantNext := []byte{0x20, 0, 0, 8, 0, 0x80, 8, 0, 0, 0, 0, 0, 0x40, 0x12, 0x34, 0x56, 0x78}
	if !bytes.Equal(second[:17], wantNext) {
		t.Fatalf("wrapped packet header=%x want=%x", second[:17], wantNext)
	}
	third, _ := packetizer.contentDirectPCM(make([]byte, 320), start.Add(65540*time.Millisecond))
	if !bytes.Equal(third[:4], []byte{0x20, 0, 0x40, 1}) {
		t.Fatalf("media tick did not wrap independently: %x", third[:4])
	}
}

func TestMediaDiagnosticsClassifyDiscardedPackets(t *testing.T) {
	audio := make([]byte, 177)
	audio[0], audio[5], audio[6] = 0x20, 0x80, 8
	copy(audio[17:], bytes.Repeat([]byte{0xd5}, 160))
	unsupported := append([]byte(nil), audio...)
	unsupported[6] = 111
	rtcp := append([]byte(nil), audio...)
	rtcp[6] = 200
	malformed := append([]byte(nil), audio...)
	malformed[5] = 0x90 // Extension flag, but the claimed extension does not fit.
	malformed[19], malformed[20] = 0xff, 0xff
	stream := &VirtualStream{localRoute: 7, conn: &TLSConn{pendingRouted: map[uint16][]routedDatagram{
		7: {{data: []byte{0}}, {data: []byte{1, 2}}, {data: []byte{0x60, 0, 0, 1}}, {data: unsupported}, {data: rtcp}, {data: malformed}, {data: audio}},
	}}}
	frame, err := stream.ReadContentDirectPCM(time.Second)
	if err != nil || len(frame.PCM) != 320 {
		t.Fatalf("audio was not read after non-audio packets: bytes=%d err=%v", len(frame.PCM), err)
	}
	s := stream.MediaStats()
	if s.Datagrams != 7 || s.Keepalives != 1 || s.NonRTP != 1 || s.Fragments != 1 || s.Unsupported[111] != 1 || s.RTCP != 1 || s.Malformed != 1 {
		t.Fatalf("incorrect diagnostics: %s", s)
	}
	if s.RX.SignalFrames != 0 || s.RX.Peak != 8 || s.RX.RMS() != 8 {
		t.Fatalf("PCMA digital silence was reported as signal: %+v", s.RX)
	}
}

func TestMediaSequenceDiagnosticsHandleWrapAndReordering(t *testing.T) {
	var stats MediaStats
	rtp := make([]byte, 12)
	for _, seq := range []uint16{65534, 65535, 0, 2, 1, 2, 3} {
		binary.BigEndian.PutUint16(rtp[2:], seq)
		stats.observeRTP(rtp)
		stats.RX.Add([]byte{0, 0})
	}
	if stats.SequenceGaps != 1 || stats.OutOfOrder != 2 || stats.SSRCChanges != 0 {
		t.Fatalf("incorrect wrap/reorder counters: %s", stats)
	}
}

func TestRTPPayloadPCMA(t *testing.T) {
	packet := make([]byte, 14)
	packet[0] = 0x80
	packet[1] = PCMAPayloadType
	packet[12], packet[13] = 0xd5, 0x55
	payload, ok := rtpPayload(packet)
	if !ok || len(payload) != 2 || payload[0] != 0xd5 {
		t.Fatalf("payload=%x ok=%v", payload, ok)
	}
}

func TestRTPRecorder(t *testing.T) {
	recorder, err := ListenPCMA(0)
	if err != nil {
		t.Fatal(err)
	}
	defer recorder.Close()
	sender, err := net.DialUDP("udp", nil, &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: recorder.Port()})
	if err != nil {
		t.Fatal(err)
	}
	defer sender.Close()
	go func() {
		packet := make([]byte, 14)
		packet[0] = 0x80
		packet[1] = PCMAPayloadType
		packet[12], packet[13] = 0xd5, 0x55
		_, _ = sender.Write(packet)
	}()
	pcm, err := recorder.Record(context.Background(), 20*time.Millisecond)
	if err != nil {
		t.Fatal(err)
	}
	if len(pcm) != 4 || Energy(pcm) == 0 {
		t.Fatalf("recorded %d bytes with energy %d", len(pcm), Energy(pcm))
	}
}

func TestMediaReadProcessesReliableControlBeforeAudio(t *testing.T) {
	cipher := NewVirtualPacketCipher(123)
	payload, err := cipher.Encrypt([]byte{0x0e})
	if err != nil {
		t.Fatal(err)
	}
	header, err := (ReliableHeader{Session: 0xffff, Transmission: 101, Control: 0x20}).Marshal()
	if err != nil {
		t.Fatal(err)
	}
	control := append(header, append([]byte{0xff}, payload...)...)
	audio := make([]byte, 19)
	audio[5], audio[6], audio[17], audio[18] = 0x80, PCMAPayloadType, 0xd5, 0x55
	route := RouterPathHeader{ComponentB: RouterPathComponent{Field20: 7}}
	stream := &VirtualStream{localRoute: 7, conn: &TLSConn{pendingRouted: map[uint16][]routedDatagram{
		7: {{route: route, data: control}, {route: route, data: audio}},
	}}}
	stream.observePeer(100)
	frame, err := stream.ReadContentDirectPCM(time.Second)
	if err != nil {
		t.Fatal(err)
	}
	if len(frame.PCM) != 4 || stream.peerRelease != 101 || !stream.recvCipher.initialized {
		t.Fatalf("media control not processed: PCM=%d release=%d cipher=%v", len(frame.PCM), stream.peerRelease, stream.recvCipher.initialized)
	}
}
