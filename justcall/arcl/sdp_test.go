package arcl

import (
	"strings"
	"testing"
)

func TestAnswerNegotiatesOfferedAudio(t *testing.T) {
	for _, test := range []struct {
		name, offer, want string
		codec             AudioCodec
		fail              bool
	}{
		{"g729_only", "m=audio 9000 RTP/AVP 18 101\r\na=rtpmap:101 telephone-event/8000\r\n", "18 101", CodecG729, false},
		{"g729_preferred", "m=audio 9000 RTP/AVP 18 8", "18 8", CodecG729, false},
		{"pcma_only", "m=audio 9000 RTP/AVP 8", "8", CodecPCMA, false},
		{"ignore_video", "m=video 9000 RTP/AVP 18\nm=audio 9002 RTP/AVP 8", "8", CodecPCMA, false},
		{"unsupported", "m=audio 9000 RTP/AVP 111\na=rtpmap:111 opus/48000/2", "", 0, true},
		{"wrong_static_mapping", "m=audio 9000 RTP/AVP 18\na=rtpmap:18 G729D/8000", "", 0, true},
		{"missing_legacy_offer", "", "8 18 101", CodecPCMA, false},
	} {
		t.Run(test.name, func(t *testing.T) {
			fields, _, err := AnswerExtrasForOfferOnPort("caller", 37324, test.offer)
			if test.fail {
				if err == nil {
					t.Fatal("unsupported codec was accepted")
				}
				return
			}
			if err != nil {
				t.Fatal(err)
			}
			sdp := fields["RseEx.SDP"]
			if !strings.Contains(sdp, "m=audio 37324 RTP/AVP "+test.want+"\r\n") {
				t.Fatalf("incorrect answer: %s", sdp)
			}
			if strings.Contains(test.want, "18") && !strings.Contains(sdp, "a=fmtp:18 annexb=no\r\n") {
				t.Fatal("G729 advertised Annex B support")
			}
			if codec, ok := PreferredAudioCodec(sdp); !ok || codec != test.codec {
				t.Fatalf("codec=%s ok=%v", codec, ok)
			}
		})
	}
}

func TestAudioSDPSummaryDoesNotExposeIdentifiers(t *testing.T) {
	sdp := "o=private-id 1234 0 IN IP4 192.0.2.1\nc=IN IP4 192.0.2.2\nm=audio 9123 RTP/AVP 18 111\na=rtpmap:111 PRIVATE/secret\na=private:password\n"
	if summary := AudioSDPSummary(sdp); summary != "audio=[18:G729/8000,111:unsupported]" {
		t.Fatalf("unsafe or incorrect summary: %s", summary)
	}
}
