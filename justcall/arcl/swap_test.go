package arcl

import (
	"bytes"
	"fmt"
	"os"
	"reflect"
	"testing"
)

func TestSwapSessionTakesReadyInFlightResponseOutOfOrder(t *testing.T) {
	stream := &VirtualStream{pendingResponses: map[uint32][]byte{12: {0xaa}}}
	session := &SwapSession{stream: stream, inFlight: []uint32{11, 12}}
	body, ok := session.takePendingFlight()
	if !ok || !bytes.Equal(body, []byte{0xaa}) {
		t.Fatalf("takePendingFlight() = %x, %v", body, ok)
	}
	if !reflect.DeepEqual(session.inFlight, []uint32{11}) {
		t.Fatalf("remaining in-flight calls = %v", session.inFlight)
	}
}

type pollTransport struct {
	*VirtualStream
	sent   []DirectCall
	next   uint32
	onSend func(DirectCall)
}

func (p *pollTransport) SendBatch(calls []DirectCall) ([]uint32, error) {
	ids := make([]uint32, len(calls))
	for i, call := range calls {
		p.next++
		ids[i] = p.next
		p.sent = append(p.sent, call)
		if p.onSend != nil {
			p.onSend(call)
		}
	}
	return ids, nil
}

func swapReply(cookie uint32, responses ...SwapResponse) []byte {
	var e Encoder
	e.Write([]byte{0, 1})
	for _, value := range []uint32{0x11223344, 1, 1, cookie, 1, 1, 0, uint32(len(responses))} {
		e.Uint32(value)
	}
	for _, response := range responses {
		e.Uint32(response.ID)
		e.Uint32(response.Status)
		e.Uint32(uint32(len(response.Body)))
		e.Write(response.Body)
	}
	return e.Bytes()
}

func TestSwapFlushesCreateAndAcceptsResponseOnEitherPoll(t *testing.T) {
	for _, replyID := range []uint32{11, 12} {
		t.Run(fmt.Sprint(replyID), func(t *testing.T) {
			stream := &pollTransport{VirtualStream: &VirtualStream{pendingResponses: make(map[uint32][]byte)}, next: 11}
			session := &SwapSession{stream: stream, initialized: true, clientCookie: 123, inFlight: []uint32{11}, nextRequestID: 1, completed: make(map[uint32]SwapResponse)}
			id := session.Queue("create.CallServerEx.CallEx", RequestPreamble[:], nil, nil)
			stream.onSend = func(call DirectCall) {
				ids, err := decodeSwapRequestIDs(call.Arguments)
				if err != nil || !reflect.DeepEqual(ids, []uint32{id}) {
					t.Fatalf("sent IDs=%v err=%v", ids, err)
				}
				stream.pendingResponses[replyID] = swapReply(123, SwapResponse{ID: id, Body: []byte{42}})
			}
			if _, err := session.Exchange(0); err != nil {
				t.Fatal(err)
			}
			if response, ok := session.TakeResponse(id); !ok || !bytes.Equal(response.Body, []byte{42}) {
				t.Fatalf("create response missing: %v", ok)
			}
			if len(stream.sent) != 1 || len(session.inFlight) != 1 || len(session.outgoing) != 0 {
				t.Fatal("incorrect sent or pending state")
			}
		})
	}
}

func TestReadyIdleResponseCannotStarveQueuedCreate(t *testing.T) {
	stream := &pollTransport{VirtualStream: &VirtualStream{pendingResponses: map[uint32][]byte{11: swapReply(123)}}, next: 11}
	session := &SwapSession{stream: stream, initialized: true, clientCookie: 123, inFlight: []uint32{11}, nextRequestID: 1, completed: make(map[uint32]SwapResponse)}
	session.Queue("create.CallServerEx.CallEx", RequestPreamble[:], nil, nil)
	if _, err := session.Exchange(0); err != nil {
		t.Fatal(err)
	}
	if len(stream.sent) != 1 {
		t.Fatal("ready response delayed outgoing create")
	}
}

func TestAwaitAnyKeepsOtherReadyResponses(t *testing.T) {
	stream := &VirtualStream{pendingResponses: map[uint32][]byte{11: {1}, 12: {2}}}
	id, body, err := stream.AwaitAny([]uint32{11, 12}, 0)
	if err != nil || id != 11 || !bytes.Equal(body, []byte{1}) {
		t.Fatalf("await any: %d %x %v", id, body, err)
	}
	body, ok := stream.TakePending(12)
	if !ok || !bytes.Equal(body, []byte{2}) {
		t.Fatal("other ready response lost")
	}
}

func TestAwaitTimeoutPreservesPartialBatch(t *testing.T) {
	stream := &VirtualStream{pendingResponses: map[uint32][]byte{11: {1}}}
	if _, err := stream.Await([]uint32{11, 12}, 0); !os.IsTimeout(err) {
		t.Fatalf("want timeout: %v", err)
	}
	if _, ok := stream.TakePending(11); !ok {
		t.Fatal("partial batch response lost on timeout")
	}
}

func TestSwapSessionReportsInFlightCalls(t *testing.T) {
	session := &SwapSession{}
	if session.HasInFlight() {
		t.Fatal("new session unexpectedly has an in-flight call")
	}
	session.inFlight = []uint32{1}
	if !session.HasInFlight() {
		t.Fatal("session did not report its in-flight call")
	}
}

func TestCapturedInitialAccountBatchShape(t *testing.T) {
	session := &SwapSession{
		accountSession: "102286_1234567",
		token:          string(make([]byte, 64)),
		clientCookie:   0x01020304,
		txSequence:     1,
		txMask:         1,
		nextRequestID:  1,
	}
	session.Queue("getRelations.User.User", RequestPreamble[:], map[string]string{"id": "#User"}, []string{"id"})
	arguments, err := session.marshal()
	if err != nil {
		t.Fatal(err)
	}
	if len(arguments) != 133 {
		t.Fatalf("initial swap arguments got %d bytes, want 133", len(arguments))
	}
	var magic [16]byte
	swapCall, err := encodeDirectAgentCall(1, CmdSwapCalls, "AccountEntry", arguments, "token", session.token, magic)
	if err != nil {
		t.Fatal(err)
	}
	if len(swapCall)+1 != 353 {
		t.Fatalf("initial swap packet got %d bytes, want 353", len(swapCall)+1)
	}
	offlineCall, err := encodeDirectAgentCall(2, CmdGetOffline, "AccountEntry", EncodeGetOfflineMessages(session.accountSession, 1), "token", session.token, magic)
	if err != nil {
		t.Fatal(err)
	}
	if len(offlineCall)+1 != 284 {
		t.Fatalf("offline packet got %d bytes, want 284", len(offlineCall)+1)
	}
}

func TestCapturedSecondSwapShape(t *testing.T) {
	session := &SwapSession{
		accountSession: "102286_1234567",
		clientCookie:   0x92f641ae,
		txSequence:     2,
		txMask:         3,
		nextRequestID:  1,
	}
	session.Queue("getRelations.User.User", RequestPreamble[:], map[string]string{"id": "#User"}, []string{"id"})
	loginInfo, err := EncodeUserProps(map[string]string{
		"Public.LoginInfo": `{"Date":1787983173,"Brand":"google","Model":"sdk_gphone64_arm64","Ver":"16(36)","AppVer":"1"}`,
	}, []string{"Public.LoginInfo"})
	if err != nil {
		t.Fatal(err)
	}
	stranger, err := EncodeUserProps(map[string]string{"StrangerForbid": "F"}, []string{"StrangerForbid"})
	if err != nil {
		t.Fatal(err)
	}
	update, err := (SipGatewayRegistration{
		AccountURI:     "[username:+8521234567890@102286.cloud.justalk.com]",
		SIPPassword:    "123456",
		SIPNumber:      "+8521234567890",
		SIPFlag:        "4",
		ChannelID:      "kcc",
		DeleteIntCode:  "1",
		AuthnamePrefix: "CMIJEGOM",
	}).MarshalArguments()
	if err != nil {
		t.Fatal(err)
	}
	session.Queue("setUserProps.User.User", loginInfo, map[string]string{"id": "#User"}, []string{"id"})
	session.Queue("setUserProps.User.User", stranger, map[string]string{"id": "#User"}, []string{"id"})
	session.Queue("loadRegionConfigs.JSME.JSM", RequestPreamble[:], map[string]string{"id": "#JSME"}, []string{"id"})
	session.Queue(CmdUpdateStatus, update, map[string]string{"id": "#SipGateway"}, []string{"id"})
	arguments, err := session.marshal()
	if err != nil {
		t.Fatal(err)
	}
	if len(arguments) != 735 {
		t.Fatalf("second swap arguments got %d bytes, want 735", len(arguments))
	}
	session.dropInitialRequest()
	session.txMask = 1
	successor, err := session.marshal()
	if err != nil {
		t.Fatal(err)
	}
	ids, err := decodeSwapRequestIDs(successor)
	if err != nil {
		t.Fatal(err)
	}
	if len(ids) != 4 || ids[0] != 2 || ids[1] != 3 || ids[2] != 4 || ids[3] != 5 {
		t.Fatalf("successor request IDs got %v, want [2 3 4 5]", ids)
	}
}

func TestMergePeerStateKeepsCumulativeMask(t *testing.T) {
	session := &SwapSession{rxSequence: 1, rxMask: 1}
	session.mergePeerState(2, 1)
	if session.rxSequence != 2 || session.rxMask != 3 {
		t.Fatalf("merged peer state got sequence=%d mask=%x, want sequence=2 mask=3", session.rxSequence, session.rxMask)
	}
}

func TestSuccessorDoesNotRepeatPendingRequests(t *testing.T) {
	session := &SwapSession{accountSession: "102286_1234567", nextRequestID: 1}
	session.Queue("getRelations.User.User", RequestPreamble[:], map[string]string{"id": "#User"}, []string{"id"})
	session.outgoing = nil
	arguments, err := session.marshal()
	if err != nil {
		t.Fatal(err)
	}
	d := NewDecoder(arguments)
	if _, err := d.Bytes(uint32(len(RequestPreamble))); err != nil {
		t.Fatal(err)
	}
	if _, err := d.String(); err != nil {
		t.Fatal(err)
	}
	if _, err := d.String(); err != nil {
		t.Fatal(err)
	}
	for range 6 {
		if _, err := d.Uint32(); err != nil {
			t.Fatal(err)
		}
	}
	requestCount, err := d.Uint32()
	if err != nil {
		t.Fatal(err)
	}
	if requestCount != 0 {
		t.Fatalf("successor request count got %d, want 0", requestCount)
	}
	if len(session.pending) != 1 {
		t.Fatalf("pending request count got %d, want 1", len(session.pending))
	}
}

func TestOfflineMessagesUsesInitialCursor(t *testing.T) {
	d := NewDecoder(EncodeGetOfflineMessages("session", 1))
	if _, err := d.Bytes(uint32(len(RequestPreamble))); err != nil {
		t.Fatal(err)
	}
	if _, err := d.String(); err != nil {
		t.Fatal(err)
	}
	if _, err := d.String(); err != nil {
		t.Fatal(err)
	}
	cursor, err := d.Uint64()
	if err != nil {
		t.Fatal(err)
	}
	limit, err := d.Uint32()
	if err != nil {
		t.Fatal(err)
	}
	if cursor != 1 || limit != 100 || d.Remaining() != 0 {
		t.Fatalf("offline request cursor=%d limit=%d trailing=%d, want 1, 100, 0", cursor, limit, d.Remaining())
	}
}

func decodeSwapRequestIDs(arguments []byte) ([]uint32, error) {
	d := NewDecoder(arguments)
	if _, err := d.Bytes(uint32(len(RequestPreamble))); err != nil {
		return nil, err
	}
	if _, err := d.String(); err != nil {
		return nil, err
	}
	if _, err := d.String(); err != nil {
		return nil, err
	}
	for range 6 {
		if _, err := d.Uint32(); err != nil {
			return nil, err
		}
	}
	count, err := d.Uint32()
	if err != nil {
		return nil, err
	}
	ids := make([]uint32, 0, count)
	for range count {
		id, err := d.Uint32()
		if err != nil {
			return nil, err
		}
		ids = append(ids, id)
		if _, err := d.String(); err != nil {
			return nil, err
		}
		length, err := d.Uint32()
		if err != nil {
			return nil, err
		}
		if _, err := d.Bytes(length); err != nil {
			return nil, err
		}
		if _, _, err := d.StringMap(); err != nil {
			return nil, err
		}
	}
	return ids, nil
}
