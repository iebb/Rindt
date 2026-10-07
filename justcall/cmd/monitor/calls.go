package main

import (
	"bufio"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"math"
	"sort"
	"strconv"
	"strings"
	"time"

	"github.com/iebb/justcall/arcl"
)

const (
	voicemailMaximum    = 2 * time.Minute
	mediaSilenceLimit   = 10 * time.Second
	outgoingSetupLimit  = 60 * time.Second
	releaseLimit        = 8 * time.Second
	activeCallInterval  = 20 * time.Millisecond
	transmitBufferLimit = 8000 // At most 500 ms of 8 kHz signed 16-bit PCM.
)

type monitorCommand struct {
	ValidateCredentials bool   `json:"validate_credentials,omitempty"`
	pauseRejected       func() `json:"-"`
	Type                string `json:"type"`
	AccountIndex        int    `json:"account_index"`
	CallID              string `json:"call_id"`
	RequestID           string `json:"request_id,omitempty"`
	Number              string `json:"number,omitempty"`
	Mode                string `json:"mode,omitempty"`
	Audio               string `json:"audio,omitempty"`
	Digit               string `json:"digit,omitempty"`
	DisplayName         string `json:"display_name,omitempty"`
	MediaMode           string `json:"media_mode,omitempty"`
	MediaRevision       int    `json:"media_revision,omitempty"`
}

type activeCall struct {
	invite             *arcl.CallInvite
	callID             uint64
	peer               string
	direction          string
	requestID          string
	createRequestID    uint32
	mode               string
	acceptRequestID    uint32
	releaseRequestID   uint32
	releaseReason      string
	releaseQueuedAt    time.Time
	accepted           bool
	serverOID          string
	media              callMedia
	mediaFields        map[string]string
	mediaAcknowledged  bool
	mediaMode          string
	mediaRevision      int
	mediaOfferedFields map[string]string
	mediaOfferedCodec  byte
	mediaReady         bool
	packetizer         *arcl.RTPPacketizer
	audioChannel       byte
	audioCodec         arcl.AudioCodec
	txPCM              []byte
	dtmfPCM            []byte
	startedAt          time.Time
	lastAudioAt        time.Time
	receivedAudio      bool
	audioFrames        uint64
	txAudioFrames      uint64
	microphone         arcl.PCMStats
	txDroppedBytes     uint64
	micBeforeAnswer    uint64
	micInvalid         uint64
	mediaConnectedAt   time.Time
	lastTransmitAt     time.Time
	lastMicrophoneAt   time.Time
	primingFrames      uint64
	keepAliveNext      time.Time
	keepAliveSent      time.Time
	keepAliveAck       time.Time
	keepAlivePending   uint32
	keepAliveWarned    bool
	keepAliveAcks      uint64
}

type callSession interface {
	Queue(string, []byte, map[string]string, []string) uint32
	Respond(uint32, uint32, []byte)
	TakeResponse(uint32) (arcl.SwapResponse, bool)
}

type callController struct {
	lastSecondaryHealth time.Time
	index               int
	account             arcl.Account
	session             callSession
	mediaBase           callMedia
	commands            chan monitorCommand
	emit                func(monitorEvent)
	active              *activeCall
	restartErr          error
	stopping            bool
	probeID             uint32
	probeAt             time.Time
	lastDiagnostic      time.Time
}

func readMonitorCommands(input io.Reader, channels []chan monitorCommand, emit func(monitorEvent)) {
	dropped := make([]uint64, len(channels))
	lastDropLog := make([]time.Time, len(channels))
	scanner := bufio.NewScanner(input)
	scanner.Buffer(make([]byte, 4096), 2<<20)
	for scanner.Scan() {
		var command monitorCommand
		if err := json.Unmarshal(scanner.Bytes(), &command); err != nil {
			log.Printf("decode monitor command: %v", err)
			continue
		}
		if command.AccountIndex < 0 || command.AccountIndex >= len(channels) {
			emit(monitorEvent{Type: "status", AccountIndex: command.AccountIndex, Error: "monitor command account is out of range"})
			continue
		}
		if command.Type == "call_audio" {
			select {
			case channels[command.AccountIndex] <- command:
			default:
				i := command.AccountIndex
				dropped[i]++
				if time.Since(lastDropLog[i]) >= 5*time.Second {
					log.Printf("account %d: microphone command queue full dropped=%d queued=%d", i, dropped[i], len(channels[i]))
					lastDropLog[i] = time.Now()
				}
			}
			continue
		}
		channels[command.AccountIndex] <- command
	}
	if err := scanner.Err(); err != nil {
		log.Printf("read monitor commands: %v", err)
	}
}

func newCallController(index int, account arcl.Account, session *arcl.SwapSession, media callMedia, commands chan monitorCommand, emit func(monitorEvent)) *callController {
	media.index = index
	return &callController{
		index: index, account: account, session: session, mediaBase: media, commands: commands, emit: emit,
	}
}

func (controller *callController) maintainSecondary() error {
	if controller.mediaBase.secondary == nil || time.Since(controller.lastSecondaryHealth) < 3*time.Second {
		return nil
	}
	started := time.Now()
	// The secondary Router does not carry swap polling. TCP keepalive alone
	// does not satisfy the Router's application idle timeout.
	id, err := controller.mediaBase.secondary.WriteRPC("clientResolveHosts.RouterClient.Common", "Router", arcl.EncodeResolveHosts("AccountEntry"))
	if err != nil {
		return fmt.Errorf("secondary Router health request: %w", err)
	}
	body, err := controller.mediaBase.secondary.ReadRPC(id, time.Second)
	if err != nil {
		return fmt.Errorf("secondary Router health response: %w", err)
	}
	if _, err := arcl.DecodeResolveHosts(body); err != nil {
		return fmt.Errorf("secondary Router health response: %w", err)
	}
	controller.lastSecondaryHealth = time.Now()
	if verboseEnabled() {
		log.Printf("account %d: secondary Router healthy elapsed=%s", controller.index, time.Since(started).Round(time.Millisecond))
	}
	return nil
}

func (controller *callController) processCommands() {
	for {
		select {
		case command := <-controller.commands:
			controller.processCommand(command)
			if controller.restartErr != nil {
				return
			}
		default:
			return
		}
	}
}

func (controller *callController) exchangeTimeout() time.Duration {
	if controller.active != nil {
		return activeCallInterval
	}
	return 250 * time.Millisecond
}

func (controller *callController) processCommand(command monitorCommand) {
	if controller.restartErr != nil {
		return
	}
	call := controller.active
	if command.Type == "stop_account" {
		controller.stopping = true
		if call == nil {
			controller.restartErr = errAccountStopped
		} else {
			controller.releaseCall("local_hangup")
		}
		return
	}
	if command.Type == "account_suspend" {
		if call != nil {
			if command.pauseRejected != nil {
				command.pauseRejected()
			}
			controller.emit(accountControlEvent(controller.index, "rejected", command.RequestID, "call_in_progress"))
		} else {
			controller.restartErr = &accountPaused{requestID: command.RequestID}
		}
		return
	}
	if command.Type == "probe_session" {
		if controller.probeID == 0 {
			controller.probeID = controller.session.Queue("getRelations.User.User", arcl.RequestPreamble[:], map[string]string{"id": "#User"}, []string{"id"})
			controller.probeAt = time.Now()
			log.Printf("account %d: session probe queued inner=%d", controller.index, controller.probeID)
		}
		return
	}
	if command.Type != "call_audio" {
		log.Printf("account %d: command type=%s active=%v", controller.index, command.Type, call != nil)
	}
	if command.Type == "dial_call" {
		controller.dial(command)
		return
	}
	if call == nil || !call.matches(command) {
		return
	}
	switch command.Type {
	case "answer_call":
		if call.mode != "" || (command.Mode != "bridge" && command.Mode != "voicemail") {
			return
		}
		port, err := arcl.NewArcPort()
		if err != nil {
			controller.failCall("prepare_answer", err)
			return
		}
		offer := firstMetadata(call.invite.Fields, "RseEx.SDP", "rtpGateway.SDP")
		fields, order, err := arcl.AnswerExtrasForOfferOnPort(accountNumber(controller.account), int(port), offer)
		if err != nil {
			controller.failCall("prepare_answer", err)
			return
		}
		arguments, err := arcl.EncodeAcceptCall(call.callID, fields, order)
		if err != nil {
			controller.failCall("prepare_answer", err)
			return
		}
		oid := call.serverOID
		if oid == "" {
			oid = firstMetadata(call.invite.Fields, "callServerEx.oid", "CallServerEx.Oid", "callServerOid")
		}
		if oid == "" {
			oid = "#CallServerEx"
		}
		call.mode = command.Mode
		if command.Mode == "bridge" && command.MediaMode == directMobileMediaMode {
			call.mediaMode = directMobileMediaMode
		}
		call.serverOID = oid
		call.keepAliveNext = time.Now().Add(arcl.CallKeepAliveInterval)
		call.audioCodec, _ = arcl.PreferredAudioCodec(fields["RseEx.SDP"])
		controller.logMediaSDP("answer", fields)
		call.acceptRequestID = controller.session.Queue(arcl.CmdAcceptCall, arguments, map[string]string{"id": oid}, []string{"id"})
		log.Printf("account %d: call answer queued (%s) sdp_audio_port=%d", controller.index, call.mode, port)
		controller.emitCall("answering", "")
	case "call_media_ready", "call_media_fallback":
		controller.processMediaCommand(command)
	case "call_audio":
		if call.mediaMode == directMobileMediaMode {
			return
		}
		if call.mode != "bridge" || !call.accepted {
			call.micBeforeAnswer++
			return
		}
		pcm, err := base64.StdEncoding.DecodeString(command.Audio)
		if err != nil || len(pcm) == 0 || len(pcm)%2 != 0 {
			call.micInvalid++
			return
		}
		call.microphone.Add(pcm)
		call.lastMicrophoneAt = time.Now()
		call.queuePCM(pcm)
		controller.flushOutgoingAudio()
	case "call_dtmf":
		if call.mediaMode == directMobileMediaMode {
			return
		}
		if call.accepted && len(call.dtmfPCM) == 0 {
			call.dtmfPCM = dtmfPCM(command.Digit)
		}
	case "hangup_call":
		controller.releaseCall("telegram_hangup")
	}
}

func (controller *callController) dial(command monitorCommand) {
	if controller.stopping || controller.restartErr != nil || controller.active != nil || command.RequestID == "" || !isE164(command.Number) {
		controller.emit(monitorEvent{
			Type: "call", AccountIndex: controller.index, State: "dial_rejected",
			Direction: "outgoing", RequestID: command.RequestID,
		})
		return
	}
	port, err := arcl.NewArcPort()
	if err != nil {
		controller.emitDialFailure(command.RequestID, "prepare_dial", err)
		return
	}
	caller := accountNumber(controller.account)
	if command.DisplayName != "" {
		caller = command.DisplayName
	}
	extras, order, err := arcl.CallExtrasOnPort(caller, command.Number, int(port))
	if err != nil {
		controller.emitDialFailure(command.RequestID, "prepare_dial", err)
		return
	}
	arguments, err := arcl.EncodeCreateCall(arcl.AccountURI(command.Number), extras, order)
	if err != nil {
		controller.emitDialFailure(command.RequestID, "prepare_dial", err)
		return
	}
	cookie, err := arcl.NewCallCookie()
	if err != nil {
		controller.emitDialFailure(command.RequestID, "prepare_dial", err)
		return
	}
	requestID := controller.session.Queue(arcl.CmdCreateCall, arguments, map[string]string{
		"id": "#CallServerEx", "RseEx.Cookie": cookie,
	}, []string{"id", "RseEx.Cookie"})
	controller.active = &activeCall{
		peer: command.Number, direction: "outgoing", requestID: command.RequestID,
		createRequestID: requestID, mode: "bridge", media: controller.mediaBase,
		startedAt: time.Now(),
	}
	if command.MediaMode == directMobileMediaMode {
		controller.active.mediaMode = directMobileMediaMode
	}
	log.Printf("account %d: outgoing call create queued", controller.index)
}

func (controller *callController) emitDialFailure(requestID, state string, err error) {
	log.Printf("account %d: call %s: %v", controller.index, state, publicError(err))
	controller.emit(monitorEvent{
		Type: "call", AccountIndex: controller.index, State: state,
		Direction: "outgoing", RequestID: requestID,
	})
}

func (controller *callController) handleRequest(request arcl.SwapRequest) bool {
	if request.Command == arcl.CmdCallInvited {
		if controller.stopping || controller.restartErr != nil {
			controller.session.Respond(request.ID, 0, arcl.EncodeCallInviteResponse(false))
			return true
		}
		invite, err := arcl.DecodeCallInvite(request.Arguments)
		if err != nil {
			log.Printf("account %d: decode incoming call invitation: %v", controller.index, publicError(err))
			controller.session.Respond(request.ID, 1, nil)
			return true
		}
		controller.session.Respond(request.ID, 0, arcl.EncodeCallInviteResponse(true))
		if controller.active != nil && controller.active.callID != invite.CallID {
			controller.finishCall("replaced", false)
		}
		if controller.active == nil {
			controller.active = &activeCall{
				invite: &invite, callID: invite.CallID, peer: invite.Peer,
				direction: "incoming", media: controller.mediaBase,
				startedAt: time.Now(),
				serverOID: firstMetadata(invite.Fields, "callServerEx.oid", "CallServerEx.Oid", "callServerOid"),
			}
			keys := make([]string, 0, len(invite.Fields))
			for key := range invite.Fields {
				keys = append(keys, key)
			}
			sort.Strings(keys)
			log.Printf("account %d: incoming call invitation received (fields: %s)", controller.index, strings.Join(keys, ","))
			controller.logMediaSDP("invitation", invite.Fields)
			controller.emitCall("ringing", invite.Peer)
		}
		return true
	}
	if !strings.HasSuffix(request.Command, ".CallClientEx.CallEx") {
		return false
	}
	event, err := arcl.DecodeCallEvent(request.Arguments)
	if err != nil {
		log.Printf("account %d: decode %s: %v", controller.index, request.Command, publicError(err))
		controller.session.Respond(request.ID, 1, nil)
		return true
	}
	body := arcl.EncodeHandledResponse(false)
	if request.Command == "onAccepted.CallClientEx.CallEx" {
		body = append(body, 0, 0, 0, 0)
	}
	controller.session.Respond(request.ID, 0, body)
	call := controller.active
	if call == nil || event.CallID != call.callID {
		return true
	}
	log.Printf("account %d: call event %s", controller.index, request.Command)
	controller.logMediaSDP(request.Command, event.Fields)
	if codec, ok := arcl.PreferredAudioCodec(firstMetadata(event.Fields, "RseEx.SDP", "rtpGateway.SDP")); ok {
		controller.setAudioCodec(codec, "remote_sdp")
	}
	if oid := firstMetadata(event.Fields, "callServerEx.oid", "CallServerEx.Oid", "callServerOid"); oid != "" {
		call.serverOID = oid
	}
	if hasMediaRoute(event.Fields) {
		log.Printf("account %d: call media route received via %s", controller.index, request.Command)
		call.mediaFields = event.Fields
		call.mediaAcknowledged = false
	}
	switch request.Command {
	case "onAccepted.CallClientEx.CallEx":
		if call.direction == "incoming" && call.mode == "" {
			controller.finishCall("answered_elsewhere", false)
			return true
		}
		controller.markAccepted()
	case "onWaitingAcception.CallClientEx.CallEx":
		if call.direction == "outgoing" {
			controller.emitCall("ringing", "")
		}
	default:
		lower := strings.ToLower(request.Command)
		for _, terminal := range []string{"terminated", "didterm", "released", "canceled", "rejected", "ended", "disconnected"} {
			if strings.Contains(lower, terminal) {
				reason := firstMetadata(event.Fields, "RseEx.Reason", "reason")
				description := firstMetadata(event.Fields, "RseEx.Description", "description")
				keys := make([]string, 0, len(event.Fields))
				for key := range event.Fields {
					keys = append(keys, key)
				}
				sort.Strings(keys)
				log.Printf("account %d: remote call release reason=%q description=%q sip_code=%q ocs_code=%q fields=%s", controller.index,
					reason, description, firstMetadata(event.Fields, "sipCode", "SipCode"),
					firstMetadata(event.Fields, "ocsCode", "OcsCode"), strings.Join(keys, ","))
				controller.finishCall("remote_hangup", false)
				break
			}
		}
	}
	return true
}

func (controller *callController) checkCreateResponse() {
	call := controller.active
	if call == nil || call.createRequestID == 0 {
		return
	}
	response, ok := controller.session.TakeResponse(call.createRequestID)
	if !ok {
		return
	}
	call.createRequestID = 0
	if response.Status != 0 {
		controller.failCall("dial_rejected", fmt.Errorf("status %d", response.Status))
		return
	}
	callID, err := arcl.DecodeCreateCallResponse(response.Body)
	if err != nil {
		controller.failCall("dial_rejected", err)
		return
	}
	call.callID = callID
	if call.releaseReason != "" {
		controller.releaseCall(call.releaseReason)
		return
	}
	call.keepAliveNext = time.Now().Add(arcl.CallKeepAliveInterval)
	log.Printf("account %d: outgoing call created", controller.index)
	controller.emitCall("dialing", call.peer)
}

func (controller *callController) checkAcceptResponse() {
	call := controller.active
	if call == nil || call.acceptRequestID == 0 {
		return
	}
	response, ok := controller.session.TakeResponse(call.acceptRequestID)
	if !ok {
		return
	}
	call.acceptRequestID = 0
	if response.Status != 0 {
		controller.failCall("answer_rejected", fmt.Errorf("status %d", response.Status))
		return
	}
	answer, err := arcl.DecodeAcceptCallResponse(response.Body)
	if err != nil {
		controller.failCall("answer_rejected", fmt.Errorf("decode answer (%d bytes): %w", len(response.Body), err))
		return
	}
	keys := append([]string(nil), answer.FieldOrder...)
	sort.Strings(keys)
	log.Printf("account %d: call answer result bytes=%d fields=%s", controller.index, len(response.Body), strings.Join(keys, ","))
	controller.logMediaSDP("answer_result", answer.Fields)
	if oid := firstMetadata(answer.Fields, "callServerEx.oid", "CallServerEx.Oid", "callServerOid"); oid != "" {
		call.serverOID = oid
	}
	// The callee gets its Endpoint/content route in this RPC result. The
	// server sends onAccepted to the caller, so waiting for it here leaves
	// incoming calls silent indefinitely.
	if hasMediaRoute(answer.Fields) {
		call.mediaFields = answer.Fields
		call.mediaAcknowledged = true // A received RPC result needs no event reply.
		log.Printf("account %d: media route received with answer result", controller.index)
	}
	if call.mediaFields == nil {
		controller.failCall("answer_media_missing", errors.New("answer result is missing Endpoint media routing"))
		return
	}
	controller.markAccepted()
}

func (controller *callController) markAccepted() {
	call := controller.active
	if call == nil || call.accepted {
		return
	}
	call.accepted = true
	call.startedAt = time.Now()
	// The native SDK also informs immediately when the call becomes talking.
	call.keepAliveNext = call.startedAt
	log.Printf("account %d: call accepted locally (%s)", controller.index, call.direction)
	controller.emitCall("connected", "")
}

func (controller *callController) checkReleaseResponse() {
	call := controller.active
	if call == nil || call.releaseRequestID == 0 {
		return
	}
	response, ok := controller.session.TakeResponse(call.releaseRequestID)
	if !ok {
		return
	}
	call.releaseRequestID = 0
	if response.Status != 0 {
		controller.failCall("release_rejected", fmt.Errorf("status %d", response.Status))
		return
	}
	controller.finishCall(call.releaseReason, false)
}

func (controller *callController) poll() {
	controller.processCommands()
	if controller.restartErr != nil {
		return
	}
	if controller.probeID != 0 {
		if response, ok := controller.session.TakeResponse(controller.probeID); ok {
			log.Printf("account %d: session probe completed status=%d elapsed=%s", controller.index, response.Status, time.Since(controller.probeAt).Round(time.Millisecond))
			controller.probeID = 0
		}
	}
	if time.Since(controller.lastDiagnostic) >= 5*time.Second && (controller.active != nil || controller.probeID != 0) {
		controller.lastDiagnostic = time.Now()
		if call := controller.active; call != nil {
			controller.logAudioProgress("progress")
		} else {
			log.Printf("account %d: session probe waiting elapsed=%s", controller.index, time.Since(controller.probeAt).Round(time.Millisecond))
		}
	}
	call := controller.active
	if call == nil {
		if controller.stopping {
			controller.restartErr = errAccountStopped
		}
		return
	}
	if controller.stopping && call.releaseReason == "" {
		controller.releaseCall("local_hangup")
	}
	if call.releaseReason != "" {
		if time.Since(call.releaseQueuedAt) >= releaseLimit {
			log.Printf("account %d: call release response timed out", controller.index)
			controller.finishCall(call.releaseReason, true)
		}
		return
	}
	controller.maintainCall(time.Now())
	controller.connectSavedMedia()
	if controller.restartErr != nil {
		return
	}
	if call.direction == "outgoing" && !call.accepted && time.Since(call.startedAt) >= outgoingSetupLimit {
		controller.releaseCall("dial_timeout")
		return
	}
	controller.pollMedia()
}

// pollMedia is shared by the server bridge and the iOS media-only transport.
// The phone uses bridge mode; account and CallEx renewal stay in poll().
func (controller *callController) pollMedia() {
	call := controller.active
	if call == nil || call.media.stream == nil {
		return
	}
	// Start transmitting as soon as media is ready. Some callee gateways do
	// not send RTP until they receive it; waiting for a receive prefix deadlocks.
	controller.flushOutgoingAudio()
	if controller.active != call || controller.restartErr != nil {
		return
	}
	// Prime an idle bridge (including voicemail) without waiting for microphone
	// callbacks. This sends silence only after acceptance and never in a burst.
	if call.accepted && time.Since(call.lastTransmitAt) >= 100*time.Millisecond {
		if !controller.sendAudioFrame(make([]byte, 320)) {
			return
		}
		call.primingFrames++
	}
	if call.media.endpointStream != nil {
		if err := call.media.endpointStream.PollControl(time.Millisecond); err != nil && !isTimeout(err) {
			controller.failCall("endpoint_control", err)
			return
		}
	}
	if time.Since(call.media.lastKeepAlive) >= time.Second {
		if call.media.endpointStream != nil {
			if err := call.media.endpointStream.KeepAlive(); err != nil {
				controller.failCall("media_keepalive", err)
				return
			}
		}
		if err := call.media.stream.KeepAlive(); err != nil {
			controller.failCall("media_keepalive", err)
			return
		}
		call.media.lastKeepAlive = time.Now()
	}
	for range 16 {
		frame, err := call.media.stream.ReadContentDirectPCM(4 * time.Millisecond)
		if err != nil {
			if isTimeout(err) {
				break
			}
			log.Printf("account %d: media receive failed: %v", controller.index, publicError(err))
			controller.finishCall("media_closed", false)
			return
		}
		if call.packetizer != nil && call.packetizer.Channel != frame.Prefix[4] {
			log.Printf("account %d: media audio channel changed from=%d to=%d", controller.index, call.packetizer.Channel, frame.Prefix[4])
			call.packetizer.Channel = frame.Prefix[4]
		}
		call.audioChannel = frame.Prefix[4]
		// Some gateways keep sending their original codec despite the SDP
		// answer. Decode the actual payload and use the same codec in return.
		controller.setAudioCodec(frame.Codec, "received_rtp")
		call.receivedAudio = true
		call.audioFrames++
		if call.lastAudioAt.IsZero() {
			log.Printf("account %d: first caller audio frame received after_media=%s channel=%d pcm_bytes=%d", controller.index, time.Since(call.mediaConnectedAt).Round(time.Millisecond), frame.Prefix[4], len(frame.PCM))
		}
		call.lastAudioAt = time.Now()
		controller.emit(monitorEvent{
			Type: "call_audio", AccountIndex: controller.index,
			CallID: strconv.FormatUint(call.callID, 10), Mode: call.mode,
			Audio: base64.StdEncoding.EncodeToString(frame.PCM), SampleRate: arcl.PCMASampleRate,
		})
		controller.flushOutgoingAudio()
		if controller.active != call || controller.restartErr != nil {
			return
		}
	}
	now := time.Now()
	if call.mode == "voicemail" && !call.startedAt.IsZero() && now.Sub(call.startedAt) >= voicemailMaximum {
		controller.releaseCall("recording_limit")
		return
	}
	if call.mode == "voicemail" && call.receivedAudio && now.Sub(call.lastAudioAt) >= mediaSilenceLimit {
		controller.releaseCall("media_silence")
	}
}

func (controller *callController) releaseCall(reason string) {
	call := controller.active
	if call == nil || call.releaseRequestID != 0 {
		return
	}
	if call.callID == 0 {
		// A create request may already be in flight. Keep its request ID so
		// its reply can be matched and the created call released immediately.
		if call.createRequestID != 0 {
			if call.releaseReason == "" {
				call.releaseReason = reason
				call.releaseQueuedAt = time.Now()
			}
		} else {
			controller.finishCall(reason, true)
		}
		return
	}
	arguments, err := arcl.EncodeReleaseCall(call.callID)
	if err != nil {
		controller.failCall("prepare_release", err)
		return
	}
	oid := call.serverOID
	if oid == "" {
		oid = "#CallServerEx"
	}
	call.releaseReason = reason
	call.releaseQueuedAt = time.Now()
	call.releaseRequestID = controller.session.Queue(arcl.CmdReleaseCall, arguments, map[string]string{"id": oid}, []string{"id"})
	log.Printf("account %d: call release queued", controller.index)
}

func (controller *callController) connectSavedMedia() {
	call := controller.active
	if call == nil || call.media.stream != nil || call.mediaFields == nil || !call.mediaAcknowledged || call.mode == "" {
		return
	}
	if call.mediaMode == directMobileMediaMode {
		controller.offerMobileMedia()
		return
	}
	if err := call.media.connectFields(call.mediaFields); err != nil {
		controller.failCall("media_connect", err)
		return
	}
	call.mediaConnectedAt = time.Now()
}

func (controller *callController) markMediaAcknowledged() {
	if controller.active != nil && controller.active.mediaFields != nil {
		controller.active.mediaAcknowledged = true
	}
}

func (controller *callController) flushOutgoingAudio() {
	call := controller.active
	if call == nil || !call.accepted || call.releaseRequestID != 0 || call.media.stream == nil {
		return
	}
	for len(call.txPCM) >= 320 {
		if !controller.sendAudioFrame(call.txPCM[:320]) {
			return
		}
		call.txPCM = call.txPCM[320:]
	}
}

func (controller *callController) sendAudioFrame(pcm []byte) bool {
	call := controller.active
	if call == nil || !call.accepted || call.releaseRequestID != 0 || call.media.stream == nil {
		return false
	}
	if call.packetizer == nil {
		packetizer, err := arcl.NewRTPPacketizer()
		if err != nil {
			controller.failCall("media_send", err)
			return false
		}
		call.packetizer = packetizer
		call.packetizer.Channel = call.audioChannel
		call.packetizer.Codec = call.audioCodec
	}
	if len(call.dtmfPCM) > 0 {
		// Replace microphone frames at the normal 20 ms cadence, never burst a tone.
		pcm = append([]byte(nil), pcm...)
		n := copy(pcm, call.dtmfPCM)
		call.dtmfPCM = call.dtmfPCM[n:]
	}
	if err := call.media.stream.WriteContentDirectPCM(call.packetizer, pcm); err != nil {
		controller.failCall("media_send", err)
		return false
	}
	call.txAudioFrames++
	call.lastTransmitAt = time.Now()
	if call.txAudioFrames == 1 {
		log.Printf("account %d: first provider audio frame sent received_peer_audio=%v channel=%d", controller.index, call.receivedAudio, call.packetizer.Channel)
	}
	return true
}

func (call *activeCall) queuePCM(pcm []byte) {
	if len(pcm) >= transmitBufferLimit {
		call.txDroppedBytes += uint64(len(call.txPCM) + len(pcm) - transmitBufferLimit)
		call.txPCM = append(call.txPCM[:0], pcm[len(pcm)-transmitBufferLimit:]...)
		return
	}
	call.txPCM = append(call.txPCM, pcm...)
	if excess := len(call.txPCM) - transmitBufferLimit; excess > 0 {
		call.txDroppedBytes += uint64(excess)
		copy(call.txPCM, call.txPCM[excess:])
		call.txPCM = call.txPCM[:transmitBufferLimit]
	}
}

func audioAge(at time.Time) string {
	if at.IsZero() {
		return "never"
	}
	return time.Since(at).Round(time.Millisecond).String()
}

func (controller *callController) setAudioCodec(codec arcl.AudioCodec, source string) {
	call := controller.active
	if call == nil || call.audioCodec.PayloadType() == codec.PayloadType() {
		return
	}
	log.Printf("account %d: media transmit codec changed from=%s to=%s source=%s", controller.index, call.audioCodec, codec, source)
	call.audioCodec = codec
	if call.packetizer != nil {
		call.packetizer.Codec = codec
	}
}

func (controller *callController) logMediaSDP(stage string, fields map[string]string) {
	for _, key := range []string{"RseEx.SDP", "rtpGateway.SDP"} {
		if sdp := fields[key]; sdp != "" {
			log.Printf("account %d: media SDP stage=%s key=%s %s", controller.index, stage, key, arcl.AudioSDPSummary(sdp))
		}
	}
}

func (controller *callController) logAudioProgress(kind string) {
	call := controller.active
	if call == nil {
		return
	}
	log.Printf("account %d: call keepalive pending=%v acknowledgements=%d sent_age=%s ack_age=%s", controller.index, call.keepAlivePending != 0, call.keepAliveAcks, audioAge(call.keepAliveSent), audioAge(call.keepAliveAck))
	log.Printf("account %d: call %s direction=%s age=%s create_pending=%v answer_pending=%v accepted=%v media=%v rx_frames=%d tx_frames=%d tx_buffer_ms=%d tx_dropped_bytes=%d mic_frames=%d mic_signal=%d mic_peak=%d mic_rms=%d mic_before_answer=%d mic_invalid=%d rx_age=%s tx_age=%s mic_age=%s priming_frames=%d", controller.index, kind, call.direction, audioAge(call.startedAt), call.createRequestID != 0, call.acceptRequestID != 0, call.accepted, call.media.stream != nil, call.audioFrames, call.txAudioFrames, len(call.txPCM)/16, call.txDroppedBytes, call.microphone.Frames, call.microphone.SignalFrames, call.microphone.Peak, call.microphone.RMS(), call.micBeforeAnswer, call.micInvalid, audioAge(call.lastAudioAt), audioAge(call.lastTransmitAt), audioAge(call.lastMicrophoneAt), call.primingFrames)
	if call.media.stream != nil {
		log.Printf("account %d: media diagnostics %s", controller.index, call.media.stream.MediaStats())
		if call.accepted && call.audioFrames == 0 && time.Since(call.mediaConnectedAt) >= 5*time.Second {
			log.Printf("account %d: media waiting_for_first_rtp elapsed=%s sent_frames=%d", controller.index, audioAge(call.mediaConnectedAt), call.txAudioFrames)
		}
	}
}

func (controller *callController) emitCall(state, peer string) {
	if controller.active == nil {
		return
	}
	controller.emit(monitorEvent{
		Type: "call", AccountIndex: controller.index,
		CallID: strconv.FormatUint(controller.active.callID, 10),
		State:  state, Mode: controller.active.mode, Peer: peer,
		Direction: controller.active.direction, RequestID: controller.active.requestID,
		MediaMode: controller.active.effectiveMediaMode(), MediaRevision: controller.active.mediaRevision,
	})
}

func (controller *callController) failCall(state string, err error) {
	log.Printf("account %d: call %s: %v", controller.index, state, publicError(err))
	controller.emitCall(state, "")
	controller.finishCall(state, true)
}

func (controller *callController) finishCall(reason string, restart bool) {
	if controller.active == nil {
		return
	}
	log.Printf("account %d: call ended (%s)", controller.index, reason)
	controller.logAudioProgress("media summary")
	controller.emitCall("ended", "")
	controller.active = nil
	if restart && controller.restartErr == nil {
		controller.restartErr = errors.New("call session closed")
	}
}

func (controller *callController) close(reason string) {
	controller.finishCall(reason, false)
}

func (controller *callController) err() error {
	return controller.restartErr
}

func hasMediaRoute(fields map[string]string) bool {
	endpoint := firstMetadata(fields, "endpoint", "calleeEp")
	content := firstMetadata(fields, "content", "rtpGateway.cp")
	return endpoint != "" && content != ""
}

func (call *activeCall) matches(command monitorCommand) bool {
	if command.RequestID != "" && command.RequestID == call.requestID {
		return true
	}
	return call.callID != 0 && command.CallID == strconv.FormatUint(call.callID, 10)
}

func isE164(number string) bool {
	if len(number) < 7 || len(number) > 16 || number[0] != '+' || number[1] == '0' {
		return false
	}
	for _, value := range number[1:] {
		if value < '0' || value > '9' {
			return false
		}
	}
	return true
}

// In-band DTMF uses the negotiated speech codec and works with the existing
// media path; keep each key to 160 ms plus 40 ms silence.
func dtmfPCM(digit string) []byte {
	if len(digit) != 1 {
		return nil
	}
	rows := [4]float64{697, 770, 852, 941}
	cols := [4]float64{1209, 1336, 1477, 1633}
	keys := "123A456B789C*0#D"
	position := strings.IndexByte(keys, digit[0])
	if position < 0 {
		return nil
	}
	pcm := make([]byte, 3200)
	for i := 0; i < 1280; i++ {
		sample := int16(5000 * (math.Sin(2*math.Pi*rows[position/4]*float64(i)/8000) + math.Sin(2*math.Pi*cols[position%4]*float64(i)/8000)))
		binary.LittleEndian.PutUint16(pcm[2*i:], uint16(sample))
	}
	return pcm
}
