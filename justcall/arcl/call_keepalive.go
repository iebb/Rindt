package arcl

import (
	"errors"
	"strconv"
	"time"
)

// CallKeepAliveInterval is the native SDK's session timer. Its wire value is
// milliseconds, shared by create, accept, and periodic inform requests.
const CallKeepAliveInterval = 30 * time.Second

func callKeepAliveValue() string {
	return strconv.FormatInt(CallKeepAliveInterval.Milliseconds(), 10)
}

// EncodeCallKeepAlive matches the original SDK's SessTmr -> inform_begin path:
// request preamble, signed 64-bit call ID, then {"keepAlive": "30000"}.
// This is independent of Router, AccountAlive, and media transport heartbeats.
// See docs/call-keepalive.md for the native implementation evidence.
func EncodeCallKeepAlive(callID uint64) ([]byte, error) {
	if callID == 0 {
		return nil, errors.New("call keepalive requires an established call ID")
	}
	return EncodeAcceptCall(callID, map[string]string{
		"keepAlive": callKeepAliveValue(),
	}, []string{"keepAlive"})
}
