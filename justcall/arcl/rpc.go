package arcl

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"sync/atomic"
)

var rpcCounter uint32
var rpcPrefix [12]byte

func init() {
	var seed [16]byte
	_, _ = rand.Read(seed[:])
	copy(rpcPrefix[:], seed[:12])
	rpcCounter = binary.BigEndian.Uint32(seed[12:])
}

const (
	CmdConnect1         = "clientConnect1.RouterClient.Common"
	CmdGetAppConfig     = "getAppConfigs.AccountEntry.Account"
	CmdGetOffline       = "getOfflineMessages.AccountEntry.Account"
	CmdLoginSession     = "loginSession.AccountEntry.Account"
	CmdRegisterAlive    = "registerAlive.AccountAlive.Account"
	CmdNotifyDisconnect = "notifyDisconnect.ClientEx.Client"
	CmdUpdateStatus     = "updateStatus.SipGatewayPub.SipGateway"
	CmdCreateCall       = "create.CallServerEx.CallEx"
	CmdAcceptCall       = "accept.CallServerEx.CallEx"
	CmdReleaseCall      = "release.CallServerEx.CallEx"
	DefaultDomain       = "102286.cloud.justalk.com"
	DefaultRouterID     = 30682
	DefaultAppKey       = "50f3e61050214e8e05a44095"
)

func EncodeConnect1(clientID, refClientID, routerID uint32) []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	e.Uint32(clientID)
	e.Uint32(refClientID)
	e.Uint32(routerID)
	return e.Bytes()
}

func DecodeConnect1Response(data []byte) (selectedClientID uint32, ok bool, err error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return 0, false, err
	}
	if version != 0 {
		return 0, false, fmt.Errorf("unexpected clientConnect1 response version %d", version)
	}
	ok, err = d.Bool()
	if err != nil {
		return 0, false, err
	}
	selectedClientID, err = d.Uint32()
	if err != nil {
		return 0, false, err
	}
	return selectedClientID, ok, nil
}

func DecodeRouterHint(data []byte) (uint32, bool) {
	const marker = "Router."
	text := string(data)
	for offset := 0; offset < len(text); {
		index := strings.Index(text[offset:], marker)
		if index < 0 {
			return 0, false
		}
		start := offset + index + len(marker)
		end := start
		var value uint32
		for end < len(text) && text[end] >= '0' && text[end] <= '9' {
			value = value*10 + uint32(text[end]-'0')
			end++
		}
		if end > start && value <= 0xffff {
			return value, true
		}
		offset = start
	}
	return 0, false
}

func EncodeResolveHosts(oid string) []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	_ = e.String(oid)
	return e.Bytes()
}

func DecodeResolveHosts(data []byte) ([]uint32, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return nil, err
	}
	if version != 0 {
		return nil, fmt.Errorf("unexpected clientResolveHosts response version %d", version)
	}
	ok, err := d.Bool()
	if err != nil {
		return nil, err
	}
	if !ok {
		return nil, errors.New("clientResolveHosts rejected")
	}
	count, err := d.Uint32()
	if err != nil {
		return nil, err
	}
	ports := make([]uint32, 0, count)
	for range count {
		value, err := d.String()
		if err != nil {
			return nil, err
		}
		var port uint32
		if _, err := fmt.Sscanf(value, "%d", &port); err != nil {
			return nil, fmt.Errorf("invalid Router endpoint %q", value)
		}
		ports = append(ports, port)
	}
	if d.Remaining() != 4 {
		return nil, fmt.Errorf("clientResolveHosts response has %d trailing bytes", d.Remaining())
	}
	if _, err := d.Uint32(); err != nil {
		return nil, err
	}
	return ports, nil
}

func EncodeRPC(command, oid string, arguments []byte) []byte {
	magic := nextRPCMagic()
	var callID uint32
	_ = binary.Read(rand.Reader, binary.BigEndian, &callID)
	return encodeAgentCall(callID, command, oid, arguments, magic, isRouterConnect(command))
}

func nextRPCMagic() [16]byte {
	var magic [16]byte
	copy(magic[:12], rpcPrefix[:])
	binary.BigEndian.PutUint32(magic[12:], atomic.AddUint32(&rpcCounter, 1))
	return magic
}

func encodeAgentCall(callID uint32, command, oid string, arguments []byte, magic [16]byte, arcVersion bool) []byte {
	var e Encoder
	_ = e.WriteByte(0)
	e.Uint32(callID)
	metadata := map[string]string{
		"domain":  "102286",
		"id":      oid,
		"__magic": string(magic[:]),
	}
	order := []string{"domain", "id"}
	if arcVersion {
		metadata["arcVer"] = "16777216"
		order = append(order, "arcVer")
	}
	order = append(order, "__magic")
	_ = e.StringMap(metadata, order)
	_ = e.String(command)
	e.Uint32(uint32(len(arguments)))
	e.Write(arguments)
	return e.Bytes()
}

func encodeDirectAgentCall(callID uint32, command, oid string, arguments []byte, credentialKey, credentialValue string, magic [16]byte) ([]byte, error) {
	metadata := map[string]string{
		"domain":   "102286",
		"id":       oid,
		"__magic":  string(magic[:]),
		"__locate": "direct",
	}
	order := []string{"domain", "id"}
	if credentialKey != "" {
		if credentialKey != "pwd" && credentialKey != "token" {
			return nil, fmt.Errorf("unsupported direct RPC credential %q", credentialKey)
		}
		metadata[credentialKey] = credentialValue
		order = append(order, credentialKey)
	}
	order = append(order, "__magic", "__locate")
	return encodeDirectAgentCallMetadata(callID, command, arguments, metadata, order)
}

func encodeAccountAliveAgentCall(callID uint32, arguments []byte, token, mainAccount string, magic [16]byte) ([]byte, error) {
	if token == "" {
		return nil, errors.New("AccountAlive token is empty")
	}
	if mainAccount == "" {
		return nil, errors.New("AccountAlive main account is empty")
	}
	metadata := map[string]string{
		"domain":      "102286",
		"id":          "AccountAlive",
		"token":       token,
		"__magic":     string(magic[:]),
		"__locate":    "direct",
		"mainAccount": mainAccount,
	}
	order := []string{"domain", "id", "token", "__magic", "__locate", "mainAccount"}
	return encodeDirectAgentCallMetadata(callID, CmdRegisterAlive, arguments, metadata, order)
}

func encodeDirectAgentCallMetadata(callID uint32, command string, arguments []byte, metadata map[string]string, order []string) ([]byte, error) {
	var e Encoder
	_ = e.WriteByte(0)
	e.Uint32(callID)
	if err := e.StringMap(metadata, order); err != nil {
		return nil, err
	}
	if err := e.String(command); err != nil {
		return nil, err
	}
	e.Uint32(uint32(len(arguments)))
	e.Write(arguments)
	return e.Bytes(), nil
}

func isRouterConnect(command string) bool {
	return command == CmdConnect1 || command == "clientConnect2.RouterClient.Common"
}

func AccountURI(e164 string) string {
	return fmt.Sprintf("[username:%s@%s]", e164, DefaultDomain)
}

func EncodeGetAppConfigs(appKey string) []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	_ = e.String(appKey)
	return e.Bytes()
}

func EncodeGetOfflineMessages(accountSession string, nextPosition uint64) []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	_ = e.String(accountSession)
	_ = e.String("<UnifiedSession>")
	e.Uint64(nextPosition)
	e.Uint32(100)
	return e.Bytes()
}

func EncodeRegisterAlive(accountSession string, epochMillis int64) []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	_ = e.String(accountSession)
	_ = e.String("<UnifiedSession>")
	e.Uint64(uint64(epochMillis))
	e.Uint32(180)
	return e.Bytes()
}

func DecodeRegisterAliveResponse(data []byte) error {
	return DecodeSuccessResponse(data)
}

func DecodeSuccessResponse(data []byte) error {
	want := [...]byte{0, 1, 0, 0, 0, 0}
	if len(data) != len(want) {
		return fmt.Errorf("success response length %d, want %d", len(data), len(want))
	}
	for index := range want {
		if data[index] != want[index] {
			return fmt.Errorf("invalid success response byte %d", index)
		}
	}
	return nil
}

func EncodeAccountAliveNotificationResponse() []byte {
	return []byte{0, 1, 0, 0, 0, 0}
}

func EncodeUserProps(values map[string]string, order []string) ([]byte, error) {
	var e Encoder
	e.Write(RequestPreamble[:])
	if err := e.StringMap(values, order); err != nil {
		return nil, err
	}
	return e.Bytes(), nil
}

func EncodeLoginSession(uri, clientID, deviceID, countryCode string) []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	_ = e.String(uri)
	_ = e.String("<UnifiedSession>")
	countryCode = strings.TrimPrefix(countryCode, "+")
	m := map[string]string{
		"__app":                          "2",
		"ClientId":                       clientID,
		"DeviceId":                       deviceID,
		"__appKey":                       DefaultAppKey,
		"__domain":                       "102286",
		"ForceFlag":                      "1",
		"DeviceInfo.CC":                  countryCode,
		"DeviceInfo.LANG":                "en_US",
		"DeviceInfo.CLIENT_VERSION":      "b2e56d7(250219)",
		"DeviceInfo.TERMINAL_MODEL":      "sdk_gphone64_arm64",
		"DeviceInfo.TERMINAL_VENDOR":     "Google",
		"DeviceInfo.TERMINAL_SW_VERSION": "16",
	}
	order := []string{
		"__app", "ClientId", "DeviceId", "__appKey", "__domain", "ForceFlag",
		"DeviceInfo.CC", "DeviceInfo.LANG", "DeviceInfo.CLIENT_VERSION",
		"DeviceInfo.TERMINAL_MODEL", "DeviceInfo.TERMINAL_VENDOR", "DeviceInfo.TERMINAL_SW_VERSION",
	}
	_ = e.StringMap(m, order)
	return e.Bytes()
}

type LoginSessionResponse struct {
	AccountSession string
	Token          string
	Account        map[string]string
	Server         map[string]string
}

func DecodeLoginSessionResponse(data []byte) (LoginSessionResponse, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return LoginSessionResponse{}, err
	}
	if version != 0 {
		return LoginSessionResponse{}, fmt.Errorf("unexpected loginSession response version %d", version)
	}
	ok, err := d.Bool()
	if err != nil {
		return LoginSessionResponse{}, err
	}
	if !ok {
		return LoginSessionResponse{}, errors.New("loginSession rejected")
	}
	accountSession, err := d.String()
	if err != nil {
		return LoginSessionResponse{}, err
	}
	token, err := d.String()
	if err != nil {
		return LoginSessionResponse{}, err
	}
	account, _, err := d.StringMap()
	if err != nil {
		return LoginSessionResponse{}, err
	}
	if _, err := d.Uint32(); err != nil {
		return LoginSessionResponse{}, err
	}
	server, _, err := d.StringMap()
	if err != nil {
		return LoginSessionResponse{}, err
	}
	if d.Remaining() != 0 {
		return LoginSessionResponse{}, fmt.Errorf("loginSession response has %d trailing bytes", d.Remaining())
	}
	return LoginSessionResponse{
		AccountSession: accountSession,
		Token:          token,
		Account:        account,
		Server:         server,
	}, nil
}

func (r LoginSessionResponse) AccountRoute() (endpoint, peer uint16, err error) {
	var host, port uint32
	value := r.Account["mainAccountServer"]
	if _, err := fmt.Sscanf(value, "AccountEntry:sarc -h %d -p %d;", &host, &port); err != nil {
		return 0, 0, fmt.Errorf("invalid mainAccountServer route: %w", err)
	}
	if host > 0xffff || port > 0xffff {
		return 0, 0, fmt.Errorf("mainAccountServer route exceeds 16 bits")
	}
	return uint16(host), uint16(port), nil
}

func EncodeCreateCall(uri string, extras map[string]string, order []string) ([]byte, error) {
	var e Encoder
	e.Write(RequestPreamble[:])
	if err := e.String(uri); err != nil {
		return nil, err
	}
	if extras == nil {
		extras = map[string]string{}
	}
	if err := e.StringMap(extras, order); err != nil {
		return nil, err
	}
	return e.Bytes(), nil
}

func DecodeCreateCallResponse(data []byte) (uint64, error) {
	d := NewDecoder(data)
	version, err := d.Byte()
	if err != nil {
		return 0, err
	}
	if version != 0 {
		return 0, fmt.Errorf("unexpected create-call response version %d", version)
	}
	ok, err := d.Bool()
	if err != nil {
		return 0, err
	}
	if !ok {
		return 0, errors.New("create call was rejected")
	}
	callID, err := d.Uint64()
	if err != nil {
		return 0, err
	}
	if callID == 0 || callID>>63 != 0 {
		return 0, errors.New("create call returned an invalid call ID")
	}
	reserved, err := d.Uint32()
	if err != nil {
		return 0, err
	}
	if reserved != 0 {
		return 0, fmt.Errorf("create-call response reserved word is %d", reserved)
	}
	if d.Remaining() != 0 {
		return 0, fmt.Errorf("create-call response has %d trailing bytes", d.Remaining())
	}
	return callID, nil
}

func EncodeAcceptCall(callID uint64, fields map[string]string, order []string) ([]byte, error) {
	if callID>>63 != 0 {
		return nil, errors.New("CallEx call ID exceeds signed 64-bit range")
	}
	var e Encoder
	e.Write(RequestPreamble[:])
	e.Uint64(callID)
	if fields == nil {
		fields = map[string]string{}
	}
	if err := e.StringMap(fields, order); err != nil {
		return nil, err
	}
	return e.Bytes(), nil
}

func EncodeReleaseCall(callID uint64) ([]byte, error) {
	return EncodeAcceptCall(callID, map[string]string{
		"RseEx.Reason":      "1000",
		"RseEx.Description": "",
	}, []string{"RseEx.Reason", "RseEx.Description"})
}

func CallExtras(caller, callee string) (map[string]string, []string, error) {
	return CallExtrasOnPort(caller, callee, 37324)
}

func CallExtrasOnPort(caller, callee string, port int) (map[string]string, []string, error) {
	sessionID, err := randomUint32()
	if err != nil {
		return nil, nil, err
	}
	sdp := fmt.Sprintf("v=0\r\no=%s %d 0 IN IP4 0.0.0.0\r\ns=-\r\nc=IN IP4 0.0.0.0\r\nt=0 0\r\nm=audio %d RTP/AVP 8 101\r\na=rtpmap:101 telephone-event/8000\r\na=rtcp-mux\r\n", caller, sessionID, port)
	values := map[string]string{
		"RseEx.SDP":     sdp,
		"SDK.IsNew":     "1",
		"keepAlive":     "30000",
		"mediaType":     "audio",
		"calleeDisplay": caller,
	}
	_ = callee
	return values, []string{"RseEx.SDP", "SDK.IsNew", "keepAlive", "mediaType", "calleeDisplay"}, nil
}

func AnswerExtrasOnPort(caller string, port int) (map[string]string, []string, error) {
	values, _, err := CallExtrasOnPort(caller, "", port)
	if err != nil {
		return nil, nil, err
	}
	delete(values, "SDK.IsNew")
	delete(values, "calleeDisplay")
	return values, []string{"RseEx.SDP", "mediaType", "keepAlive"}, nil
}

func EncodeSwapCalls(accountSession, innerCmd string, innerArgs []byte) []byte {
	var e Encoder
	e.Write(RequestPreamble[:])
	_ = e.String(accountSession)
	_ = e.String("<UnifiedSession>")
	e.Uint32(0x3e9ae290)
	e.Uint32(1)
	e.Uint32(1)
	e.Uint32(0)
	e.Uint32(0)
	e.Uint32(0)
	e.Uint32(1)
	e.Uint32(1)
	_ = e.String(innerCmd)
	e.Uint32(uint32(len(innerArgs)))
	e.Uint32(0x100)
	e.Uint32(0)
	e.Write(innerArgs)
	return e.Bytes()
}
