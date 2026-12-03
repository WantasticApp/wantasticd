package agent

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"wantastic-agent/internal/auth"
	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device"
	wgdevice "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/diaglog"
	modemPkg "wantastic-agent/internal/modem"
	"wantastic-agent/internal/platform/budget"
	"wantastic-agent/internal/wusp"
	"wantastic-agent/internal/wusp/platforms"
)

// tunnelDialer is implemented by transports that can reach addresses inside
// the tunnel (the device: through the userspace netstack when there is no
// system TUN). Controller-supplied transfer URLs may point into the tunnel.
type tunnelDialer interface {
	DialContext(ctx context.Context, network, address string) (net.Conn, error)
}

type uspTransport interface {
	SendWUSPToServer([]byte) error
	// IsServerConnected reports whether there is an active WireGuard handshake
	// with the server peer. Used to gate OnBoardRequest sending so we don't
	// fire into the void before the tunnel is up.
	IsServerConnected() bool
}

// uspInitPending / uspInitReady are the two init-state values stored in
// uspRuntime.initState via atomic load/store.
const (
	uspInitPending int32 = 0
	uspInitReady   int32 = 1

	uspWarmupAnnounceGrace       = 3 * time.Second
	uspWarmupReannounceTimeout   = 5 * time.Second
	uspDataModelCacheRefresh     = 60 * time.Second
	wuspControlFragmentPaceEvery = 16
	wuspControlFragmentPaceDelay = time.Millisecond
	wuspControlReplayTTL         = 2 * time.Minute
	wuspControlReplayMaxEntries  = 256
	// Read replies are kept briefly so a controller that lost one fragment of
	// a large Get can ask for just that fragment (wusp.MetadataKeyResendFragments)
	// instead of waiting out its deadline and asking for everything again.
	// They are kept compressed and pre-fragmented, and bounded in total so a
	// small router never holds more than a few hundred KiB for this.
	wuspReadReplayTTL         = 30 * time.Second
	wuspReadReplayMaxBytes    = 2 << 20
	wuspReadReplayMaxReply    = 512 << 10
	wuspReadReplayMissMessage = "read replay unavailable"
)

type uspControlReplayKey struct {
	peer     string
	request  uint64
	sequence uint64
}

type uspControlReplayEntry struct {
	fingerprint [sha256.Size]byte
	// frames is the reply exactly as first sent: replaying the same frames
	// keeps fragment indices stable, so a controller can combine fragments
	// from both sends.
	frames    [][]byte
	bytes     int
	read      bool
	ready     chan struct{}
	expiresAt time.Time
}

type uspControlReplayTicket struct {
	key         uspControlReplayKey
	fingerprint [sha256.Size]byte
}

type uspRuntime struct {
	ctx                    context.Context
	cancel                 context.CancelFunc
	transport              uspTransport
	agent                  *wusp.USPAgent
	dataModelCache         *persistentDataModelCache
	rawBackend             wusp.DataBackend
	networkSpeed           *networkSpeedManager
	controllerPublicKeyHex string
	deviceID               string
	softwareVersion        string
	httpClient             *http.Client
	transferDir            string
	// transferRoot confines every local path an Upload or Download reads or
	// writes; empty (the daemon) leaves them unconfined. Inside the macOS
	// App Store app extension it is the App Group state directory
	// (guideline 2.5.2: no reading or writing outside the container).
	transferRoot string
	stats        uspRuntimeStats

	nextID  atomic.Uint64
	pending sync.Map // map[uint64]chan wusp.USPAgentResponse
	streams sync.Map // map[uint64]*uspTransferSession

	controlReplayMu sync.Mutex
	controlReplay   map[uspControlReplayKey]*uspControlReplayEntry

	// Initialization state machine.
	initState  atomic.Int32
	initReady  chan struct{} // closed once initState == uspInitReady
	warmupDone chan struct{} // closed after initial live cellular collection
}

type USPRuntimeStats struct {
	InboundFrames              uint64
	InboundBytes               uint64
	InboundRequests            uint64
	InboundResponses           uint64
	UnauthorizedRequests       uint64
	OutboundResponses          uint64
	ControlResponseReplays     uint64
	ResponseFragmentsSent      uint64
	FragmentedResponses        uint64
	TransferFramesSent         uint64
	TransferFrameBytesSent     uint64
	TransferFramesReceived     uint64
	TransferFrameBytesReceived uint64
	TransferSessionsStarted    uint64
	TransferSessionsCompleted  uint64
	TransferSessionsAborted    uint64
	TransferAckTimeouts        uint64
	TransferChunkResends       uint64
	TransferUnknownSessions    uint64
	TransferPayloadBytes       uint64
	TransferDurationTotal      time.Duration
	TransferDurationMax        time.Duration
}

type uspRuntimeStats struct {
	inboundFrames              atomic.Uint64
	inboundBytes               atomic.Uint64
	inboundRequests            atomic.Uint64
	inboundResponses           atomic.Uint64
	unauthorizedRequests       atomic.Uint64
	outboundResponses          atomic.Uint64
	controlResponseReplays     atomic.Uint64
	responseFragmentsSent      atomic.Uint64
	fragmentedResponses        atomic.Uint64
	transferFramesSent         atomic.Uint64
	transferFrameBytesSent     atomic.Uint64
	transferFramesReceived     atomic.Uint64
	transferFrameBytesReceived atomic.Uint64
	transferSessionsStarted    atomic.Uint64
	transferSessionsCompleted  atomic.Uint64
	transferSessionsAborted    atomic.Uint64
	transferAckTimeouts        atomic.Uint64
	transferChunkResends       atomic.Uint64
	transferUnknownSessions    atomic.Uint64
	transferPayloadBytes       atomic.Uint64
	transferDurationNS         atomic.Uint64
	transferDurationMaxNS      atomic.Uint64
}

func (r *uspRuntime) StatsSnapshot() USPRuntimeStats {
	if r == nil {
		return USPRuntimeStats{}
	}
	return USPRuntimeStats{
		InboundFrames:              r.stats.inboundFrames.Load(),
		InboundBytes:               r.stats.inboundBytes.Load(),
		InboundRequests:            r.stats.inboundRequests.Load(),
		InboundResponses:           r.stats.inboundResponses.Load(),
		UnauthorizedRequests:       r.stats.unauthorizedRequests.Load(),
		OutboundResponses:          r.stats.outboundResponses.Load(),
		ControlResponseReplays:     r.stats.controlResponseReplays.Load(),
		ResponseFragmentsSent:      r.stats.responseFragmentsSent.Load(),
		FragmentedResponses:        r.stats.fragmentedResponses.Load(),
		TransferFramesSent:         r.stats.transferFramesSent.Load(),
		TransferFrameBytesSent:     r.stats.transferFrameBytesSent.Load(),
		TransferFramesReceived:     r.stats.transferFramesReceived.Load(),
		TransferFrameBytesReceived: r.stats.transferFrameBytesReceived.Load(),
		TransferSessionsStarted:    r.stats.transferSessionsStarted.Load(),
		TransferSessionsCompleted:  r.stats.transferSessionsCompleted.Load(),
		TransferSessionsAborted:    r.stats.transferSessionsAborted.Load(),
		TransferAckTimeouts:        r.stats.transferAckTimeouts.Load(),
		TransferChunkResends:       r.stats.transferChunkResends.Load(),
		TransferUnknownSessions:    r.stats.transferUnknownSessions.Load(),
		TransferPayloadBytes:       r.stats.transferPayloadBytes.Load(),
		TransferDurationTotal:      time.Duration(r.stats.transferDurationNS.Load()),
		TransferDurationMax:        time.Duration(r.stats.transferDurationMaxNS.Load()),
	}
}

func (r *uspRuntime) recordTransferDuration(duration time.Duration) {
	if r == nil || duration <= 0 {
		return
	}
	value := uint64(duration)
	r.stats.transferDurationNS.Add(value)
	observeUSPUint64Max(&r.stats.transferDurationMaxNS, value)
}

func (r *uspRuntime) recordTransferSessionStart() {
	if r == nil {
		return
	}
	r.stats.transferSessionsStarted.Add(1)
}

func (r *uspRuntime) recordTransferSessionComplete(session *uspTransferSession) {
	if r == nil || session == nil {
		return
	}
	r.stats.transferSessionsCompleted.Add(1)
	r.stats.transferPayloadBytes.Add(uint64(maxInt64(session.transferred, 0)))
	r.recordTransferDuration(time.Since(session.startedAt))
	log.Printf("[USP] transfer session completed: peer=%s session=%d method=%s bytes=%d duration=%s",
		session.peerPublicKeyHex, session.id, session.method.String(), session.transferred, time.Since(session.startedAt))
}

func (r *uspRuntime) recordTransferSessionAbort(session *uspTransferSession, err error) {
	if r == nil || session == nil {
		return
	}
	r.stats.transferSessionsAborted.Add(1)
	r.recordTransferDuration(time.Since(session.startedAt))
	if err != nil {
		log.Printf("[USP] transfer session aborted: peer=%s session=%d method=%s bytes=%d duration=%s err=%v",
			session.peerPublicKeyHex, session.id, session.method.String(), session.transferred, time.Since(session.startedAt), err)
		return
	}
	log.Printf("[USP] transfer session aborted: peer=%s session=%d method=%s bytes=%d duration=%s",
		session.peerPublicKeyHex, session.id, session.method.String(), session.transferred, time.Since(session.startedAt))
}

func observeUSPUint64Max(target *atomic.Uint64, value uint64) {
	if target == nil {
		return
	}
	for {
		current := target.Load()
		if value <= current {
			return
		}
		if target.CompareAndSwap(current, value) {
			return
		}
	}
}

func newUSPRuntime(cfg *config.Config, transport uspTransport, softwareVersion string) (*uspRuntime, error) {
	if cfg == nil {
		log.Printf("[USP] WUSP disabled: no configuration provided")
		return nil, nil
	}

	controllerPublicKeyHex, err := normalizeWGPublicKeyToHex(cfg.Server.PublicKey)
	if err != nil {
		return nil, err
	}
	if controllerPublicKeyHex == "" {
		return nil, fmt.Errorf("controller public key is required for WUSP")
	}

	wuspSerial := cfg.DeviceID
	if serial, serialErr := auth.PersistentSerialNumber(); serialErr == nil && strings.TrimSpace(serial) != "" {
		wuspSerial = strings.TrimSpace(serial)
	} else if serialErr != nil {
		log.Printf("[USP] persistent serial unavailable, using config device ID: %v", serialErr)
	}

	log.Printf("[USP] Runtime initializing: deviceID=%q serial=%q controllerKey=%q", cfg.DeviceID, wuspSerial, controllerPublicKeyHex)

	backendOptions := platforms.Options{}
	if cfg.OLT.Enable {
		// Proxy mode: this agent manages a remote FOS OLT over its goform
		// API instead of collecting the local host.
		backendOptions = platforms.Options{
			Kind:           platforms.KindOLT,
			OLTAPIURL:      cfg.OLT.URL,
			OLTAPIUser:     cfg.OLT.User,
			OLTAPIPassword: cfg.OLT.Password,
		}
	}
	// Inside the macOS app extension the collectors may not start
	// subprocesses.
	backendOptions.Embedded = device.Embedded()
	backend := platforms.NewBackend(backendOptions)
	telemetryBackend, networkSpeed := newTelemetryBackend(backend, device.Embedded(), auth.PersistentFilePath("network-speed.json"))
	if exit, ok := transport.(exitNodeController); ok {
		telemetryBackend = &exitNodeBackend{backend: telemetryBackend, exit: exit}
	}
	// v2: written with string paths. The v1 file used registry field IDs,
	// which shift whenever the model grows, so it is never read again.
	_ = os.Remove(auth.PersistentFilePath("wusp-datamodel.cache"))
	cachedBackend := newPersistentDataModelCache(telemetryBackend, dataModelCachePath(auth.PersistentFilePath("wusp-datamodel.v2.cache"), instanceTempDir(ramCacheDir)), uspDataModelCacheRefresh)
	if r, ok := backend.(interface {
		RefreshOLTPaths(context.Context, []string) (*wusp.Message, []string)
	}); ok {
		cachedBackend.onDemand = r.RefreshOLTPaths
	}
	runtimeCtx, runtimeCancel := context.WithCancel(context.Background())
	runtime := &uspRuntime{
		ctx:                    runtimeCtx,
		cancel:                 runtimeCancel,
		transport:              transport,
		dataModelCache:         cachedBackend,
		rawBackend:             backend,
		networkSpeed:           networkSpeed,
		controllerPublicKeyHex: controllerPublicKeyHex,
		deviceID:               wuspSerial,
		softwareVersion:        softwareVersion,
		httpClient:             newTransferHTTPClient(transport),
		transferDir:            instanceTempDir(filepath.Join(os.TempDir(), "wantastic-usp")),
		controlReplay:          make(map[uspControlReplayKey]*uspControlReplayEntry),
		initReady:              make(chan struct{}),
		warmupDone:             make(chan struct{}),
	}
	if device.Embedded() {
		runtime.transferRoot = auth.PersistentDir()
		runtime.transferDir = filepath.Join(runtime.transferRoot, "wusp-transfers")
	}
	runtime.agent = wusp.NewUSPAgent(wusp.USPAgentOptions{
		Collector:       cachedBackend,
		Setter:          cachedBackend,
		UploadHandler:   runtime.handleUpload,
		DownloadHandler: runtime.handleDownload,
		OperateHandler:  runtime.handleOperate,
		EventSender:     runtime, // uspRuntime implements wusp.USPEventSender
	})
	if controller, ok := backend.(interface {
		SetEasyMeshObserver(func(*wusp.Message))
	}); ok {
		controller.SetEasyMeshObserver(runtime.handleEasyMeshUpdate)
	}
	cachedBackend.SetChangeObserver(func(previous, current *wusp.Message) {
		go runtime.emitDataModelChanges(previous, current)
	})
	// The schema fill holds a generated value for every TR-181 parameter
	// (about 75 MB of heap); the iOS budget leaves it out and serves only
	// what the collectors report.
	if budget.Current().WUSPSchemaFill {
		if err := runtime.agent.Bootstrap(wusp.FillOptions{
			Profile:   wusp.FillProfileRealistic,
			DeviceID:  wuspSerial,
			Timestamp: time.Now().UTC(),
			Overwrite: true,
		}); err != nil {
			runtime.Close()
			return nil, err
		}
	}
	go func() {
		defer close(runtime.warmupDone)
		defer cachedBackend.Start(runtime.ctx)
		started := time.Now()
		// The RM520N-GL native AT bridge serializes a broad telemetry sweep and
		// can legitimately need more than 45 seconds. Do not announce WUSP with
		// an empty cellular cache merely because the modem is still collecting.
		warmCtx, cancel := context.WithTimeout(runtime.ctx, 2*time.Minute)
		defer cancel()
		log.Printf("[USP] DataModel warmup: starting live cellular collection")
		if err := cachedBackend.Warmup(warmCtx); err != nil {
			log.Printf("[USP] DataModel warmup: incomplete after %s: %v; continuing with available values", time.Since(started).Round(time.Millisecond), err)
			return
		}
		log.Printf("[USP] DataModel warmup: complete in %s", time.Since(started).Round(time.Millisecond))
		if !runtime.transport.IsServerConnected() {
			log.Printf("[USP] DataModel warmup: cache ready; controller re-announce deferred until tunnel is connected")
			return
		}
		announceCtx, announceCancel := context.WithTimeout(context.Background(), uspWarmupReannounceTimeout)
		defer announceCancel()
		if err := runtime.emitOnBoardRequest(announceCtx); err != nil {
			log.Printf("[USP] DataModel warmup: populated-cache re-announce failed: %v", err)
			return
		}
		log.Printf("[USP] DataModel warmup: re-announced OnBoardRequest with populated cache")
	}()
	// Override WUSP-specific fields with actual values (Bootstrap fills
	// them with synthetic path-derived placeholders).
	wuspOverrides := map[string]wusp.Value{
		"Device.WUSP.Enable":              wusp.Bool(true),
		"Device.WUSP.Status":              wusp.String("Active"),
		"Device.WUSP.ProtocolVersion":     wusp.String(wusp.WUSPModelVersion),
		"Device.WUSP.MaxControlPayload":   wusp.Uint(uint64(wusp.WUSPMaxDatagramPayload)),
		"Device.WUSP.TunnelOnly":          wusp.Bool(true),
		"Device.WUSP.ReliableControl":     wusp.Bool(true),
		"Device.WUSP.ControlCompression":  wusp.List(wusp.String("nested-message-lz4")),
		"Device.WUSP.TransferCompression": wusp.List(wusp.String("stream-chunk-lz4")),
	}
	for path, val := range wuspOverrides {
		if err := runtime.agent.Set(path, val); err != nil {
			log.Printf("[USP] WARNING: Set(%s) failed: %v", path, err)
		}
	}
	return runtime, nil
}

func (r *uspRuntime) HandlePeerPacket(peer *wgdevice.Peer, data []byte) {
	if peer == nil {
		return
	}
	peerHex := peer.PublicKeyHex()
	diaglog.Printf("[USP] HandlePeerPacket: peer=%s bytes=%d", peerHex, len(data))
	if err := r.handleFrameFromPeer(peerHex, data, func(frame []byte) error {
		diaglog.Printf("[USP] Sending WUSP response: peer=%s bytes=%d", peerHex, len(frame))
		return peer.SendWUSPDatagram(frame)
	}); err != nil {
		log.Printf("[USP] WUSP frame handling failed: peer=%s err=%v", peerHex, err)
	}
}

func replayableWUSPControlMethod(method wusp.USPAgentMethod) bool {
	if wusp.IsReadReplayMethod(method) {
		return true
	}
	switch method {
	case wusp.USPAgentMethodSet,
		wusp.USPAgentMethodAdd,
		wusp.USPAgentMethodDelete,
		wusp.USPAgentMethodOperate,
		wusp.USPAgentMethodNotify:
		return true
	default:
		return false
	}
}

func wuspControlRequestFingerprint(req wusp.USPAgentRequest) ([sha256.Size]byte, error) {
	semantic := req
	semantic.Metadata = wusp.CloneMetadata(req.Metadata)
	delete(semantic.Metadata, wusp.MetadataKeyResponseMaxControlPayload)
	// A resend asks for part of the same reply; it is the same request.
	delete(semantic.Metadata, wusp.MetadataKeyResendFragments)
	payload, err := wusp.EncodeUSPAgentRequest(semantic)
	if err != nil {
		return [sha256.Size]byte{}, err
	}
	return sha256.Sum256(payload), nil
}

func (r *uspRuntime) beginControlReplay(
	ctx context.Context,
	peerPublicKeyHex string,
	req wusp.USPAgentRequest,
) (*uspControlReplayTicket, [][]byte, error) {
	if r == nil || !replayableWUSPControlMethod(req.Method) {
		return nil, nil, nil
	}
	fingerprint, err := wuspControlRequestFingerprint(req)
	if err != nil {
		return nil, nil, fmt.Errorf("fingerprint WUSP request: %w", err)
	}
	sequence, _ := wusp.RequestSequence(req.Metadata)
	key := uspControlReplayKey{peer: peerPublicKeyHex, request: req.ID, sequence: sequence}

	r.controlReplayMu.Lock()
	if r.controlReplay == nil {
		r.controlReplay = make(map[uspControlReplayKey]*uspControlReplayEntry)
	}
	now := time.Now()
	for replayKey, entry := range r.controlReplay {
		if now.After(entry.expiresAt) {
			delete(r.controlReplay, replayKey)
		}
	}
	if entry := r.controlReplay[key]; entry != nil {
		if entry.fingerprint != fingerprint {
			r.controlReplayMu.Unlock()
			return nil, nil, fmt.Errorf("request identity %d/%d was reused with different action data", req.ID, sequence)
		}
		ready := entry.ready
		r.controlReplayMu.Unlock()
		select {
		case <-ready:
		case <-ctx.Done():
			return nil, nil, fmt.Errorf("wait for original request %d: %w", req.ID, ctx.Err())
		}
		r.controlReplayMu.Lock()
		entry = r.controlReplay[key]
		if entry == nil || len(entry.frames) == 0 {
			r.controlReplayMu.Unlock()
			if wusp.IsReadReplayMethod(req.Method) {
				return nil, nil, errReadReplayMiss
			}
			return nil, nil, fmt.Errorf("original request %d completed without a replayable response", req.ID)
		}
		frames := entry.frames
		r.controlReplayMu.Unlock()
		return nil, frames, nil
	}
	if _, resend := wusp.ResendFragments(req.Metadata); resend && wusp.IsReadReplayMethod(req.Method) {
		// The controller holds part of a reply this agent no longer keeps
		// (expired, evicted, or the agent restarted). A fresh reply could
		// differ, so never let it be mixed with the old fragments: say so,
		// and the controller asks again under a new request ID.
		r.controlReplayMu.Unlock()
		return nil, nil, errReadReplayMiss
	}
	if len(r.controlReplay) >= wuspControlReplayMaxEntries {
		var oldestKey uspControlReplayKey
		var oldestExpiry time.Time
		found := false
		for replayKey, entry := range r.controlReplay {
			if len(entry.frames) == 0 {
				continue
			}
			if !found || entry.expiresAt.Before(oldestExpiry) {
				oldestKey = replayKey
				oldestExpiry = entry.expiresAt
				found = true
			}
		}
		if !found {
			r.controlReplayMu.Unlock()
			return nil, nil, fmt.Errorf("reliable control queue is full")
		}
		delete(r.controlReplay, oldestKey)
	}
	r.controlReplay[key] = &uspControlReplayEntry{
		fingerprint: fingerprint,
		read:        wusp.IsReadReplayMethod(req.Method),
		ready:       make(chan struct{}),
		expiresAt:   now.Add(wuspControlReplayTTL),
	}
	r.controlReplayMu.Unlock()
	return &uspControlReplayTicket{key: key, fingerprint: fingerprint}, nil, nil
}

func (r *uspRuntime) completeControlReplay(ticket *uspControlReplayTicket, frames [][]byte) {
	if r == nil || ticket == nil || len(frames) == 0 {
		return
	}
	r.controlReplayMu.Lock()
	defer r.controlReplayMu.Unlock()
	entry := r.controlReplay[ticket.key]
	if entry == nil || entry.fingerprint != ticket.fingerprint || len(entry.frames) != 0 {
		return
	}
	size := 0
	for _, frame := range frames {
		size += len(frame)
	}
	if entry.read && size > wuspReadReplayMaxReply {
		// Too large to keep on a small device: a resend gets a miss and the
		// controller asks for a fresh reply.
		delete(r.controlReplay, ticket.key)
		close(entry.ready)
		return
	}
	entry.frames = frames
	entry.bytes = size
	ttl := wuspControlReplayTTL
	if entry.read {
		ttl = wuspReadReplayTTL
	}
	entry.expiresAt = time.Now().Add(ttl)
	close(entry.ready)
	if entry.read {
		r.trimReadReplayLocked(ticket.key)
	}
}

// trimReadReplayLocked evicts the oldest kept read replies until they fit
// wuspReadReplayMaxBytes. keep is never evicted. Caller holds controlReplayMu.
func (r *uspRuntime) trimReadReplayLocked(keep uspControlReplayKey) {
	for {
		total := 0
		var oldestKey uspControlReplayKey
		var oldest *uspControlReplayEntry
		for key, entry := range r.controlReplay {
			if !entry.read || len(entry.frames) == 0 {
				continue
			}
			total += entry.bytes
			if key != keep && (oldest == nil || entry.expiresAt.Before(oldest.expiresAt)) {
				oldestKey, oldest = key, entry
			}
		}
		if total <= wuspReadReplayMaxBytes || oldest == nil {
			return
		}
		delete(r.controlReplay, oldestKey)
	}
}

func (r *uspRuntime) abortControlReplay(ticket *uspControlReplayTicket) {
	if r == nil || ticket == nil {
		return
	}
	r.controlReplayMu.Lock()
	defer r.controlReplayMu.Unlock()
	entry := r.controlReplay[ticket.key]
	if entry == nil || entry.fingerprint != ticket.fingerprint || len(entry.frames) != 0 {
		return
	}
	delete(r.controlReplay, ticket.key)
	close(entry.ready)
}

func (r *uspRuntime) handleFrameFromPeer(peerPublicKeyHex string, data []byte, reply func([]byte) error) error {
	if r == nil || len(data) == 0 {
		return nil
	}
	r.stats.inboundFrames.Add(1)
	r.stats.inboundBytes.Add(uint64(len(data)))

	if streamFrame, err := wusp.DecodeUSPTransferStreamFrame(data); err == nil {
		r.stats.transferFramesReceived.Add(1)
		r.stats.transferFrameBytesReceived.Add(uint64(len(data)))
		diaglog.Printf("[USP] handleFrameFromPeer: stream frame from peer=%s phase=%d", peerPublicKeyHex, streamFrame.Phase)
		return r.handleTransferStreamFrame(peerPublicKeyHex, streamFrame)
	}

	if resp, err := wusp.DecodeUSPAgentResponse(data); err == nil {
		r.stats.inboundResponses.Add(1)
		diaglog.Printf("[USP] handleFrameFromPeer: response id=%d method=%d from peer=%s", resp.ID, resp.Method, peerPublicKeyHex)
		if !r.isControllerPeer(peerPublicKeyHex) {
			return nil
		}
		if r.dispatchResponse(resp) {
			return nil
		}
		return nil
	}

	req, err := wusp.DecodeUSPAgentRequest(data)
	if err != nil {
		isCtrl := r.isControllerPeer(peerPublicKeyHex)
		prefix := data[:min(4, len(data))]
		if isCtrl {
			// Controller sent something we can't decode — worth logging as a warning.
			log.Printf("[USP] handleFrameFromPeer: failed to decode controller request peer=%s bytes=%d err=%v data[0:4]=%x",
				peerPublicKeyHex, len(data), err, prefix)
		} else {
			// Non-controller peer sent something on the WUSP channel (type-8) that is
			// not a valid WUSP payload — likely IP traffic from a P2P peer that has a
			// different interpretation of message type 8. Drop silently.
			log.Printf("[USP] handleFrameFromPeer: ignoring non-WUSP type-8 from non-controller peer=%s bytes=%d data[0:4]=%x (isController=false)",
				peerPublicKeyHex, len(data), prefix)
		}
		return nil // don't propagate — not actionable, prevents HandlePeerPacket error spam
	}
	r.stats.inboundRequests.Add(1)

	diaglog.Printf("[USP] handleFrameFromPeer: request id=%d method=%d from peer=%s isController=%v",
		req.ID, req.Method, peerPublicKeyHex, r.isControllerPeer(peerPublicKeyHex))
	if req.Method == wusp.USPAgentMethodOperate {
		commandPath, commandErr := wusp.OperationCommandPath(req.ObjectPath, req.Metadata)
		hasCommandMetadata := strings.TrimSpace(req.Metadata[wusp.MetadataKeyOperationCommandPath]) != ""
		log.Printf("[USP] handleFrameFromPeer: operate id=%d object=%q command=%q command_metadata=%t err=%v",
			req.ID, req.ObjectPath, commandPath, hasCommandMetadata, commandErr)
	}

	if !r.isControllerPeer(peerPublicKeyHex) {
		r.stats.unauthorizedRequests.Add(1)
		// Authorization failed. Reply with an explicit error so the controller
		// receives an immediate response instead of waiting for a probe timeout.
		// Also log so the operator can diagnose key-mismatch issues.
		log.Printf("[USP] Rejected request method=%d id=%d from peer %s (configured controller=%q)",
			req.Method, req.ID, peerPublicKeyHex, r.controllerPublicKeyHex)
		if reply != nil {
			if encErr := r.replyControlResponse(reply, req, wusp.USPAgentResponse{
				ID:     req.ID,
				Method: req.Method,
				Error:  "unauthorized",
			}); encErr != nil {
				log.Printf("[USP] failed to encode unauthorized reply: %v", encErr)
			}
		}
		return fmt.Errorf("wusp request from unauthorized peer %s", peerPublicKeyHex)
	}

	if reply == nil {
		return fmt.Errorf("missing reply transport for request %d", req.ID)
	}

	// The controller retries control requests after roughly six seconds. Keep
	// the agent deadline below that so every request receives a response instead
	// of accumulating behind a slow platform collector.
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if req.Method == wusp.USPAgentMethodUpload || req.Method == wusp.USPAgentMethodDownload {
		return r.handleTransferControlRequest(ctx, peerPublicKeyHex, req, reply)
	}

	if req.Method == wusp.USPAgentMethodGetSupportedProtocol {
		diaglog.Printf("[USP] Replying GetSupportedProtocol directly: id=%d", req.ID)
		protocol := r.agent.GetSupportedProtocol()
		protocol.ControlTransport = wusp.WUSPControlTransportReliable
		return r.replyControlResponse(reply, req, wusp.USPAgentResponse{
			ID:       req.ID,
			Method:   req.Method,
			Protocol: protocol,
		})
	}

	replayTicket, replayFrames, replayErr := r.beginControlReplay(ctx, peerPublicKeyHex, req)
	if replayErr != nil {
		metadata := wusp.ResponseMetadataForRequest(req)
		if errors.Is(replayErr, errReadReplayMiss) {
			metadata = wusp.WithReadReplayMiss(metadata)
		}
		return r.replyControlResponse(reply, req, wusp.USPAgentResponse{
			ID:       req.ID,
			Method:   req.Method,
			Metadata: metadata,
			Error:    replayErr.Error(),
		})
	}
	if len(replayFrames) != 0 {
		r.stats.controlResponseReplays.Add(1)
		resend, partial := wusp.ResendFragments(req.Metadata)
		diaglog.Printf("[USP] replaying cached control response: method=%s id=%d fragments=%d partial=%t", req.Method, req.ID, len(replayFrames), partial)
		if partial {
			return r.sendControlFrames(reply, req, selectControlFrames(replayFrames, resend))
		}
		return r.sendControlFrames(reply, req, replayFrames)
	}
	replayCompleted := false
	defer func() {
		if !replayCompleted {
			r.abortControlReplay(replayTicket)
		}
	}()

	if req.Method == wusp.USPAgentMethodGet && r.dataModelCache != nil {
		// Someone is looking at this device: keep its values fresh.
		r.dataModelCache.MarkWatched()
	}
	diaglog.Printf("[USP] Calling agent.HandleRequest method=%d id=%d", req.Method, req.ID)
	type requestResult struct {
		resp wusp.USPAgentResponse
		err  error
	}
	resultCh := make(chan requestResult, 1)
	go func() {
		resp, err := r.agent.HandleRequest(ctx, req)
		resultCh <- requestResult{resp: resp, err: err}
	}()
	var resp wusp.USPAgentResponse
	err = nil
	select {
	case result := <-resultCh:
		resp, err = result.resp, result.err
	case <-ctx.Done():
		err = fmt.Errorf("USP %s request exceeded %s: %w", req.Method, 5*time.Second, ctx.Err())
	}
	if err != nil {
		log.Printf("[USP] agent.HandleRequest failed: method=%d id=%d err=%v", req.Method, req.ID, err)
		resp = wusp.USPAgentResponse{
			ID:       req.ID,
			Method:   req.Method,
			Metadata: wusp.ResponseMetadataForRequest(req),
			Error:    err.Error(),
		}
	}
	if resp.Message != nil {
		objects, values := dataModelMessageCounts(resp.Message)
		diaglog.Printf("[USP] DataModel message collected: method=%s objects=%d values=%d requested_paths=%d",
			req.Method, objects, values, len(req.Paths))
	}
	if resp.SupportedDataModel != nil {
		diaglog.Printf("[USP] DataModel schema: models=%d objects=%d parameters=%d",
			len(resp.SupportedDataModel.Models), len(resp.SupportedDataModel.Objects), len(resp.SupportedDataModel.Params))
	}
	resp = wusp.FinalizeAgentResponse(req, resp)
	resp.Metadata = wusp.WithReadReplay(resp.Metadata)
	frame, err := wusp.EncodeUSPAgentResponse(resp)
	if err != nil {
		// Encoding can fail if the platform backend returned a value whose
		// TypeTag doesn't match the BBF TR-181 schema (e.g. string instead of
		// list).  Send an error response so the controller gets an immediate
		// reply rather than waiting for a round-trip timeout.
		log.Printf("[USP] EncodeUSPAgentResponse failed: method=%d id=%d err=%v — sending error response", req.Method, req.ID, err)
		fallback := wusp.FinalizeAgentResponse(req, wusp.USPAgentResponse{
			ID:       req.ID,
			Method:   req.Method,
			Metadata: wusp.WithReadReplay(wusp.ResponseMetadataForRequest(req)),
			Error:    err.Error(),
		})
		resp = fallback
		frame, err = wusp.EncodeUSPAgentResponse(fallback)
		if err != nil {
			return err
		}
	}
	frames, err := r.fragmentControlPayload(req, frame)
	if err != nil {
		return err
	}
	r.completeControlReplay(replayTicket, frames)
	replayCompleted = true
	controlResult, _ := wusp.ControlResultFromMetadata(resp.Metadata)
	diaglog.Printf("[USP] HandleRequest done: method=%d id=%d state=%s code=%s response_bytes=%d", req.Method, req.ID, controlResult.State, controlResult.Code, len(frame))
	return r.sendControlFrames(reply, req, frames)
}

// errReadReplayMiss answers a fragment resend for a read reply this agent no
// longer keeps.
var errReadReplayMiss = errors.New(wuspReadReplayMissMessage)

// selectControlFrames returns the frames whose fragment index is in want, in
// order. A frame that does not decode as a fragment is always kept.
func selectControlFrames(frames [][]byte, want map[uint32]struct{}) [][]byte {
	out := make([][]byte, 0, len(want))
	for _, frame := range frames {
		fragment, isFragment, err := wusp.DecodeUSPControlFragment(frame)
		if err != nil || !isFragment {
			out = append(out, frame)
			continue
		}
		if _, ok := want[fragment.Index]; ok {
			out = append(out, frame)
		}
	}
	return out
}

func dataModelMessageCounts(msg *wusp.Message) (objects, values int) {
	if msg == nil {
		return 0, 0
	}
	objectPaths := make(map[string]struct{})
	for _, field := range msg.Fields {
		path := strings.TrimSpace(field.Path)
		if path == "" {
			continue
		}
		values++
		if dot := strings.LastIndexByte(path, '.'); dot > 0 {
			objectPaths[path[:dot+1]] = struct{}{}
		}
	}
	return len(objectPaths), values
}

func (r *uspRuntime) replyControlResponse(reply func([]byte) error, req wusp.USPAgentRequest, resp wusp.USPAgentResponse) error {
	resp = wusp.FinalizeAgentResponse(req, resp)
	if !wusp.SupportsReadReplay(resp.Metadata) {
		resp.Metadata = wusp.WithReadReplay(resp.Metadata)
	}
	frame, err := wusp.EncodeUSPAgentResponse(resp)
	if err != nil {
		return err
	}
	return r.replyControlPayload(reply, req, frame)
}

func (r *uspRuntime) replyControlPayload(reply func([]byte) error, req wusp.USPAgentRequest, payload []byte) error {
	frames, err := r.fragmentControlPayload(req, payload)
	if err != nil {
		return err
	}
	return r.sendControlFrames(reply, req, frames)
}

func (r *uspRuntime) fragmentControlPayload(req wusp.USPAgentRequest, payload []byte) ([][]byte, error) {
	budget := wusp.RequestedResponseMaxControlPayload(req.Metadata, wusp.WUSPMaxDatagramPayload)
	return wusp.FragmentUSPControlPayload(payload, req.ID, budget)
}

func (r *uspRuntime) sendControlFrames(reply func([]byte) error, req wusp.USPAgentRequest, frames [][]byte) error {
	if reply == nil {
		return fmt.Errorf("missing reply transport for request %d", req.ID)
	}
	budget := wusp.RequestedResponseMaxControlPayload(req.Metadata, wusp.WUSPMaxDatagramPayload)
	r.stats.outboundResponses.Add(1)
	r.stats.responseFragmentsSent.Add(uint64(len(frames)))
	if len(frames) > 1 {
		r.stats.fragmentedResponses.Add(1)
		wireBytes := 0
		for _, frame := range frames {
			wireBytes += len(frame)
		}
		log.Printf("[USP] fragmented control response: request=%d method=%s budget=%d fragments=%d wire_bytes=%d",
			req.ID, req.Method.String(), budget, len(frames), wireBytes)
	}
	for i, frame := range frames {
		if err := reply(frame); err != nil {
			return err
		}
		if len(frames) > wuspControlFragmentPaceEvery && (i+1)%wuspControlFragmentPaceEvery == 0 {
			time.Sleep(wuspControlFragmentPaceDelay)
		}
	}
	return nil
}

func (r *uspRuntime) CallController(ctx context.Context, req wusp.USPAgentRequest) (wusp.USPAgentResponse, error) {
	if r == nil || r.transport == nil {
		return wusp.USPAgentResponse{}, fmt.Errorf("usp transport unavailable")
	}
	if r.controllerPublicKeyHex == "" {
		return wusp.USPAgentResponse{}, fmt.Errorf("controller public key not configured")
	}

	if req.ID == 0 {
		req.ID = r.nextID.Add(1)
	}
	frame, err := wusp.EncodeUSPAgentRequest(req)
	if err != nil {
		return wusp.USPAgentResponse{}, err
	}

	waitCh := make(chan wusp.USPAgentResponse, 1)
	r.pending.Store(req.ID, waitCh)
	defer r.pending.Delete(req.ID)

	if err := r.transport.SendWUSPToServer(frame); err != nil {
		return wusp.USPAgentResponse{}, err
	}

	select {
	case <-ctx.Done():
		return wusp.USPAgentResponse{}, ctx.Err()
	case resp := <-waitCh:
		return resp, nil
	}
}

func (r *uspRuntime) dispatchResponse(resp wusp.USPAgentResponse) bool {
	waitCh, ok := r.pending.Load(resp.ID)
	if !ok {
		return false
	}
	ch, ok := waitCh.(chan wusp.USPAgentResponse)
	if !ok {
		return false
	}
	select {
	case ch <- resp:
	default:
	}
	return true
}

func (r *uspRuntime) isControllerPeer(peerPublicKeyHex string) bool {
	if r.controllerPublicKeyHex == "" {
		return false
	}
	return strings.EqualFold(strings.TrimSpace(peerPublicKeyHex), r.controllerPublicKeyHex)
}

// isOLTProxy reports whether this agent represents an OLT it manages over the
// FOS API rather than its own host. For such a proxy, host-level operations
// (rebooting or factory-resetting the machine the agent runs on) are both
// meaningless and dangerous: they would act on the companion box, not the OLT.
// A generic Device.Reboot() once made the OLT companion try to reboot its
// Windows host and exit, taking the OLT offline in the console. The OLT's own
// reboot/restore are exposed via the dedicated WUSP.OLT.* commands instead.
func (r *uspRuntime) isOLTProxy() bool {
	_, ok := r.rawBackend.(interface {
		OLTOperate(context.Context, string, *wusp.Message) error
	})
	return ok
}

// handleOperate implements TR-181 USP Operate commands. The dashboard sends
// canonical "Device.Foo()" command paths; we route them to platform-specific
// effects. Unsupported commands return ErrUSPPathUnsupported, which the
// controller surfaces back to the dashboard as a clean "not supported" error.
func (r *uspRuntime) handleOperate(ctx context.Context, cmdPath string, input *wusp.Message, _ map[string]string) (*wusp.Message, error) {
	cmd := strings.TrimSpace(cmdPath)
	log.Printf("[USP] Operate request: %s", cmd)
	switch cmd {
	case "Device.Reboot()":
		if r.isOLTProxy() {
			// Rebooting this agent's host would reboot the companion machine,
			// not the OLT. Refuse; the OLT is rebooted via WUSP.OLT.Reboot().
			return nil, fmt.Errorf("%w: reboot the OLT with its own Reboot control, not Device.Reboot()", wusp.ErrUSPPathUnsupported)
		}
		if device.Embedded() {
			// Inside the app extension no supervisor restarts an exited
			// process: the Mac would stay disconnected.
			return nil, fmt.Errorf("%w: the macOS app's tunnel cannot restart itself; reconnect it from the app", wusp.ErrUSPPathUnsupported)
		}
		// Schedule a reboot a few seconds out so the response can flow back
		// to the controller before the device disappears. Real reboot needs
		// root privileges; if `reboot`/`shutdown` is not on PATH or the
		// process lacks privileges, the OS call fails silently and we just
		// exit the agent (let the supervisor restart us in a cleaner state).
		go func() {
			time.Sleep(2 * time.Second)
			log.Printf("[USP] Executing Device.Reboot()")
			// Best-effort: try `reboot`, fall through to os.Exit for non-root
			// or non-privileged environments where supervisor will respawn us.
			if err := tryReboot(); err != nil {
				log.Printf("[USP] Reboot fallback (process exit): %v", err)
				os.Exit(0)
			}
		}()
		return nil, nil
	case "Device.FactoryReset()":
		if r.isOLTProxy() {
			return nil, fmt.Errorf("%w: use the OLT's own controls, not Device.FactoryReset()", wusp.ErrUSPPathUnsupported)
		}
		if device.Embedded() {
			// The reset exits for a supervisor to restart, and the app
			// extension has none; its configuration also lives in the App
			// Group, not /etc/wantastic.
			return nil, fmt.Errorf("%w: remove the account from the macOS app instead", wusp.ErrUSPPathUnsupported)
		}
		// Best-effort: clear the on-disk config and exit. The supervisor
		// (systemd / wantasticd-watch / launchd) restarts the agent in a
		// clean state, which then prompts the user to re-enroll.
		go func() {
			time.Sleep(2 * time.Second)
			log.Printf("[USP] Executing Device.FactoryReset()")
			_ = tryFactoryReset()
			os.Exit(0)
		}()
		return nil, nil
	case wusp.WUSPSpectralTelemetryPrefix + "Capture()":
		return r.handleSpectralCapture()
	case wusp.WUSPOLTRebootCommand, wusp.WUSPOLTFactoryRestoreCommand,
		wusp.WUSPOLTONURebootCommand, wusp.WUSPOLTONUResetCommand,
		wusp.WUSPOLTONUEnableCommand, wusp.WUSPOLTONUDisableCommand:
		if controller, ok := r.rawBackend.(interface {
			OLTOperate(context.Context, string, *wusp.Message) error
		}); ok {
			return nil, controller.OLTOperate(ctx, cmd, input)
		}
		return nil, fmt.Errorf("OLT Operate not supported on this platform")
	case wusp.WUSPOLTUpgradeCommand:
		if controller, ok := r.rawBackend.(interface {
			OLTOperateWithDir(context.Context, string, string, *wusp.Message) error
		}); ok {
			return nil, controller.OLTOperateWithDir(ctx, cmd, r.transferDir, input)
		}
		return nil, fmt.Errorf("OLT Operate not supported on this platform")
	case wusp.WUSPONURebootCommand, wusp.WUSPONUFactoryRestoreCommand:
		if controller, ok := r.rawBackend.(interface {
			ONUOperate(context.Context, string, *wusp.Message) error
		}); ok {
			return nil, controller.ONUOperate(ctx, cmd, input)
		}
		return nil, fmt.Errorf("ONU Operate not supported on this platform")
	case wusp.WUSPONUUpgradeCommand:
		if controller, ok := r.rawBackend.(interface {
			ONUOperateWithDir(context.Context, string, string, *wusp.Message) error
		}); ok {
			return nil, controller.ONUOperateWithDir(ctx, cmd, r.transferDir, input)
		}
		return nil, fmt.Errorf("ONU Operate not supported on this platform")
	case wusp.WUSPONUBackupConfigCommand, wusp.WUSPONURestoreConfigCommand:
		if controller, ok := r.rawBackend.(interface {
			ONUOperate(context.Context, string, *wusp.Message) error
		}); ok {
			output := input
			if output == nil {
				output = wusp.NewMessage()
			}
			if err := controller.ONUOperate(ctx, cmd, output); err != nil {
				return nil, err
			}
			return output, nil
		}
		return nil, fmt.Errorf("ONU Operate not supported on this platform")
	case wusp.WUSPOSUsersRebootCommand, wusp.WUSPOSUsersLogOffSessionCommand,
		wusp.WUSPOSUsersEnableUserCommand, wusp.WUSPOSUsersDisableUserCommand,
		wusp.WUSPOSUsersGrantAdministratorCommand, wusp.WUSPOSUsersRevokeAdministratorCommand,
		wusp.WUSPOSUsersCreateUserCommand, wusp.WUSPOSUsersDeleteUserCommand:
		// The device reports the outcome in LastOperationStatus /
		// LastOperationCode / LastOperationMessage, so a refusal comes back
		// as a reply carrying the closed-vocabulary code, not as an error.
		controller, ok := r.rawBackend.(interface {
			OSUsersOperate(context.Context, string, *wusp.Message) (*wusp.Message, error)
		})
		if !ok {
			return nil, wusp.ErrUSPPathUnsupported
		}
		return controller.OSUsersOperate(ctx, cmd, input)
	case wusp.WUSPWantasticMeshRestartCommand,
		wusp.WUSPWantasticMeshSetChannelCommand,
		wusp.WUSPWantasticMeshSetTxPowerCommand:
		return r.handleWantasticMeshOperate(ctx, cmd, input)
	case "Device.WUSP_MeshTelemetry.EasyMesh.1.ApplyTopology()":
		if controller, ok := r.rawBackend.(interface {
			StartApplyEasyMeshTopology(context.Context, string) error
		}); ok {
			topologyJSON := cellularInputString(input, "TopologyJSON")
			if topologyJSON == "" {
				return nil, fmt.Errorf("EasyMesh TopologyJSON is required")
			}
			if err := controller.StartApplyEasyMeshTopology(ctx, topologyJSON); err != nil {
				return nil, err
			}
			output := wusp.NewMessage()
			output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationStatus", wusp.String("Pending"))
			output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationCode", wusp.String(wusp.ControlCodeOperationAccepted))
			output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationPhase", wusp.String("Accepted"))
			output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationMessage", wusp.String("Topology accepted; applying the vendor topology policy"))
			return output, nil
		}
		controller, ok := r.rawBackend.(interface {
			ApplyEasyMeshTopology(context.Context, string) error
		})
		if !ok {
			return nil, wusp.ErrUSPPathUnsupported
		}
		topologyJSON := cellularInputString(input, "TopologyJSON")
		if topologyJSON == "" {
			return nil, fmt.Errorf("EasyMesh TopologyJSON is required")
		}
		if err := controller.ApplyEasyMeshTopology(ctx, topologyJSON); err != nil {
			return nil, err
		}
		output := wusp.NewMessage()
		output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationStatus", wusp.String("Success"))
		output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationCode", wusp.String(wusp.ControlCodeOperationSuccess))
		output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationMessage", wusp.String("Topology applied"))
		return output, nil
	case "Device.WUSP_MeshTelemetry.EasyMesh.1.RemoveStation()":
		controller, ok := r.rawBackend.(interface {
			RemoveEasyMeshStation(context.Context, string, string) error
		})
		if !ok {
			return nil, wusp.ErrUSPPathUnsupported
		}
		station := cellularInputString(input, "Station", "InterfaceName")
		user := cellularInputString(input, "User", "MACAddress")
		if station == "" || user == "" {
			return nil, fmt.Errorf("EasyMesh station and user MAC address are required")
		}
		if err := controller.RemoveEasyMeshStation(ctx, station, user); err != nil {
			return nil, err
		}
		return easyMeshOperationStatus("Station removed"), nil
	case "Device.WUSP_MeshTelemetry.EasyMesh.1.SetMode()":
		controller, ok := r.rawBackend.(interface {
			SetEasyMeshMode(context.Context, string) error
		})
		if !ok {
			return nil, wusp.ErrUSPPathUnsupported
		}
		mode := cellularInputString(input, "Mode")
		if mode == "" {
			return nil, fmt.Errorf("EasyMesh mode is required")
		}
		if err := controller.SetEasyMeshMode(ctx, mode); err != nil {
			return nil, err
		}
		return easyMeshOperationStatus("Mode updated"), nil
	case "Device.WUSP_MeshTelemetry.EasyMesh.1.RefreshTopology()",
		"Device.WUSP_MeshTelemetry.EasyMesh.1.DiscoverNeighbors()",
		"Device.WUSP_MeshTelemetry.EasyMesh.1.AnnounceTopology()",
		"Device.WUSP_MeshTelemetry.EasyMesh.1.RefreshRadioCapabilities()":
		controller, ok := r.rawBackend.(interface {
			RunEasyMeshConsoleAction(context.Context, string) (string, error)
		})
		if !ok {
			return nil, wusp.ErrUSPPathUnsupported
		}
		action := strings.TrimSuffix(strings.TrimPrefix(
			cmd,
			"Device.WUSP_MeshTelemetry.EasyMesh.1.",
		), "()")
		message, err := controller.RunEasyMeshConsoleAction(ctx, action)
		if err != nil {
			return nil, err
		}
		return easyMeshOperationStatus(message), nil
	default:
		if strings.HasPrefix(cmd, "Device.WUSP_CellularControl.Interface.") {
			if strings.HasSuffix(cmd, ".") {
				recovered := cellularOperateCommandFallback(cmd, input)
				if recovered == "" {
					return nil, fmt.Errorf("%w: cellular operation command metadata is missing; update the controller", wusp.ErrUSPPathUnsupported)
				}
				log.Printf("[USP] Recovered cellular Operate command from input hint: %s", recovered)
				cmd = recovered
			}
			return r.handleCellularOperate(ctx, cmd, input)
		}
		if strings.HasPrefix(cmd, wusp.WUSPOLTPrefix) {
			// Every other OLT command (Network.*, DescribeControls, ...) is
			// dispatched by the fiberolt registry; result fields come back
			// in the output message.
			controller, ok := r.rawBackend.(interface {
				OLTOperateResult(context.Context, string, string, *wusp.Message) (*wusp.Message, error)
			})
			if !ok {
				return nil, wusp.ErrUSPPathUnsupported
			}
			return controller.OLTOperateResult(ctx, cmd, r.transferDir, input)
		}
		if strings.HasPrefix(cmd, wusp.WUSPONUPrefix) {
			controller, ok := r.rawBackend.(interface {
				ONUOperate(context.Context, string, *wusp.Message) error
			})
			if !ok {
				return nil, wusp.ErrUSPPathUnsupported
			}
			output := input
			if output == nil {
				output = wusp.NewMessage()
			}
			if err := controller.ONUOperate(ctx, cmd, output); err != nil {
				return nil, err
			}
			return output, nil
		}
		return nil, wusp.ErrUSPPathUnsupported
	}
}

// handleSpectralCapture runs one operator-requested QCA spectral capture.
// Captures take several seconds per radio, longer than the control deadline,
// so the reply only says the capture is running; once it finishes the data
// model cache is refreshed and the next Get carries the spectrum.
func (r *uspRuntime) handleSpectralCapture() (*wusp.Message, error) {
	requester, ok := r.rawBackend.(interface {
		RequestSpectralCapture(func()) (bool, error)
	})
	if !ok {
		return nil, wusp.ErrUSPPathUnsupported
	}
	started, err := requester.RequestSpectralCapture(r.refreshAfterSpectralCapture)
	if err != nil {
		return nil, err
	}
	log.Printf("[USP] Spectral capture requested: started=%t", started)
	output := wusp.NewMessage()
	output.Set(wusp.WUSPSpectralTelemetryPrefix+"Status", wusp.String("Capturing"))
	if r.dataModelCache != nil {
		if err := r.dataModelCache.Patch(output); err != nil {
			log.Printf("[USP] DataModel cache spectral patch warning: continue_on_error=true err=%v", err)
		}
	}
	return output, nil
}

func (r *uspRuntime) refreshAfterSpectralCapture() {
	if r == nil || r.dataModelCache == nil {
		return
	}
	r.dataModelCache.refreshSoon()
}

func easyMeshOperationStatus(message string) *wusp.Message {
	output := wusp.NewMessage()
	output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationStatus", wusp.String("Success"))
	output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationCode", wusp.String(wusp.ControlCodeOperationSuccess))
	output.Set("Device.WUSP_MeshTelemetry.EasyMesh.1.LastOperationMessage", wusp.String(message))
	return output
}

func cellularOperateCommandFallback(objectPath string, input *wusp.Message) string {
	if !strings.HasPrefix(objectPath, "Device.WUSP_CellularControl.Interface.") || !strings.HasSuffix(objectPath, ".") {
		return ""
	}
	operation := normalizeCellularOperationHint(cellularInputString(input, "Operation", "Command", "LastCommandOutput"))
	if operation == "" {
		switch {
		case cellularInputString(input, "PhoneNumber", "Message", "To", "Body") != "":
			operation = "SendSMS"
		case cellularInputString(input, "DeleteIndex", "SMSIndex", "Index") != "":
			operation = "DeleteSMS"
		case cellularInputString(input, "APN", "APNPDPType", "APNProfileNumber", "PDPType", "Profile") != "":
			operation = "ApplyAPN"
		case cellularInputString(input, "ModemFunctionality", "Mode") != "":
			operation = "SetFunctionality"
		case cellularInputString(input, "SIMSlot", "Slot") != "":
			operation = "SwitchSIM"
		case cellularInputString(input, "IMEIOverride", "IMEI") != "":
			operation = "SetIMEI"
		}
	}
	if !supportedCellularOperate(operation) {
		return ""
	}
	return objectPath + operation + "()"
}

func normalizeCellularOperationHint(value string) string {
	value = strings.TrimSpace(value)
	value = strings.TrimPrefix(value, "operation:")
	value = strings.TrimPrefix(value, "Operation:")
	value = strings.TrimPrefix(value, "operation=")
	value = strings.TrimPrefix(value, "Operation=")
	value = strings.TrimSpace(strings.TrimSuffix(value, "()"))
	if separator := strings.LastIndex(value, "."); separator >= 0 && separator < len(value)-1 {
		value = value[separator+1:]
	}
	return value
}

func supportedCellularOperate(operation string) bool {
	switch operation {
	case "SetFunctionality", "SwitchSIM", "SetIMEI", "ApplyAPN", "StartGNSS", "StopGNSS", "RefreshGNSS", "SendSMS", "ListSMS", "DeleteSMS":
		return true
	default:
		return false
	}
}

// Cellular operations talk to the modem and can outlast the 5 s control
// deadline: an AT+CMGL over the vendor CGI bridge, a CMGS waiting for the
// network, a CFUN cycle. The operation therefore runs on its own; when it
// finishes inside cellularOperateBudget the reply carries the result,
// otherwise the reply says it is still running and the result is patched
// into the cache and pushed as ValueChange notifications when it lands.
// Before, an overrun returned a deadline error and the finished inbox was
// discarded, so ListSMS never loaded on slow bridges.
const cellularOperateBudget = 3500 * time.Millisecond

// Headroom kept under the request deadline for encoding and the reply.
const cellularOperateReplyMargin = 750 * time.Millisecond

type cellularOperateFlight struct {
	done chan struct{}
	msg  *wusp.Message
}

var cellularOperateFlights = struct {
	sync.Mutex
	running map[string]*cellularOperateFlight
}{running: map[string]*cellularOperateFlight{}}

// cellularOperateJoinable reports read-only operations a repeated request
// may share instead of queueing a second modem pass behind the first (the
// controller retries after ~6 s).
func cellularOperateJoinable(operation string) bool {
	return operation == "ListSMS" || operation == "RefreshGNSS"
}

func (r *uspRuntime) handleCellularOperate(ctx context.Context, cmd string, input *wusp.Message) (*wusp.Message, error) {
	const prefix = "Device.WUSP_CellularControl.Interface."
	rest := strings.TrimPrefix(cmd, prefix)
	parts := strings.SplitN(rest, ".", 2)
	if len(parts) != 2 {
		return nil, wusp.ErrUSPPathUnsupported
	}
	index, err := strconv.Atoi(parts[0])
	if err != nil || index <= 0 {
		return nil, wusp.ErrUSPPathUnsupported
	}
	operation := strings.TrimSuffix(parts[1], "()")
	if operation == parts[1] || operation == "" || !supportedCellularOperate(operation) {
		return nil, wusp.ErrUSPPathUnsupported
	}

	key := fmt.Sprintf("%d.%s", index, operation)
	cellularOperateFlights.Lock()
	flight, running := cellularOperateFlights.running[key]
	if !running || !cellularOperateJoinable(operation) {
		flight = &cellularOperateFlight{done: make(chan struct{})}
		if cellularOperateJoinable(operation) {
			cellularOperateFlights.running[key] = flight
		}
		go func() {
			status, output, inbox := cellularOperateRunner(index, operation, input)
			msg := r.cachedCellularOperateStatus(index, status, output, inbox)
			cellularOperateFlights.Lock()
			if cellularOperateFlights.running[key] == flight {
				delete(cellularOperateFlights.running, key)
			}
			flight.msg = msg
			cellularOperateFlights.Unlock()
			close(flight.done)
		}()
	}
	cellularOperateFlights.Unlock()

	wait := cellularOperateBudget
	if deadline, ok := ctx.Deadline(); ok {
		if remaining := time.Until(deadline) - cellularOperateReplyMargin; remaining < wait {
			wait = max(remaining, 0)
		}
	}
	timer := time.NewTimer(wait)
	defer timer.Stop()
	select {
	case <-flight.done:
		cellularOperateFlights.Lock()
		msg := flight.msg
		cellularOperateFlights.Unlock()
		return msg, nil
	case <-timer.C:
	case <-ctx.Done():
	}
	log.Printf("[USP] Cellular %s still running after %s; result follows as ValueChange", operation, wait.Round(time.Millisecond))
	output := operation + " is still running on the modem; the result is pushed when it completes"
	if operation == "ListSMS" {
		// Keep showing the last inbox meanwhile instead of an empty one.
		inboxPath := fmt.Sprintf("%s%d.SMSInboxJSON", prefix, index)
		return cellularOperateStatus(index, "Success", "SMS inbox is loading; the refreshed inbox is pushed when ready", r.cachedString(inboxPath)), nil
	}
	return cellularOperateStatus(index, "Idle", output, ""), nil
}

// cellularOperateRunner is replaced in tests.
var cellularOperateRunner = runCellularOperate

// runCellularOperate performs one modem operation and returns the
// LastCommandStatus, LastCommandOutput and (for ListSMS) the inbox JSON.
func runCellularOperate(index int, operation string, input *wusp.Message) (string, string, string) {
	ctl := modemPkg.New()
	defer ctl.Close()
	control, ok := ctl.(modemPkg.ControlController)
	if !ok {
		return "Error", "cellular control backend is not available", ""
	}
	devicePath := cellularOperateDevicePath(ctl, input, index)
	var output string
	var err error

	switch operation {
	case "SetFunctionality":
		mode := cellularInputString(input, "ModemFunctionality", "Mode")
		if mode == "" {
			mode = "Full"
		}
		err = control.SetFunctionality(devicePath, mode)
		output = "modem functionality set to " + mode
	case "SwitchSIM":
		slot := cellularInputInt(input, 1, "SIMSlot", "Slot")
		err = control.SetSIMSlot(devicePath, slot)
		output = fmt.Sprintf("SIM slot switched to %d", slot)
	case "SetIMEI":
		imei := cellularInputString(input, "IMEIOverride", "IMEI")
		err = control.SetIMEI(devicePath, imei)
		output = "IMEI command accepted"
	case "ApplyAPN":
		profile := cellularInputInt(input, 1, "APNProfileNumber", "Profile")
		pdpType := cellularInputString(input, "APNPDPType", "PDPType")
		apn := cellularInputString(input, "APN")
		err = control.SetAPNProfile(devicePath, profile, pdpType, apn)
		output = "APN profile applied"
	case "StartGNSS":
		err = control.SetGNSS(devicePath, true)
		output = "GNSS session started"
	case "StopGNSS":
		err = control.SetGNSS(devicePath, false)
		output = "GNSS session stopped"
	case "RefreshGNSS":
		var gnss *modemPkg.GNSSInfo
		gnss, err = control.GetGNSS(devicePath)
		output = cellularGNSSOutput(gnss)
	case "SendSMS":
		phone := cellularInputString(input, "PhoneNumber", "To")
		message := cellularInputString(input, "Message", "Body")
		err = control.SendSMS(devicePath, phone, message)
		output = "SMS sent"
	case "ListSMS":
		var inbox string
		inbox, err = control.ListSMS(devicePath)
		if err == nil {
			return "Success", "SMS inbox refreshed", capSMSInboxJSON(firstNonEmpty(inbox, "[]"), wusp.WUSPSMSInboxMaxLength)
		}
	case "DeleteSMS":
		index := cellularInputString(input, "DeleteIndex", "SMSIndex", "Index")
		err = control.DeleteSMS(devicePath, index)
		output = "SMS deleted"
	default:
		return "Error", "unsupported cellular operation " + operation, ""
	}
	if err != nil {
		return "Error", err.Error(), ""
	}
	return "Success", output, ""
}

func cellularOperateDevicePath(ctl modemPkg.Controller, input *wusp.Message, index int) string {
	if path := cellularInputString(input, "ModemPath"); path != "" {
		return path
	}
	devices, err := ctl.Discover()
	if err == nil && index > 0 && len(devices) >= index {
		return devices[index-1]
	}
	if err == nil && len(devices) > 0 {
		return devices[0]
	}
	return ""
}

func cellularInputString(input *wusp.Message, names ...string) string {
	if input == nil {
		return ""
	}
	for _, name := range names {
		if value, ok := input.Get(name); ok {
			return strings.TrimSpace(wusp.ValueToString(value))
		}
		for _, field := range input.Fields {
			if strings.HasSuffix(field.Path, "."+name) || field.Path == name {
				return strings.TrimSpace(wusp.ValueToString(field.Val))
			}
		}
	}
	return ""
}

func cellularInputInt(input *wusp.Message, fallback int, names ...string) int {
	value := cellularInputString(input, names...)
	if value == "" {
		return fallback
	}
	if parsed, err := strconv.Atoi(value); err == nil {
		return parsed
	}
	return fallback
}

func cellularOperateStatus(index int, status, output, smsInbox string) *wusp.Message {
	// The controller decodes replies strictly; an output over the schema
	// limit would fail the whole reply, so keep it within bounds.
	output = truncateUTF8(output, wusp.WUSPCellularCommandOutputMaxLength)
	msg := wusp.NewMessage()
	prefix := fmt.Sprintf("Device.WUSP_CellularControl.Interface.%d.", index)
	msg.Set(prefix+"LastCommandStatus", wusp.String(status))
	msg.Set(prefix+"LastCommandOutput", wusp.String(output))
	if smsInbox != "" {
		msg.Set(prefix+"SMSInboxJSON", wusp.String(smsInbox))
	}
	return msg
}

func (r *uspRuntime) cachedCellularOperateStatus(index int, status, output, smsInbox string) *wusp.Message {
	msg := cellularOperateStatus(index, status, output, smsInbox)
	if r == nil || r.dataModelCache == nil {
		return msg
	}
	if err := r.dataModelCache.Patch(msg); err != nil {
		log.Printf("[USP] DataModel cache operation patch warning: continue_on_error=true err=%v", err)
	}
	r.emitCellularOperateValueChanges(msg)
	return msg
}

func (r *uspRuntime) emitCellularOperateValueChanges(msg *wusp.Message) {
	if r == nil || r.agent == nil || msg == nil || len(msg.Fields) == 0 {
		return
	}
	fields := append([]wusp.Field(nil), msg.Fields...)
	go func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		for _, field := range fields {
			if !strings.HasPrefix(field.Path, "Device.WUSP_CellularControl.Interface.") {
				continue
			}
			if err := r.agent.EmitValueChange(ctx, field.Path, wusp.ValueToString(field.Val)); err != nil {
				log.Printf("[USP] Cellular operate notify warning: continue_on_error=true path=%q err=%v", field.Path, err)
				return
			}
		}
	}()
}

func cellularGNSSOutput(info *modemPkg.GNSSInfo) string {
	if info == nil {
		return "GNSS status unavailable"
	}
	if info.Latitude != 0 || info.Longitude != 0 {
		return fmt.Sprintf(
			"GNSS %s %.6f,%.6f sats=%d hdop=%.1f",
			firstNonEmpty(info.Status, "Unknown"),
			info.Latitude,
			info.Longitude,
			info.SatellitesUsed,
			info.HDOP,
		)
	}
	return "GNSS " + firstNonEmpty(info.Status, "Unknown")
}

// tryReboot attempts to issue a system reboot. Returns an error if no
// reboot mechanism is available; the caller treats that as a signal to
// exit the agent process (supervisor will restart us).
func tryReboot() error {
	// Implementation lives in platform-specific files; here we just return
	// an error so the caller falls back to process exit. Platforms can
	// override via build tags if they need a real reboot.
	return errors.New("native reboot not implemented; exiting for supervisor restart")
}

// tryFactoryReset removes the agent's on-disk config so the supervisor
// restarts it in an unenrolled state.
func tryFactoryReset() error {
	cfgPath := os.Getenv("WANTASTIC_CONFIG")
	if cfgPath == "" {
		cfgPath = "/etc/wantastic"
	}
	// Best-effort cleanup. We don't hard-fail on missing files because
	// the next start will treat the agent as unenrolled regardless.
	_ = os.RemoveAll(cfgPath + "/config.json")
	_ = os.RemoveAll(cfgPath + "/agent.json")
	return nil
}

func (r *uspRuntime) handleUpload(ctx context.Context, req wusp.USPTransferRequest) (wusp.USPTransferResult, error) {
	switch schemeFromURI(req.URI) {
	case "http", "https":
		return r.httpUpload(ctx, req)
	default:
		return r.localUpload(req)
	}
}

func (r *uspRuntime) handleDownload(ctx context.Context, req wusp.USPTransferRequest) (wusp.USPTransferResult, error) {
	switch schemeFromURI(req.URI) {
	case "http", "https":
		return r.httpDownload(ctx, req)
	default:
		return r.localDownload(req)
	}
}

func (r *uspRuntime) httpUpload(ctx context.Context, req wusp.USPTransferRequest) (wusp.USPTransferResult, error) {
	body, err := r.uploadBody(req)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}

	method := strings.ToUpper(strings.TrimSpace(req.Metadata["method"]))
	if method == "" {
		method = http.MethodPut
	}
	httpReq, err := http.NewRequestWithContext(ctx, method, req.URI, bytes.NewReader(body))
	if err != nil {
		return wusp.USPTransferResult{}, err
	}
	if contentType := strings.TrimSpace(req.ContentType); contentType != "" {
		httpReq.Header.Set("Content-Type", contentType)
	}

	resp, err := r.httpClient.Do(httpReq)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}
	defer resp.Body.Close()
	_, _ = io.Copy(io.Discard, resp.Body)
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return wusp.USPTransferResult{}, fmt.Errorf("http upload failed: %s", resp.Status)
	}

	return wusp.USPTransferResult{
		Path:  req.Path,
		URI:   req.URI,
		Bytes: int64(len(body)),
		Metadata: map[string]string{
			"status":      resp.Status,
			"contentType": firstNonEmpty(req.ContentType, httpReq.Header.Get("Content-Type")),
		},
	}, nil
}

func (r *uspRuntime) localUpload(req wusp.USPTransferRequest) (wusp.USPTransferResult, error) {
	targetPath := firstNonEmpty(localPathFromURI(req.URI), strings.TrimSpace(req.Filename))
	if targetPath == "" {
		targetPath = filepath.Join(r.transferDirectory(), sanitizeTransferName(req.Path)+".upload")
	}
	if err := r.checkTransferPath(targetPath); err != nil {
		return wusp.USPTransferResult{}, err
	}
	body, err := r.uploadBody(req)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}
	if err := os.MkdirAll(filepath.Dir(targetPath), 0o755); err != nil {
		return wusp.USPTransferResult{}, err
	}
	if err := os.WriteFile(targetPath, body, 0o644); err != nil {
		return wusp.USPTransferResult{}, err
	}
	return wusp.USPTransferResult{
		Path:  req.Path,
		URI:   "file://" + targetPath,
		Bytes: int64(len(body)),
		Metadata: map[string]string{
			wusp.TransferMetadataDestination: targetPath,
		},
	}, nil
}

func (r *uspRuntime) httpDownload(ctx context.Context, req wusp.USPTransferRequest) (wusp.USPTransferResult, error) {
	targetPath := firstNonEmpty(strings.TrimSpace(req.Filename), req.Metadata[wusp.TransferMetadataDestination])
	if targetPath == "" {
		targetPath = filepath.Join(r.transferDirectory(), sanitizeTransferName(req.Path)+".download")
	}
	// Before anything is fetched.
	if err := r.checkTransferPath(targetPath); err != nil {
		return wusp.USPTransferResult{}, err
	}
	httpReq, err := http.NewRequestWithContext(ctx, http.MethodGet, req.URI, nil)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}

	resp, err := r.httpClient.Do(httpReq)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}
	defer resp.Body.Close()
	if resp.StatusCode < 200 || resp.StatusCode >= 300 {
		return wusp.USPTransferResult{}, fmt.Errorf("http download failed: %s", resp.Status)
	}

	if err := os.MkdirAll(filepath.Dir(targetPath), 0o755); err != nil {
		return wusp.USPTransferResult{}, err
	}
	file, err := os.Create(targetPath)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}
	defer file.Close()

	written, err := io.Copy(file, resp.Body)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}
	return wusp.USPTransferResult{
		Path:  req.Path,
		URI:   req.URI,
		Bytes: written,
		Metadata: map[string]string{
			wusp.TransferMetadataDestination: targetPath,
			"status":                         resp.Status,
		},
	}, nil
}

func (r *uspRuntime) localDownload(req wusp.USPTransferRequest) (wusp.USPTransferResult, error) {
	sourcePath := firstNonEmpty(localPathFromURI(req.URI), strings.TrimSpace(req.Filename))
	if sourcePath == "" {
		return wusp.USPTransferResult{}, fmt.Errorf("local download source not provided")
	}
	if err := r.checkTransferPath(sourcePath); err != nil {
		return wusp.USPTransferResult{}, err
	}

	info, err := os.Stat(sourcePath)
	if err != nil {
		return wusp.USPTransferResult{}, err
	}

	destination := strings.TrimSpace(req.Metadata[wusp.TransferMetadataDestination])
	if destination != "" && filepath.Clean(destination) != filepath.Clean(sourcePath) {
		if err := r.checkTransferPath(destination); err != nil {
			return wusp.USPTransferResult{}, err
		}
		if err := copyFile(sourcePath, destination); err != nil {
			return wusp.USPTransferResult{}, err
		}
		return wusp.USPTransferResult{
			Path:  req.Path,
			URI:   "file://" + sourcePath,
			Bytes: info.Size(),
			Metadata: map[string]string{
				wusp.TransferMetadataSource:      sourcePath,
				wusp.TransferMetadataDestination: destination,
			},
		}, nil
	}

	return wusp.USPTransferResult{
		Path:  req.Path,
		URI:   "file://" + sourcePath,
		Bytes: info.Size(),
		Metadata: map[string]string{
			wusp.TransferMetadataSource: sourcePath,
		},
	}, nil
}

func (r *uspRuntime) uploadBody(req wusp.USPTransferRequest) ([]byte, error) {
	if len(req.Payload) > 0 {
		return append([]byte(nil), req.Payload...), nil
	}
	sourcePath := firstNonEmpty(strings.TrimSpace(req.Metadata[wusp.TransferMetadataSource]), strings.TrimSpace(req.Filename))
	if sourcePath == "" {
		return nil, errors.New("upload payload or source file required")
	}
	if err := r.checkTransferPath(sourcePath); err != nil {
		return nil, err
	}
	data, err := os.ReadFile(sourcePath)
	if err != nil {
		return nil, err
	}
	return data, nil
}

// instanceTempDir gives an agent with its own WANTASTIC_STATE_DIR its own
// subdirectory of a shared temp location, so two agents on one host do not
// restore or overwrite each other's data-model cache or transfer files.
// Without the variable the shared location is used unchanged.
func instanceTempDir(base string) string {
	dir := strings.TrimSpace(os.Getenv("WANTASTIC_STATE_DIR"))
	if dir == "" {
		return base
	}
	name := strings.Trim(strings.NewReplacer("/", "_", ":", "_").Replace(filepath.ToSlash(filepath.Clean(dir))), "_")
	if name == "" || name == "." {
		return base
	}
	return filepath.Join(base, name)
}

// errTransferOutsideContainer refuses an Upload or Download path outside
// transferRoot.
var errTransferOutsideContainer = errors.New("the macOS app reads and writes transfer files only inside its own container")

// checkTransferPath refuses path when transferRoot is set and path, with
// every symlink resolved, is not inside it. Without transferRoot (the
// daemon) every path is allowed, as before.
func (r *uspRuntime) checkTransferPath(path string) error {
	if r == nil || strings.TrimSpace(r.transferRoot) == "" {
		return nil
	}
	if !pathWithin(r.transferRoot, path) {
		return fmt.Errorf("%w: %s", errTransferOutsideContainer, path)
	}
	return nil
}

// pathWithin reports whether path is root or inside it once both are
// absolute, cleaned and have the symlinks of their existing part resolved,
// so neither "..", a relative path nor a symlink inside root leads out.
func pathWithin(root, path string) bool {
	if strings.TrimSpace(root) == "" || strings.TrimSpace(path) == "" {
		return false
	}
	resolvedRoot, err := resolveExisting(root)
	if err != nil {
		return false
	}
	resolved, err := resolveExisting(path)
	if err != nil {
		return false
	}
	rel, err := filepath.Rel(resolvedRoot, resolved)
	if err != nil || filepath.IsAbs(rel) {
		return false
	}
	return rel == "." || (rel != ".." && !strings.HasPrefix(rel, ".."+string(filepath.Separator)))
}

// resolveExisting makes path absolute and resolves the symlinks of its
// longest existing prefix; the part that does not exist yet is appended
// unchanged (it cannot hold a symlink).
func resolveExisting(path string) (string, error) {
	abs, err := filepath.Abs(path)
	if err != nil {
		return "", err
	}
	abs = filepath.Clean(abs)
	var rest []string
	current := abs
	for {
		if resolved, err := filepath.EvalSymlinks(current); err == nil {
			for i := len(rest) - 1; i >= 0; i-- {
				resolved = filepath.Join(resolved, rest[i])
			}
			return resolved, nil
		} else if !os.IsNotExist(err) {
			return "", err
		}
		parent := filepath.Dir(current)
		if parent == current {
			return abs, nil
		}
		rest = append(rest, filepath.Base(current))
		current = parent
	}
}

func (r *uspRuntime) transferDirectory() string {
	if strings.TrimSpace(r.transferDir) != "" {
		return r.transferDir
	}
	return os.TempDir()
}

func normalizeWGPublicKeyToHex(value string) (string, error) {
	value = strings.TrimSpace(value)
	if value == "" {
		return "", nil
	}
	if decoded, err := base64.StdEncoding.DecodeString(value); err == nil {
		if len(decoded) != 32 {
			return "", fmt.Errorf("invalid wireguard public key length %d", len(decoded))
		}
		return hex.EncodeToString(decoded), nil
	}
	if len(value) == 64 {
		if _, err := hex.DecodeString(value); err == nil {
			return strings.ToLower(value), nil
		}
	}
	return "", fmt.Errorf("invalid wireguard public key encoding")
}

func schemeFromURI(raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || u == nil {
		return ""
	}
	return strings.ToLower(u.Scheme)
}

func localPathFromURI(raw string) string {
	raw = strings.TrimSpace(raw)
	if raw == "" {
		return ""
	}
	u, err := url.Parse(raw)
	if err != nil || u == nil {
		return raw
	}
	switch strings.ToLower(u.Scheme) {
	case "":
		return raw
	case "file":
		return u.Path
	default:
		return ""
	}
}

func sanitizeTransferName(path string) string {
	replacer := strings.NewReplacer("/", "_", "\\", "_", ":", "_", ".", "_", "{", "", "}", "")
	value := replacer.Replace(strings.TrimSpace(path))
	if value == "" {
		return "transfer"
	}
	return value
}

func copyFile(sourcePath, destinationPath string) error {
	if err := os.MkdirAll(filepath.Dir(destinationPath), 0o755); err != nil {
		return err
	}
	source, err := os.Open(sourcePath)
	if err != nil {
		return err
	}
	defer source.Close()

	destination, err := os.Create(destinationPath)
	if err != nil {
		return err
	}
	defer destination.Close()

	if _, err := io.Copy(destination, source); err != nil {
		return err
	}
	return nil
}

func firstNonEmpty(values ...string) string {
	for _, value := range values {
		value = strings.TrimSpace(value)
		if value != "" {
			return value
		}
	}
	return ""
}

func maxInt64(values ...int64) int64 {
	var max int64
	for _, value := range values {
		if value > max {
			max = value
		}
	}
	return max
}

// SendUSPNotify implements wusp.USPEventSender. It delivers encoded WUSP
// Notify payloads (output of wusp.EncodeUSPAgentRequest) to the controller
// over the tunnel. Notifications are fire-and-forget; no response is awaited.
func (r *uspRuntime) SendUSPNotify(ctx context.Context, data []byte) error {
	if r == nil || r.transport == nil {
		return fmt.Errorf("usp transport unavailable")
	}
	return r.transport.SendWUSPToServer(data)
}

const dataModelChangeEventName = "DataModelChange!"

// handleEasyMeshUpdate persists asynchronous operation phases and live parent
// graph changes, then emits them immediately. This is deliberately independent
// of the 60-second collector so cloud and portal state cannot lag the device.
func (r *uspRuntime) handleEasyMeshUpdate(patch *wusp.Message) {
	if r == nil || r.agent == nil || patch == nil || len(patch.Fields) == 0 {
		return
	}
	if r.dataModelCache != nil {
		if err := r.dataModelCache.Patch(patch); err != nil {
			log.Printf("[USP] EasyMesh live cache patch warning: continue_on_error=true err=%v", err)
		}
	}

	params := make(map[string]string, len(patch.Fields))
	for _, field := range patch.Fields {
		params[field.Path] = wusp.ValueToString(field.Val)
	}
	ctx := r.ctx
	if ctx == nil {
		ctx = context.Background()
	}
	notifyCtx, cancel := context.WithTimeout(ctx, 3*time.Second)
	defer cancel()
	if err := r.agent.Emit(notifyCtx, wusp.USPEvent{
		Type:         wusp.USPEventTypeEvent,
		EventName:    dataModelChangeEventName,
		ObjPath:      "Device.WUSP_MeshTelemetry.EasyMesh.1.",
		Params:       params,
		ParamMessage: patch,
	}); err != nil && !errors.Is(err, context.Canceled) {
		log.Printf("[USP] EasyMesh live notify warning: continue_on_error=true err=%v", err)
	}
}

// Close stops runtime-owned background collection and joins backend operations.
func (r *uspRuntime) Close() {
	if r == nil {
		return
	}
	if r.cancel != nil {
		r.cancel()
	}
	if closer, ok := r.rawBackend.(interface{ Close() error }); ok {
		if err := closer.Close(); err != nil {
			log.Printf("[USP] backend shutdown warning: %v", err)
		}
	}
}

// emitDataModelChanges turns each successful periodic platform collection into
// compact push updates. The transport fragments large events, while bounded
// batches avoid making one changed counter hold every other update hostage.
func (r *uspRuntime) emitDataModelChanges(previous, current *wusp.Message) {
	if r == nil || r.agent == nil {
		return
	}
	params := changedDataModelParams(previous, current)
	if len(params) == 0 {
		return
	}
	currentValues := make(map[string]wusp.Value, len(current.Fields))
	for _, field := range current.Fields {
		currentValues[field.Path] = field.Val
	}
	keys := make([]string, 0, len(params))
	for path := range params {
		keys = append(keys, path)
	}
	sort.Slice(keys, func(i, j int) bool {
		leftCount := authoritativeDataModelCountPath(keys[i])
		rightCount := authoritativeDataModelCountPath(keys[j])
		if leftCount != rightCount {
			return leftCount
		}
		if leftCount && len(keys[i]) != len(keys[j]) {
			return len(keys[i]) > len(keys[j])
		}
		return keys[i] < keys[j]
	})

	const maxParamsPerEvent = 96
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	for offset := 0; offset < len(keys); offset += maxParamsPerEvent {
		end := offset + maxParamsPerEvent
		if end > len(keys) {
			end = len(keys)
		}
		batch := make(map[string]string, end-offset)
		batchMessage := wusp.NewMessage()
		for _, path := range keys[offset:end] {
			batch[path] = params[path]
			if value, ok := currentValues[path]; ok {
				batchMessage.Set(path, value)
			}
		}
		if err := r.agent.Emit(ctx, wusp.USPEvent{
			Type:         wusp.USPEventTypeEvent,
			EventName:    dataModelChangeEventName,
			ObjPath:      "Device.",
			Params:       batch,
			ParamMessage: batchMessage,
		}); err != nil {
			log.Printf("[USP] DataModel change notify warning: continue_on_error=true fields=%d err=%v", len(batch), err)
			return
		}
	}
	diaglog.Printf("[USP] DataModel changes pushed: fields=%d", len(params))
}

func changedDataModelParams(previous, current *wusp.Message) map[string]string {
	if previous == nil || current == nil || len(previous.Fields) == 0 {
		return nil
	}
	previousValues := make(map[string]string, len(previous.Fields))
	for _, field := range previous.Fields {
		previousValues[field.Path] = wusp.ValueToString(field.Val)
	}
	currentValues := make(map[string]string, len(current.Fields))
	changed := make(map[string]string)
	for _, field := range current.Fields {
		path := strings.TrimSpace(field.Path)
		if !safeDataModelEventPath(path) {
			continue
		}
		value := strings.ReplaceAll(wusp.ValueToString(field.Val), "\x00", "")
		currentValues[path] = value
		if previousValue, exists := previousValues[path]; !exists || previousValue != value {
			changed[path] = value
		}
	}

	// Count changes are authoritative table boundaries. Include the current
	// rows with the count so the controller and portal can remove disconnected
	// stations/hosts without losing unchanged rows that remain in the table.
	for path := range changed {
		if !strings.HasSuffix(path, "NumberOfEntries") ||
			(!strings.HasPrefix(path, "Device.WiFi.") && !strings.HasPrefix(path, "Device.Hosts.")) {
			continue
		}
		prefix := strings.TrimSuffix(path, "NumberOfEntries") + "."
		for currentPath, value := range currentValues {
			if strings.HasPrefix(currentPath, prefix) {
				changed[currentPath] = value
			}
		}
	}
	return changed
}

func safeDataModelEventPath(path string) bool {
	if !strings.HasPrefix(path, "Device.") {
		return false
	}
	lower := strings.ToLower(path)
	for _, token := range []string{"password", "passphrase", "username", "secret", "privatekey", "token", "credential", "psk", "presharedkey", "certificate"} {
		if strings.Contains(lower, token) {
			return false
		}
	}
	return true
}

func authoritativeDataModelCountPath(path string) bool {
	return strings.HasSuffix(path, "NumberOfEntries") &&
		(strings.HasPrefix(path, "Device.WiFi.") || strings.HasPrefix(path, "Device.Hosts."))
}

// IsReady reports whether WUSP initialization has completed successfully.
func (r *uspRuntime) IsReady() bool {
	return r != nil && r.initState.Load() == uspInitReady
}

// wuspRetryDelay returns the backoff duration for the given attempt number.
// Attempts are grouped in sets of 3; each group uses a larger base delay and
// the delay doubles within the group (expanding margin).
//
//	Group 0 (attempts 0-2):  1s → 2s → 4s
//	Group 1 (attempts 3-5):  8s → 16s → 32s
//	Group 2 (attempts 6-8):  60s → 120s → 240s
//	Group 3+ (attempts 9+):  capped at 5 min
func wuspRetryDelay(attempt int) time.Duration {
	const maxDelay = 5 * time.Minute
	groupBases := [3]time.Duration{
		1 * time.Second,  // group 0
		8 * time.Second,  // group 1
		60 * time.Second, // group 2
	}
	group := attempt / 3
	if group >= len(groupBases) {
		return maxDelay
	}
	delay := groupBases[group] << uint(attempt%3) // base * 2^pos
	if delay > maxDelay {
		return maxDelay
	}
	return delay
}

// uspReannounceInterval is the WUSP liveness heartbeat after the initial
// successful send. It keeps controller reachability fresh across transient
// routing changes without waiting for a user-triggered sync.
const uspReannounceInterval = 45 * time.Second

// runInit drives the WUSP initialization loop with grouped retry backoff.
// After the first successful OnBoardRequest it keeps re-announcing at
// uspReannounceInterval so the controller always knows this peer is alive
// and WUSP-capable (handles controller restarts transparently).
func (r *uspRuntime) runInit(ctx context.Context) {
	log.Printf("[USP] Starting WUSP initialization")
	for attempt := 0; ; attempt++ {
		if err := r.initializeOnce(ctx); err == nil {
			if !r.IsReady() {
				r.initState.Store(uspInitReady)
				close(r.initReady)
				log.Printf("[USP] WUSP ready (attempt %d)", attempt+1)
			} else {
				diaglog.Printf("[USP] WUSP re-announced OnBoardRequest to controller")
			}
			// Re-announce periodically. Reset backoff counter so the next
			// failure (e.g. controller restart) uses fast initial retries again.
			attempt = -1
			select {
			case <-ctx.Done():
				return
			case <-time.After(uspReannounceInterval):
			}
		} else {
			delay := wuspRetryDelay(attempt)
			log.Printf("[USP] Init failed (attempt %d, group %d): %v — retry in %s",
				attempt+1, attempt/3, err, delay)
			select {
			case <-ctx.Done():
				log.Printf("[USP] Init cancelled: %v", ctx.Err())
				return
			case <-time.After(delay):
			}
		}
	}
}

// initializeOnce performs one WUSP initialization attempt.
//
// WUSP is controller-initiated: the controller sends requests TO the device.
// The device's role at startup is only to ANNOUNCE itself via OnBoardRequest
// (a fire-and-forget notification). We must NOT send requests to the controller
// (e.g. GetSupportedProtocol) — the controller doesn't act as a WUSP endpoint
// that responds to device-originated requests, and doing so causes it to mark
// the device as malfunctioning.
//
// We gate sending on an active WireGuard handshake because peer.SendWUSP drops
// the packet silently when the peer goroutines haven't started yet, and returns
// nil anyway (fire-and-forget). Without this check the init loop would declare
// success immediately and never retry even though the packet was discarded.
func (r *uspRuntime) initializeOnce(ctx context.Context) error {
	connected := r.transport.IsServerConnected()
	diaglog.Printf("[USP] initializeOnce: server_connected=%v deviceID=%q", connected, r.deviceID)
	if !connected {
		return fmt.Errorf("wusp: server tunnel not up (no active WireGuard handshake)")
	}
	if r.warmupDone != nil {
		select {
		case <-r.warmupDone:
		case <-time.After(uspWarmupAnnounceGrace):
			log.Printf("[USP] DataModel warmup still running after %s; announcing WUSP and serving cached/partial values", uspWarmupAnnounceGrace)
		case <-ctx.Done():
			return fmt.Errorf("wusp: data model warmup: %w", ctx.Err())
		}
	}
	diaglog.Printf("[USP] Sending OnBoardRequest to controller")
	err := r.emitOnBoardRequest(ctx)
	if err != nil {
		log.Printf("[USP] OnBoardRequest emit failed: %v", err)
	}
	return err
}

func (r *uspRuntime) emitOnBoardRequest(ctx context.Context) error {
	return r.agent.EmitOnBoardRequest(ctx, wusp.USPOnBoardInfo{
		SerialNumber:                   r.deviceID,
		Manufacturer:                   "Wantastic",
		ProductClass:                   "wantasticd",
		SoftwareVersion:                r.softwareVersion,
		AgentSupportedProtocolVersions: wusp.WUSPModelVersion,
	})
}

// newTransferHTTPClient is the client for USP upload/download transfers. It
// dials through the transport when that can reach tunnel addresses, so a
// transfer URL inside the tunnel works on the userspace netstack too.
func newTransferHTTPClient(transport uspTransport) *http.Client {
	client := &http.Client{Timeout: 2 * time.Minute}
	if d, ok := transport.(tunnelDialer); ok {
		t := http.DefaultTransport.(*http.Transport).Clone()
		t.DialContext = d.DialContext
		client.Transport = t
	}
	return client
}
