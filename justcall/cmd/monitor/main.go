package main

import (
	"context"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"os"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/iebb/justcall/arcl"
)

type monitorEvent struct {
	Type               string            `json:"type"`
	AccountIndex       int               `json:"account_index"`
	Account            string            `json:"account,omitempty"`
	CallID             string            `json:"call_id,omitempty"`
	State              string            `json:"state,omitempty"`
	Mode               string            `json:"mode,omitempty"`
	Audio              string            `json:"audio,omitempty"`
	SampleRate         int               `json:"sample_rate,omitempty"`
	Sender             string            `json:"sender,omitempty"`
	Text               string            `json:"text,omitempty"`
	Peer               string            `json:"peer,omitempty"`
	Metadata           map[string]string `json:"metadata,omitempty"`
	Error              string            `json:"error,omitempty"`
	ErrorCode          string            `json:"error_code,omitempty"`
	EventID            string            `json:"event_id,omitempty"`
	MessageKey         string            `json:"message_key,omitempty"`
	messageFingerprint string
	RequestID          string            `json:"request_id,omitempty"`
	Direction          string            `json:"direction,omitempty"`
	Remaining          string            `json:"remaining_minutes,omitempty"`
	TotalMinutes       string            `json:"total_minutes,omitempty"`
	MediaMode          string            `json:"media_mode,omitempty"`
	MediaRevision      int               `json:"media_revision,omitempty"`
	MediaFields        map[string]string `json:"media_fields,omitempty"`
	CodecPayloadType   int               `json:"codec_payload_type,omitempty"`
}

func main() {
	log.SetFlags(log.Ldate | log.Ltime | log.Lmicroseconds)
	accountsPath := flag.String("accounts", "../rinkx/.local/accounts.json", "account export")
	caPath := flag.String("ca", "certs/juphoon-ca.pem", "pinned Router CA")
	endpoint := flag.String("endpoint", arcl.DefaultRouterEndpoints[0], "Router TLS endpoint")
	routerID := flag.Uint("router-id", arcl.DefaultRouterID, "Router ID")
	accountIndex := flag.Int("account-index", -1, "monitor only this account index")
	probeAfter := flag.Duration("probe-after", 0, "send a read-only session probe after monitoring starts (diagnostic)")
	heartbeatInterval := flag.Duration("keepalive-interval", 30*time.Second, "account session heartbeat interval")
	heartbeatTimeout := flag.Duration("keepalive-timeout", 15*time.Second, "heartbeat and AccountAlive outage timeout before reconnecting")
	ownershipPath := flag.String("ownership-state", "", "persisted mobile account ownership JSON")
	yieldOnDisconnect := flag.Bool("yield-on-disconnect", true, "pause when provider explicitly replaces the account session")
	flag.Parse()
	if *heartbeatInterval < time.Second || *heartbeatTimeout < time.Second {
		fatal(errors.New("keepalive interval and timeout must be at least one second"))
	}

	accounts, err := arcl.LoadAccounts(*accountsPath)
	if err != nil {
		fatal(err)
	}
	if *accountIndex < -1 || *accountIndex >= len(accounts) {
		fatal(fmt.Errorf("account index %d is out of range", *accountIndex))
	}
	pausedAccounts, err := loadPausedAccounts(*ownershipPath)
	if err != nil {
		fatal(err)
	}
	encoder := json.NewEncoder(os.Stdout)
	var output sync.Mutex
	emit := func(event monitorEvent) {
		output.Lock()
		defer output.Unlock()
		if event.AccountIndex >= 0 && event.AccountIndex < len(accounts) {
			event = event.withAccount(accountNumber(accounts[event.AccountIndex]))
		}
		if err := encoder.Encode(event); err != nil {
			log.Printf("encode event: %v", err)
		}
	}
	initialAuthExpired := make(map[int]bool)
	for index := range accounts {
		if *accountIndex >= 0 && index != *accountIndex {
			continue
		}
		emit(connectionAttemptEvent(index, false))
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		authRefreshErr := arcl.RefreshHTTPTokenSession(ctx, accounts[index].HTTPToken)
		cancel()
		emit(authenticationEvent(index, authRefreshErr))
		initialAuthExpired[index] = errors.Is(authRefreshErr, arcl.ErrCloudAuthenticationExpired)
		if authRefreshErr != nil {
			log.Printf("account %d: JegoTrip authentication refresh failed: %v", index, publicError(authRefreshErr))
		} else {
			log.Printf("account %d: JegoTrip authentication refreshed", index)
		}
		if !errors.Is(authRefreshErr, arcl.ErrCloudAuthenticationExpired) {
			go maintainHTTPTokenSession(index, accounts[index].HTTPToken, authRefreshErr == nil, emit)
		}

	}
	commands := make([]chan monitorCommand, len(accounts))
	for index := range commands {
		commands[index] = make(chan monitorCommand, 128)
	}
	go readMonitorCommands(os.Stdin, commands, emit)
	for index, account := range accounts {
		if *accountIndex >= 0 && index != *accountIndex {
			continue
		}
		go monitorCallBalance(index, account, emit)
	}
	for index, account := range accounts {
		if *accountIndex >= 0 && index != *accountIndex {
			continue
		}
		_, initiallyPaused := pausedAccounts[accountNumber(account)]
		credentials := routerCredentials{fetch: arcl.RefreshPhoneLoginToken}
		reconnecting := false
		startupAuthenticationExpired := initialAuthExpired[index]
		run := func(ctx context.Context, commands chan monitorCommand, onReady func()) error {
			emit(connectionAttemptEvent(index, reconnecting))
			reconnecting = true
			if startupAuthenticationExpired {
				startupAuthenticationExpired = false
				return arcl.ErrCloudAuthenticationExpired
			}
			refreshCtx, cancel := context.WithTimeout(ctx, 15*time.Second)
			refreshed, err := credentials.refresh(refreshCtx, &account, time.Now())
			cancel()
			if ctx.Err() != nil {
				return ctx.Err()
			}
			if refreshed || err != nil {
				emit(authenticationEvent(index, err))
			}
			if err != nil {
				log.Printf("account %d: Router token refresh failed: %v", index, publicError(err))
				if errors.Is(err, arcl.ErrCloudAuthenticationExpired) {
					return err
				}
			}
			return monitorAccountContext(ctx, true, index, account, *caPath, *endpoint, uint32(*routerID), *heartbeatInterval, *heartbeatTimeout, commands, func() {
				onReady()
				if *probeAfter > 0 {
					go func() {
						select {
						case <-ctx.Done():
							return
						case <-time.After(*probeAfter):
						}
						select {
						case commands <- monitorCommand{Type: "probe_session", AccountIndex: index}:
						case <-ctx.Done():
						}
					}()
				}
			}, emit)
		}
		verify := func(ctx context.Context) error {
			startupAuthenticationExpired = false
			credentials.nextRefresh = time.Time{}
			_, err := credentials.refresh(ctx, &account, time.Now())
			emit(authenticationEvent(index, err))
			return err
		}
		go runAccountOwnership(context.Background(), index, initiallyPaused, *yieldOnDisconnect, commands[index], run, emit, verify)
	}
	select {}
}

func monitorCallBalance(index int, account arcl.Account, emit func(monitorEvent)) {
	delay := time.Duration(0)
	for {
		time.Sleep(delay)
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		balance, err := arcl.GetOutgoingCallBalance(ctx, account)
		cancel()
		if err != nil {
			log.Printf("account %d: call balance refresh failed: %v", index, publicError(err))
			emit(monitorEvent{Type: "balance", AccountIndex: index, Error: publicError(err)})
			delay = time.Minute
			continue
		}
		emit(monitorEvent{
			Type: "balance", AccountIndex: index,
			Remaining: balance.Remaining, TotalMinutes: balance.Total,
		})
		log.Printf("account %d: call balance refreshed", index)
		delay = 5 * time.Minute
	}
}

func maintainHTTPTokenSession(index int, token string, initialSucceeded bool, emit func(monitorEvent)) {
	if token == "" {
		return
	}
	retryDelays := []time.Duration{time.Minute, 5 * time.Minute, 30 * time.Minute, time.Hour}
	retry := 0
	delay := retryDelays[0]
	if initialSucceeded {
		delay = 24*time.Hour + time.Duration(index)*5*time.Minute
	}
	for {
		time.Sleep(delay)
		ctx, cancel := context.WithTimeout(context.Background(), 15*time.Second)
		err := arcl.RefreshHTTPTokenSession(ctx, token)
		cancel()
		emit(authenticationEvent(index, err))
		if err == nil {
			log.Printf("account %d: JegoTrip authentication refreshed", index)
			retry = 0
			delay = 24*time.Hour + time.Duration(index)*5*time.Minute
			continue
		}
		log.Printf("account %d: JegoTrip authentication refresh failed: %v", index, publicError(err))
		if errors.Is(err, arcl.ErrCloudAuthenticationExpired) {
			return
		}
		delay = retryDelays[min(retry, len(retryDelays)-1)]
		retry++
	}
}

func monitorAccount(index int, account arcl.Account, caPath, endpoint string, routerID uint32, heartbeatInterval, heartbeatTimeout time.Duration, commands chan monitorCommand, onReady func(), emit func(monitorEvent)) error {
	return monitorAccountContext(context.Background(), true, index, account, caPath, endpoint, routerID, heartbeatInterval, heartbeatTimeout, commands, onReady, emit)
}

func monitorAccountContext(ctx context.Context, registerGateway bool, index int, account arcl.Account, caPath, endpoint string, routerID uint32, heartbeatInterval, heartbeatTimeout time.Duration, commands chan monitorCommand, onReady func(), emit func(monitorEvent)) error {
	if account.PhoneLoginToken == "" {
		return errors.New("account missing Router token")
	}
	password, err := account.SIPCredential()
	if err != nil {
		return err
	}
	tlsConn, err := arcl.DialTLSContext(ctx, endpoint, caPath, 8*time.Second)
	if err != nil {
		return fmt.Errorf("TLS handshake: %w", err)
	}
	defer tlsConn.Abort()
	stopClose := context.AfterFunc(ctx, func() { _ = tlsConn.Abort() })
	defer stopClose()
	log.Printf("account %d: TLS connected", index)

	clientID := "com.rinkx.rinkx" + account.DeviceId
	if clientID == "com.rinkx.rinkx" {
		clientID = "com.rinkx.rinkx3420b67f-7efd-43be-a767-ab3a9176de75"
	}
	deviceID := account.DeviceId
	if deviceID == "" {
		deviceID = "3420b67f-7efd-43be-a767-ab3a9176de75"
	}
	selectedClientID, routerID, ok, err := connectRouter(tlsConn, routerID)
	if err != nil {
		return err
	}
	if !ok {
		return errors.New("clientConnect1 rejected without a Router hint")
	}
	var accountConn *arcl.TLSConn
	var accountClientID, accountRouterID uint32

	resolveID, err := tlsConn.WriteRPC("clientResolveHosts.RouterClient.Common", "Router", arcl.EncodeResolveHosts("AccountEntry"))
	if err != nil {
		return err
	}
	resolveReply, err := tlsConn.ReadRPC(resolveID, 4*time.Second)
	if err != nil {
		return fmt.Errorf("clientResolveHosts: %w", err)
	}
	ports, err := arcl.DecodeResolveHosts(resolveReply)
	if err != nil {
		return fmt.Errorf("decode clientResolveHosts: %w", err)
	}
	if len(ports) == 0 {
		return errors.New("clientResolveHosts returned no account endpoints")
	}
	refRouterID := ports[0]
	if refRouterID > 0xffff {
		return fmt.Errorf("invalid account endpoint %d", refRouterID)
	}
	connect2Args := (arcl.Connect2Request{
		ClientID:    selectedClientID,
		RefClientID: tlsConn.PeerID(),
		RouterID:    routerID,
		RefRouterID: refRouterID,
	}).MarshalArguments()
	connect2ID, err := tlsConn.WriteRPC("clientConnect2.RouterClient.Common", "Router", connect2Args)
	if err != nil {
		return err
	}
	connect2Reply, err := tlsConn.ReadRPC(connect2ID, 4*time.Second)
	if err != nil {
		return fmt.Errorf("clientConnect2: %w", err)
	}
	connect2Status, err := arcl.DecodeConnect2Response(connect2Reply)
	if err != nil {
		return fmt.Errorf("decode clientConnect2: %w", err)
	}
	if !connect2Status.Success {
		return fmt.Errorf("clientConnect2 rejected: %s", connect2Status.Reason)
	}
	if accountConn == nil {
		accountConn, accountClientID, accountRouterID, err = dialOtherRouterContext(ctx, endpoint, caPath, routerID)
		if err != nil {
			return err
		}
		defer accountConn.Abort()
		stopSecondary := context.AfterFunc(ctx, func() { _ = accountConn.Abort() })
		defer stopSecondary()
	}
	secondaryConnectArgs := (arcl.Connect2Request{
		ClientID:    0,
		RefClientID: accountConn.PeerID(),
		RouterID:    accountRouterID,
		RefRouterID: refRouterID,
	}).MarshalArguments()
	secondaryConnectID, err := accountConn.WriteRPC("clientConnect2.RouterClient.Common", "Router", secondaryConnectArgs)
	if err != nil {
		return err
	}
	secondaryConnectBody, err := accountConn.ReadRPC(secondaryConnectID, 5*time.Second)
	if err != nil {
		return fmt.Errorf("secondary clientConnect2: %w", err)
	}
	secondaryConnect, err := arcl.DecodeConnect2Response(secondaryConnectBody)
	if err != nil {
		return fmt.Errorf("decode secondary clientConnect2: %w", err)
	}
	if !secondaryConnect.Success {
		return fmt.Errorf("secondary clientConnect2 rejected: %s", secondaryConnect.Reason)
	}
	accountClientID = secondaryConnect.SelectedClientID
	if refRouterID > 0xffff {
		return fmt.Errorf("invalid virtual endpoint %d", refRouterID)
	}
	virtualEndpoint := uint16(refRouterID)
	configStream, err := tlsConn.OpenVirtualStream(virtualEndpoint, 5*time.Second)
	if err != nil {
		return fmt.Errorf("open app-config stream: %w", err)
	}
	_, err = configStream.Call(
		arcl.CmdGetAppConfig,
		"AccountEntry",
		arcl.EncodeGetAppConfigs(arcl.DefaultAppKey),
		"",
		"",
		5*time.Second,
	)
	if err != nil {
		return fmt.Errorf("getAppConfigs: %w", err)
	}
	loginEndpoint := uint16(3030)
	if virtualEndpoint != loginEndpoint {
		loginConnect, err := connectEndpoint(tlsConn, connect2Status.SelectedClientID, routerID, uint32(loginEndpoint))
		if err != nil {
			return fmt.Errorf("login endpoint clientConnect2: %w", err)
		}
		connect2Status = loginConnect
		secondaryLogin, err := connectEndpoint(accountConn, 0, accountRouterID, uint32(loginEndpoint))
		if err != nil {
			return fmt.Errorf("secondary login clientConnect2: %w", err)
		}
		accountClientID = secondaryLogin.SelectedClientID
	}

	loginStream, err := tlsConn.OpenVirtualStream(loginEndpoint, 5*time.Second)
	if err != nil {
		return fmt.Errorf("open login stream: %w", err)
	}
	log.Printf("account %d: login stream established", index)
	loginBody, err := loginStream.Call(
		arcl.CmdLoginSession,
		"AccountEntry",
		arcl.EncodeLoginSession(account.URI(), clientID, deviceID, account.CountryCode),
		"pwd",
		account.PhoneLoginToken,
		8*time.Second,
	)
	if err != nil {
		return fmt.Errorf("loginSession: %w", err)
	}
	login, err := arcl.DecodeLoginSessionResponse(loginBody)
	if err != nil {
		return fmt.Errorf("decode loginSession: %w", err)
	}
	log.Printf("account %d: Router login complete", index)
	aliveContext, cancelAlive := context.WithCancel(ctx)
	aliveClient := arcl.NewAccountAliveClient(caPath)
	aliveErrors := make(chan error, 1)
	aliveDone := make(chan struct{})
	defer func() { cancelAlive(); <-aliveDone }()
	aliveClient.OnNotification = func(command string) {
		log.Printf("account %d: AccountAlive acknowledged %s", index, command)
	}
	aliveClient.OnStateChange = func(endpoint string, err error) {
		if err != nil {
			log.Printf("account %d: AccountAlive connection failed: %s", index, publicError(err))
		} else if endpoint != "" && verboseEnabled() {
			log.Printf("account %d: AccountAlive connected", index)
		}
	}
	go func() {
		defer close(aliveDone)
		if err := aliveClient.Run(aliveContext, login.AccountSession, login.Token, login.Account["mainAccount"]); err != nil && !errors.Is(err, context.Canceled) {
			log.Printf("account %d: AccountAlive stopped: %v", index, publicError(err))
			aliveErrors <- err
		}
	}()
	// Allow an entire endpoint cycle; an eight-second total wait cancels the
	// first timed-out dial before the client can reach a healthy fallback.
	registrationTimeout := time.Duration(len(aliveClient.Endpoints)) * (aliveClient.DialTimeout + aliveClient.RPCTimeout)
	if err := waitForAccountAlive(aliveContext, aliveClient, aliveErrors, registrationTimeout); err != nil {
		return err
	}
	log.Printf("account %d: AccountAlive registered", index)

	accountEndpoint, accountPeer, err := login.AccountRoute()
	if err != nil {
		return err
	}
	if routerID > 0xffff {
		return fmt.Errorf("invalid connected Router %d", routerID)
	}
	var accountStream *arcl.VirtualStream
	if accountEndpoint == loginEndpoint {
		accountStream, err = tlsConn.BeginLoginVirtualStream(accountEndpoint)
		if err != nil {
			return fmt.Errorf("begin direct account stream: %w", err)
		}
	} else {
		log.Printf("account %d: establishing routed account stream endpoint=%d", index, accountEndpoint)
		sourceConnectArgs := (arcl.Connect2Request{
			ClientID:    connect2Status.SelectedClientID,
			RefClientID: tlsConn.PeerID(),
			RouterID:    routerID,
			RefRouterID: uint32(accountEndpoint),
		}).MarshalArguments()
		sourceConnectID, err := tlsConn.WriteRPC("clientConnect2.RouterClient.Common", "Router", sourceConnectArgs)
		if err != nil {
			return err
		}
		accountConnectArgs := (arcl.Connect2Request{
			ClientID:    accountClientID,
			RefClientID: accountConn.PeerID(),
			RouterID:    accountRouterID,
			RefRouterID: uint32(accountEndpoint),
		}).MarshalArguments()
		accountConnectID, err := accountConn.WriteRPC("clientConnect2.RouterClient.Common", "Router", accountConnectArgs)
		if err != nil {
			return err
		}
		sourceConnectBody, err := tlsConn.ReadRPC(sourceConnectID, 5*time.Second)
		if err != nil {
			return fmt.Errorf("source account clientConnect2: %w", err)
		}
		sourceConnect, err := arcl.DecodeConnect2Response(sourceConnectBody)
		if err != nil {
			return fmt.Errorf("decode source account clientConnect2: %w", err)
		}
		if !sourceConnect.Success {
			return fmt.Errorf("source account clientConnect2 rejected: %s", sourceConnect.Reason)
		}
		accountConnectBody, err := accountConn.ReadRPC(accountConnectID, 5*time.Second)
		if err != nil {
			return fmt.Errorf("account clientConnect2: %w", err)
		}
		accountConnect, err := arcl.DecodeConnect2Response(accountConnectBody)
		if err != nil {
			return fmt.Errorf("decode account clientConnect2: %w", err)
		}
		if !accountConnect.Success {
			return fmt.Errorf("account clientConnect2 rejected: %s", accountConnect.Reason)
		}
		connect2Status = sourceConnect
		accountClientID = accountConnect.SelectedClientID
		accountStream, err = tlsConn.BeginRoutedVirtualStream(
			accountEndpoint,
			accountPeer,
			uint16(accountRouterID),
			accountClientID,
		)
		if err != nil {
			return fmt.Errorf("begin routed account stream: %w", err)
		}
	}
	if err := accountStream.Establish(15 * time.Second); err != nil {
		return fmt.Errorf("open account stream: %w", err)
	}
	swap, err := arcl.NewSwapSession(accountStream, login.AccountSession, login.Token)
	if err != nil {
		return err
	}
	if verboseEnabled() {
		trace := func(format string, args ...any) { log.Printf("account %d: "+format, append([]any{index}, args...)...) }
		swap.SetTrace(trace)
		accountStream.SetTrace(trace)
	}
	update, err := (arcl.SipGatewayRegistration{
		AccountURI:     account.URI(),
		SIPPassword:    password,
		SIPNumber:      account.E164,
		SIPFlag:        "4",
		ChannelID:      "kcc",
		DeleteIntCode:  "1",
		AuthnamePrefix: "CMIJEGOM",
	}).MarshalArguments()
	if err != nil {
		return err
	}
	relationsID := swap.Queue("getRelations.User.User", arcl.RequestPreamble[:], map[string]string{"id": "#User"}, []string{"id"})
	loginInfo, err := arcl.EncodeUserProps(map[string]string{
		"Public.LoginInfo": fmt.Sprintf(
			`{"Date":%d,"Brand":"google","Model":"sdk_gphone64_arm64","Ver":"16(36)","AppVer":"1"}`,
			time.Now().Unix(),
		),
	}, []string{"Public.LoginInfo"})
	if err != nil {
		return err
	}
	strangerPolicy, err := arcl.EncodeUserProps(map[string]string{"StrangerForbid": "F"}, []string{"StrangerForbid"})
	if err != nil {
		return err
	}
	swap.Queue("setUserProps.User.User", loginInfo, map[string]string{"id": "#User"}, []string{"id"})
	swap.Queue("setUserProps.User.User", strangerPolicy, map[string]string{"id": "#User"}, []string{"id"})
	swap.Queue("loadRegionConfigs.JSME.JSM", arcl.RequestPreamble[:], map[string]string{"id": "#JSME"}, []string{"id"})
	var updateID uint32
	if registerGateway {
		updateID = swap.Queue(arcl.CmdUpdateStatus, update, map[string]string{"id": "#SipGateway"}, []string{"id"})
	}
	if _, err := waitForSwapResponse(index, swap, relationsID, emit, 15*time.Second); err != nil {
		return fmt.Errorf("initialize account stream: %w", err)
	}
	if registerGateway {
		updateResponse, err := waitForSwapResponse(index, swap, updateID, emit, 15*time.Second)
		if err != nil {
			return fmt.Errorf("register SIP gateway: %w", err)
		}
		if err := arcl.DecodeSuccessResponse(updateResponse); err != nil {
			return fmt.Errorf("register SIP gateway: %w", err)
		}
	}
	result, err := swap.Exchange(250 * time.Millisecond)
	if err != nil && !isTimeout(err) {
		return fmt.Errorf("finish account initialization: %w", err)
	}
	// Successful registration may leave only an idle long-poll. Its timeout
	// is normal and must not reconnect an otherwise ready account.
	for _, request := range result.Requests {
		handleMonitorRequest(index, swap, request, emit)
	}
	emitOfflineMessages(index, result.Offline, emit)
	log.Printf("account %d: monitoring", index)
	onReady()
	if err := ctx.Err(); err != nil {
		return err
	}
	emit(monitorEvent{Type: "ready", AccountIndex: index, State: "online"})
	calls := newCallController(index, account, swap, callMedia{
		primary:         tlsConn,
		secondary:       accountConn,
		primaryClient:   connect2Status.SelectedClientID,
		secondaryClient: accountClientID,
		primaryRouter:   routerID,
		secondaryRouter: accountRouterID,
	}, commands, emit)
	defer calls.close("connection_lost")
	heartbeat := accountHeartbeat{index: index, interval: heartbeatInterval, timeout: heartbeatTimeout, next: time.Now().Add(heartbeatInterval)}
	log.Printf("account %d: keepalive enabled interval=%s timeout=%s", index, heartbeatInterval, heartbeatTimeout)
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-aliveErrors:
			return fmt.Errorf("AccountAlive session ended: %w", err)
		default:
		}
		if healthy, err := heartbeat.poll(swap, time.Now(), aliveClient.Endpoint() != ""); err != nil {
			return err
		} else if healthy {
			emit(monitorEvent{Type: "ready", AccountIndex: index, State: "online"})
		}
		if err := swap.Maintain(); err != nil {
			return fmt.Errorf("maintain Router polling route: %w", err)
		}
		if err := calls.maintainSecondary(); err != nil {
			return err
		}
		calls.processCommands()
		if err := calls.err(); err != nil {
			return err
		}
		result, err := swap.Exchange(calls.exchangeTimeout())
		if err != nil {
			if isTimeout(err) {
				calls.markMediaAcknowledged()
				calls.checkAcceptResponse()
				calls.checkCreateResponse()
				calls.checkReleaseResponse()
				calls.poll()
				if err := calls.err(); err != nil {
					return err
				}
				continue
			}
			return err
		}
		calls.markMediaAcknowledged()
		calls.checkAcceptResponse()
		calls.checkCreateResponse()
		calls.checkReleaseResponse()
		for _, request := range result.Requests {
			if !calls.handleRequest(request) {
				handleMonitorRequest(index, swap, request, emit)
			}
		}
		emitOfflineMessages(index, result.Offline, emit)
		calls.poll()
		if err := calls.err(); err != nil {
			return err
		}
	}
}

func waitForAccountAlive(ctx context.Context, client *arcl.AccountAliveClient, failures <-chan error, timeout time.Duration) error {
	timer := time.NewTimer(timeout)
	defer timer.Stop()
	ticker := time.NewTicker(50 * time.Millisecond)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-failures:
			return fmt.Errorf("AccountAlive registration: %w", err)
		case <-timer.C:
			if err := client.LastError(); err != nil {
				return fmt.Errorf("AccountAlive registration: %w", err)
			}
			return errors.New("AccountAlive registration timed out")
		case <-ticker.C:
			if client.Endpoint() != "" {
				return nil
			}
		}
	}
}

func handleMonitorRequest(index int, session *arcl.SwapSession, request arcl.SwapRequest, emit func(monitorEvent)) {
	switch request.Command {
	case arcl.CmdReceiveOnlineMessage:
		message, err := arcl.DecodeOnlineMessage(request.Arguments)
		if err != nil {
			session.Respond(request.ID, 1, nil)
			return
		}
		session.Respond(request.ID, 0, arcl.EncodeHandledResponse(true))
		emit(smsMonitorEvent(index, message))
	case arcl.CmdCallInvited:
		invite, err := arcl.DecodeCallInvite(request.Arguments)
		if err != nil {
			session.Respond(request.ID, 1, nil)
			return
		}
		session.Respond(request.ID, 0, arcl.EncodeCallInviteResponse(false))
		emit(monitorEvent{Type: "call", AccountIndex: index, Peer: invite.Peer})
	case arcl.CmdCheckAlive:
		session.Respond(request.ID, 0, arcl.EncodeCheckAliveResponse())
	case arcl.CmdMoreOfflineMessages:
		highWatermark, err := arcl.DecodeMoreOfflineMessages(request.Arguments)
		if err != nil {
			session.Respond(request.ID, 1, nil)
			return
		}
		session.Respond(request.ID, 0, arcl.EncodeHandledResponse(true))
		messages, err := session.FetchOffline(highWatermark, 15*time.Second)
		if err != nil {
			log.Printf("account %d: fetch offline messages: %v", index, publicError(err))
			return
		}
		emitOfflineMessages(index, messages, emit)
	case arcl.CmdNotifyCalls:
		session.Respond(request.ID, 0, arcl.EncodeHandledResponse(true))
	default:
		session.Respond(request.ID, 0, arcl.EncodeHandledResponse(false))
	}
}

func emitOfflineMessages(index int, messages []arcl.OfflineMessage, emit func(monitorEvent)) {
	for _, offline := range messages {
		emit(smsMonitorEvent(index, offline.Message))
	}
}

// Keep event_id byte-for-byte compatible with existing delivery databases.
// The extra identity is scoped by the full number when the output binds the
// account, so phone index 0 and a reordered server account refer to one SMS.
func smsMonitorEvent(index int, message arcl.OnlineMessage) monitorEvent {
	sender, text := smsContent(message)
	return monitorEvent{Type: "sms", AccountIndex: index, Sender: sender, Text: text,
		EventID: messageEventID(index, message), messageFingerprint: messageEventID(0, message)}
}

func (event monitorEvent) withAccount(account string) monitorEvent {
	event.Account = account
	if event.Type == "sms" && event.messageFingerprint != "" && account != "" {
		digest := sha256.Sum256([]byte("rindt-sms-v1\x00" + account + "\x00" + event.messageFingerprint))
		event.MessageKey = fmt.Sprintf("v1:%x", digest)
	}
	return event
}

func messageEventID(index int, message arcl.OnlineMessage) string {
	hash := sha256.New()
	fmt.Fprintf(hash, "%d\x00%s\x00", index, message.Body)
	keys := make([]string, 0, len(message.Metadata))
	for key := range message.Metadata {
		keys = append(keys, key)
	}
	sort.Strings(keys)
	for _, key := range keys {
		fmt.Fprintf(hash, "%s\x00%s\x00", key, message.Metadata[key])
	}
	return fmt.Sprintf("%x", hash.Sum(nil))
}

func firstMetadata(values map[string]string, keys ...string) string {
	for _, key := range keys {
		if value := values[key]; value != "" {
			return value
		}
	}
	for _, key := range keys {
		for candidate, value := range values {
			if value != "" && strings.EqualFold(candidate, key) {
				return value
			}
		}
	}
	return ""
}

func smsContent(message arcl.OnlineMessage) (string, string) {
	sender := firstMetadata(message.Metadata,
		"Sip.Message.From", "MtcSmgwMessageFromKey", "from", "sender", "peer", "userId", "fromUri", "peerUri",
	)
	text := firstMetadata(message.Metadata, "MtcSmgwMessageKey", "message", "text", "body")
	if payloadSender, payloadText, ok := decodeSMSPayload(message.Body); ok {
		if sender == "" {
			sender = payloadSender
		}
		if text == "" {
			text = payloadText
		}
	} else if text == "" {
		text = message.Body
	}
	if sender == "" || text == "" {
		for _, value := range message.Metadata {
			payloadSender, payloadText, ok := decodeSMSPayload(value)
			if !ok {
				continue
			}
			if sender == "" {
				sender = payloadSender
			}
			if text == "" {
				text = payloadText
			}
		}
	}
	return normalizeSender(sender), text
}

func decodeSMSPayload(value string) (string, string, bool) {
	var payload map[string]any
	if !json.Valid([]byte(value)) || json.Unmarshal([]byte(value), &payload) != nil {
		return "", "", false
	}
	values := make(map[string]string, len(payload))
	for key, item := range payload {
		if text, ok := item.(string); ok {
			values[key] = text
		}
	}
	sender := firstMetadata(values, "MtcSmgwMessageFromKey", "from", "sender", "peer", "userId")
	text := firstMetadata(values, "MtcSmgwMessageKey", "message", "text", "body")
	return sender, text, sender != "" || text != ""
}

func normalizeSender(value string) string {
	value = strings.TrimSpace(value)
	value = strings.Trim(value, "<>\"")
	lower := strings.ToLower(value)
	for _, prefix := range []string{"sip:", "sips:", "tel:"} {
		if strings.HasPrefix(lower, prefix) {
			value = value[len(prefix):]
			break
		}
	}
	if separator := strings.IndexAny(value, "@;"); separator >= 0 {
		value = value[:separator]
	}
	return strings.TrimSpace(value)
}

func accountNumber(account arcl.Account) string {
	if number := strings.TrimSpace(account.E164); number != "" {
		if strings.HasPrefix(number, "+") {
			return number
		}
		return "+" + number
	}
	return "+" + strings.TrimPrefix(strings.TrimSpace(account.CountryCode), "+") + strings.TrimSpace(account.Mobile)
}

func publicError(err error) string {
	text := err.Error()
	for _, marker := range []string{"token", "password", "session="} {
		if strings.Contains(strings.ToLower(text), marker) {
			return "account connection failed"
		}
	}
	return text
}

func connectRouter(conn *arcl.TLSConn, routerID uint32) (uint32, uint32, bool, error) {
	for attempt := 0; attempt < 2; attempt++ {
		callID, err := conn.WriteRPC(arcl.CmdConnect1, "Router", arcl.EncodeConnect1(0, conn.PeerID(), routerID))
		if err != nil {
			return 0, 0, false, err
		}
		reply, err := conn.ReadRPC(callID, 4*time.Second)
		if err != nil {
			return 0, 0, false, fmt.Errorf("clientConnect1: %w", err)
		}
		selected, ok, err := arcl.DecodeConnect1Response(reply)
		if err != nil {
			return 0, 0, false, fmt.Errorf("decode clientConnect1: %w", err)
		}
		if ok {
			return selected, routerID, true, nil
		}
		hint, found := arcl.DecodeRouterHint(reply)
		if !found || hint == routerID {
			return 0, 0, false, nil
		}
		log.Printf("switching Router backend")
		routerID = hint
	}
	return 0, 0, false, nil
}

func connectEndpoint(conn *arcl.TLSConn, clientID, routerID, endpoint uint32) (arcl.Connect2Response, error) {
	arguments := (arcl.Connect2Request{
		ClientID:    clientID,
		RefClientID: conn.PeerID(),
		RouterID:    routerID,
		RefRouterID: endpoint,
	}).MarshalArguments()
	callID, err := conn.WriteRPC("clientConnect2.RouterClient.Common", "Router", arguments)
	if err != nil {
		return arcl.Connect2Response{}, err
	}
	body, err := conn.ReadRPC(callID, 5*time.Second)
	if err != nil {
		return arcl.Connect2Response{}, err
	}
	response, err := arcl.DecodeConnect2Response(body)
	if err != nil {
		return arcl.Connect2Response{}, err
	}
	if !response.Success {
		return arcl.Connect2Response{}, fmt.Errorf("clientConnect2 rejected: %s", response.Reason)
	}
	return response, nil
}

func dialOtherRouter(endpoint, caPath string, primaryRouter uint32) (*arcl.TLSConn, uint32, uint32, error) {
	return dialOtherRouterContext(context.Background(), endpoint, caPath, primaryRouter)
}

func dialOtherRouterContext(ctx context.Context, endpoint, caPath string, primaryRouter uint32) (*arcl.TLSConn, uint32, uint32, error) {
	candidates := make([]string, 0, len(arcl.DefaultRouterEndpoints)+1)
	for _, candidate := range arcl.DefaultRouterEndpoints {
		if candidate != endpoint {
			candidates = append(candidates, candidate)
		}
	}
	candidates = append(candidates, endpoint)
	requested := uint32(30682)
	if primaryRouter == requested {
		requested = 30692
	}
	for attempt := 0; attempt < 6; attempt++ {
		candidate := candidates[attempt%len(candidates)]
		if err := ctx.Err(); err != nil {
			return nil, 0, 0, err
		}
		conn, err := arcl.DialTLSContext(ctx, candidate, caPath, 8*time.Second)
		if err != nil {
			continue
		}
		stopCancel := context.AfterFunc(ctx, func() { _ = conn.Abort() })
		clientID, routerID, ok, err := connectRouter(conn, requested)
		stopCancel()
		if err != nil || !ok || routerID == primaryRouter || ctx.Err() != nil {
			conn.Abort()
			continue
		}
		log.Printf("secondary Router connected")
		return conn, clientID, routerID, nil
	}
	return nil, 0, 0, fmt.Errorf("could not connect second Router backend distinct from %d", primaryRouter)
}

func waitForSwapResponse(index int, session *arcl.SwapSession, requestID uint32, emit func(monitorEvent), timeout time.Duration) ([]byte, error) {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		if response, ok := session.TakeResponse(requestID); ok {
			if response.Status != 0 {
				return nil, fmt.Errorf("inner RPC status %d", response.Status)
			}
			return response.Body, nil
		}
		result, err := session.Exchange(minDuration(5*time.Second, time.Until(deadline)))
		if err != nil {
			if isTimeout(err) {
				continue
			}
			return nil, err
		}
		for _, request := range result.Requests {
			handleMonitorRequest(index, session, request, emit)
		}
		emitOfflineMessages(index, result.Offline, emit)
	}
	return nil, os.ErrDeadlineExceeded
}

type mediaAudioStream interface {
	ReadContentDirectPCM(time.Duration) (arcl.ContentDirectFrame, error)
	WriteContentDirectPCM(*arcl.RTPPacketizer, []byte) error
	KeepAlive() error
	MediaStats() arcl.MediaStats
}

type callMedia struct {
	index           int
	endpointStream  *arcl.VirtualStream
	lastKeepAlive   time.Time
	primary         *arcl.TLSConn
	secondary       *arcl.TLSConn
	primaryClient   uint32
	secondaryClient uint32
	primaryRouter   uint32
	secondaryRouter uint32
	stream          mediaAudioStream
}

func (media *callMedia) connect(request arcl.SwapRequest) error {
	if media.stream != nil {
		return nil
	}
	event, err := arcl.DecodeCallEvent(request.Arguments)
	if err != nil {
		return fmt.Errorf("decode %s: %w", request.Command, err)
	}
	return media.connectFields(event.Fields)
}

func (media *callMedia) connectFields(fields map[string]string) error {
	if media.stream != nil {
		return nil
	}
	started := time.Now()
	endpointValue := fields["endpoint"]
	endpointKey, contentKey := "endpoint", "content"
	if endpointValue == "" {
		endpointValue = fields["calleeEp"]
		endpointKey = "calleeEp"
	}
	content := fields["content"]
	if content == "" {
		content = fields["rtpGateway.cp"]
		contentKey = "rtpGateway.cp"
	}
	if endpointValue == "" || content == "" {
		return errors.New("call event is missing Endpoint media routing")
	}
	endpoint, err := arcl.ParseArcRoute(endpointValue)
	if err != nil {
		return err
	}
	log.Printf("account %d: media connect starting endpoint_key=%s content_key=%s endpoint_host=%d endpoint_peer=%d", media.index, endpointKey, contentKey, endpoint.Host, endpoint.Peer)
	endpointStream, err := media.secondary.BeginMediaVirtualStream(media.primary, endpoint.Host, endpoint.Peer)
	if err != nil {
		return fmt.Errorf("begin Endpoint stream: %w", err)
	}
	media.traceStream(endpointStream, "Endpoint")
	if _, err := connectEndpoint(media.primary, media.primaryClient, media.primaryRouter, uint32(endpoint.Host)); err != nil {
		return fmt.Errorf("primary Endpoint clientConnect2: %w", err)
	}
	if _, err := connectEndpoint(media.secondary, media.secondaryClient, media.secondaryRouter, uint32(endpoint.Host)); err != nil {
		return fmt.Errorf("secondary Endpoint clientConnect2: %w", err)
	}
	if err := endpointStream.Establish(5 * time.Second); err != nil {
		return fmt.Errorf("open Endpoint stream: %w", err)
	}
	log.Printf("account %d: Endpoint stream established elapsed=%s", media.index, time.Since(started).Round(time.Millisecond))
	arcPort, err := arcl.NewArcPort()
	if err != nil {
		return err
	}
	arguments, err := arcl.EncodeEndpointConnect(content, arcPort)
	if err != nil {
		return err
	}
	body, err := endpointStream.Call(arcl.CmdConnectEndpoint, endpoint.OID, arguments, "", "", 8*time.Second)
	if err != nil {
		return fmt.Errorf("connect Endpoint: %w", err)
	}
	connected, err := arcl.DecodeEndpointConnectResponse(body)
	if err != nil {
		return err
	}
	direct := connected.DirectContent
	log.Printf("account %d: Endpoint connected elapsed=%s response_bytes=%d arc_port=%d mpath_factor_present=%v direct_host=%d direct_peer=%d", media.index, time.Since(started).Round(time.Millisecond), len(body), arcPort, connected.MPathFactor != "", direct.Host, direct.Peer)
	directStream, err := media.secondary.BeginMediaVirtualStream(media.primary, direct.Host, direct.Peer)
	if err != nil {
		return fmt.Errorf("begin ContentDirect stream: %w", err)
	}
	media.traceStream(directStream, "ContentDirect")
	if _, err := connectEndpoint(media.primary, media.primaryClient, media.primaryRouter, uint32(direct.Host)); err != nil {
		return fmt.Errorf("primary ContentDirect clientConnect2: %w", err)
	}
	if _, err := connectEndpoint(media.secondary, media.secondaryClient, media.secondaryRouter, uint32(direct.Host)); err != nil {
		return fmt.Errorf("secondary ContentDirect clientConnect2: %w", err)
	}
	if err := directStream.Establish(5 * time.Second); err != nil {
		return fmt.Errorf("open ContentDirect stream: %w", err)
	}
	arguments, err = arcl.EncodeContentDirectConnect(endpoint.Raw)
	if err != nil {
		return err
	}
	body, err = directStream.Call(arcl.CmdConnectContentDirect, direct.OID, arguments, "", "", 8*time.Second)
	if err != nil {
		return fmt.Errorf("connect ContentDirect: %w", err)
	}
	if err := arcl.DecodeContentDirectConnectResponse(body); err != nil {
		return err
	}
	media.endpointStream = endpointStream
	media.stream = directStream
	log.Printf("account %d: ContentDirect media connected elapsed=%s response_bytes=%d", media.index, time.Since(started).Round(time.Millisecond), len(body))
	return nil
}

func (media *callMedia) traceStream(stream *arcl.VirtualStream, name string) {
	if verboseEnabled() {
		stream.SetTrace(func(format string, args ...any) {
			log.Printf("account %d: %s media: "+format, append([]any{media.index, name}, args...)...)
		})
	}
}

func verboseEnabled() bool {
	return os.Getenv("JOCHEN_VERBOSE") != "" || os.Getenv("JUSTCALL_VERBOSE") != ""
}

func waitForTalking(session *arcl.SwapSession, media *callMedia, timeout time.Duration) error {
	deadline := time.Now().Add(timeout)
	for time.Now().Before(deadline) {
		result, err := session.Exchange(minDuration(5*time.Second, time.Until(deadline)))
		if err != nil {
			if isTimeout(err) {
				continue
			}
			return err
		}
		for _, request := range result.Requests {
			fmt.Printf("call event %s\n", request.Command)
			if request.Command == "onInformed.CallClientEx.CallEx" && media.stream == nil {
				if err := media.connect(request); err != nil {
					return err
				}
			}
			body := []byte{0, 1, 0, 0, 0, 0}
			if request.Command == "onAccepted.CallClientEx.CallEx" {
				body = append(body, 0, 0, 0, 0)
			}
			session.Respond(request.ID, 0, body)
			if request.Command == "onAccepted.CallClientEx.CallEx" {
				if _, err := session.Exchange(minDuration(100*time.Millisecond, time.Until(deadline))); err != nil && !isTimeout(err) {
					return err
				}
				return nil
			}
		}
	}
	return errors.New("call did not reach Talking")
}

func minDuration(a, b time.Duration) time.Duration {
	if a < b {
		return a
	}
	return b
}

func isTimeout(err error) bool {
	var timeout interface{ Timeout() bool }
	return errors.As(err, &timeout) && timeout.Timeout()
}

func looksError(msg []byte) bool {
	code := statusOf(msg)
	return code == "0012" || code == "0013"
}

func statusOf(msg []byte) string {
	if len(msg) < 4 {
		return "none"
	}
	return fmt.Sprintf("%02x%02x", msg[len(msg)-2], msg[len(msg)-1])
}

func min(a, b int) int {
	if a < b {
		return a
	}
	return b
}

func fatal(err error) {
	fmt.Fprintln(os.Stderr, err)
	os.Exit(1)
}
