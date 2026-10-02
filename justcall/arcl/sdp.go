package arcl

import (
	"fmt"
	"strconv"
	"strings"
)

type audioSDP struct {
	found   bool
	formats []int
	mapping map[int]string
}

func parseAudioSDP(sdp string) audioSDP {
	audio := audioSDP{mapping: make(map[int]string)}
	inAudio := false
	for _, line := range strings.Split(sdp, "\n") {
		line = strings.TrimSpace(line)
		if strings.HasPrefix(line, "m=") {
			if audio.found {
				break // Only the first audio stream belongs to this bridge.
			}
			fields := strings.Fields(line)
			inAudio = len(fields) >= 4 && fields[0] == "m=audio"
			if inAudio {
				audio.found = true
				for _, value := range fields[3:] {
					if pt, err := strconv.Atoi(value); err == nil && pt >= 0 && pt <= 127 {
						audio.formats = append(audio.formats, pt)
					}
				}
			}
		}
		if inAudio && strings.HasPrefix(line, "a=rtpmap:") {
			fields := strings.Fields(strings.TrimPrefix(line, "a=rtpmap:"))
			if len(fields) == 2 {
				if pt, err := strconv.Atoi(fields[0]); err == nil {
					audio.mapping[pt] = strings.ToUpper(strings.TrimSuffix(fields[1], "/1"))
				}
			}
		}
	}
	return audio
}

func (s audioSDP) codec(pt int) (AudioCodec, bool) {
	codec := AudioCodec(pt)
	if pt != int(CodecPCMA) && pt != int(CodecG729) {
		return 0, false
	}
	if mapping := s.mapping[pt]; mapping != "" && mapping != codec.String() {
		return 0, false
	}
	return codec, true
}

func PreferredAudioCodec(sdp string) (AudioCodec, bool) {
	audio := parseAudioSDP(sdp)
	for _, pt := range audio.formats {
		if codec, ok := audio.codec(pt); ok {
			return codec, true
		}
	}
	return 0, false
}

// AudioSDPSummary exposes only numeric payload IDs and known codec names.
// SDP identities, network addresses, session IDs and arbitrary attributes
// never enter verbose logs.
func AudioSDPSummary(sdp string) string {
	audio := parseAudioSDP(sdp)
	if !audio.found {
		return "audio=missing"
	}
	var formats []string
	for _, pt := range audio.formats {
		name := "unsupported"
		if codec, ok := audio.codec(pt); ok {
			name = codec.String()
		} else if audio.mapping[pt] == "TELEPHONE-EVENT/8000" {
			name = "telephone-event/8000"
		}
		formats = append(formats, fmt.Sprintf("%d:%s", pt, name))
	}
	return "audio=[" + strings.Join(formats, ",") + "]"
}

func audioSessionDescription(caller string, sessionID uint32, port int, formats []int) string {
	var ids, attributes []string
	for _, pt := range formats {
		ids = append(ids, strconv.Itoa(pt))
		switch pt {
		case 8:
			attributes = append(attributes, "a=rtpmap:8 PCMA/8000")
		case 18:
			attributes = append(attributes, "a=rtpmap:18 G729/8000", "a=fmtp:18 annexb=no")
		default:
			attributes = append(attributes, fmt.Sprintf("a=rtpmap:%d telephone-event/8000", pt), fmt.Sprintf("a=fmtp:%d 0-15", pt))
		}
	}
	return fmt.Sprintf("v=0\r\no=%s %d 0 IN IP4 0.0.0.0\r\ns=-\r\nc=IN IP4 0.0.0.0\r\nt=0 0\r\nm=audio %d RTP/AVP %s\r\n%s\r\na=ptime:20\r\na=rtcp-mux\r\n", caller, sessionID, port, strings.Join(ids, " "), strings.Join(attributes, "\r\n"))
}

// AnswerExtrasForOfferOnPort answers using only supported offered formats,
// preserving the caller's preference. Missing SDP retains a PCMA fallback.
func AnswerExtrasForOfferOnPort(caller string, port int, offer string) (map[string]string, []string, error) {
	audio := parseAudioSDP(offer)
	formats := []int{8, 18, 101}
	if audio.found {
		formats = nil
		hasCodec := false
		for _, pt := range audio.formats {
			if _, ok := audio.codec(pt); ok {
				formats = append(formats, pt)
				hasCodec = true
			} else if pt >= 96 && audio.mapping[pt] == "TELEPHONE-EVENT/8000" {
				formats = append(formats, pt)
			}
		}
		if !hasCodec {
			return nil, nil, fmt.Errorf("no supported incoming audio codec: %s", AudioSDPSummary(offer))
		}
	}
	sessionID, err := randomUint32()
	if err != nil {
		return nil, nil, err
	}
	return map[string]string{
		"RseEx.SDP": audioSessionDescription(caller, sessionID, port, formats),
		"mediaType": "audio", "keepAlive": callKeepAliveValue(),
	}, []string{"RseEx.SDP", "mediaType", "keepAlive"}, nil
}
