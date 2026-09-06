package arcl

import (
	"errors"
	"fmt"
)

type LevelCost struct {
	Cost0 uint16
	Cost1 uint16
	Cost2 uint16
	Cost3 uint16
}

func (cost LevelCost) encode(e *Encoder) {
	e.Uint16(cost.Cost0)
	e.Uint16(cost.Cost1)
	e.Uint16(cost.Cost2)
	e.Uint16(cost.Cost3)
}

func decodeLevelCost(d *Decoder) (LevelCost, error) {
	var cost LevelCost
	fields := []*uint16{&cost.Cost0, &cost.Cost1, &cost.Cost2, &cost.Cost3}
	for _, field := range fields {
		value, err := d.Uint16()
		if err != nil {
			return LevelCost{}, err
		}
		*field = value
	}
	return cost, nil
}

type Connect2Request struct {
	ClientID    uint32
	RefClientID uint32
	RouterID    uint32
	RefRouterID uint32
	Unknown     uint32
}

func (request Connect2Request) MarshalArguments() []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	e.Uint32(request.ClientID)
	e.Uint32(request.RefClientID)
	e.Uint32(request.RouterID)
	e.Uint32(request.RefRouterID)
	e.Uint32(request.Unknown)
	return e.Bytes()
}

type Connect2Response struct {
	Version          byte
	Success          bool
	SelectedClientID uint32
	PrimaryCost      LevelCost
	SecondaryCost    LevelCost
	Reason           string
	Shared           string
}

func DecodeConnect2Response(data []byte) (Connect2Response, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return Connect2Response{}, err
	}
	success, err := d.Bool()
	if err != nil {
		return Connect2Response{}, err
	}
	clientID, err := d.Uint32()
	if err != nil {
		return Connect2Response{}, err
	}
	primary, err := decodeLevelCost(d)
	if err != nil {
		return Connect2Response{}, err
	}
	secondary, err := decodeLevelCost(d)
	if err != nil {
		return Connect2Response{}, err
	}
	reason, err := d.String()
	if err != nil {
		return Connect2Response{}, err
	}
	shared, err := d.String()
	if err != nil {
		return Connect2Response{}, err
	}
	if d.Remaining() != 0 {
		return Connect2Response{}, fmt.Errorf("Connect2 response has %d trailing bytes", d.Remaining())
	}
	return Connect2Response{
		Version:          version,
		Success:          success,
		SelectedClientID: clientID,
		PrimaryCost:      primary,
		SecondaryCost:    secondary,
		Reason:           reason,
		Shared:           shared,
	}, nil
}

var SipGatewayFieldOrder = []string{
	"SipPwd",
	"SipFlag",
	"ChannelId",
	"SipNumber",
	"DeleteIntCode",
	"AuthnamePrefix",
}

type SipGatewayRegistration struct {
	AccountURI     string
	SIPPassword    string
	SIPNumber      string
	SIPFlag        string
	ChannelID      string
	DeleteIntCode  string
	AuthnamePrefix string
}

func (registration SipGatewayRegistration) MarshalArguments() ([]byte, error) {
	if registration.AccountURI == "" || registration.SIPPassword == "" || registration.SIPNumber == "" {
		return nil, errors.New("SipGateway registration requires account URI, SIP password, and SIP number")
	}
	values := map[string]string{
		"SipPwd":         registration.SIPPassword,
		"SipFlag":        registration.SIPFlag,
		"ChannelId":      registration.ChannelID,
		"SipNumber":      registration.SIPNumber,
		"DeleteIntCode":  registration.DeleteIntCode,
		"AuthnamePrefix": registration.AuthnamePrefix,
	}
	var e Encoder
	e.Write(RequestPreamble[:])
	if err := e.String(registration.AccountURI); err != nil {
		return nil, err
	}
	if err := e.StringMap(values, SipGatewayFieldOrder); err != nil {
		return nil, err
	}
	return e.Bytes(), nil
}

func DecodeSipGatewayRegistration(data []byte) (SipGatewayRegistration, error) {
	d := NewDecoder(data)
	if err := DecodeRequestPreamble(d); err != nil {
		return SipGatewayRegistration{}, err
	}
	accountURI, err := d.String()
	if err != nil {
		return SipGatewayRegistration{}, err
	}
	values, order, err := d.StringMap()
	if err != nil {
		return SipGatewayRegistration{}, err
	}
	if len(order) != len(SipGatewayFieldOrder) {
		return SipGatewayRegistration{}, fmt.Errorf("unexpected SipGateway field count %d", len(order))
	}
	for index := range order {
		if order[index] != SipGatewayFieldOrder[index] {
			return SipGatewayRegistration{}, fmt.Errorf("unexpected SipGateway field %q at index %d", order[index], index)
		}
	}
	if d.Remaining() != 0 {
		return SipGatewayRegistration{}, fmt.Errorf("SipGateway arguments have %d trailing bytes", d.Remaining())
	}
	return SipGatewayRegistration{
		AccountURI:     accountURI,
		SIPPassword:    values["SipPwd"],
		SIPNumber:      values["SipNumber"],
		SIPFlag:        values["SipFlag"],
		ChannelID:      values["ChannelId"],
		DeleteIntCode:  values["DeleteIntCode"],
		AuthnamePrefix: values["AuthnamePrefix"],
	}, nil
}
