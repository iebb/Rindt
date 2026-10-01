package arcl

import (
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"sync"
	"time"
)

const STCPCertificateName = RouterCertificateName

var DefaultAccountAliveEndpoints = []string{
	"18.162.135.30:8008",
	"16.162.59.136:8008",
	"18.167.251.156:8008",
	"18.162.71.27:8008",
	"18.163.90.101:8008",
	"43.198.64.129:8008",
}

type STCPConn struct {
	conn    net.Conn
	send    *stcpRecordEncoder
	receive stcpStreamReader
	writeMu sync.Mutex
	readMu  sync.Mutex
	callMu  sync.Mutex
	nextID  uint32
	pending map[uint32][]byte
}

func DialSTCPContext(ctx context.Context, endpoint, _ string, timeout time.Duration) (*STCPConn, error) {
	dialer := net.Dialer{Timeout: timeout}
	connection, err := dialer.DialContext(ctx, "tcp", endpoint)
	if err != nil {
		return nil, err
	}
	stopCancel := context.AfterFunc(ctx, func() { _ = connection.Close() })
	defer stopCancel()
	fail := func(err error) (*STCPConn, error) {
		_ = connection.Close()
		if contextErr := ctx.Err(); contextErr != nil {
			return nil, contextErr
		}
		return nil, err
	}
	seed, err := randomUint32()
	if err != nil {
		return fail(fmt.Errorf("generate STCP record seed: %w", err))
	}
	nextID, err := randomUint32()
	if err != nil {
		return fail(fmt.Errorf("generate STCP call ID: %w", err))
	}
	if err := connection.SetDeadline(time.Time{}); err != nil {
		return fail(err)
	}
	if !stopCancel() {
		return fail(ctx.Err())
	}
	return &STCPConn{
		conn: connection, send: newSTCPRecordEncoder(seed),
		receive: stcpStreamReader{reader: connection}, nextID: nextID & 0x7fffffff,
	}, nil
}

func (c *STCPConn) Close() error {
	if c.conn == nil {
		return nil
	}
	return c.conn.Close()
}

func (c *STCPConn) WriteRPC(command, oid string, arguments []byte) (uint32, error) {
	callID := c.nextCallID()
	agentCall, err := encodeDirectAgentCall(callID, command, oid, arguments, "", "", nextRPCMagic())
	if err != nil {
		return 0, err
	}
	if err := c.writePayload(0, agentCall); err != nil {
		return 0, err
	}
	return callID, nil
}

func (c *STCPConn) nextCallID() uint32 {
	c.callMu.Lock()
	defer c.callMu.Unlock()
	callID := c.nextID
	c.nextID++
	return callID
}

func (c *STCPConn) ReadRPC(callID uint32, timeout time.Duration) ([]byte, error) {
	c.readMu.Lock()
	defer c.readMu.Unlock()
	defer c.conn.SetReadDeadline(time.Time{})
	if body, ok := c.pending[callID]; ok {
		delete(c.pending, callID)
		return body, nil
	}
	deadline := time.Now().Add(timeout)
	for {
		remaining := time.Until(deadline)
		if remaining <= 0 {
			return nil, os.ErrDeadlineExceeded
		}
		if err := c.conn.SetReadDeadline(time.Now().Add(remaining)); err != nil {
			return nil, err
		}
		dataType, payload, err := c.receive.ReadPayload()
		if err != nil {
			return nil, err
		}
		switch dataType {
		case stcpDataPing:
			if err := c.writePayload(stcpDataPong, nil); err != nil {
				return nil, fmt.Errorf("reply to STCP ping: %w", err)
			}
		case stcpDataPong:
			// Transport keepalive acknowledgements have no RPC body.
		case 0:
			serverCall, err := parseSTCPServerCall(payload)
			if err != nil {
				return nil, err
			}
			if err := c.replyToAccountAliveCall(serverCall); err != nil {
				return nil, err
			}
		case 1:
			responseID, status, body, err := parseSTCPRPCResponse(payload)
			if err != nil {
				return nil, err
			}
			if status != 0 {
				return nil, fmt.Errorf("STCP RPC status %d", status)
			}
			if responseID == callID {
				return body, nil
			}
			if c.pending == nil {
				c.pending = make(map[uint32][]byte)
			}
			c.pending[responseID] = body
		default:
			return nil, fmt.Errorf("unsupported STCP RPC envelope type %d", dataType)
		}
	}
}

func (c *STCPConn) ServeAccountAlive(timeout time.Duration) (string, error) {
	c.readMu.Lock()
	defer c.readMu.Unlock()
	defer c.conn.SetReadDeadline(time.Time{})
	if err := c.conn.SetReadDeadline(time.Now().Add(timeout)); err != nil {
		return "", err
	}
	dataType, payload, err := c.receive.ReadPayload()
	if err != nil {
		return "", err
	}
	switch dataType {
	case stcpDataPing:
		// Native StreamConnectionI dispatches type 2 to an empty type 0x0e
		// reply (libmtc ARM64 0xdda57c -> 0xdda7e4). Keep the cipher stream.
		return "", c.writePayload(stcpDataPong, nil)
	case stcpDataPong:
		return "", nil
	case 0:
		serverCall, err := parseSTCPServerCall(payload)
		if err != nil {
			return "", err
		}
		return serverCall.command, c.replyToAccountAliveCall(serverCall)
	case 1:
		callID, status, body, err := parseSTCPRPCResponse(payload)
		if err != nil {
			return "", err
		}
		if status != 0 {
			return "", fmt.Errorf("STCP RPC status %d", status)
		}
		if c.pending == nil {
			c.pending = make(map[uint32][]byte)
		}
		c.pending[callID] = body
		return "", nil
	default:
		return "", fmt.Errorf("unsupported STCP RPC envelope type %d", dataType)
	}
}

func (c *STCPConn) replyToAccountAliveCall(call stcpServerCall) error {
	var response []byte
	switch call.command {
	case CmdCheckAlive:
		response = EncodeCheckAliveResponse()
	case CmdNotifyCalls, CmdNotifyDisconnect:
		response = EncodeAccountAliveNotificationResponse()
	default:
		return fmt.Errorf("unsupported STCP server call %q", call.command)
	}
	if err := c.writeRPCResponse(call.callID, 0, response); err != nil {
		return fmt.Errorf("reply to %s: %w", call.command, err)
	}
	return nil
}

func (c *STCPConn) RegisterAlive(accountSession, token, mainAccount string, now time.Time, timeout time.Duration) error {
	callID := c.nextCallID()
	agentCall, err := encodeAccountAliveAgentCall(
		callID,
		EncodeRegisterAlive(accountSession, now.UnixMilli()),
		token,
		mainAccount,
		nextRPCMagic(),
	)
	if err != nil {
		return err
	}
	if err := c.writePayload(0, agentCall); err != nil {
		return err
	}
	response, err := c.ReadRPC(callID, timeout)
	if err != nil {
		return err
	}
	return DecodeRegisterAliveResponse(response)
}

func (c *STCPConn) writeRPCResponse(callID, status uint32, body []byte) error {
	payload := make([]byte, 13+len(body))
	payload[0] = 0
	binary.BigEndian.PutUint32(payload[1:5], callID)
	binary.BigEndian.PutUint32(payload[5:9], status)
	binary.BigEndian.PutUint32(payload[9:13], uint32(len(body)))
	copy(payload[13:], body)
	return c.writePayload(1, payload)
}

func (c *STCPConn) writePayload(dataType byte, payload []byte) error {
	fragments, err := fragmentSTCPPayload(dataType, payload)
	if err != nil {
		return err
	}
	c.writeMu.Lock()
	defer c.writeMu.Unlock()
	for _, fragment := range fragments {
		record, err := c.send.Encode(fragment)
		if err != nil {
			return err
		}
		if err := writeWithDeadline(c.conn, record, 8*time.Second); err != nil {
			return err
		}
	}
	return nil
}

type stcpStreamReader struct {
	reader    io.Reader
	started   bool
	cipher    stcpCipher
	assembler stcpFragmentAssembler
}

func (r *stcpStreamReader) ReadPayload() (byte, []byte, error) {
	for {
		fragment, err := r.readFragment()
		if err != nil {
			return 0, nil, err
		}
		dataType, payload, ready, err := r.assembler.Accept(fragment)
		if err != nil {
			return 0, nil, err
		}
		if !ready {
			continue
		}
		if dataType&0x10 != 0 {
			return 0, nil, errors.New("compressed STCP payloads are not supported")
		}
		dataType &= 0x0f
		if dataType != 0 && dataType != 1 && dataType != stcpDataPing && dataType != stcpDataPong {
			return 0, nil, fmt.Errorf("unsupported STCP data type %d", dataType)
		}
		return dataType, payload, nil
	}
}

func (r *stcpStreamReader) readFragment() ([]byte, error) {
	var lengthBytes [4]byte
	if _, err := io.ReadFull(r.reader, lengthBytes[:]); err != nil {
		return nil, err
	}
	length := int(binary.BigEndian.Uint32(lengthBytes[:]))
	if length < 3 || length > stcpMaxPayloadSize+7 {
		return nil, fmt.Errorf("invalid STCP record length %d", length)
	}
	packet := make([]byte, length)
	if _, err := io.ReadFull(r.reader, packet); err != nil {
		return nil, err
	}
	if packet[0] != 0xff || packet[1] != 0xff || packet[2] == 0xff {
		return nil, errors.New("invalid STCP record header")
	}
	dataType := packet[2]
	if dataType == stcpDataKeyExchange {
		return nil, errors.New("unexpected STCP key exchange record after handshake")
	}
	body := packet[3:]
	if !r.started {
		if len(body) < 4 {
			return nil, errors.New("truncated first STCP record seed")
		}
		r.cipher = newSTCPCipher(binary.BigEndian.Uint32(body[:4]))
		r.started = true
		body = body[4:]
	}
	if dataType&0x10 != 0 {
		return nil, errors.New("compressed STCP payloads are not supported")
	}
	r.cipher.XORKeyStream(body)
	return append([]byte{dataType}, body...), nil
}

func nextSTCPFragmentSize(remaining int) int {
	size := min(remaining, stcpMaxFragmentSize)
	if remaining > stcpMaxFragmentSize && remaining < 2*stcpMaxFragmentSize {
		size = remaining / 2
	}
	return size
}

type stcpServerCall struct {
	callID  uint32
	command string
	args    []byte
}

func parseSTCPServerCall(payload []byte) (stcpServerCall, error) {
	if len(payload) < 9 || payload[0] != 0 {
		return stcpServerCall{}, errors.New("invalid STCP ServerCall")
	}
	call := stcpServerCall{callID: binary.BigEndian.Uint32(payload[1:5])}
	d := NewDecoder(payload[5:])
	if _, _, err := d.StringMap(); err != nil {
		return stcpServerCall{}, fmt.Errorf("parse STCP ServerCall metadata: %w", err)
	}
	command, err := d.String()
	if err != nil {
		return stcpServerCall{}, fmt.Errorf("parse STCP ServerCall command: %w", err)
	}
	argumentSize, err := d.Uint32()
	if err != nil {
		return stcpServerCall{}, fmt.Errorf("parse STCP ServerCall arguments: %w", err)
	}
	arguments, err := d.Bytes(argumentSize)
	if err != nil || d.Remaining() != 0 {
		return stcpServerCall{}, errors.New("invalid STCP ServerCall argument length")
	}
	call.command = command
	call.args = arguments
	return call, nil
}

func parseSTCPRPCResponse(payload []byte) (uint32, uint32, []byte, error) {
	if len(payload) < 13 || payload[0] != 0 {
		return 0, 0, nil, errors.New("invalid STCP RPC response")
	}
	callID := binary.BigEndian.Uint32(payload[1:5])
	status := binary.BigEndian.Uint32(payload[5:9])
	length := int(binary.BigEndian.Uint32(payload[9:13]))
	if length != len(payload)-13 {
		return 0, 0, nil, fmt.Errorf("STCP RPC response length %d does not match %d", length, len(payload)-13)
	}
	return callID, status, append([]byte(nil), payload[13:]...), nil
}

func writeFull(writer io.Writer, data []byte) error {
	for len(data) > 0 {
		written, err := writer.Write(data)
		if err != nil {
			return err
		}
		if written == 0 {
			return io.ErrShortWrite
		}
		data = data[written:]
	}
	return nil
}
