package main

import (
	"log"
	"time"

	"github.com/iebb/justcall/arcl"
)

// maintainCall runs in the same loop as signaling and audio. Never wait for a
// reply here: doing so stops both media forwarding and server-event handling.
func (controller *callController) maintainCall(now time.Time) {
	call := controller.active
	if call == nil {
		return
	}
	if call.keepAlivePending != 0 {
		if response, ok := controller.session.TakeResponse(call.keepAlivePending); ok {
			id := call.keepAlivePending
			call.keepAlivePending = 0
			if response.Status != 0 {
				log.Printf("account %d: call keepalive rejected request=%d status=%d elapsed=%s", controller.index, id, response.Status, now.Sub(call.keepAliveSent).Round(time.Millisecond))
			} else if err := arcl.DecodeSuccessResponse(response.Body); err != nil {
				log.Printf("account %d: call keepalive invalid reply request=%d bytes=%d error=%v", controller.index, id, len(response.Body), err)
			} else {
				call.keepAliveAck = now
				call.keepAliveAcks++
				log.Printf("account %d: call keepalive ok request=%d elapsed=%s acknowledgements=%d", controller.index, id, now.Sub(call.keepAliveSent).Round(time.Millisecond), call.keepAliveAcks)
			}
		} else {
			if !call.keepAliveWarned && now.Sub(call.keepAliveSent) >= arcl.CallKeepAliveInterval {
				call.keepAliveWarned = true
				log.Printf("account %d: call keepalive awaiting reply request=%d elapsed=%s", controller.index, call.keepAlivePending, now.Sub(call.keepAliveSent).Round(time.Millisecond))
			}
			// Keep at most one renewal in flight. A late/missing response is
			// diagnostic evidence, not a reason to reset a working audio call.
			return
		}
	}
	if call.callID == 0 || call.mode == "" || call.releaseRequestID != 0 || call.keepAliveNext.IsZero() || now.Before(call.keepAliveNext) {
		return
	}
	call.keepAliveNext = now.Add(arcl.CallKeepAliveInterval)
	arguments, err := arcl.EncodeCallKeepAlive(call.callID)
	if err != nil {
		log.Printf("account %d: call keepalive not sent: %v", controller.index, err)
		return
	}
	oid := call.serverOID
	if oid == "" {
		oid = "#CallServerEx"
	}
	call.keepAlivePending = controller.session.Queue(arcl.CmdInformCall, arguments, map[string]string{"id": oid}, []string{"id"})
	call.keepAliveSent = now
	call.keepAliveWarned = false
	log.Printf("account %d: call keepalive queued request=%d interval=%s routed=%v accepted=%v", controller.index, call.keepAlivePending, arcl.CallKeepAliveInterval, oid != "#CallServerEx", call.accepted)
}
