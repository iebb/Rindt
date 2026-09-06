package arcl

import (
	"fmt"
	"sort"
	"strings"
	"time"
)

const CmdSwapCalls = "swapCalls.AccountEntry.Account"

type SwapRequest struct {
	ID            uint32
	Command       string
	Arguments     []byte
	Metadata      map[string]string
	MetadataOrder []string
}

type SwapResponse struct {
	ID     uint32
	Status uint32
	Body   []byte
}

type SwapResult struct {
	Requests  []SwapRequest
	Responses []SwapResponse
	Offline   []OfflineMessage
}

type swapTransport interface {
	Call(string, string, []byte, string, string, time.Duration) ([]byte, error)
	SendBatch([]DirectCall) ([]uint32, error)
	Await([]uint32, time.Duration) ([][]byte, error)
	AwaitAny([]uint32, time.Duration) (uint32, []byte, error)
	TakePending(uint32) ([]byte, bool)
	KeepAlive() error
}

type SwapSession struct {
	stream         swapTransport
	trace          func(string, ...any)
	accountSession string
	token          string
	clientCookie   uint32
	peerCookie     uint32
	txSequence     uint32
	txMask         uint32
	rxSequence     uint32
	rxMask         uint32
	nextRequestID  uint32
	pending        []SwapRequest
	outgoing       []SwapRequest
	responses      []SwapResponse
	completed      map[uint32]SwapResponse
	initialized    bool
	inFlight       []uint32
	dirty          bool
	lastKeepAlive  time.Time
	offlineNext    uint64
	offlineHigh    uint64
}

// SetTrace enables metadata-only diagnostics; arguments, tokens and cookies are excluded.
func (s *SwapSession) SetTrace(trace func(string, ...any)) { s.trace = trace }

func (s *SwapSession) debug(format string, args ...any) {
	if s.trace != nil {
		s.trace(format, args...)
	}
}

func (s *SwapSession) Maintain() error {
	if !s.initialized || (!s.lastKeepAlive.IsZero() && time.Since(s.lastKeepAlive) < 3*time.Second) {
		return nil
	}
	if err := s.stream.KeepAlive(); err != nil {
		return err
	}
	s.lastKeepAlive = time.Now()
	return nil
}

func NewSwapSession(stream *VirtualStream, accountSession, token string) (*SwapSession, error) {
	cookie, err := randomUint32()
	if err != nil {
		return nil, err
	}
	cookie |= 0x80000000
	return &SwapSession{
		stream:         stream,
		accountSession: accountSession,
		token:          token,
		clientCookie:   cookie,
		nextRequestID:  1,
		completed:      make(map[uint32]SwapResponse),
		offlineNext:    1,
	}, nil
}

func NewCallCookie() (string, error) {
	value, err := randomUint32()
	if err != nil {
		return "", err
	}
	return strings.ToUpper(fmt.Sprintf("%08x", value)), nil
}

func (s *SwapSession) Queue(command string, arguments []byte, metadata map[string]string, order []string) uint32 {
	id := s.nextRequestID
	s.nextRequestID++
	request := SwapRequest{
		ID:            id,
		Command:       command,
		Arguments:     append([]byte(nil), arguments...),
		Metadata:      metadata,
		MetadataOrder: append([]string(nil), order...),
	}
	s.pending = append(s.pending, request)
	s.outgoing = append(s.outgoing, request)
	s.dirty = true
	s.debug("queue inner=%d command=%s in_flight=%v", id, command, s.inFlight)
	return id
}

func (s *SwapSession) Respond(id, status uint32, body []byte) {
	s.responses = append(s.responses, SwapResponse{ID: id, Status: status, Body: append([]byte(nil), body...)})
	s.dirty = true
}

func (s *SwapSession) TakeResponse(id uint32) (SwapResponse, bool) {
	response, ok := s.completed[id]
	if ok {
		delete(s.completed, id)
	}
	return response, ok
}

func (s *SwapSession) HasInFlight() bool {
	return len(s.inFlight) != 0
}

func (s *SwapSession) Exchange(timeout time.Duration) (SwapResult, error) {
	if s.initialized && !s.dirty && len(s.inFlight) != 0 {
		if body, ok := s.takePendingFlight(); ok {
			return s.accept(body)
		}
	}

	hadWork := s.dirty
	if hadWork {
		s.txSequence++
		s.txMask = s.txMask<<1 | 1
		s.dirty = false
	}
	arguments, err := s.marshal()
	if err != nil {
		return SwapResult{}, err
	}
	var body []byte
	if !s.initialized {
		initialArguments := arguments
		if len(s.outgoing) > 1 {
			initialArguments, err = s.marshalRequests(s.outgoing[:1])
			if err != nil {
				return SwapResult{}, err
			}
		}
		callIDs, err := s.stream.SendBatch([]DirectCall{
			{
				Command: CmdSwapCalls, OID: "AccountEntry", Arguments: initialArguments,
				CredentialKey: "token", CredentialValue: s.token,
			},
			{
				Command: CmdGetOffline, OID: "AccountEntry", Arguments: EncodeGetOfflineMessages(s.accountSession, s.offlineNext),
				CredentialKey: "token", CredentialValue: s.token,
			},
		})
		if err != nil {
			return SwapResult{}, err
		}
		time.Sleep(10 * time.Millisecond)
		s.txSequence++
		s.txMask = s.txMask<<1 | 1
		s.dropInitialRequest()
		nextArguments, err := s.marshal()
		if err != nil {
			return SwapResult{}, err
		}
		next, err := s.stream.SendBatch([]DirectCall{{
			Command: CmdSwapCalls, OID: "AccountEntry", Arguments: nextArguments,
			CredentialKey: "token", CredentialValue: s.token,
		}})
		if err != nil {
			return SwapResult{}, err
		}
		s.inFlight = append(s.inFlight, next[0])
		s.responses = nil
		s.outgoing = nil
		s.initialized = true
		bodies, err := s.stream.Await(callIDs, timeout)
		if err != nil {
			return SwapResult{}, err
		}
		body = bodies[0]
		batch, err := DecodeOfflineMessages(bodies[1])
		if err != nil {
			return SwapResult{}, err
		}
		result, err := s.accept(body)
		if err != nil {
			return SwapResult{}, err
		}
		result.Offline = append(result.Offline, s.acceptOfflineBatch(batch)...)
		more, err := s.fetchOffline(s.offlineHigh, timeout)
		if err != nil {
			return SwapResult{}, err
		}
		result.Offline = append(result.Offline, more...)
		return result, nil
	} else {
		if len(s.inFlight) == 0 || hadWork {
			next, err := s.stream.SendBatch([]DirectCall{{
				Command: CmdSwapCalls, OID: "AccountEntry", Arguments: arguments,
				CredentialKey: "token", CredentialValue: s.token,
			}})
			if err != nil {
				return SwapResult{}, err
			}
			s.inFlight = append(s.inFlight, next[0])
			s.debug("send outer=%d tx=%d/%08x rx=%d/%08x requests=%d responses=%d in_flight=%v", next[0], s.txSequence, s.txMask, s.rxSequence, s.rxMask, len(s.outgoing), len(s.responses), s.inFlight)
			s.outgoing = nil
			s.responses = nil
		}
		// Any outstanding long-poll can carry the new call's response or events.
		// Waiting on one specific ID can hide the ready response behind an idle poll.
		started := time.Now()
		id, reply, err := s.stream.AwaitAny(s.inFlight, timeout)
		if err != nil {
			return SwapResult{}, err
		}
		for index, candidate := range s.inFlight {
			if candidate == id {
				s.inFlight = append(s.inFlight[:index], s.inFlight[index+1:]...)
				break
			}
		}
		s.debug("receive outer=%d wait=%s bytes=%d in_flight=%v", id, time.Since(started).Round(time.Millisecond), len(reply), s.inFlight)
		body = reply
	}
	return s.accept(body)
}

func (s *SwapSession) takePendingFlight() ([]byte, bool) {
	for index, id := range s.inFlight {
		if body, ok := s.stream.TakePending(id); ok {
			s.inFlight = append(s.inFlight[:index], s.inFlight[index+1:]...)
			return body, true
		}
	}
	return nil, false
}

func (s *SwapSession) FetchOffline(highWatermark uint64, timeout time.Duration) ([]OfflineMessage, error) {
	if highWatermark > s.offlineHigh {
		s.offlineHigh = highWatermark
	}
	return s.fetchOffline(s.offlineHigh, timeout)
}

func (s *SwapSession) fetchOffline(highWatermark uint64, timeout time.Duration) ([]OfflineMessage, error) {
	messages := make([]OfflineMessage, 0)
	for s.offlineNext <= highWatermark {
		cursor := s.offlineNext
		body, err := s.stream.Call(
			CmdGetOffline,
			"AccountEntry",
			EncodeGetOfflineMessages(s.accountSession, cursor),
			"token",
			s.token,
			timeout,
		)
		if err != nil {
			return nil, err
		}
		batch, err := DecodeOfflineMessages(body)
		if err != nil {
			return nil, err
		}
		messages = append(messages, s.acceptOfflineBatch(batch)...)
		if s.offlineNext <= cursor {
			return nil, fmt.Errorf("offline cursor did not advance from %d", cursor)
		}
		highWatermark = max(highWatermark, s.offlineHigh)
	}
	return messages, nil
}

func (s *SwapSession) acceptOfflineBatch(batch OfflineMessageBatch) []OfflineMessage {
	if batch.HighWatermark > s.offlineHigh {
		s.offlineHigh = batch.HighWatermark
	}
	sort.Slice(batch.Messages, func(i, j int) bool {
		return batch.Messages[i].Position < batch.Messages[j].Position
	})
	accepted := make([]OfflineMessage, 0, len(batch.Messages))
	for _, message := range batch.Messages {
		if message.Position < s.offlineNext {
			continue
		}
		accepted = append(accepted, message)
		s.offlineNext = message.Position + 1
	}
	if len(batch.Messages) == 0 && batch.HighWatermark >= s.offlineNext {
		s.offlineNext = batch.HighWatermark + 1
	}
	return accepted
}

func (s *SwapSession) accept(body []byte) (SwapResult, error) {
	state, result, err := decodeSwapResponse(body)
	if err != nil {
		return SwapResult{}, err
	}
	if state.clientCookie != s.clientCookie {
		return SwapResult{}, fmt.Errorf("swap response echoed client cookie %08x, want %08x", state.clientCookie, s.clientCookie)
	}
	if s.peerCookie == 0 {
		s.peerCookie = state.peerCookie
	} else if state.peerCookie != 0 && state.peerCookie != s.peerCookie {
		return SwapResult{}, fmt.Errorf("swap peer cookie changed from %08x to %08x", s.peerCookie, state.peerCookie)
	}
	s.debug("accept peer_tx=%d/%08x client_ack=%d/%08x requests=%d responses=%d", state.peerSequence, state.peerMask, state.clientSequence, state.clientMask, len(result.Requests), len(result.Responses))
	s.mergePeerState(state.peerSequence, state.peerMask)
	if difference := s.txSequence - state.clientSequence; state.clientSequence <= s.txSequence && difference < 32 {
		s.txMask &^= state.clientMask << difference
	} else if difference := state.clientSequence - s.txSequence; state.clientSequence > s.txSequence && difference < 32 {
		s.txMask &^= state.clientMask >> difference
	}
	for _, response := range result.Responses {
		s.debug("complete inner=%d status=%d bytes=%d", response.ID, response.Status, len(response.Body))
		s.completed[response.ID] = response
		for index := 0; index < len(s.pending); index++ {
			if s.pending[index].ID == response.ID {
				s.pending = append(s.pending[:index], s.pending[index+1:]...)
				break
			}
		}
	}
	return result, nil
}

func (s *SwapSession) mergePeerState(sequence, mask uint32) {
	if s.rxSequence == 0 {
		s.rxSequence = sequence
		s.rxMask = mask
		return
	}
	if sequence >= s.rxSequence {
		difference := sequence - s.rxSequence
		if difference < 32 {
			s.rxMask = mask | s.rxMask<<difference
		} else {
			s.rxMask = mask
		}
		s.rxSequence = sequence
		return
	}
	if difference := s.rxSequence - sequence; difference < 32 {
		s.rxMask |= mask << difference
	}
}

func (s *SwapSession) marshal() ([]byte, error) {
	return s.marshalRequests(s.outgoing)
}

func (s *SwapSession) dropInitialRequest() {
	if len(s.outgoing) > 1 {
		s.outgoing = s.outgoing[1:]
	} else {
		s.outgoing = nil
	}
}

func (s *SwapSession) marshalRequests(requests []SwapRequest) ([]byte, error) {
	var e Encoder
	e.Write(RequestPreamble[:])
	if err := e.String(s.accountSession); err != nil {
		return nil, err
	}
	if err := e.String("<UnifiedSession>"); err != nil {
		return nil, err
	}
	e.Uint32(s.clientCookie)
	e.Uint32(s.txSequence)
	e.Uint32(s.txMask)
	e.Uint32(s.peerCookie)
	e.Uint32(s.rxSequence)
	e.Uint32(s.rxMask)
	e.Uint32(uint32(len(requests)))
	for _, request := range requests {
		e.Uint32(request.ID)
		if err := e.String(request.Command); err != nil {
			return nil, err
		}
		e.Uint32(uint32(len(request.Arguments)))
		e.Write(request.Arguments)
		if err := e.StringMap(request.Metadata, request.MetadataOrder); err != nil {
			return nil, err
		}
	}
	e.Uint32(uint32(len(s.responses)))
	for _, response := range s.responses {
		e.Uint32(response.ID)
		e.Uint32(response.Status)
		e.Uint32(uint32(len(response.Body)))
		e.Write(response.Body)
	}
	return e.Bytes(), nil
}

type swapResponseState struct {
	peerCookie     uint32
	peerSequence   uint32
	peerMask       uint32
	clientCookie   uint32
	clientSequence uint32
	clientMask     uint32
}

func decodeSwapResponse(data []byte) (swapResponseState, SwapResult, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return swapResponseState{}, SwapResult{}, err
	}
	if version != 0 {
		return swapResponseState{}, SwapResult{}, fmt.Errorf("unexpected swap response version %d", version)
	}
	ok, err := d.Bool()
	if err != nil {
		return swapResponseState{}, SwapResult{}, err
	}
	if !ok {
		return swapResponseState{}, SwapResult{}, fmt.Errorf("swapCalls rejected")
	}
	state := swapResponseState{}
	words := []*uint32{
		&state.peerCookie, &state.peerSequence, &state.peerMask,
		&state.clientCookie, &state.clientSequence, &state.clientMask,
	}
	for _, word := range words {
		*word, err = d.Uint32()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
	}
	requestCount, err := d.Uint32()
	if err != nil {
		return swapResponseState{}, SwapResult{}, err
	}
	result := SwapResult{Requests: make([]SwapRequest, 0, requestCount)}
	for range requestCount {
		id, err := d.Uint32()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		command, err := d.String()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		length, err := d.Uint32()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		arguments, err := d.Bytes(length)
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		metadata, order, err := d.StringMap()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		result.Requests = append(result.Requests, SwapRequest{
			ID: id, Command: command, Arguments: arguments, Metadata: metadata, MetadataOrder: order,
		})
	}
	responseCount, err := d.Uint32()
	if err != nil {
		return swapResponseState{}, SwapResult{}, err
	}
	result.Responses = make([]SwapResponse, 0, responseCount)
	for range responseCount {
		id, err := d.Uint32()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		status, err := d.Uint32()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		length, err := d.Uint32()
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		body, err := d.Bytes(length)
		if err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		result.Responses = append(result.Responses, SwapResponse{ID: id, Status: status, Body: body})
	}
	if d.Remaining() != 0 {
		if _, _, err := d.StringMap(); err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		if _, err := d.Uint32(); err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
		if _, _, err := d.StringMap(); err != nil {
			return swapResponseState{}, SwapResult{}, err
		}
	}
	if d.Remaining() != 0 {
		return swapResponseState{}, SwapResult{}, fmt.Errorf("swap response has %d trailing bytes", d.Remaining())
	}
	return state, result, nil
}
