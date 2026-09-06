package arcl

import (
	"bytes"
	"crypto/tls"
	"encoding/hex"
	"io"
	"net"
	"net/http/httptest"
	"slices"
	"testing"
	"time"
)

func TestType10Header(t *testing.T) {
	want := "ce120f5404bf0010"
	header := Type10Header{
		Sequence:   0xce12,
		Timestamp:  0x0f54,
		Fragment:   0x04bf,
		PacketType: VirtualPacketNormal,
	}
	encoded := header.Marshal()
	if hex.EncodeToString(encoded) != want {
		t.Fatalf("got %x want %s", encoded, want)
	}
	decoded, err := ParseType10Header(encoded)
	if err != nil {
		t.Fatal(err)
	}
	if decoded != header {
		t.Fatalf("got %#v want %#v", decoded, header)
	}
}

func TestType10SplitPayloadReassembly(t *testing.T) {
	conn := &TLSConn{}
	first := Type10Header{Sequence: 0xffff, PacketType: 2}.Marshal()
	first = append(first, []byte("first-")...)
	second := Type10Header{Sequence: 0, PacketType: 3}.Marshal()
	second = append(second, []byte("second")...)
	if payload, ready := conn.virtualPayload(first); ready || payload != nil {
		t.Fatalf("first half unexpectedly produced payload %q", payload)
	}
	payload, ready := conn.virtualPayload(second)
	if !ready || string(payload) != "first-second" {
		t.Fatalf("reassembled payload got %q ready=%v", payload, ready)
	}
}

func TestReliablePeerAckMask(t *testing.T) {
	stream := &VirtualStream{}
	stream.observePeer(0xa181)
	stream.peerAckDirty = false
	stream.peerAckAdvertised = 0xa181
	for transmission := uint16(0xa182); transmission <= 0xa185; transmission++ {
		stream.observePeer(transmission)
	}
	implicit, mask := stream.ackAdvertisement()
	if stream.peerTx != 0xa185 || implicit || !bytes.Equal(mask, []byte{0x3e}) || !stream.peerAckDirty {
		t.Fatalf("peer ACK state got tx=%04x implicit=%v mask=%x dirty=%v", stream.peerTx, implicit, mask, stream.peerAckDirty)
	}
	stream.peerAckAdvertised = 0xa185
	for transmission := uint16(0xa186); transmission <= 0xa18a; transmission++ {
		stream.observePeer(transmission)
	}
	implicit, mask = stream.ackAdvertisement()
	if stream.peerTx != 0xa18a || !implicit || !bytes.Equal(mask, []byte{0x07}) {
		t.Fatalf("rolled peer ACK state got tx=%04x implicit=%v mask=%x", stream.peerTx, implicit, mask)
	}
}

func TestReliableReceiveOrdering(t *testing.T) {
	type receiveStep struct {
		transmission uint16
		control      byte
		data         []byte
		want         []string
		wantError    bool
	}
	tests := []struct {
		name    string
		initial uint16
		steps   []receiveStep
	}{
		{
			name:    "missing dependencies are buffered",
			initial: 0x100,
			steps: []receiveStep{
				{transmission: 0x103, control: 0x20, data: []byte("c"), want: []string{"c"}},
				{transmission: 0x101, control: 0x20, data: []byte("a"), want: []string{"a"}},
				{transmission: 0x102, control: 0x20, data: []byte("b"), want: []string{"b"}},
			},
		},
		{
			name:    "management packets and low bit are not payload",
			initial: 0x200,
			steps: []receiveStep{
				{transmission: 0x201, control: 0x40, data: []byte("ignored")},
				{transmission: 0x202, control: 0x41, data: []byte("ignored")},
				{transmission: 0x203, control: 0x22, data: []byte("data"), want: []string{"data"}},
			},
		},
		{
			name:    "captured first data dependency",
			initial: 0x300,
			steps: []receiveStep{
				{transmission: 0x305, control: 0x24, data: []byte("data"), want: []string{"data"}},
			},
		},
		{
			name:    "duplicates are ignored",
			initial: 0x400,
			steps: []receiveStep{
				{transmission: 0x401, control: 0x20, data: []byte("once"), want: []string{"once"}},
				{transmission: 0x401, control: 0x20, data: []byte("twice")},
			},
		},
		{
			name:    "unconditional data supersedes an older dependency",
			initial: 0x500,
			steps: []receiveStep{
				{transmission: 0x502, control: 0x20, data: []byte("blocked"), want: []string{"blocked"}},
				{transmission: 0x503, control: 0x00, data: []byte("current"), want: []string{"current"}},
			},
		},
		{
			name:    "transmissions wrap at sixteen bits",
			initial: 0xfffe,
			steps: []receiveStep{
				{transmission: 0x0000, control: 0x21, data: []byte("zero"), want: []string{"zero"}},
				{transmission: 0x0001, control: 0x20, data: []byte("one"), want: []string{"one"}},
			},
		},
		{
			name:    "extended dependency is stripped",
			initial: 0x002a,
			steps: []receiveStep{
				{transmission: 0x0050, control: 0x3f, data: []byte{0x00, 0x2a, 'x'}, want: []string{"x"}},
			},
		},
		{
			name:    "stale dependency is rejected",
			initial: 0x0100,
			steps: []receiveStep{
				{transmission: 0x0102, control: 0x22, data: []byte("bad"), want: []string{"bad"}},
			},
		},
	}

	for _, test := range tests {
		t.Run(test.name, func(t *testing.T) {
			stream := VirtualStream{}
			for _, step := range test.steps {
				payloads, err := stream.acceptReliable(ReliableHeader{
					Transmission: step.transmission,
					Control:      step.control,
				}, step.data)
				if step.wantError {
					if err == nil {
						t.Fatalf("transmission %04x unexpectedly succeeded", step.transmission)
					}
					continue
				}
				if err != nil {
					t.Fatalf("transmission %04x: %v", step.transmission, err)
				}
				got := make([]string, len(payloads))
				for index, payload := range payloads {
					got[index] = string(payload)
				}
				if !slices.Equal(got, step.want) {
					t.Fatalf("transmission %04x got %q want %q", step.transmission, got, step.want)
				}
			}
		})
	}
}

func TestReliablePayloadReassembly(t *testing.T) {
	stream := &VirtualStream{}
	parts := []struct {
		transmission uint16
		data         []byte
	}{
		{1, []byte{0xfe, 0x01, 0x02}},
		{2, []byte{0xfe, 0x03, 0x04}},
		{3, []byte{0xff, 0x05, 0x06}},
	}
	for index, part := range parts {
		payloads, err := stream.acceptReliable(ReliableHeader{Transmission: part.transmission, Control: 0x20}, part.data)
		if err != nil {
			t.Fatal(err)
		}
		if index < len(parts)-1 && len(payloads) != 0 {
			t.Fatalf("part %d unexpectedly emitted %x", index, payloads)
		}
		if index == len(parts)-1 {
			want := []byte{0xff, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06}
			if len(payloads) != 1 || !bytes.Equal(payloads[0], want) {
				t.Fatalf("assembled payload got %x want %x", payloads, want)
			}
		}
	}
}

func TestRouterPathHeaderCapturedLayouts(t *testing.T) {
	tests := []string{
		"0000000001200000a89b0bd700400062",
		"000000000130000077da5222b381a89b0bd700000062",
	}
	for _, encoded := range tests {
		data, err := hex.DecodeString(encoded)
		if err != nil {
			t.Fatal(err)
		}
		header, consumed, err := ParseRouterPathHeader(data)
		if err != nil {
			t.Fatal(err)
		}
		if consumed != len(data) {
			t.Fatalf("consumed %d of %d bytes", consumed, len(data))
		}
		roundTrip, err := header.Marshal()
		if err != nil {
			t.Fatal(err)
		}
		if !bytes.Equal(roundTrip, data) {
			t.Fatalf("got %x want %x", roundTrip, data)
		}
	}
}

func TestReliableHeaderCapturedLayout(t *testing.T) {
	data, err := hex.DecodeString("ffffb5cd2201d7e8d7e8f0")
	if err != nil {
		t.Fatal(err)
	}
	header, consumed, err := ParseReliableHeader(data)
	if err != nil {
		t.Fatal(err)
	}
	if consumed != len(data) || header.Transmission != 0xb5cd || header.Control != 0x22 || !bytes.Equal(header.AckMask, []byte{0xf0}) {
		t.Fatalf("unexpected decoded header: %#v consumed=%d", header, consumed)
	}
	roundTrip, err := header.Marshal()
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(roundTrip, data) {
		t.Fatalf("got %x want %x", roundTrip, data)
	}
}

func TestVirtualStreamCipher(t *testing.T) {
	want, err := hex.DecodeString("3249a2353249a235907ca23580ee96bdb33838f12ae134081ee934083fcd5d18")
	if err != nil {
		t.Fatal(err)
	}
	got := make([]byte, len(want))
	cipher := newVirtualStreamCipher(1)
	cipher.xor(got)
	if !bytes.Equal(got, want) {
		t.Fatalf("got %x want %x", got, want)
	}
	if cipher.offset != 32 || cipher.word1 != 556034319 || cipher.word2 != 1070423320 {
		t.Fatalf("unexpected state: offset=%d word1=%d word2=%d", cipher.offset, cipher.word1, cipher.word2)
	}
}

func TestVirtualPacketCipherPreservesClearPrefixAndState(t *testing.T) {
	cipher := NewVirtualPacketCipher(1)
	first, err := cipher.Encrypt(make([]byte, 18))
	if err != nil {
		t.Fatal(err)
	}
	wantFirst, _ := hex.DecodeString("00000000013249a2353249a235907ca23580ee96bdb3")
	if !bytes.Equal(first, wantFirst) {
		t.Fatalf("first packet got %x want %x", first, wantFirst)
	}

	second, err := cipher.Encrypt(make([]byte, 16))
	if err != nil {
		t.Fatal(err)
	}
	wantSecond, _ := hex.DecodeString("003838f12ae134081ee934083fcd5d18")
	if !bytes.Equal(second, wantSecond) {
		t.Fatalf("second packet got %x want %x", second, wantSecond)
	}

	decipher := &VirtualPacketDecipher{}
	decryptedFirst, err := decipher.Decrypt(first)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(decryptedFirst, make([]byte, 18)) {
		t.Fatalf("first decrypt got %x", decryptedFirst)
	}
	decryptedSecond, err := decipher.Decrypt(second)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(decryptedSecond, make([]byte, 16)) {
		t.Fatalf("second decrypt got %x", decryptedSecond)
	}
}

func TestVirtualPacketCipherInitialControlPacket(t *testing.T) {
	cipher := NewVirtualPacketCipher(0x12345678)
	control, err := cipher.Encrypt([]byte{0x02})
	if err != nil {
		t.Fatal(err)
	}
	response := []byte{0x01, 0x00, 1, 2, 3, 4, 0, 0, 0, 0, 0, 0, 0, 0}
	encryptedResponse, err := cipher.Encrypt(response)
	if err != nil {
		t.Fatal(err)
	}
	decipher := &VirtualPacketDecipher{}
	decryptedControl, err := decipher.Decrypt(control)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(decryptedControl, []byte{0x02}) {
		t.Fatalf("control decrypt got %x", decryptedControl)
	}
	decryptedResponse, err := decipher.Decrypt(encryptedResponse)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(decryptedResponse, response) {
		t.Fatalf("response decrypt got %x want %x", decryptedResponse, response)
	}
}

func TestDirectVirtualRouteAndOpener(t *testing.T) {
	stream := VirtualStream{localRoute: 0x7bb9, endpoint: 0x0bd7, peerRoute: 0x62, tx: 0xdd9c}
	route, err := stream.route().Marshal()
	if err != nil {
		t.Fatal(err)
	}
	wantRoute, _ := hex.DecodeString("00000000002000007bb90bd700000062")
	if !bytes.Equal(route, wantRoute) {
		t.Fatalf("route got %x want %x", route, wantRoute)
	}
	header, err := (ReliableHeader{Session: 0xffff, Transmission: stream.tx, Control: 0x40}).Marshal()
	if err != nil {
		t.Fatal(err)
	}
	header = append(header, 0x80, 0x01, 0x80, 0x01, 0x00, 0x01)
	wantHeader, _ := hex.DecodeString("ffffdd9c400000000000800180010001")
	if !bytes.Equal(header, wantHeader) {
		t.Fatalf("opener got %x want %x", header, wantHeader)
	}
}

func TestEstablishedMediaRoute(t *testing.T) {
	stream := VirtualStream{
		localRoute:  0x8f5c,
		endpoint:    0x0c26,
		peerRoute:   0x4a72,
		peerState:   0x007d,
		established: true,
		dataControl: 0x21,
	}
	route, err := stream.route().Marshal()
	if err != nil {
		t.Fatal(err)
	}
	want, _ := hex.DecodeString("00000000002000008f5c0c26007d4a72")
	if !bytes.Equal(route, want) {
		t.Fatalf("media route got %x want %x", route, want)
	}
	if stream.dataControl != 0x21 {
		t.Fatalf("media data control=%02x, want 21", stream.dataControl)
	}
}

func TestExpandedVirtualRoute(t *testing.T) {
	stream := VirtualStream{
		localRoute:   0x7bbb,
		endpoint:     0x0bd6,
		peerRoute:    0x62,
		sourceRouter: 0x77e4,
		sourceClient: 0x07c42e21,
	}
	route, err := stream.route().Marshal()
	if err != nil {
		t.Fatal(err)
	}
	want, _ := hex.DecodeString("000000000030000077e407c42e217bbb0bd600000062")
	if !bytes.Equal(route, want) {
		t.Fatalf("route got %x want %x", route, want)
	}
}

func TestLoginVirtualRoute(t *testing.T) {
	stream := VirtualStream{
		localRoute:       0x978b,
		endpoint:         0x0bd7,
		peerRoute:        0x62,
		initialPeerState: 0x54,
	}
	route, err := stream.route().Marshal()
	if err != nil {
		t.Fatal(err)
	}
	want, _ := hex.DecodeString("0000000000200000978b0bd700540062")
	if !bytes.Equal(route, want) {
		t.Fatalf("route got %x want %x", route, want)
	}
}

func TestParseVirtualRPCResponse(t *testing.T) {
	packet, _ := hex.DecodeString("0100010203040000000000000003010203")
	callID, body, err := parseVirtualRPCResponse(packet)
	if err != nil {
		t.Fatal(err)
	}
	if callID != 0x01020304 || !bytes.Equal(body, []byte{1, 2, 3}) {
		t.Fatalf("call ID=%08x body=%x", callID, body)
	}
}

func TestIdleAckDoesNotAcknowledgeUnsentData(t *testing.T) {
	stream := &VirtualStream{}
	stream.observePeer(0x385f)
	stream.peerAckDirty = false
	stream.peerAckAdvertised = stream.peerTx
	stream.observeReliable(ReliableHeader{Transmission: 0x3860, Control: 0x60}, nil)
	if stream.peerTx != 0x385f || stream.peerRelease != 0x385f || stream.peerAckDirty {
		t.Fatal("ACK-only transmission was advertised as received reliable data")
	}
	// The captured server response explicitly skips two ACK-only slots.
	stream.observeReliable(ReliableHeader{Transmission: 0x3862, Control: 0x22}, nil)
	stream.observeReliable(ReliableHeader{Transmission: 0x3863, Control: 0x20}, nil)
	_, mask := stream.ackAdvertisement()
	if stream.peerTx != 0x3863 || stream.peerRelease != 0x3863 || !bytes.Equal(mask, []byte{0x0f}) {
		t.Fatalf("after idle response: tx=%04x release=%04x mask=%x", stream.peerTx, stream.peerRelease, mask)
	}
}

func TestReliableDependencyAcrossSequenceWrap(t *testing.T) {
	stream := &VirtualStream{}
	stream.observePeer(0xfffe)
	stream.observeReliable(ReliableHeader{Transmission: 1, Control: 0x22}, nil)
	if stream.peerTx != 1 || stream.peerRelease != 1 {
		t.Fatalf("wrapped release=%04x", stream.peerRelease)
	}
}

// Exercise the actual framed writer over TLS so ACK-only traffic cannot
// silently reintroduce an undeclared gap in the next application packet.
func TestReliableWriterDeclaresKeepaliveGaps(t *testing.T) {
	certServer := httptest.NewTLSServer(nil)
	defer certServer.Close()
	clientPipe, serverPipe := net.Pipe()
	clientTLS := tls.Client(clientPipe, &tls.Config{InsecureSkipVerify: true}) // test-only certificate
	serverTLS := tls.Server(serverPipe, certServer.TLS)
	defer clientPipe.Close()
	defer serverPipe.Close()
	clientPipe.SetDeadline(time.Now().Add(3 * time.Second))
	serverPipe.SetDeadline(time.Now().Add(3 * time.Second))
	frames := make(chan []byte, 42)
	errors := make(chan error, 1)
	go func() {
		if err := serverTLS.Handshake(); err != nil {
			errors <- err
			return
		}
		for range 40 {
			var header [4]byte
			if _, err := io.ReadFull(serverTLS, header[:]); err != nil {
				errors <- err
				return
			}
			frame := make([]byte, binaryUint32(header[:]))
			if _, err := io.ReadFull(serverTLS, frame); err != nil {
				errors <- err
				return
			}
			frames <- frame
		}
		errors <- nil
	}()
	if err := clientTLS.Handshake(); err != nil {
		t.Fatal(err)
	}
	stream := &VirtualStream{conn: &TLSConn{conn: clientTLS}, localRoute: 1, endpoint: 2, peerRoute: 3, tx: 100}
	send := func(control byte, payload []byte) {
		t.Helper()
		if err := stream.sendReliable(control, payload); err != nil {
			t.Fatal(err)
		}
	}
	send(0x20, []byte{0xff, 2})
	for range 2 {
		send(0x60, nil)
	}
	send(0x20, []byte{0xff, 2})
	for range 35 {
		send(0x60, nil)
	}
	send(0x20, []byte{0xff, 2})
	if err := <-errors; err != nil {
		t.Fatal(err)
	}
	for index := range 40 {
		frame := <-frames
		_, length, err := ParseRouterPathHeader(frame[8:])
		if err != nil {
			t.Fatal(err)
		}
		header, consumed, err := ParseReliableHeader(frame[8+length:])
		if err != nil {
			t.Fatal(err)
		}
		if header.Transmission != uint16(100+index) {
			t.Fatalf("frame %d transmission=%d", index, header.Transmission)
		}
		if index == 3 && header.Control != 0x22 {
			t.Fatalf("post-keepalive control=%02x", header.Control)
		}
		if index == 39 {
			payload := frame[8+length+consumed:]
			if header.Control != 0x3f || !bytes.Equal(payload, []byte{0, 35, 0xff, 2}) {
				t.Fatalf("long idle control=%02x payload=%x", header.Control, payload)
			}
		}
	}
}

func TestMediaReadsQueuedAlternateBeforeIdlePrimary(t *testing.T) {
	route := RouterPathHeader{ComponentB: RouterPathComponent{Field20: 7}}
	stream := &VirtualStream{
		localRoute: 7,
		conn:       &TLSConn{}, // no readable socket; it must not be touched
		alternate: &TLSConn{pendingRouted: map[uint16][]routedDatagram{
			7: {{route: route, data: []byte{1, 2, 3}}},
		}},
	}
	got, body, err := stream.readRoutedDatagram(4 * time.Millisecond)
	if err != nil || got.ComponentB.Field20 != 7 || !bytes.Equal(body, []byte{1, 2, 3}) {
		t.Fatalf("alternate media: route=%d data=%x err=%v", got.ComponentB.Field20, body, err)
	}
}

func TestRetransmissionSlotsAreNotNewReliableData(t *testing.T) {
	stream := &VirtualStream{}
	stream.observePeer(0x1c49)
	stream.peerAckDirty = false
	for tx := uint16(0x1c4a); tx <= 0x1c4c; tx++ {
		stream.observeReliable(ReliableHeader{Transmission: tx, Control: 0x40}, []byte{0, 1})
	}
	if stream.peerTx != 0x1c49 || stream.peerRelease != 0x1c49 || stream.peerAckDirty {
		t.Fatalf("retransmission incorrectly acknowledged: tx=%04x release=%04x", stream.peerTx, stream.peerRelease)
	}
	stream.observeReliable(ReliableHeader{Transmission: 0x1c4f, Control: 0x25}, nil)
	if stream.peerRelease != 0x1c4f {
		t.Fatalf("dependency failed to release skipped slots: %04x", stream.peerRelease)
	}
}
