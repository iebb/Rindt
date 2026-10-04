package arcl

import (
	"context"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"time"
)

type TLSConn struct {
	frameHeader      [4]byte
	frameHeaderRead  int
	frameBody        []byte
	frameBodyRead    int
	conn             *tls.Conn
	server           Hello
	hello            Hello
	seq              uint16
	src              uint16
	dst              uint16
	nextID           uint32
	nextVirtualRoute uint16
	virtualTimestamp uint16
	virtualFragment  uint16
	virtualLast      time.Time
	pendingVirtual   [][]byte
	pendingRouted    map[uint16][]routedDatagram
	virtualFirstHalf map[uint16][]byte
}

type routedDatagram struct {
	route RouterPathHeader
	data  []byte
}

func DialTLS(endpoint, caPath string, timeout time.Duration) (*TLSConn, error) {
	return DialTLSContext(context.Background(), endpoint, caPath, timeout)
}

// DialTLSContext also cancels the protocol hello after the TLS handshake.
func DialTLSContext(ctx context.Context, endpoint, caPath string, timeout time.Duration) (*TLSConn, error) {
	pem, err := os.ReadFile(caPath)
	if err != nil {
		return nil, err
	}
	roots := x509.NewCertPool()
	if !roots.AppendCertsFromPEM(pem) {
		return nil, errors.New("Router CA file contains no certificates")
	}
	dialer := &tls.Dialer{
		NetDialer: &net.Dialer{Timeout: timeout, KeepAlive: 3 * time.Second},
		Config: &tls.Config{
			MinVersion: tls.VersionTLS12,
			MaxVersion: tls.VersionTLS12,
			RootCAs:    roots,
			ServerName: RouterCertificateName,
		},
	}
	conn, err := dialer.DialContext(ctx, "tcp", endpoint)
	if err != nil {
		return nil, err
	}
	tlsConn := conn.(*tls.Conn)
	session := &TLSConn{conn: tlsConn}
	stopCancel := context.AfterFunc(ctx, func() { _ = tlsConn.NetConn().Close() })
	defer stopCancel()
	if err := session.handshake(); err != nil {
		tlsConn.Close()
		return nil, err
	}
	if err := ctx.Err(); err != nil {
		tlsConn.Close()
		return nil, err
	}
	return session, nil
}

func (c *TLSConn) Close() error { return c.conn.Close() }

// Abort closes the socket without waiting for a TLS close-notify write. The
// media-only client uses it when its owner switches transports or hangs up.
func (c *TLSConn) Abort() error { return c.conn.NetConn().Close() }

func (c *TLSConn) handshake() error {
	c.conn.SetDeadline(time.Now().Add(8 * time.Second))
	server, err := c.readFrame()
	if err != nil {
		return fmt.Errorf("server hello: %w", err)
	}
	hello, err := ParseHello(server)
	if err != nil {
		return err
	}
	reply := Hello{ID: hello.ID, Type: HelloType, Router: DefaultHelloRouter, Flag: HelloFlagClient}
	if err := c.writeFrame(reply.Marshal()); err != nil {
		return err
	}
	peer, err := c.readFrame()
	if err != nil {
		return fmt.Errorf("hello reply: %w", err)
	}
	parsed, err := ParseHello(peer)
	if err != nil {
		return err
	}
	c.hello = parsed
	c.server = hello
	c.seq = reply.Seq() + 1
	c.src = parsed.Destination()
	c.dst = 0
	if c.src == 0 {
		c.src = parsed.Source()
	}
	var nextID [4]byte
	if _, err := rand.Read(nextID[:]); err != nil {
		return err
	}
	c.nextID = binaryUint32(nextID[:])
	c.conn.SetDeadline(time.Time{})
	return nil
}

func (c *TLSConn) WriteMessage(payload []byte) error {
	return c.WriteRaw(payload)
}

func (c *TLSConn) WritePath(dst, typ uint16, payload []byte) error {
	return c.writePath(c.src, dst, typ, payload)
}

func (c *TLSConn) WritePathFrom(src, dst, typ uint16, payload []byte) error {
	return c.writePath(src, dst, typ, payload)
}

func (c *TLSConn) writePath(src, dst, typ uint16, payload []byte) error {
	header := PathHeader(c.seq, src, dst, typ, 0).Marshal()
	path := make([]byte, len(header)+len(payload))
	copy(path, header)
	copy(path[len(header):], payload)
	c.seq++
	return c.writeFrame(path)
}

func (c *TLSConn) WriteRPC(command, oid string, arguments []byte) (uint32, error) {
	callID := c.nextID
	c.nextID++
	payload := encodeAgentCall(callID, command, oid, arguments, nextRPCMagic(), isRouterConnect(command))
	return callID, c.writePath(c.src, c.dst, HelloType, payload)
}

func (c *TLSConn) ReadRPC(callID uint32, timeout time.Duration) ([]byte, error) {
	deadline := time.Now().Add(timeout)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return nil, os.ErrDeadlineExceeded
		}
		body, err := c.ReadMessage(remaining)
		if err != nil {
			return nil, err
		}
		if isType10Frame(body) {
			c.pendingVirtual = append(c.pendingVirtual, body)
			continue
		}
		if len(body) < 36 {
			continue
		}
		header, err := ParseHello(body[:23])
		if err != nil || header.MessageType() != HelloType || header.Flag != 1 {
			continue
		}
		if binaryUint32(body[24:28]) != callID {
			continue
		}
		status := binaryUint32(body[28:32])
		if status != 0 {
			return nil, fmt.Errorf("Router RPC status %d", status)
		}
		length := int(binaryUint32(body[32:36]))
		if length < 0 || length > len(body)-36 {
			return nil, fmt.Errorf("invalid Router RPC response length %d", length)
		}
		return body[36 : 36+length], nil
	}
}

func (c *TLSConn) WriteRaw(payload []byte) error {
	return c.writeFrame(payload)
}

func (c *TLSConn) ReadMessage(timeout time.Duration) ([]byte, error) {
	c.conn.SetReadDeadline(time.Now().Add(timeout))
	defer c.conn.SetReadDeadline(time.Time{})
	body, err := c.readFrame()
	if err != nil {
		return nil, err
	}
	return body, nil
}

func (c *TLSConn) NextSeq() uint16 {
	v := c.seq
	c.seq++
	return v
}

func (c *TLSConn) Src() uint16 { return c.src }
func (c *TLSConn) Dst() uint16 { return c.dst }
func (c *TLSConn) Seq() uint16 { return c.seq }

// PeerID is the full ID advertised by the Router during the hello exchange.
// clientConnect1 uses this value as its reference client ID.
func (c *TLSConn) PeerID() uint32 { return c.hello.ID }

func (c *TLSConn) ServerID() uint32 { return c.server.ID }

func (c *TLSConn) ServerHello() Hello { return c.server }

func (c *TLSConn) PeerHello() Hello { return c.hello }

func (c *TLSConn) writeFrame(body []byte) error {
	return writeWithDeadline(c.conn, PrefixLength(body), 8*time.Second)
}

// Bound writes as well as reads: a blackholed socket must not prevent the
// account loop from reaching its heartbeat deadline and reconnecting.
func writeWithDeadline(conn net.Conn, data []byte, timeout time.Duration) error {
	if err := conn.SetWriteDeadline(time.Now().Add(timeout)); err != nil {
		return err
	}
	defer conn.SetWriteDeadline(time.Time{})
	return writeFull(conn, data)
}

func (c *TLSConn) readFrame() ([]byte, error) { return c.readFrameFrom(c.conn) }

// Poll timeouts can split either the length prefix or its body. Retain the
// partial frame so the next poll never interprets body bytes as a new length.
func (c *TLSConn) readFrameFrom(reader io.Reader) ([]byte, error) {
	if c.frameHeaderRead < len(c.frameHeader) {
		n, err := io.ReadFull(reader, c.frameHeader[c.frameHeaderRead:])
		c.frameHeaderRead += n
		if err != nil {
			return nil, err
		}
	}
	length := int(binaryUint32(c.frameHeader[:]))
	if length < 0 || length > 1<<20 {
		return nil, fmt.Errorf("invalid frame length %d", length)
	}
	if c.frameBody == nil {
		c.frameBody = make([]byte, length)
	}
	n, err := io.ReadFull(reader, c.frameBody[c.frameBodyRead:])
	c.frameBodyRead += n
	if err != nil {
		return nil, err
	}
	body := c.frameBody
	c.frameHeaderRead = 0
	c.frameBody = nil
	c.frameBodyRead = 0
	return body, nil
}

func (c *TLSConn) writeVirtualDatagram(route RouterPathHeader, reliable []byte) error {
	routeData, err := route.Marshal()
	if err != nil {
		return err
	}
	header, err := c.nextType10Header()
	if err != nil {
		return err
	}
	body := header.Marshal()
	body = append(body, routeData...)
	body = append(body, reliable...)
	return c.writeFrame(body)
}

func (c *TLSConn) readVirtualDatagram(localRoute uint16, timeout time.Duration) (RouterPathHeader, ReliableHeader, []byte, error) {
	route, payload, err := c.readRoutedDatagram(localRoute, timeout)
	if err != nil {
		return RouterPathHeader{}, ReliableHeader{}, nil, err
	}
	reliable, reliableLength, err := ParseReliableHeader(payload)
	if err != nil {
		return RouterPathHeader{}, ReliableHeader{}, nil, fmt.Errorf("parse reliable header on route %04x: %w", localRoute, err)
	}
	return route, reliable, append([]byte(nil), payload[reliableLength:]...), nil
}

func (c *TLSConn) readRoutedDatagram(localRoute uint16, timeout time.Duration) (RouterPathHeader, []byte, error) {
	deadline := time.Now().Add(timeout)
	for {
		if queued := c.pendingRouted[localRoute]; len(queued) != 0 {
			datagram := queued[0]
			c.pendingRouted[localRoute] = queued[1:]
			return datagram.route, datagram.data, nil
		}
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return RouterPathHeader{}, nil, os.ErrDeadlineExceeded
		}
		var frame []byte
		if len(c.pendingVirtual) != 0 {
			frame = c.pendingVirtual[0]
			c.pendingVirtual = c.pendingVirtual[1:]
		} else {
			var err error
			frame, err = c.ReadMessage(remaining)
			if err != nil {
				return RouterPathHeader{}, nil, err
			}
		}
		if !isType10Frame(frame) {
			continue
		}
		payload, ready := c.virtualPayload(frame)
		if !ready {
			continue
		}
		route, routeLength, err := ParseRouterPathHeader(payload)
		if err != nil {
			return RouterPathHeader{}, nil, fmt.Errorf("parse RouterPathI in %d-byte frame: %w", len(frame), err)
		}
		data := append([]byte(nil), payload[routeLength:]...)
		target := route.ComponentB.Field20
		if target != localRoute {
			if c.pendingRouted == nil {
				c.pendingRouted = make(map[uint16][]routedDatagram)
			}
			c.pendingRouted[target] = append(c.pendingRouted[target], routedDatagram{route: route, data: data})
			continue
		}
		return route, data, nil
	}
}

func isType10Frame(frame []byte) bool {
	if len(frame) < 8 || frame[6] != 0 || frame[7]&0x0f != 0 {
		return false
	}
	packetType := frame[7] >> 4
	return packetType >= VirtualPacketNormal && packetType <= 3
}

func (c *TLSConn) virtualPayload(frame []byte) ([]byte, bool) {
	header, err := ParseType10Header(frame)
	if err != nil {
		return nil, false
	}
	switch header.PacketType {
	case VirtualPacketNormal:
		return frame[8:], true
	case 2:
		if c.virtualFirstHalf == nil {
			c.virtualFirstHalf = make(map[uint16][]byte)
		}
		c.virtualFirstHalf[header.Sequence] = append([]byte(nil), frame[8:]...)
		return nil, false
	case 3:
		sequence := header.Sequence - 1
		first, ok := c.virtualFirstHalf[sequence]
		if !ok {
			return nil, false
		}
		delete(c.virtualFirstHalf, sequence)
		return append(first, frame[8:]...), true
	default:
		return nil, false
	}
}

func (c *TLSConn) nextType10Header() (Type10Header, error) {
	now := time.Now()
	if c.virtualLast.IsZero() {
		fragment, err := randomUint16()
		if err != nil {
			return Type10Header{}, err
		}
		c.virtualTimestamp = uint16(now.UnixMilli())
		c.virtualFragment = fragment
	} else {
		delta := uint16(now.Sub(c.virtualLast) / time.Millisecond)
		c.virtualTimestamp += delta
		c.virtualFragment += delta
	}
	header := Type10Header{
		Sequence:   c.seq,
		Timestamp:  c.virtualTimestamp,
		Fragment:   c.virtualFragment,
		PacketType: VirtualPacketNormal,
	}
	c.seq++
	c.virtualLast = now
	return header, nil
}

func binaryUint32(data []byte) uint32 {
	return uint32(data[0])<<24 | uint32(data[1])<<16 | uint32(data[2])<<8 | uint32(data[3])
}
