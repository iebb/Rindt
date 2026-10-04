package main

import (
	"log"
	"maps"
	"strconv"
)

const directMobileMediaMode = "direct_mobile"

func (call *activeCall) effectiveMediaMode() string {
	if call.mode == "" {
		return ""
	}
	if call.mediaMode == directMobileMediaMode {
		return directMobileMediaMode
	}
	return "relay"
}

func mediaRoutingFields(fields map[string]string) map[string]string {
	return map[string]string{
		"endpoint": firstMetadata(fields, "endpoint", "calleeEp"),
		"content":  firstMetadata(fields, "content", "rtpGateway.cp"),
	}
}

func (controller *callController) offerMobileMedia() {
	call := controller.active
	if call == nil || !hasMediaRoute(call.mediaFields) {
		return
	}
	fields := mediaRoutingFields(call.mediaFields)
	codec := call.audioCodec.PayloadType()
	if maps.Equal(call.mediaOfferedFields, fields) && call.mediaOfferedCodec == codec {
		return
	}
	call.mediaRevision++
	call.mediaOfferedFields = fields
	call.mediaOfferedCodec = codec
	call.mediaReady = false
	log.Printf("account %d: call media path=direct_mobile state=offer revision=%d", controller.index, call.mediaRevision)
	controller.emit(monitorEvent{
		Type: "call_media", AccountIndex: controller.index,
		CallID: strconv.FormatUint(call.callID, 10), RequestID: call.requestID,
		State: "offer", MediaMode: directMobileMediaMode,
		MediaRevision: call.mediaRevision, MediaFields: maps.Clone(fields),
		CodecPayloadType: int(codec),
	})
}

func (controller *callController) processMediaCommand(command monitorCommand) {
	call := controller.active
	// A request ID alone must not authorize an old transport to alter the
	// current call, even while an outgoing request is acquiring its call ID.
	if call == nil || call.mediaMode != directMobileMediaMode || call.releaseRequestID != 0 ||
		call.callID == 0 || command.CallID != strconv.FormatUint(call.callID, 10) ||
		command.MediaRevision <= 0 || command.MediaRevision != call.mediaRevision {
		return
	}
	if command.Type == "call_media_ready" {
		if !call.mediaReady {
			log.Printf("account %d: call media path=direct_mobile state=ready revision=%d", controller.index, call.mediaRevision)
		}
		call.mediaReady = true
		return
	}
	if command.Type != "call_media_fallback" {
		return
	}
	// The owning phone sends this only after its media transport has closed.
	// Future route changes remain on the relay for this call rather than
	// reopening a second media client on a late provider event.
	call.mediaMode = "relay"
	call.mediaReady = false
	log.Printf("account %d: call media path=relay state=fallback revision=%d", controller.index, call.mediaRevision)
	controller.emit(monitorEvent{
		Type: "call_media", AccountIndex: controller.index,
		CallID: strconv.FormatUint(call.callID, 10), RequestID: call.requestID,
		State: "relay", MediaMode: "relay", MediaRevision: call.mediaRevision,
	})
}
