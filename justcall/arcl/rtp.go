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

	"github.com/hunydev/g729"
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
	Codec  AudioCodec
}

type RTPPacketizer struct {
	Sequence    uint16
	Timestamp   uint32
	SSRC        uint32
	Codec       AudioCodec
	g729Encoder *g729.Encoder
	// ContentDirect has its own sender sequence, independent of the RTP and
	// receive sequences. Path 2 is the ContentDirect relay in the native SDK.
	MediaSequence uint16
	Channel       byte
	startedAt     time.Time
	first         bool
}

func NewRTPPacketizer() (*RTPPacketizer, error) {
	var seed [10]byte
	if _, err := rand.Read(seed[:]); err != nil {
		return nil, err
	}
	return &RTPPacketizer{
		Sequence:      binary.BigEndian.Uint16(seed[:2]),
		Timestamp:     binary.BigEndian.Uint32(seed[2:6]),
		SSRC:          binary.BigEndian.Uint32(seed[6:]),
		MediaSequence: binary.BigEndian.Uint16(seed[:2]) & 0x3fff,
		startedAt:     time.Now(),
		first:         true,
	}, nil
}

// RecordContentDirect receives supported audio RTP tunneled through an established ARC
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
		s.mediaStats.Datagrams++
		s.mediaStats.WireBytes += uint64(len(data))
		if len(data) >= 2 && data[0] == 0xff && data[1] == 0xff {
			s.mediaStats.Reliable++
			header, consumed, err := ParseReliableHeader(data)
			if err != nil {
				s.mediaStats.Malformed++
				continue
			}
			if err := s.processReliable(header, data[consumed:]); err != nil {
				return ContentDirectFrame{}, err
			}
			continue
		}
		if len(data) == 1 && data[0] == 0 {
			s.mediaStats.Keepalives++
			continue
		}
		if len(data) >= 4 && data[0]>>6 != 0 {
			s.mediaStats.Fragments++
			s.logMediaSkip("fragment", data)
			continue
		}
		if len(data) < 5+12 || data[5]>>6 != 2 {
			s.mediaStats.NonRTP++
			s.logMediaSkip("non_rtp", data)
			continue
		}
		if data[6] >= 192 && data[6] <= 223 {
			s.mediaStats.RTCP++
			continue
		}
		pt := data[6] & 0x7f
		if pt != PCMAPayloadType && pt != byte(CodecG729) {
			s.mediaStats.Unsupported[pt]++
			if s.mediaStats.Unsupported[pt] == 1 {
				s.debug("media RX unsupported payload_type=%d bytes=%d channel=%d", pt, len(data), data[4])
			}
			continue
		}
		payload, ok := rtpPayload(data[5:])
		if !ok {
			s.mediaStats.Malformed++
			s.logMediaSkip("malformed_rtp", data)
			continue
		}
		var prefix [5]byte
		copy(prefix[:], data[:5])
		codec := AudioCodec(pt)
		s.mediaStats.observeRTP(data[5:])
		var pcm []byte
		if codec == CodecG729 {
			var sid, stale bool
			pcm, sid, stale, err = s.audioDecoder.decodeG729(payload, binary.BigEndian.Uint32(data[13:17]), binary.BigEndian.Uint16(data[7:9]))
			if err != nil {
				s.mediaStats.Malformed++
				s.logMediaSkip("invalid_g729", data)
				continue
			}
			if stale {
				continue
			}
			if sid {
				s.mediaStats.ComfortNoise++
			}
		} else {
			pcm = DecodePCMA(payload)
		}
		if s.mediaStats.RX.Frames == 0 || s.mediaStats.RXCodec != codec {
			s.debug("media RX codec=%s payload_type=%d payload_bytes=%d", codec, pt, len(payload))
		}
		s.mediaStats.RXCodec = codec
		s.mediaStats.RX.Add(pcm)
		if s.mediaStats.RX.Frames == 1 || s.mediaStats.RX.Frames%250 == 0 {
			header := binary.BigEndian.Uint32(data[:4])
			s.debug("media RX frames=%d path=%d media_seq=%d tick_ms=%d channel=%d rtp_seq=%d rtp_timestamp=%d pcm_bytes=%d peak=%d rms=%d", s.mediaStats.RX.Frames, (header>>28)&3, (header>>14)&0x3fff, (header&0x3fff)*4, data[4], binary.BigEndian.Uint16(data[7:9]), binary.BigEndian.Uint32(data[9:13]), len(pcm), s.mediaStats.RX.Peak, s.mediaStats.RX.RMS())
		}
		return ContentDirectFrame{Prefix: prefix, PCM: pcm, Codec: codec}, nil
	}
	return ContentDirectFrame{}, os.ErrDeadlineExceeded
}

func (s *VirtualStream) WriteContentDirectPCM(packetizer *RTPPacketizer, pcm []byte) error {
	data, err := packetizer.contentDirectPCM(pcm, time.Now())
	if err != nil {
		return err
	}
	if err := s.conn.writeVirtualDatagram(s.route(), data); err != nil {
		s.mediaStats.SendErrors++
		return err
	}
	if s.mediaStats.TX.Frames == 0 || s.mediaStats.TXCodec.PayloadType() != packetizer.Codec.PayloadType() {
		s.debug("media TX codec=%s payload_type=%d payload_bytes=%d", packetizer.Codec, packetizer.Codec.PayloadType(), len(data)-17)
	}
	s.mediaStats.TXCodec = packetizer.Codec
	s.mediaStats.TX.Add(pcm)
	if s.mediaStats.TX.Frames == 1 || s.mediaStats.TX.Frames%250 == 0 {
		header := binary.BigEndian.Uint32(data[:4])
		s.debug("media TX frames=%d path=%d media_seq=%d tick_ms=%d channel=%d rtp_seq=%d rtp_timestamp=%d pcm_bytes=%d peak=%d rms=%d", s.mediaStats.TX.Frames, (header>>28)&3, (header>>14)&0x3fff, (header&0x3fff)*4, data[4], binary.BigEndian.Uint16(data[7:9]), binary.BigEndian.Uint32(data[9:13]), len(pcm), s.mediaStats.TX.Peak, s.mediaStats.TX.RMS())
	}
	return nil
}

func (packetizer *RTPPacketizer) contentDirectPCM(pcm []byte, now time.Time) ([]byte, error) {
	if len(pcm) != 320 {
		return nil, fmt.Errorf("ContentDirect PCM frame has %d bytes, want 320", len(pcm))
	}
	if packetizer == nil {
		return nil, errors.New("ContentDirect RTP packetizer is nil")
	}
	if packetizer.startedAt.IsZero() {
		packetizer.startedAt = now
	}
	payload, err := packetizer.encodeAudio(pcm)
	if err != nil {
		return nil, err
	}
	data := make([]byte, 5+12+len(payload))
	// Native Mpath::PacketInfo::encode (libmtc.so 8.8.4.0, 0x659d60):
	// fragment:2 | path:2 | sequence:14 | (milliseconds >> 2):14, big endian,
	// followed by the media channel byte. Never echo a peer's sequence/tick.
	tick := uint32(now.Sub(packetizer.startedAt).Milliseconds()/4) & 0x3fff
	binary.BigEndian.PutUint32(data[:4], 2<<28|uint32(packetizer.MediaSequence&0x3fff)<<14|tick)
	data[4] = packetizer.Channel
	rtp := data[5:]
	rtp[0] = 0x80
	rtp[1] = packetizer.Codec.PayloadType()
	if packetizer.first {
		rtp[1] |= 0x80
		packetizer.first = false
	}
	binary.BigEndian.PutUint16(rtp[2:4], packetizer.Sequence)
	binary.BigEndian.PutUint32(rtp[4:8], packetizer.Timestamp)
	binary.BigEndian.PutUint32(rtp[8:12], packetizer.SSRC)
	copy(rtp[12:], payload)
	packetizer.Sequence++
	packetizer.Timestamp += uint32(len(pcm) / 2)
	packetizer.MediaSequence = (packetizer.MediaSequence + 1) & 0x3fff
	return data, nil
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
		if ok && packet[1]&0x7f == PCMAPayloadType {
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
	if len(packet) < 12 || packet[0]>>6 != 2 {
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
