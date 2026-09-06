package arcl

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"os"
	"time"
)

const (
	PCMAPayloadType = 8
	PCMASampleRate  = 8000
)

// RTPRecorder receives the unencrypted PCMA stream used by the native client.
type RTPRecorder struct {
	conn *net.UDPConn
}

type ContentDirectFrame struct {
	Prefix [5]byte
	PCM    []byte
}

type RTPPacketizer struct {
	Sequence  uint16
	Timestamp uint32
	SSRC      uint32
	first     bool
}

func NewRTPPacketizer() (*RTPPacketizer, error) {
	var seed [10]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return nil, err
	}
	return &RTPPacketizer{
		Sequence:  binary.BigEndian.Uint16(seed[:2]),
		Timestamp: binary.BigEndian.Uint32(seed[2:6]),
		SSRC:      binary.BigEndian.Uint32(seed[6:]),
		first:     true,
	}, nil
}

// RecordContentDirect receives PCMA RTP tunneled through an established ARC
// ContentDirect virtual stream.
func (s *VirtualStream) RecordContentDirect(ctx context.Context, duration time.Duration) ([]byte, error) {
	if duration <= 0 {
		return nil, errors.New("RTP recording duration must be positive")
	}
	deadline := time.Now().Add(duration)
	pcm := bytes.NewBuffer(nil)
	for time.Now().Before(deadline) {
		remaining := minTime(deadline, time.Now().Add(250*time.Millisecond)).Sub(time.Now())
		frame, err := s.ReadContentDirectPCM(remaining)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				select {
				case <-ctx.Done():
					return pcm.Bytes(), ctx.Err()
				default:
					continue
				}
			}
			return nil, err
		}
		pcm.Write(frame.PCM)
	}
	return pcm.Bytes(), nil
}

func (s *VirtualStream) ReadContentDirectPCM(timeout time.Duration) (ContentDirectFrame, error) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		_, data, err := s.readRoutedDatagram(time.Until(deadline))
		if err != nil {
			return ContentDirectFrame{}, err
		}
		if len(data) >= 2 && data[0] == 0xff && data[1] == 0xff {
			header, consumed, err := ParseReliableHeader(data)
			if err != nil {
				continue
			}
			if err := s.processReliable(header, data[consumed:]); err != nil {
				return ContentDirectFrame{}, err
			}
			continue
		}
		if len(data) == 1 && data[0] == 0 {
			continue
		}
		if len(data) < 5+12 || data[5]>>6 != 2 {
			continue
		}
		payload, ok := rtpPayload(data[5:])
		if !ok {
			continue
		}
		var prefix [5]byte
		copy(prefix[:], data[:5])
		return ContentDirectFrame{Prefix: prefix, PCM: DecodePCMA(payload)}, nil
	}
	return ContentDirectFrame{}, os.ErrDeadlineExceeded
}

func (s *VirtualStream) WriteContentDirectPCM(prefix [5]byte, packetizer *RTPPacketizer, pcm []byte) error {
	if len(pcm) != 320 {
		return fmt.Errorf("ContentDirect PCM frame has %d bytes, want 320", len(pcm))
	}
	if packetizer == nil {
		return errors.New("ContentDirect RTP packetizer is nil")
	}
	rtp := make([]byte, 12+len(pcm)/2)
	rtp[0] = 0x80
	rtp[1] = PCMAPayloadType
	if packetizer.first {
		rtp[1] |= 0x80
		packetizer.first = false
	}
	binary.BigEndian.PutUint16(rtp[2:4], packetizer.Sequence)
	binary.BigEndian.PutUint32(rtp[4:8], packetizer.Timestamp)
	binary.BigEndian.PutUint32(rtp[8:12], packetizer.SSRC)
	for index := 0; index < len(pcm); index += 2 {
		sample := int16(binary.LittleEndian.Uint16(pcm[index:]))
		rtp[12+index/2] = linearToALaw(sample)
	}
	packetizer.Sequence++
	packetizer.Timestamp += uint32(len(pcm) / 2)
	data := append(prefix[:], rtp...)
	return s.conn.writeVirtualDatagram(s.route(), data)
}

func ListenPCMA(port int) (*RTPRecorder, error) {
	conn, err := net.ListenUDP("udp", &net.UDPAddr{IP: net.IPv4zero, Port: port})
	if err != nil {
		return nil, fmt.Errorf("listen RTP: %w", err)
	}
	return &RTPRecorder{conn: conn}, nil
}

func (r *RTPRecorder) Port() int { return r.conn.LocalAddr().(*net.UDPAddr).Port }

func (r *RTPRecorder) Close() error { return r.conn.Close() }

func (r *RTPRecorder) Record(ctx context.Context, duration time.Duration) ([]byte, error) {
	if duration <= 0 {
		return nil, errors.New("RTP recording duration must be positive")
	}
	deadline := time.Now().Add(duration)
	pcm := bytes.NewBuffer(nil)
	packet := make([]byte, 2048)
	for {
		if err := r.conn.SetReadDeadline(minTime(deadline, time.Now().Add(250*time.Millisecond))); err != nil {
			return nil, err
		}
		n, _, err := r.conn.ReadFromUDP(packet)
		if err != nil {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				select {
				case <-ctx.Done():
					return pcm.Bytes(), ctx.Err()
				default:
				}
				if time.Now().After(deadline) {
					return pcm.Bytes(), nil
				}
				continue
			}
			return nil, err
		}
		payload, ok := rtpPayload(packet[:n])
		if ok {
			pcm.Write(DecodePCMA(payload))
		}
	}
}

func minTime(a, b time.Time) time.Time {
	if a.Before(b) {
		return a
	}
	return b
}

func rtpPayload(packet []byte) ([]byte, bool) {
	if len(packet) < 12 || packet[0]>>6 != 2 || int(packet[1]&0x7f) != PCMAPayloadType {
		return nil, false
	}
	headerLen := 12 + int(packet[0]&0x0f)*4
	if len(packet) < headerLen {
		return nil, false
	}
	if packet[0]&0x10 != 0 {
		if len(packet) < headerLen+4 {
			return nil, false
		}
		extensionLen := int(binary.BigEndian.Uint16(packet[headerLen+2:])) * 4
		headerLen += 4 + extensionLen
	}
	if headerLen > len(packet) {
		return nil, false
	}
	end := len(packet)
	if packet[0]&0x20 != 0 {
		padding := int(packet[len(packet)-1])
		if padding == 0 || padding > end-headerLen {
			return nil, false
		}
		end -= padding
	}
	return packet[headerLen:end], end > headerLen
}
