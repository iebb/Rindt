package arcl

import (
	"bufio"
	"bytes"
	"fmt"
	"io"
	"net"
	"strconv"
	"strings"
	"time"
)

type HTTPConn struct {
	conn   net.Conn
	reader *bufio.Reader
	host   string
	connID string
}

func DialHTTP(address string, timeout time.Duration) (*HTTPConn, error) {
	conn, err := net.DialTimeout("tcp", address, timeout)
	if err != nil {
		return nil, err
	}
	return &HTTPConn{conn: conn, reader: bufio.NewReader(conn), host: address}, nil
}

func (c *HTTPConn) Close() error {
	if c.conn == nil {
		return nil
	}
	return c.conn.Close()
}

func (c *HTTPConn) Handshake() (Hello, error) {
	hello := Hello{ID: 1, Type: HelloType, Router: DefaultHelloRouter, Flag: HelloFlagClient}
	if _, err := c.Post(hello.Marshal()); err != nil {
		return Hello{}, err
	}
	body, err := c.Post(hello.Marshal())
	if err != nil {
		return Hello{}, err
	}
	inner, err := ParseLengthPrefixed(body)
	if err != nil {
		inner = body
	}
	return ParseHello(inner)
}
func (c *HTTPConn) Post(payload []byte) ([]byte, error) {
	var header bytes.Buffer
	fmt.Fprintf(&header, "POST /data HTTP/1.1\r\nHost: %s\r\n", c.host)
	if c.connID != "" {
		fmt.Fprintf(&header, "Cookie: connId=%s\r\n", c.connID)
	}
	fmt.Fprintf(&header, "Connection: keep-alive\r\nPragma: no-cache\r\nContent-Length: %d\r\n\r\n", len(payload))
	if _, err := c.conn.Write(append(header.Bytes(), payload...)); err != nil {
		return nil, err
	}
	return c.readResponse()
}

func (c *HTTPConn) readResponse() ([]byte, error) {
	c.conn.SetReadDeadline(time.Now().Add(8 * time.Second))
	status, err := c.reader.ReadString('\n')
	if err != nil {
		return nil, err
	}
	if !strings.Contains(status, "200") {
		return nil, fmt.Errorf("HTTP tunnel %s", strings.TrimSpace(status))
	}
	length := 0
	for {
		line, err := c.reader.ReadString('\n')
		if err != nil {
			return nil, err
		}
		line = strings.TrimRight(line, "\r\n")
		if line == "" {
			break
		}
		lower := strings.ToLower(line)
		if strings.HasPrefix(lower, "content-length:") {
			length, err = strconv.Atoi(strings.TrimSpace(line[len("Content-Length:"):]))
			if err != nil {
				return nil, err
			}
		}
		if strings.HasPrefix(lower, "set-cookie:") && strings.Contains(line, "connId=") {
			part := line[strings.Index(line, "connId=")+7:]
			if i := strings.Index(part, ";"); i >= 0 {
				part = part[:i]
			}
			c.connID = strings.TrimSpace(part)
		}
	}
	if length == 0 {
		return nil, nil
	}
	body := make([]byte, length)
	if _, err := io.ReadFull(c.reader, body); err != nil {
		return nil, err
	}
	return body, nil
}
