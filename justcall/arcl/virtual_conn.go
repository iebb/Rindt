package arcl

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"os"
	"time"
)

const directRoutePeer = 98

// VirtualStream is one reliable, encrypted RPC stream multiplexed over a
// Router type-0x10 connection.
type VirtualStream struct {
	lastReliableTx    uint16
	hasReliableTx     bool
	trace             func(string, ...any)
	mediaStats        MediaStats
	audioDecoder      audioDecoder
	conn              *TLSConn
	alternate         *TLSConn
	connDead          bool
	alternateDead     bool
	localRoute        uint16
	endpoint          uint16
	peerRoute         uint16
	sourceRouter      uint16
	sourceClient      uint32
	tx                uint16
	peerTx            uint16
	peerRelease       uint16
	peerAckAdvertised uint16
	peerSeen          map[uint16]struct{}
	peerAckReady      bool
	peerAckDirty      bool
	peerAckPending    int
	established       bool
	routeControl      byte
	peerState         uint16
	openerControl     byte
	openerPayload     []byte
	initialPeerState  uint16
	dataControl       byte
	virtualControl    byte
	nextCallID        uint32
	sendCipher        *VirtualPacketCipher
	recvCipher        VirtualPacketDecipher
	sentData          bool
	sentBoundary      bool
	receivedReliable  map[uint16]struct{}
	receivedCipher    map[string]struct{}
	reliableFragment  []byte
	pendingResponses  map[uint32][]byte
}

func (s *VirtualStream) SetTrace(trace func(string, ...any)) { s.trace = trace }

func (s *VirtualStream) debug(format string, args ...any) {
	if s.trace != nil {
		s.trace(format, args...)
	}
}

type DirectCall struct {
	Command         string
	OID             string
	Arguments       []byte
	CredentialKey   string
	CredentialValue string
}

func (c *TLSConn) OpenVirtualStream(endpoint uint16, timeout time.Duration) (*VirtualStream, error) {
	var lastErr error
	for attempt := 0; attempt < 3; attempt++ {
		stream, err := c.beginVirtualStream(endpoint, directRoutePeer, 0, 0, 0, 0x40, []byte{0x80, 0x01, 0x80, 0x01, 0x00, 0x01}, 0x24)
		if err == nil {
			if err = stream.Establish(timeout); err == nil {
				if os.Getenv("ARCL_TRACE") != "" {
					fmt.Printf("virtual stream established endpoint=%d route=%04x\n", endpoint, stream.localRoute)
				}
				return stream, nil
			}
		}
		lastErr = err
		if attempt < 2 {
			time.Sleep(250 * time.Millisecond)
		}
	}
	return nil, lastErr
}

func (c *TLSConn) OpenRoutedVirtualStream(endpoint, peerRoute, sourceRouter uint16, sourceClient uint32, timeout time.Duration) (*VirtualStream, error) {
	stream, err := c.BeginRoutedVirtualStream(endpoint, peerRoute, sourceRouter, sourceClient)
	if err != nil {
		return nil, err
	}
	return stream, stream.Establish(timeout)
}

func (c *TLSConn) BeginRoutedVirtualStream(endpoint, peerRoute, sourceRouter uint16, sourceClient uint32) (*VirtualStream, error) {
	return c.beginVirtualStream(endpoint, peerRoute, sourceRouter, sourceClient, 0, 0, nil, 0x21)
}

// BeginMediaVirtualStream matches the routed opener used by Endpoint and
// ContentDirect services.
func (c *TLSConn) BeginMediaVirtualStream(alternate *TLSConn, endpoint, peerRoute uint16) (*VirtualStream, error) {
	stream, err := c.beginVirtualStream(endpoint, peerRoute, 0, 0, 0, 0, nil, 0x21)
	if err != nil {
		return nil, err
	}
	stream.alternate = alternate
	stream.virtualControl = 0x26
	return stream, nil
}

func (c *TLSConn) BeginLoginVirtualStream(endpoint uint16) (*VirtualStream, error) {
	return c.beginVirtualStream(endpoint, directRoutePeer, 0, 0, 0x54, 0, nil, 0x21)
}

func (c *TLSConn) beginVirtualStream(endpoint, peerRoute, sourceRouter uint16, sourceClient uint32, initialPeerState uint16, openerControl byte, openerPayload []byte, dataControl byte) (*VirtualStream, error) {
	if endpoint == 0 {
		return nil, fmt.Errorf("virtual stream endpoint is zero")
	}
	if c.nextVirtualRoute == 0 {
		value, err := randomUint16()
		if err != nil {
			return nil, err
		}
		if value == 0 {
			value = 1
		}
		c.nextVirtualRoute = value
	}
	tx, err := randomUint16()
	if err != nil {
		return nil, err
	}
	callID, err := randomUint32()
	if err != nil {
		return nil, err
	}
	callID &= 0x7fffffff
	seed, err := randomUint32()
	if err != nil {
		return nil, err
	}
	stream := &VirtualStream{
		conn:             c,
		localRoute:       c.nextVirtualRoute,
		endpoint:         endpoint,
		peerRoute:        peerRoute,
		sourceRouter:     sourceRouter,
		sourceClient:     sourceClient,
		tx:               tx,
		openerControl:    openerControl,
		openerPayload:    openerPayload,
		initialPeerState: initialPeerState,
		dataControl:      dataControl,
		nextCallID:       callID,
		sendCipher:       NewVirtualPacketCipher(seed),
	}
	c.nextVirtualRoute++
	if err := stream.sendReliable(stream.openerControl, stream.openerPayload); err != nil {
		return nil, fmt.Errorf("send virtual opener: %w", err)
	}
	return stream, nil
}

func (stream *VirtualStream) Establish(timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return os.ErrDeadlineExceeded
		}
		route, reliable, _, err := stream.readVirtualDatagram(remaining)
		if err != nil {
			return fmt.Errorf("read virtual opener: %w", err)
		}
		if route.ComponentB.Field20 != stream.localRoute ||
			reliable.Session != 0xffff ||
			reliable.Control != 0 ||
			reliable.AckCursor1 != stream.tx-1 {
			continue
		}
		stream.observePeer(reliable.Transmission)
		stream.peerAckDirty = false
		stream.routeControl = route.Control
		stream.peerState = route.ComponentA.Field0C
		stream.established = true
		if err := stream.sendReliable(0x60, nil); err != nil {
			return fmt.Errorf("ack virtual opener: %w", err)
		}
		return nil
	}
}

func (s *VirtualStream) Call(command, oid string, arguments []byte, credentialKey, credentialValue string, timeout time.Duration) ([]byte, error) {
	responses, err := s.CallBatch([]DirectCall{{
		Command: command, OID: oid, Arguments: arguments,
		CredentialKey: credentialKey, CredentialValue: credentialValue,
	}}, timeout)
	if err != nil {
		return nil, err
	}
	return responses[0], nil
}

func (s *VirtualStream) CallBatch(calls []DirectCall, timeout time.Duration) ([][]byte, error) {
	callIDs, err := s.SendBatch(calls)
	if err != nil {
		return nil, err
	}
	return s.Await(callIDs, timeout)
}

func (s *VirtualStream) SendBatch(calls []DirectCall) ([]uint32, error) {
	if len(calls) == 0 {
		return nil, fmt.Errorf("virtual RPC batch is empty")
	}
	callIDs := make([]uint32, len(calls))
	for index, call := range calls {
		callID := s.nextCallID
		s.nextCallID++
		callIDs[index] = callID
		s.debug("rpc send outer=%d command=%s route=%04x reliable_tx=%04x bytes=%d", callID, call.Command, s.localRoute, s.tx, len(call.Arguments))
		agentCall, err := encodeDirectAgentCall(callID, call.Command, call.OID, call.Arguments, call.CredentialKey, call.CredentialValue, nextRPCMagic())
		if err != nil {
			return nil, err
		}
		packet := append([]byte{0}, agentCall...)
		encrypted, err := s.sendCipher.Encrypt(packet)
		if err != nil {
			return nil, err
		}
		control := byte(0x20)
		if !s.sentData {
			control = s.dataControl
		}
		if err := s.sendReliable(control, append([]byte{0xff}, encrypted...)); err != nil {
			return nil, err
		}
		s.sentData = true
	}
	if !s.sentBoundary {
		if err := s.sendReliable(0x20, []byte{0xff, 0x02}); err != nil {
			return nil, err
		}
		s.sentBoundary = true
	}
	return callIDs, nil
}

func (s *VirtualStream) Await(callIDs []uint32, timeout time.Duration) ([][]byte, error) {
	return s.awaitResponses(callIDs, timeout, false)
}

func (s *VirtualStream) AwaitAny(callIDs []uint32, timeout time.Duration) (uint32, []byte, error) {
	responses, err := s.awaitResponses(callIDs, timeout, true)
	if err != nil {
		return 0, nil, err
	}
	selected := -1
	for index, body := range responses {
		if body == nil {
			continue
		}
		if selected < 0 {
			selected = index
			continue
		}
		if s.pendingResponses == nil {
			s.pendingResponses = make(map[uint32][]byte)
		}
		s.pendingResponses[callIDs[index]] = body
	}
	return callIDs[selected], responses[selected], nil
}

func (s *VirtualStream) awaitResponses(callIDs []uint32, timeout time.Duration, anyResponse bool) (result [][]byte, resultErr error) {
	if len(callIDs) == 0 {
		return nil, fmt.Errorf("virtual RPC wait set is empty")
	}
	wanted := make(map[uint32]int, len(callIDs))
	responses := make([][]byte, len(callIDs))
	received := 0
	// A timeout must not discard a response already received for a batch.
	defer func() {
		if resultErr == nil {
			return
		}
		for index, body := range responses {
			if body != nil {
				if s.pendingResponses == nil {
					s.pendingResponses = make(map[uint32][]byte)
				}
				s.pendingResponses[callIDs[index]] = body
			}
		}
	}()
	ready := func() bool { return received == len(callIDs) || (anyResponse && received > 0) }
	for index, callID := range callIDs {
		wanted[callID] = index
		if body, ok := s.pendingResponses[callID]; ok {
			responses[index] = body
			delete(s.pendingResponses, callID)
			received++
		}
	}
	if ready() {
		return responses, nil
	}
	deadline := time.Now().Add(timeout)
	var lastSeen string
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			if ready() {
				return responses, nil
			}
			return nil, os.ErrDeadlineExceeded
		}
		route, reliable, data, err := s.readVirtualDatagram(remaining)
		if err != nil {
			if ready() && os.IsTimeout(err) {
				return responses, nil
			}
			if received != 0 {
				return nil, fmt.Errorf("received %d of %d virtual RPC responses: %w", received, len(callIDs), err)
			}
			if lastSeen != "" {
				return nil, fmt.Errorf("%w (last valid datagram: %s)", err, lastSeen)
			}
			return nil, err
		}
		lastSeen = fmt.Sprintf("route=%04x transmission=%04x control=%02x length=%d", route.ComponentB.Field20, reliable.Transmission, reliable.Control, len(data))
		if route.ComponentB.Field20 != s.localRoute || reliable.Session != 0xffff {
			continue
		}
		if os.Getenv("ARCL_TRACE") != "" {
			fmt.Printf("reliable rx route=%04x tx=%04x control=%02x ack=%04x/%04x implicit=%v mask=%x payload=%d prefix=%x\n", s.localRoute, reliable.Transmission, reliable.Control, reliable.AckCursor1, reliable.AckCursor2, reliable.AckImplicit, reliable.AckMask, len(data), data[:min(len(data), 16)])
		}
		s.debug("reliable receive tx=%04x control=%02x ack=%04x/%04x implicit=%v mask=%x bytes=%d", reliable.Transmission, reliable.Control, reliable.AckCursor1, reliable.AckCursor2, reliable.AckImplicit, reliable.AckMask, len(data))
		if reliable.Control&0xe0 == 0 && len(data) == 0 {
			return nil, errors.New("virtual stream reset by peer")
		}
		if err := s.processReliable(reliable, data); err != nil {
			return nil, err
		}
		for id, index := range wanted {
			if body, ok := s.TakePending(id); ok && responses[index] == nil {
				responses[index] = body
				received++
			}
		}
		if ready() {
			return responses, nil
		}
	}
}

// processReliable keeps virtual RPC control alive even while receiving RTP.
func (s *VirtualStream) processReliable(reliable ReliableHeader, data []byte) error {
	s.debug("control receive tx=%04x control=%02x bytes=%d", reliable.Transmission, reliable.Control, len(data))
	if reliable.Control&0xe0 == 0 && len(data) == 0 {
		return errors.New("virtual stream reset by peer")
	}
	s.observeReliable(reliable, data)
	payloads, err := s.acceptReliable(reliable, data)
	if err != nil {
		return err
	}
	if len(payloads) == 0 && s.peerAckPending >= 8 {
		if err := s.sendReliable(0x60, nil); err != nil {
			return err
		}
	}
	for _, data := range payloads {
		if len(data) < 2 || data[0] != 0xff {
			continue
		}
		packet := data[1:]
		cipherKey := string(packet)
		if _, duplicate := s.receivedCipher[cipherKey]; duplicate {
			continue
		}
		candidate := s.recvCipher
		plain, err := candidate.Decrypt(packet)
		if err != nil {
			return err
		}
		switch plain[0] {
		case 0x01:
			id, body, err := parseVirtualRPCResponse(plain)
			if err != nil {
				if len(plain) >= 2 && plain[0] == 1 && plain[1] == 0 {
					return err
				}
				if s.recvCipher.initialized {
					continue
				}
				return err
			}
			s.recvCipher = candidate
			s.rememberCipherPacket(cipherKey)
			s.debug("rpc receive outer=%d route=%04x reliable_tx=%04x bytes=%d", id, s.localRoute, reliable.Transmission, len(body))
			if s.pendingResponses == nil {
				s.pendingResponses = make(map[uint32][]byte)
			}
			s.pendingResponses[id] = body
		case 0x00:
			return errors.New("unsolicited virtual ServerCall is not supported")
		case 0x02:
			s.recvCipher = candidate
			s.rememberCipherPacket(cipherKey)
			if err := s.sendVirtualControl(0x0e); err != nil {
				return err
			}
		case 0x0e:
			s.recvCipher = candidate
			s.rememberCipherPacket(cipherKey)
		}
	}
	return nil
}

// PollControl services an established control-only media Endpoint.
func (s *VirtualStream) PollControl(timeout time.Duration) error {
	_, header, data, err := s.readVirtualDatagram(timeout)
	if err != nil {
		return err
	}
	return s.processReliable(header, data)
}

func (s *VirtualStream) rememberCipherPacket(key string) {
	if s.receivedCipher == nil {
		s.receivedCipher = make(map[string]struct{})
	}
	s.receivedCipher[key] = struct{}{}
}

func (s *VirtualStream) sendVirtualControl(packetType byte) error {
	encrypted, err := s.sendCipher.Encrypt([]byte{packetType})
	if err != nil {
		return err
	}
	control := s.virtualControl
	if control == 0 {
		control = 0x20
	}
	return s.sendReliable(control, append([]byte{0xff}, encrypted...))
}

func (s *VirtualStream) acceptReliable(header ReliableHeader, data []byte) ([][]byte, error) {
	class := header.Control & 0xe0
	if class != 0 && class != 0x20 {
		return nil, nil
	}
	if s.receivedReliable == nil {
		s.receivedReliable = make(map[uint16]struct{})
	}
	if _, exists := s.receivedReliable[header.Transmission]; exists {
		return nil, nil
	}
	s.receivedReliable[header.Transmission] = struct{}{}
	if header.Control&0x1f == 0x1f {
		if len(data) < 2 {
			return nil, errors.New("extended reliable dependency is truncated")
		}
		data = data[2:]
	}
	if len(data) != 0 && data[0] == 0xfe {
		s.reliableFragment = append(s.reliableFragment, data[1:]...)
		return nil, nil
	}
	if len(data) != 0 && data[0] == 0xff && len(s.reliableFragment) != 0 {
		s.reliableFragment = append(s.reliableFragment, data[1:]...)
		assembled := append([]byte{0xff}, s.reliableFragment...)
		s.reliableFragment = nil
		return [][]byte{assembled}, nil
	}
	return [][]byte{append([]byte(nil), data...)}, nil
}

func (s *VirtualStream) TakePending(callID uint32) ([]byte, bool) {
	body, ok := s.pendingResponses[callID]
	if ok {
		delete(s.pendingResponses, callID)
	}
	return body, ok
}

func (s *VirtualStream) LocalRoute() uint16 { return s.localRoute }

func (s *VirtualStream) KeepAlive() error {
	return s.sendReliable(0x60, nil)
}

func (s *VirtualStream) readVirtualDatagram(timeout time.Duration) (RouterPathHeader, ReliableHeader, []byte, error) {
	deadline := time.Now().Add(timeout)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return RouterPathHeader{}, ReliableHeader{}, nil, os.ErrDeadlineExceeded
		}
		route, payload, err := s.readRoutedDatagram(remaining)
		if err != nil {
			return RouterPathHeader{}, ReliableHeader{}, nil, err
		}
		if len(payload) < 2 || payload[0] != 0xff || payload[1] != 0xff {
			continue
		}
		reliable, reliableLength, err := ParseReliableHeader(payload)
		if err != nil {
			// Router can deliver short control/ack frames on the same virtual
			// route. They are not application data and must not kill the stream.
			continue
		}
		return route, reliable, append([]byte(nil), payload[reliableLength:]...), nil
	}
}

func (s *VirtualStream) readRoutedDatagram(timeout time.Duration) (RouterPathHeader, []byte, error) {
	deadline := time.Now().Add(timeout)
	var lastErr error
	for time.Now().Before(deadline) {
		paths := []struct {
			conn *TLSConn
			dead *bool
		}{
			{s.conn, &s.connDead},
			{s.alternate, &s.alternateDead},
		}
		// Swap polling can already have buffered media on the alternate Router.
		// Consume queued packets before spending the deadline on an idle socket.
		livePaths := 0
		for _, path := range paths {
			if path.conn == nil || *path.dead {
				continue
			}
			livePaths++
			if len(path.conn.pendingRouted[s.localRoute]) != 0 {
				return path.conn.readRoutedDatagram(s.localRoute, 0)
			}
		}
		live := false
		for _, path := range paths {
			if path.conn == nil || *path.dead {
				continue
			}
			live = true
			remaining := time.Until(deadline)
			if remaining <= 0 {
				break
			}
			// Reserve time for each live path even with the 4 ms audio poll budget.
			// Giving the first path the full deadline permanently starves the second.
			remaining /= time.Duration(livePaths)
			livePaths--
			if s.alternate != nil && remaining > 100*time.Millisecond {
				remaining = 100 * time.Millisecond
			}
			route, payload, err := path.conn.readRoutedDatagram(s.localRoute, remaining)
			if err == nil {
				return route, payload, nil
			}
			lastErr = err
			if !os.IsTimeout(err) {
				*path.dead = true
			}
		}
		if !live {
			if lastErr != nil {
				return RouterPathHeader{}, nil, lastErr
			}
			break
		}
	}
	if lastErr != nil && !os.IsTimeout(lastErr) {
		return RouterPathHeader{}, nil, lastErr
	}
	return RouterPathHeader{}, nil, os.ErrDeadlineExceeded
}

func parseVirtualRPCResponse(packet []byte) (uint32, []byte, error) {
	if len(packet) < 14 || packet[0] != 1 || packet[1] != 0 {
		return 0, nil, fmt.Errorf("invalid virtual RPC response prefix %x", packet[:min(len(packet), 14)])
	}
	callID := binary.BigEndian.Uint32(packet[2:6])
	status := binary.BigEndian.Uint32(packet[6:10])
	if status != 0 {
		return callID, nil, fmt.Errorf("virtual RPC status %d", status)
	}
	length := int(binary.BigEndian.Uint32(packet[10:14]))
	if length != len(packet)-14 {
		return callID, nil, fmt.Errorf("virtual RPC response length %d does not match %d", length, len(packet)-14)
	}
	return callID, append([]byte(nil), packet[14:14+length]...), nil
}

func (s *VirtualStream) sendReliable(control byte, payload []byte) error {
	if control&0xe0 == 0x20 && s.hasReliableTx {
		// The low bits encode skipped non-data transmissions since the last
		// reliable payload. ACK-only keepalives still advance the wire counter.
		gap := uint16(s.tx - s.lastReliableTx - 1)
		if gap < 31 {
			control = control&0xe0 | byte(gap)
		} else {
			control = control&0xe0 | 31
			prefix := []byte{byte(gap >> 8), byte(gap)}
			payload = append(prefix, payload...)
		}
	}
	header := ReliableHeader{
		Session:      0xffff,
		Transmission: s.tx,
		Control:      control,
	}
	if s.established {
		header.AckCursor1 = s.peerTx
		header.AckCursor2 = s.peerRelease
		if s.peerAckDirty {
			header.AckImplicit, header.AckMask = s.ackAdvertisement()
		}
	}
	reliable, err := header.Marshal()
	if err != nil {
		return err
	}
	reliable = append(reliable, payload...)
	if os.Getenv("ARCL_TRACE") != "" {
		fmt.Printf("reliable tx route=%04x tx=%04x control=%02x ack=%04x/%04x implicit=%v mask=%x payload=%d\n", s.localRoute, header.Transmission, header.Control, header.AckCursor1, header.AckCursor2, header.AckImplicit, header.AckMask, len(payload))
	}
	s.debug("reliable send tx=%04x control=%02x ack=%04x/%04x implicit=%v mask=%x bytes=%d", header.Transmission, header.Control, header.AckCursor1, header.AckCursor2, header.AckImplicit, header.AckMask, len(payload))
	if err := s.conn.writeVirtualDatagram(s.route(), reliable); err != nil {
		return err
	}
	s.peerAckDirty = false
	s.peerAckPending = 0
	s.peerAckAdvertised = s.peerTx
	if control&0xe0 == 0x20 {
		s.lastReliableTx = s.tx
		s.hasReliableTx = true
	}
	s.tx++
	return nil
}

// ACK-only and retransmission wire slots are not new reliable data. A later
// payload's dependency field confirms which intervening slots can be released.
func (s *VirtualStream) observeReliable(header ReliableHeader, data []byte) {
	if class := header.Control & 0xe0; class == 0x60 || class == 0x40 {
		return
	}
	gap := uint16(header.Control & 0x1f)
	if header.Control&0xe0 == 0x20 {
		if gap == 31 {
			if len(data) < 2 {
				return
			}
			gap = binary.BigEndian.Uint16(data[:2])
		}
		for offset := gap; offset > 0; offset-- {
			s.observePeer(header.Transmission - offset)
		}
	}
	s.observePeer(header.Transmission)
}

func (s *VirtualStream) observePeer(transmission uint16) {
	if !s.peerAckReady {
		s.peerTx = transmission
		s.peerRelease = transmission
		s.peerSeen = map[uint16]struct{}{transmission: {}}
		s.peerAckReady = true
		s.peerAckDirty = true
		return
	}
	if _, seen := s.peerSeen[transmission]; !seen {
		s.peerSeen[transmission] = struct{}{}
		s.peerAckDirty = true
		s.peerAckPending++
	}
	if difference := uint16(transmission - s.peerTx); difference != 0 && difference < 0x8000 {
		s.peerTx = transmission
	}
	for {
		next := s.peerRelease + 1
		if _, seen := s.peerSeen[next]; !seen {
			break
		}
		s.peerRelease = next
	}
}

func (s *VirtualStream) ackAdvertisement() (bool, []byte) {
	start := (s.peerTx - 1) &^ 7
	mask := byte(0)
	for offset := uint16(0); offset < 8; offset++ {
		if _, seen := s.peerSeen[start+offset]; seen {
			mask |= 1 << offset
		}
	}
	first := s.peerAckAdvertised + 1
	implicit := false
	if difference := uint16(start - first); difference != 0 && difference < 0x8000 {
		implicit = true
		for sequence := first; sequence != start; sequence++ {
			if _, seen := s.peerSeen[sequence]; !seen {
				implicit = false
				break
			}
		}
	}
	return implicit, []byte{mask}
}

func (s *VirtualStream) route() RouterPathHeader {
	peerState := s.initialPeerState
	control := uint8(0)
	if s.established {
		peerState = s.peerState
		control = s.routeControl
	}
	return RouterPathHeader{
		Control: control,
		ComponentA: RouterPathComponent{
			Flags:   boolFlag(s.sourceRouter != 0, 4),
			Field18: s.sourceRouter,
			Field1C: s.sourceClient,
			Field20: s.localRoute,
		},
		ComponentB: RouterPathComponent{
			Flags:   1,
			Field08: s.endpoint,
			Field0C: peerState,
			Field20: s.peerRoute,
		},
	}
}

func boolFlag(condition bool, flag uint8) uint8 {
	if condition {
		return flag
	}
	return 0
}

func randomUint16() (uint16, error) {
	var data [2]byte
	if _, err := rand.Read(data[:]); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint16(data[:]), nil
}

func randomUint32() (uint32, error) {
	var data [4]byte
	if _, err := rand.Read(data[:]); err != nil {
		return 0, err
	}
	return binary.BigEndian.Uint32(data[:]), nil
}
