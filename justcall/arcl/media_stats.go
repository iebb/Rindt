package arcl

import (
	"encoding/binary"
	"fmt"
	"math"
	"strings"
)

// PCMStats contains levels and counts only, never audio samples. A-law digital
// silence decodes to +/-8, so counting nonzero bytes is not a voice diagnostic.
type PCMStats struct {
	Frames, Bytes, SignalFrames uint64
	Peak                        int
	squares                     float64
}

func (s *PCMStats) Add(pcm []byte) {
	if len(pcm) < 2 {
		return
	}
	s.Frames++
	s.Bytes += uint64(len(pcm) / 2 * 2)
	peak := 0
	for i := 0; i+1 < len(pcm); i += 2 {
		v := int(int16(binary.LittleEndian.Uint16(pcm[i:])))
		s.squares += float64(v) * float64(v)
		if v < 0 {
			v = -v
		}
		peak = max(peak, v)
	}
	s.Peak = max(s.Peak, peak)
	if peak > 32 {
		s.SignalFrames++
	}
}

func (s PCMStats) RMS() int {
	if s.Bytes == 0 {
		return 0
	}
	return int(math.Sqrt(s.squares / float64(s.Bytes/2)))
}

type MediaStats struct {
	Datagrams, WireBytes, Reliable, Keepalives uint64
	Fragments, NonRTP, Malformed, RTCP         uint64
	Unsupported                                [128]uint64
	SequenceGaps, OutOfOrder, SSRCChanges      uint64
	SendErrors                                 uint64
	ComfortNoise                               uint64
	RXCodec, TXCodec                           AudioCodec
	RX, TX                                     PCMStats
	lastSequence                               uint16
	ssrc                                       uint32
	skippedLogs                                int
}

func (s *MediaStats) observeRTP(rtp []byte) {
	seq, ssrc := binary.BigEndian.Uint16(rtp[2:]), binary.BigEndian.Uint32(rtp[8:])
	if s.RX.Frames == 0 || ssrc != s.ssrc {
		if s.RX.Frames != 0 {
			s.SSRCChanges++
		}
		s.ssrc, s.lastSequence = ssrc, seq
		return
	}
	delta := int16(seq - s.lastSequence)
	if delta <= 0 {
		s.OutOfOrder++
	} else {
		s.SequenceGaps += uint64(delta - 1)
		s.lastSequence = seq
	}
}

func (s *VirtualStream) MediaStats() MediaStats { return s.mediaStats }

func (s *VirtualStream) logMediaSkip(reason string, data []byte) {
	if s.mediaStats.skippedLogs < 8 {
		s.debug("media RX skipped reason=%s bytes=%d", reason, len(data))
		s.mediaStats.skippedLogs++
	}
}

func (s MediaStats) String() string {
	rxCodec, txCodec := "none", "none"
	if s.RX.Frames > 0 {
		rxCodec = s.RXCodec.String()
	}
	if s.TX.Frames > 0 {
		txCodec = s.TXCodec.String()
	}
	var unsupported []string
	for pt, count := range s.Unsupported {
		if count != 0 {
			unsupported = append(unsupported, fmt.Sprintf("%d:%d", pt, count))
		}
	}
	return fmt.Sprintf("rx_codec=%s tx_codec=%s sid=%d datagrams=%d wire_bytes=%d reliable=%d keepalives=%d fragments=%d non_rtp=%d malformed=%d rtcp=%d unsupported=[%s] seq_gaps=%d out_of_order=%d ssrc_changes=%d send_errors=%d rx_signal=%d rx_peak=%d rx_rms=%d tx_signal=%d tx_peak=%d tx_rms=%d", rxCodec, txCodec, s.ComfortNoise, s.Datagrams, s.WireBytes, s.Reliable, s.Keepalives, s.Fragments, s.NonRTP, s.Malformed, s.RTCP, strings.Join(unsupported, ","), s.SequenceGaps, s.OutOfOrder, s.SSRCChanges, s.SendErrors, s.RX.SignalFrames, s.RX.Peak, s.RX.RMS(), s.TX.SignalFrames, s.TX.Peak, s.TX.RMS())
}
