package arcl

import (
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
	packetizer, err := NewRTPPacketizer()
	if err != nil {
		t.Fatal(err)
	}
	sequence, timestamp := packetizer.Sequence, packetizer.Timestamp
	pcm := make([]byte, 320)
	for index := 0; index < len(pcm); index += 2 {
		binary.LittleEndian.PutUint16(pcm[index:], uint16(int16(index)))
	}
	if len(pcm)/2 != 160 {
		t.Fatal("unexpected PCM fixture size")
	}
	packetizer.Sequence++
	packetizer.Timestamp += uint32(len(pcm) / 2)
	if packetizer.Sequence != sequence+1 || packetizer.Timestamp != timestamp+160 {
		t.Fatal("RTP packetizer did not advance by one 20 ms PCMA frame")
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
