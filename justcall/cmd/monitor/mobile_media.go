package main

import (
	"context"
	"errors"
	"fmt"
	"log"
	"strconv"
	"sync"
	"time"

	"github.com/iebb/justcall/arcl"
)

const mobileMediaSetupTimeout = 15 * time.Second

// mobileMediaConfig deliberately contains no account credentials or account
// session IDs. Jochen retains CallEx signaling while this client opens only
// the provider's Router and media transports.
type mobileMediaConfig struct {
	CAPath           string            `json:"ca_path"`
	Account          string            `json:"account"`
	CallID           string            `json:"call_id"`
	MediaRevision    int               `json:"media_revision"`
	MediaFields      map[string]string `json:"media_fields"`
	CodecPayloadType int               `json:"codec_payload_type"`
	Accepted         bool              `json:"accepted"`
}

func (config mobileMediaConfig) validate() error {
	callID, err := strconv.ParseUint(config.CallID, 10, 64)
	if err != nil || callID == 0 || strconv.FormatUint(callID, 10) != config.CallID ||
		config.CAPath == "" || !isE164(config.Account) || config.MediaRevision <= 0 {
		return errors.New("invalid mobile media session")
	}
	if config.CodecPayloadType != int(arcl.CodecPCMA) && config.CodecPayloadType != int(arcl.CodecG729) {
		return errors.New("unsupported mobile media codec")
	}
	if _, err := arcl.ParseArcRoute(config.MediaFields["endpoint"]); err != nil || config.MediaFields["content"] == "" {
		return errors.New("invalid mobile media route")
	}
	return nil
}

type mobileMediaConnector func(context.Context, mobileMediaConfig) (callMedia, func(), error)

// runMobileMedia owns both Router connections. In particular, returning an
// error means they are already closed, so its caller can safely notify Swift
// that a server relay fallback may begin.
func runMobileMedia(ctx context.Context, config mobileMediaConfig, commands <-chan monitorCommand, emit func(monitorEvent), connect mobileMediaConnector) error {
	setupContext, cancelSetup := context.WithTimeout(ctx, mobileMediaSetupTimeout)
	media, closeTransport, err := connect(setupContext, config)
	setupError := setupContext.Err()
	cancelSetup()
	if closeTransport == nil {
		closeTransport = func() {}
	}
	// A timeout callback may already be closing the transport. The connector's
	// close function waits for that same close operation to finish.
	defer closeTransport()
	if err != nil {
		return err
	}
	if setupError != nil {
		return setupError
	}
	if err := ctx.Err(); err != nil {
		return err
	}
	stopCancel := context.AfterFunc(ctx, closeTransport)
	defer stopCancel()
	callID, _ := strconv.ParseUint(config.CallID, 10, 64)
	controller := &callController{
		active: &activeCall{
			callID: callID, mode: "bridge", accepted: config.Accepted,
			media: media, audioCodec: arcl.AudioCodec(config.CodecPayloadType),
			startedAt: time.Now(), mediaConnectedAt: time.Now(),
		},
		emit: func(event monitorEvent) {
			// Local media errors must not end the server's CallEx session. The
			// caller reports a single failure after closing these connections.
			if event.Type == "call_audio" {
				event.Account = config.Account
				event.MediaRevision = config.MediaRevision
				emit(event)
			}
		},
	}
	log.Printf("mobile media path=direct_mobile state=ready revision=%d", config.MediaRevision)
	emit(monitorEvent{
		Type: "media_state", State: "ready", Account: config.Account,
		CallID: config.CallID, MediaRevision: config.MediaRevision,
		MediaMode: directMobileMediaMode,
	})
	ticker := time.NewTicker(activeCallInterval)
	defer ticker.Stop()
	primaryHealth := mobileRouterHealth{lastProbe: time.Now()}
	secondaryHealth := mobileRouterHealth{lastProbe: time.Now()}
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case command, ok := <-commands:
			if !ok {
				return context.Canceled
			}
			applyMobileMediaCommand(controller, config, command)
		case <-ticker.C:
			// Virtual media keepalives write only the secondary transport.
			// There is no account swap polling on either media-only Router.
			// Reuse the existing Router health RPC with short reply polls so
			// two network round trips do not stall the audio loop.
			if media.primary != nil {
				if err := primaryHealth.poll(media.primary, time.Now()); err != nil {
					return fmt.Errorf("primary media Router: %w", err)
				}
			}
			if media.secondary != nil {
				if err := secondaryHealth.poll(media.secondary, time.Now()); err != nil {
					return fmt.Errorf("secondary media Router: %w", err)
				}
			}
			// CallEx/account renewal is intentionally absent. Only the media
			// transport, RTP and paced silence run on the phone.
			controller.pollMedia()
		}
		if controller.active == nil {
			return errors.New("mobile media transport closed")
		}
		if err := controller.err(); err != nil {
			return err
		}
	}
}

func applyMobileMediaCommand(controller *callController, config mobileMediaConfig, command monitorCommand) {
	if command.CallID != config.CallID || command.MediaRevision != config.MediaRevision || controller.active == nil {
		return
	}
	switch command.Type {
	case "call_media_accept":
		if !controller.active.accepted {
			controller.active.accepted = true
			controller.active.startedAt = time.Now()
		}
	case "call_audio", "call_dtmf":
		controller.processCommand(command)
	}
}

func connectMobileMedia(ctx context.Context, config mobileMediaConfig) (callMedia, func(), error) {
	media := callMedia{}
	var once sync.Once
	closeTransport := func() {
		once.Do(func() {
			if media.primary != nil {
				_ = media.primary.Abort()
			}
			if media.secondary != nil {
				_ = media.secondary.Abort()
			}
		})
	}
	// Do not capture a partially filled media struct in a cancellation callback:
	// each successful dial gets its own callback before the next blocking step.
	var stopPrimary, stopSecondary func() bool
	defer func() {
		if stopPrimary != nil {
			stopPrimary()
		}
		if stopSecondary != nil {
			stopSecondary()
		}
	}()
	endpoint := arcl.DefaultRouterEndpoints[0]
	primary, err := arcl.DialTLSContext(ctx, endpoint, config.CAPath, 8*time.Second)
	if err != nil {
		return media, closeTransport, err
	}
	media.primary = primary
	stopPrimary = context.AfterFunc(ctx, func() { _ = primary.Abort() })
	var ok bool
	media.primaryClient, media.primaryRouter, ok, err = connectRouter(primary, arcl.DefaultRouterID)
	if err != nil || !ok {
		if err == nil {
			err = errors.New("media Router rejected connection")
		}
		return media, closeTransport, err
	}
	secondary, clientID, routerID, err := dialMediaSecondary(ctx, endpoint, config.CAPath, media.primaryRouter)
	if err != nil {
		return media, closeTransport, err
	}
	media.secondary = secondary
	media.secondaryClient, media.secondaryRouter = clientID, routerID
	stopSecondary = context.AfterFunc(ctx, func() { _ = secondary.Abort() })
	if err := ctx.Err(); err != nil {
		return media, closeTransport, err
	}
	if err := media.connectFields(config.MediaFields); err != nil {
		return media, closeTransport, err
	}
	return media, closeTransport, ctx.Err()
}

func dialMediaSecondary(ctx context.Context, endpoint, caPath string, primaryRouter uint32) (*arcl.TLSConn, uint32, uint32, error) {
	candidates := make([]string, 0, len(arcl.DefaultRouterEndpoints)+1)
	for _, candidate := range arcl.DefaultRouterEndpoints {
		if candidate != endpoint {
			candidates = append(candidates, candidate)
		}
	}
	candidates = append(candidates, endpoint)
	requested := uint32(30682)
	if requested == primaryRouter {
		requested = 30692
	}
	for attempt := 0; attempt < 6 && ctx.Err() == nil; attempt++ {
		conn, err := arcl.DialTLSContext(ctx, candidates[attempt%len(candidates)], caPath, 8*time.Second)
		if err != nil {
			continue
		}
		stopCancel := context.AfterFunc(ctx, func() { _ = conn.Abort() })
		clientID, routerID, ok, err := connectRouter(conn, requested)
		stopCancel()
		if err != nil || !ok || routerID == primaryRouter || ctx.Err() != nil {
			_ = conn.Abort()
			continue
		}
		return conn, clientID, routerID, nil
	}
	if err := ctx.Err(); err != nil {
		return nil, 0, 0, err
	}
	return nil, 0, 0, fmt.Errorf("could not connect media Router distinct from %d", primaryRouter)
}

// A replacement revision waits until the previous session has returned from
// runMobileMedia (and therefore closed both Router connections). RindtStop is
// asynchronous, so cancellation alone would not provide this ordering.
type mobileMediaLease struct {
	ctx      context.Context
	cancel   context.CancelFunc
	previous <-chan struct{}
	done     chan struct{}
	revision int
}

type mobileMediaCoordinator struct {
	mu     sync.Mutex
	active map[string]*mobileMediaLease
}

func (coordinator *mobileMediaCoordinator) acquire(ctx context.Context, config mobileMediaConfig) (*mobileMediaLease, error) {
	coordinator.mu.Lock()
	defer coordinator.mu.Unlock()
	if coordinator.active == nil {
		coordinator.active = make(map[string]*mobileMediaLease)
	}
	key := config.Account + ":" + config.CallID
	previous := coordinator.active[key]
	if previous != nil && config.MediaRevision <= previous.revision {
		return nil, errors.New("mobile media revision is already active")
	}
	ctx, cancel := context.WithCancel(ctx)
	lease := &mobileMediaLease{ctx: ctx, cancel: cancel, done: make(chan struct{}), revision: config.MediaRevision}
	if previous != nil {
		previous.cancel()
		lease.previous = previous.done
	}
	coordinator.active[key] = lease
	return lease, nil
}

func (coordinator *mobileMediaCoordinator) run(config mobileMediaConfig, lease *mobileMediaLease, commands <-chan monitorCommand, emit func(monitorEvent), connect mobileMediaConnector) {
	defer func() {
		lease.cancel()
		coordinator.mu.Lock()
		key := config.Account + ":" + config.CallID
		if coordinator.active[key] == lease {
			delete(coordinator.active, key)
		}
		close(lease.done)
		coordinator.mu.Unlock()
	}()
	if lease.previous != nil {
		// Even a superseded waiter must retain the close-ordering chain for
		// the next revision. Returning on cancellation would let it overtake
		// an earlier transport that is still closing.
		<-lease.previous
	}
	if lease.ctx.Err() != nil {
		return
	}
	err := runMobileMedia(lease.ctx, config, commands, emit, connect)
	if err != nil && lease.ctx.Err() == nil {
		log.Printf("mobile media path=direct_mobile state=failed revision=%d: %v", config.MediaRevision, publicError(err))
		emit(monitorEvent{
			Type: "media_state", State: "failed", Account: config.Account,
			CallID: config.CallID, MediaRevision: config.MediaRevision,
			MediaMode: directMobileMediaMode, Error: "mobile_media_connection_failed",
		})
	}
}
