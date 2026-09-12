package arcl

import (
	"crypto/rand"
	"errors"
	"fmt"
	"math/big"
	"strconv"
	"strings"
)

const (
	CmdConnectEndpoint      = "connect.Endpoint.Endpoint"
	CmdConnectContentDirect = "connect.ContentDirect.Content"
	CmdCallInvited          = "onInvited.CallClientEx.CallEx"
)

type CallEvent struct {
	CallID     uint64
	Fields     map[string]string
	FieldOrder []string
}

type CallInvite struct {
	CallID     uint64
	Peer       string
	Fields     map[string]string
	FieldOrder []string
}

type AcceptCallResponse struct {
	Fields     map[string]string
	FieldOrder []string
}

// DecodeAcceptCallResponse decodes the answer result returned to the callee.
// Unlike the caller's onAccepted event, it has no call ID: version, accepted
// bool, output parameter map, and the trailing reserved word.
func DecodeAcceptCallResponse(data []byte) (AcceptCallResponse, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return AcceptCallResponse{}, err
	}
	if version != 0 {
		return AcceptCallResponse{}, fmt.Errorf("unexpected accept-call response version %d", version)
	}
	accepted, err := d.Bool()
	if err != nil {
		return AcceptCallResponse{}, err
	}
	if !accepted {
		return AcceptCallResponse{}, errors.New("accept call was rejected")
	}
	fields, order, err := d.StringMap()
	if err != nil {
		return AcceptCallResponse{}, fmt.Errorf("decode accept-call output parameters: %w", err)
	}
	reserved, err := d.Uint32()
	if err != nil {
		return AcceptCallResponse{}, err
	}
	if reserved != 0 || d.Remaining() != 0 {
		return AcceptCallResponse{}, errors.New("invalid accept-call response trailer")
	}
	return AcceptCallResponse{Fields: fields, FieldOrder: order}, nil
}

type ArcRoute struct {
	OID  string
	Host uint16
	Peer uint16
	Raw  string
}

type EndpointConnectResponse struct {
	MPathFactor   string
	DirectContent ArcRoute
}

func DecodeCallEvent(arguments []byte) (CallEvent, error) {
	d := NewDecoder(arguments)
	if err := DecodeRequestPreamble(d); err != nil {
		return CallEvent{}, err
	}
	callID, err := d.Uint64()
	if err != nil {
		return CallEvent{}, err
	}
	fields, order, err := d.StringMap()
	if err != nil {
		return CallEvent{}, err
	}
	if d.Remaining() != 0 {
		return CallEvent{}, fmt.Errorf("call event has %d trailing bytes", d.Remaining())
	}
	return CallEvent{CallID: callID, Fields: fields, FieldOrder: order}, nil
}

func DecodeCallInvite(arguments []byte) (CallInvite, error) {
	d := NewDecoder(arguments)
	if err := DecodeRequestPreamble(d); err != nil {
		return CallInvite{}, err
	}
	callID, err := d.Uint64()
	if err != nil {
		return CallInvite{}, err
	}
	peer, err := d.String()
	if err != nil {
		return CallInvite{}, err
	}
	fields, order, err := d.StringMap()
	if err != nil {
		return CallInvite{}, err
	}
	if d.Remaining() != 0 {
		return CallInvite{}, fmt.Errorf("call invite has %d trailing bytes", d.Remaining())
	}
	return CallInvite{CallID: callID, Peer: peer, Fields: fields, FieldOrder: order}, nil
}

func EncodeCallInviteResponse(handled bool) []byte {
	return EncodeHandledResponse(handled)
}

func ParseArcRoute(value string) (ArcRoute, error) {
	const marker = ":sarc -h "
	separator := strings.Index(value, marker)
	if separator <= 0 || !strings.HasSuffix(value, ";") {
		return ArcRoute{}, fmt.Errorf("invalid ARC route")
	}
	var host, peer uint32
	if _, err := fmt.Sscanf(value[separator+len(marker):], "%d -p %d;", &host, &peer); err != nil {
		return ArcRoute{}, fmt.Errorf("invalid ARC route coordinates: %w", err)
	}
	if host == 0 || host > 0xffff || peer == 0 || peer > 0xffff {
		return ArcRoute{}, errors.New("ARC route coordinates exceed 16 bits or are zero")
	}
	return ArcRoute{OID: value[:separator], Host: uint16(host), Peer: uint16(peer), Raw: value}, nil
}

func NewArcPort() (uint16, error) {
	value, err := rand.Int(rand.Reader, big.NewInt(60001))
	if err != nil {
		return 0, err
	}
	return uint16(value.Int64() + 1000), nil
}

func EncodeEndpointConnect(content string, arcPort uint16) ([]byte, error) {
	if content == "" || arcPort < 1000 || arcPort > 61000 {
		return nil, errors.New("Endpoint connect requires content and a valid ARC port")
	}
	var e Encoder
	e.Write(RequestPreamble[:])
	if err := e.String(content); err != nil {
		return nil, err
	}
	e.Uint32(0) // Empty peer-host set.
	if err := e.StringMap(map[string]string{"Client.ArcPort": strconv.Itoa(int(arcPort))}, []string{"Client.ArcPort"}); err != nil {
		return nil, err
	}
	return e.Bytes(), nil
}

func DecodeEndpointConnectResponse(data []byte) (EndpointConnectResponse, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return EndpointConnectResponse{}, err
	}
	if version != 0 {
		return EndpointConnectResponse{}, fmt.Errorf("unexpected Endpoint response version %d", version)
	}
	ok, err := d.Bool()
	if err != nil {
		return EndpointConnectResponse{}, err
	}
	if !ok {
		return EndpointConnectResponse{}, errors.New("Endpoint connect rejected")
	}
	count, err := d.Uint32()
	if err != nil {
		return EndpointConnectResponse{}, err
	}
	for range count {
		if _, err := d.String(); err != nil {
			return EndpointConnectResponse{}, err
		}
	}
	values, _, err := d.StringMap()
	if err != nil {
		return EndpointConnectResponse{}, err
	}
	if _, err := d.String(); err != nil {
		return EndpointConnectResponse{}, err
	}
	if d.Remaining() != 0 {
		return EndpointConnectResponse{}, fmt.Errorf("Endpoint response has %d trailing bytes", d.Remaining())
	}
	direct, err := ParseArcRoute(values["out.directContent"])
	if err != nil {
		return EndpointConnectResponse{}, fmt.Errorf("decode direct content route: %w", err)
	}
	return EndpointConnectResponse{MPathFactor: values["out.mpathFactor"], DirectContent: direct}, nil
}

func EncodeContentDirectConnect(endpointRoute string) ([]byte, error) {
	if _, err := ParseArcRoute(endpointRoute); err != nil {
		return nil, err
	}
	var e Encoder
	e.Write(RequestPreamble[:])
	if err := e.String(endpointRoute); err != nil {
		return nil, err
	}
	e.Uint32(0) // Empty peer-host set.
	return e.Bytes(), nil
}

func DecodeContentDirectConnectResponse(data []byte) error {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return err
	}
	if version != 0 {
		return fmt.Errorf("unexpected ContentDirect response version %d", version)
	}
	ok, err := d.Bool()
	if err != nil {
		return err
	}
	if !ok {
		return errors.New("ContentDirect connect rejected")
	}
	if _, err := d.String(); err != nil {
		return err
	}
	if d.Remaining() != 0 {
		return fmt.Errorf("ContentDirect response has %d trailing bytes", d.Remaining())
	}
	return nil
}
