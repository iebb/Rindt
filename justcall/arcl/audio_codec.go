package arcl

import (
	"encoding/binary"
	"fmt"

	"github.com/hunydev/g729"
)

// AudioCodec is the static RTP payload type. Its zero value preserves PCMA
// for callers which have no SDP (and for the original PCMA-only API).
type AudioCodec byte

const (
	CodecPCMA AudioCodec = 8
	CodecG729 AudioCodec = 18
)

func (c AudioCodec) PayloadType() byte {
	if c == 0 {
		return byte(CodecPCMA)
	}
	return byte(c)
}

func (c AudioCodec) String() string {
	switch c.PayloadType() {
	case byte(CodecPCMA):
		return "PCMA/8000"
	case byte(CodecG729):
		return "G729/8000"
	default:
		return fmt.Sprintf("unsupported/%d", c)
	}
}

func (p *RTPPacketizer) encodeAudio(pcm []byte) ([]byte, error) {
	switch p.Codec.PayloadType() {
	case byte(CodecPCMA):
		p.g729Encoder = nil
		payload := make([]byte, len(pcm)/2)
		for i := range payload {
			payload[i] = linearToALaw(int16(binary.LittleEndian.Uint16(pcm[2*i:])))
		}
		return payload, nil
	case byte(CodecG729):
		if p.g729Encoder == nil {
			p.g729Encoder = g729.NewEncoder()
		}
		// The monitor supplies 20 ms PCM; G.729 uses two 10 ms speech frames.
		payload := make([]byte, 2*g729.FrameBytes)
		var samples [g729.FrameSamples]int16
		for frame := range 2 {
			for i := range samples {
				samples[i] = int16(binary.LittleEndian.Uint16(pcm[frame*160+2*i:]))
			}
			if err := p.g729Encoder.EncodeFrame(samples[:], payload[frame*10:(frame+1)*10]); err != nil {
				return nil, err
			}
		}
		return payload, nil
	default:
		return nil, fmt.Errorf("unsupported transmit codec %s", p.Codec)
	}
}

type audioDecoder struct {
	g729     *g729.Decoder
	ssrc     uint32
	sequence uint16
	started  bool
}

func (d *audioDecoder) decodeG729(payload []byte, ssrc uint32, sequence uint16) (pcm []byte, sid, stale bool, err error) {
	// RFC 3551: zero or more 10-byte speech frames, optionally one 2-byte
	// Annex B SID. We advertise annexb=no, but preserve speech if a gateway
	// still appends SID; represent that 10 ms as silence, never as speech.
	sid = len(payload)%g729.FrameBytes == 2
	if len(payload) == 0 || (len(payload)%g729.FrameBytes != 0 && !sid) {
		return nil, false, false, fmt.Errorf("invalid G729 payload length %d", len(payload))
	}
	if !d.started || d.ssrc != ssrc {
		d.g729 = g729.NewDecoder()
		d.ssrc = ssrc
	} else if int16(sequence-d.sequence) <= 0 {
		// A predictive decoder must not consume a duplicate or late packet.
		return nil, sid, true, nil
	}
	d.started, d.sequence = true, sequence
	frames := len(payload) / g729.FrameBytes
	samples := frames * g729.FrameSamples
	if sid {
		samples += g729.FrameSamples
	}
	pcm = make([]byte, samples*2)
	var decoded [g729.FrameSamples]int16
	for frame := range frames {
		if err := d.g729.DecodeFrame(payload[frame*10:(frame+1)*10], decoded[:]); err != nil {
			return nil, sid, false, err
		}
		for i, sample := range decoded {
			binary.LittleEndian.PutUint16(pcm[frame*160+2*i:], uint16(sample))
		}
	}
	return pcm, sid, false, nil
}
