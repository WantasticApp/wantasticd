package device

import (
	"bufio"
	"context"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"log"
	"net"
	"net/netip"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"time"

	"wantastic-agent/internal/config"
	"wantastic-agent/internal/diaglog"
	"wantastic-agent/internal/netctl"
	"wantastic-agent/internal/platform/sockprotect"
	"wantastic-agent/internal/portmap"

	wgdevice "wantastic-agent/internal/device/wireguard-go/device"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/tun"
	virtstack "wantastic-agent/internal/device/wireguard-go/tun/netstack"

	"golang.org/x/crypto/curve25519"
)

type Device struct {
	config *config.Config
	device *wgdevice.Device
	// wg is device for readers that must not take mu (peer name lookups
	// run under callers that may hold it).
	wg atomic.Pointer[wgdevice.Device]
	// bind carries the hub link over TCP when WireGuard UDP is blocked.
	bind   *fallbackBind
	tunDev tun.Device

	mu          sync.RWMutex
	running     bool
	connectedAt time.Time
	stopCh      chan struct{}

	// hubDial is the address the hub is dialed at (under mu): the
	// NAT64-synthesized IPv6 address of an IPv4 literal on an IPv6-only
	// network (nat64.go), otherwise the configured endpoint; empty before
	// the first start.
	hubDial string

	// Router port mapping for direct P2P (see startPortMapping). portMapGen
	// numbers the mappers, so a stopped one's last report (its mapping
	// gone) cannot clear the candidate of the one that replaced it.
	portMapCancel context.CancelFunc
	portMapDone   chan struct{}
	portMapGen    uint64

	// boundNetwork is the host network (sockprotect.Network, Android's
	// net_handle) the WireGuard sockets were last opened on.
	boundNetwork atomic.Int64

	tunName     string
	addedRoutes []string

	PortForwarder func(string, int) bool

	wuspHook  func(*wgdevice.Peer, []byte)
	punchHook func(*wgdevice.Peer, []byte)

	peerHostnamesMu sync.RWMutex
	peerHostnames   map[string]string

	// TUN mode fields
	nativeTun           tun.Device // Native system TUN device (when TUNMode is enabled)
	originalTun         tun.Device // Original TUN device from wireguard-go
	systemRoutes        []string   // System routes added for TUN mode
	tenantFirewallRules []netctl.TenantFirewallRule

	// Exit-node mode (see exitnode.go): the engine owns routes/NAT, the guard
	// filters forwarded internet traffic on the TUN write path.
	exitMu    sync.Mutex
	exit      *exitEngine
	exitGuard *exitGuard

	// Local-access subnet routing is independent from exit-node routing. The
	// sharing side forwards overlay traffic to its private LAN; consuming peers
	// install tenant-coordinator route advertisements through the server peer.
	localAccessShared    bool
	localAccessPublished []string
	localAccessSources   []string
	localAccessByOwner   map[[32]byte][]string
	localAccessRoutes    []string
	localAccessSyncMu    sync.Mutex

	// Receiver-ACL (phase 3) chunk reassembly. A push carries two lists — the
	// deny set (drop inbound) and the relay-only set (keep on the relay, no direct
	// tunnel) — and may span several TUNControl frames; the client accumulates
	// both from FIRST through LAST, discarding a partial batch if a newer
	// generation starts. Guarded by aclMu.
	aclMu            sync.Mutex
	aclPendingGen    uint8
	aclPendingHasGen bool
	aclPendingDeny   [][]byte
	aclPendingRelay  [][]byte

	// Device netstack for P2P connection handling
	netstack *virtstack.Net
}

func New(cfg *config.Config) (*Device, error) {
	return &Device{
		config:             cfg,
		stopCh:             make(chan struct{}),
		peerHostnames:      make(map[string]string),
		exitGuard:          newExitGuard(),
		localAccessByOwner: make(map[[32]byte][]string),
	}, nil
}

// IsRunning safely returns whether the WireGuard device tunnel is currently active
func (d *Device) IsRunning() bool {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return d.running
}

// ConnectedAt returns when the current tunnel came up.
func (d *Device) ConnectedAt() time.Time {
	d.mu.RLock()
	defer d.mu.RUnlock()
	if !d.running {
		return time.Time{}
	}
	return d.connectedAt
}

func (d *Device) Start() error {
	d.mu.Lock()
	if d.running {
		d.mu.Unlock()
		return nil
	}
	d.running = true
	d.connectedAt = time.Time{}
	d.mu.Unlock()

	var tunDev tun.Device
	var err error

	addrs := make([]netip.Addr, len(d.config.Interface.Addresses))
	for i, prefix := range d.config.Interface.Addresses {
		addrs[i] = prefix.Addr()
	}

	// On an IPv6-only network the hub's IPv4 literal is reached through
	// NAT64 (embedded engines only; nat64.go).
	d.refreshHubDialAddress()

	tunDev, err = d.createTunnelDevice(addrs)

	if err != nil {
		d.mu.Lock()
		d.running = false
		d.mu.Unlock()
		return fmt.Errorf("create tun: %w", err)
	}

	d.tunDev = tunDev
	userspace := d.UsesNetstack()

	// 4. Start WireGuard
	logger := wgdevice.NewLogger(wgdevice.LogLevelError, fmt.Sprintf("(%s) ", d.config.DeviceID))
	if os.Getenv("LOG_LEVEL") == "debug" || d.config.Verbose {
		logger = wgdevice.NewLogger(wgdevice.LogLevelVerbose, fmt.Sprintf("(%s) ", d.config.DeviceID))
	}

	bind := newFallbackBind(conn.NewDefaultBind())
	d.bind = bind
	wd := wgdevice.NewDevice(tunDev, bind, logger)
	wd.DisableSomeRoamingForBrokenMobileSemantics()
	wd.SetWUSPHandler(d.handleWUSP)
	wd.SetPunchHandler(d.handlePunch)
	wd.SetTUNControlHandler(d.handleTUNControl)
	wd.SetAddPeerRouteHandler(d.addPeerRoute)
	// The tunnel's own addresses are never P2P candidates (an exact match:
	// the hub's routes also hold other sites' Local Access LANs).
	wd.SetOwnAddresses(d.config.Interface.Addresses)
	// Readers (status, WUSP) take mu; an account switch restarts the
	// device while they run.
	d.mu.Lock()
	d.device = wd
	d.mu.Unlock()
	d.wg.Store(wd)

	if err := d.applyConfig(); err != nil {
		d.abortStart()
		return err
	}

	if err := wd.Up(); err != nil {
		d.abortStart()
		return fmt.Errorf("device up: %w", err)
	}
	d.boundNetwork.Store(sockprotect.Network())

	// Host routes and firewall rules only exist for a system TUN. On the
	// userspace netstack the stack's own default route already sends every
	// overlay destination into WireGuard, and the host never sees the tunnel.
	if !userspace {
		d.installHostRouting()
	}

	// P2P coordination uses an authenticated WireGuard transport type. Start it
	// immediately so registration is staged behind the initial handshake. Pass
	// the exact coordinator key so dynamic peers can never be mistaken for the
	// server.
	// The idle sweep only in the app extension; daemons pre-warm only.
	wd.SetP2PIdleSweep(Embedded())
	if d.config.Server.PublicKey == "" {
		wd.StartP2P()
	} else {
		serverKeyHex, err := base64ToHex(d.config.Server.PublicKey)
		if err != nil {
			d.abortStart()
			return fmt.Errorf("decode P2P coordinator key: %w", err)
		}
		var serverKey wgdevice.NoisePublicKey
		if err := serverKey.FromHex(serverKeyHex); err != nil {
			d.abortStart()
			return fmt.Errorf("parse P2P coordinator key: %w", err)
		}
		wd.StartP2P(serverKey)
		go d.watchHubLink(wd, serverKey)
	}
	d.startPortMapping(wd)
	if userspace {
		// Exit-node sharing and use both need host routing/NAT; the engine
		// is left off so it never runs route or firewall commands, and
		// ExitStatus reports why (see netstackUnsupportedReason).
		log.Printf("[EXIT] Exit node unavailable: %s", netstackUnsupportedReason)
	} else {
		d.startExitEngine()
		go allowInboundThroughAppFirewall()
	}

	// Diagnostic: dump device state after Up() to verify configuration
	if ipcState, err := wd.IpcGet(); err == nil {
		log.Printf("WireGuard device up. Peer endpoint: %s:%d, Listen port: %d",
			d.config.Server.Endpoint, d.config.Server.Port, d.config.Interface.ListenPort)

		// Check if peer is actually configured
		if !strings.Contains(ipcState, "public_key=") {
			log.Printf("WARNING: No peers configured in WireGuard device!")
		}
		if d.config.Verbose {
			log.Printf("IPC state:\n%s", ipcState)
		}
	} else {
		log.Printf("Warning: failed to get IPC state for diagnostics: %v", err)
	}

	d.mu.Lock()
	if d.running {
		d.connectedAt = time.Now()
	}
	d.mu.Unlock()

	return nil
}

// installHostRouting adds OS routes for the server's AllowedIPs and the
// tenant firewall rules for the system TUN. Failures are logged, never fatal.
func (d *Device) installHostRouting() {
	// Add static routes to the OS networking table for the server's AllowedIPs
	// This ensures responses to pings (and other traffic) correctly route back through the TUN
	for _, ip := range d.config.Server.AllowedIPs {
		prefix, err := netip.ParsePrefix(strings.TrimSpace(ip))
		if err != nil {
			log.Printf("[TUN] Warning: invalid AllowedIP route %q: %v", ip, err)
			continue
		}
		prefix = prefix.Masked()
		if prefix.Bits() == 0 {
			// Skip adding global routes here automatically to avoid infinite routing loops
			// with the endpoint. Exit nodes handles this explicitly with endpoint exclusions.
			continue
		}
		route := prefix.String()
		if err := d.addRoute(route); err != nil {
			log.Printf("Warning: failed to add OS route for AllowedIP %s: %v", route, err)
		} else {
			// Track it so it doesn't get infinitely added by P2P later
			d.mu.Lock()
			d.systemRoutes = append(d.systemRoutes, route)
			d.mu.Unlock()
		}
	}

	// Permit traffic addressed to this device's overlay IPs from tenant routes.
	// Each backend scopes the rule to the current tunnel interface and removes
	// it during Stop; failures remain non-fatal so firewall policy never prevents
	// the tunnel from starting or changes unrelated host firewall rules.
	// Embedded in an app extension there is no host firewall to open.
	tenantRules := tenantFirewallRules(d.tunName, d.config.Interface.Addresses, d.config.Server.AllowedIPs)
	if len(tenantRules) > 0 && !Embedded() {
		err := ctl.TenantFirewallSet(tenantRules)
		d.mu.Lock()
		d.tenantFirewallRules = tenantRules
		d.mu.Unlock()
		if err != nil {
			log.Printf("[TUN] Warning: could not configure tenant firewall access: %v", err)
		} else {
			log.Printf("[TUN] Configured tenant firewall access on %s for %d tunnel address(es)", d.tunName, len(tenantRules))
		}
	}
}

func (d *Device) Stop() error {
	d.mu.Lock()
	if !d.running {
		d.mu.Unlock()
		return nil
	}
	d.running = false
	d.mu.Unlock()
	d.stopPortMapping()
	d.mu.Lock()

	wg := d.device
	td := d.tunDev
	routes := d.systemRoutes
	tenantFirewallRules := d.tenantFirewallRules
	localAccessRoutes := d.localAccessRoutes
	localAccessPublished := append([]string(nil), d.localAccessPublished...)
	localAccessSources := append([]string(nil), d.localAccessSources...)
	sharedLocalAccess := d.localAccessShared
	d.systemRoutes = nil
	d.tenantFirewallRules = nil
	d.localAccessRoutes = nil
	d.localAccessByOwner = make(map[[32]byte][]string)
	d.mu.Unlock()

	// Exit-node routes and NAT go first: bypass routes via the physical
	// gateway would outlive the tunnel, and NAT rules must not linger.
	d.stopExitEngine()

	if len(tenantFirewallRules) > 0 {
		if err := ctl.TenantFirewallClear(tenantFirewallRules); err != nil {
			log.Printf("[TUN] Warning: failed to remove tenant firewall rules: %v", err)
		}
	}

	// Remove all OS routes before closing the TUN interface so the
	// kernel doesn't leave stale entries pointing at a dead utun index.
	allRoutes := append([]string(nil), routes...)
	allRoutes = append(allRoutes, localAccessRoutes...)
	for _, route := range allRoutes {
		if err := d.removeRoute(route); err != nil {
			log.Printf("[TUN] Warning: failed to remove route %s on stop: %v", route, err)
		}
	}

	if sharedLocalAccess {
		if err := d.disableLocalAccessOS(d.tunName, localAccessPublished, localAccessSources); err != nil {
			log.Printf("[TUN] Warning: failed to disable local-access sharing on stop: %v", err)
		}
	}

	d.cleanupTUNMode()
	d.mu.Lock()
	d.netstack = nil
	d.mu.Unlock()

	if wg != nil {
		wg.Close()
	} else if td != nil {
		td.Close()
	}

	log.Printf("Stopped device")
	return nil
}

func (d *Device) Close() error { return d.Stop() }

// abortStart undoes a Start that failed after the tunnel device was created.
// Stop closes the WireGuard device, whose TUN reader would otherwise keep
// draining the interface (in embedded mode, a duplicate of the extension's
// utun that the next start opens again), and removes any routes the start
// installed; the failed device is then forgotten.
func (d *Device) abortStart() {
	_ = d.Stop()
	d.mu.Lock()
	d.device = nil
	d.tunDev = nil
	d.mu.Unlock()
	d.wg.Store(nil)
}

// startPortMapping asks the local router to forward the WireGuard port and
// advertises the public address as a direct-connection candidate, so peers
// can reach this device even where hole punching alone fails.
func (d *Device) startPortMapping(wd *wgdevice.Device) {
	d.startPortMappingAt(wd, 0, false)
}

// newPortMapper builds the router port mapper; replaced by tests.
var newPortMapper = func(port uint16, onChange func(netip.AddrPort)) interface{ Run(context.Context) } {
	return portmap.New(port, onChange)
}

// startPortMappingAt is startPortMapping that, when checkGen is set, starts
// nothing unless portMapGen is still gen: a later restart or Stop owns the
// mapping by then.
func (d *Device) startPortMappingAt(wd *wgdevice.Device, gen uint64, checkGen bool) {
	if d.config.DisablePortMapping {
		return
	}
	client := wd.GetP2PClient()
	port := wd.ListenPort()
	if client == nil || port == 0 {
		return
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	d.mu.Lock()
	if !d.running || (checkGen && d.portMapGen != gen) {
		// Stopped meanwhile (a restart racing Stop): nothing would stop
		// it. Or another restart replaced this one.
		d.mu.Unlock()
		cancel()
		return
	}
	d.portMapGen++
	gen = d.portMapGen
	d.portMapCancel, d.portMapDone = cancel, done
	d.mu.Unlock()
	mapper := newPortMapper(port, func(external netip.AddrPort) {
		// Held across SetExtraCandidates (it takes only the P2P client's
		// lock), so a restart cannot clear the candidate between the check
		// and the update.
		d.mu.RLock()
		defer d.mu.RUnlock()
		if d.portMapGen != gen {
			return // a stopped mapper; its successor owns the candidate
		}
		if !external.IsValid() {
			client.SetExtraCandidates(nil)
			return
		}
		client.SetExtraCandidates([]net.UDPAddr{*net.UDPAddrFromAddrPort(external)})
	})
	go func() {
		defer close(done)
		mapper.Run(ctx)
	}()
}

// stopPortMapping removes the router mapping, waiting briefly so it is gone
// before the process exits.
func (d *Device) stopPortMapping() {
	if done, _ := d.cancelPortMapping(); done != nil {
		select {
		case <-done:
		case <-time.After(4 * time.Second):
		}
	}
}

// cancelPortMapping stops the mapper without waiting for it to release its
// mapping, and returns the channel closed once the last mapper started has
// released it (nil if none ever ran; already closed if it finished) and the
// generation that now owns the mapping. The channel stays recorded after the
// cancel, so a second restart before the first one started a mapper waits
// for the same release. From here on the stopped mapper's reports are
// ignored.
func (d *Device) cancelPortMapping() (<-chan struct{}, uint64) {
	d.mu.Lock()
	cancel, done := d.portMapCancel, d.portMapDone
	d.portMapCancel = nil
	d.portMapGen++
	gen := d.portMapGen
	d.mu.Unlock()
	if cancel != nil {
		cancel()
	}
	return done, gen
}

// portMapReleaseWait bounds how long a restart waits for the old mapper's
// release before mapping again.
var portMapReleaseWait = time.Second

// restartPortMapping maps the current WireGuard port again after the host
// moved to another network: the old mapping's public address is no longer a
// candidate, and the new router may map the port, or the port itself
// changed when the sockets reopened.
//
// The new mapper starts once the old one has released its mapping, or after
// portMapReleaseWait, from a goroutine (network.changed does not wait). On
// the commonest move, Wi-Fi to Ethernet behind the same router, the gateway
// and the internal port are the same, and the old release (NAT-PMP lifetime
// 0, or UPnP DeletePortMapping of the same external port) sent after the new
// map request would delete the new mapping, while the new mapper went on
// announcing it until its renewal about an hour later. A release to a
// router that answers takes milliseconds; one that has not ended within the
// wait is talking to a router that is gone (the old network), which cannot
// delete anything on the new one. A later restart or Stop in the meantime
// owns the mapping, and this one starts nothing.
func (d *Device) restartPortMapping(wd *wgdevice.Device) {
	done, gen := d.cancelPortMapping()
	if client := wd.GetP2PClient(); client != nil {
		client.SetExtraCandidates(nil)
	}
	if done == nil {
		d.startPortMappingAt(wd, gen, true)
		return
	}
	go func() {
		timer := time.NewTimer(portMapReleaseWait)
		defer timer.Stop()
		select {
		case <-done:
		case <-timer.C:
		}
		d.startPortMappingAt(wd, gen, true)
	}()
}

func (d *Device) applyConfig() error {
	privHex, err := base64ToHex(d.config.PrivateKey)
	if err != nil {
		return fmt.Errorf("invalid private key: %w", err)
	}

	// Resolve endpoint hostname to IP if needed.
	// WireGuard's ParseEndpoint uses netip.ParseAddrPort which only accepts literal ip:port.
	endpointHost := d.hubEndpoint()
	if endpointHost != "" {
		if _, err := netip.ParseAddr(endpointHost); err != nil {
			// Not a literal IP — resolve DNS
			ips, err := net.LookupHost(endpointHost)
			if err != nil {
				return fmt.Errorf("resolve endpoint %q: %w", endpointHost, err)
			}
			if len(ips) == 0 {
				return fmt.Errorf("no addresses found for endpoint %q", endpointHost)
			}
			log.Printf("Resolved endpoint %s -> %s", endpointHost, ips[0])
			endpointHost = ips[0]
		}
	}

	if d.bind != nil {
		if ip, err := netip.ParseAddr(endpointHost); err == nil {
			d.bind.setHub(netip.AddrPortFrom(ip, uint16(d.config.Server.Port)))
		}
	}

	// Helper to generate the full configuration string for a given port
	genConfig := func(port int) (string, error) {
		var conf strings.Builder
		fmt.Fprintf(&conf, "private_key=%s\nlisten_port=%d\nreplace_peers=true\n", privHex, port)

		if d.config.Server.PublicKey != "" {
			pubHex, err := base64ToHex(d.config.Server.PublicKey)
			if err != nil {
				return "", fmt.Errorf("invalid public key: %w", err)
			}
			fmt.Fprintf(&conf, "public_key=%s\nendpoint=%s:%d\n", pubHex, endpointHost, d.config.Server.Port)
			if len(d.config.Server.AllowedIPs) > 0 {
				for _, ip := range d.config.Server.AllowedIPs {
					fmt.Fprintf(&conf, "allowed_ip=%s\n", ip)
				}
			} else {
				conf.WriteString("allowed_ip=0.0.0.0/0\nallowed_ip=::/0\n")
			}
			keepalive := d.config.Server.PersistentKeepalive
			if keepalive <= 0 || keepalive > 65535 {
				keepalive = 25
			}
			fmt.Fprintf(&conf, "persistent_keepalive_interval=%d\n", keepalive)
		}
		return conf.String(), nil
	}

	// Check if the configured port is available before passing it to WireGuard.
	// This avoids noisy ERROR logs from the WireGuard library when the port is in use.
	port := d.config.Interface.ListenPort
	if port != 0 {
		probe, err := net.ListenPacket("udp4", fmt.Sprintf(":%d", port))
		if err != nil {
			log.Printf("Port %d in use, using random port", port)
			port = 0
			d.config.Interface.ListenPort = 0
		} else {
			probe.Close()
		}
	}

	// Apply the full configuration with the available port
	cfgStr, err := genConfig(port)
	if err != nil {
		return err
	}

	if err := d.device.IpcSet(cfgStr); err != nil {
		return err
	}

	return nil
}

func (d *Device) HealthCheck() error {
	if d.device == nil {
		return fmt.Errorf("off")
	}
	return nil
}

func (d *Device) GetPublicKey() string {
	b, _ := base64.StdEncoding.DecodeString(d.config.PrivateKey)
	var priv [32]byte
	copy(priv[:], b)
	var pub [32]byte
	curve25519.ScalarBaseMult(&pub, &priv)
	return base64.StdEncoding.EncodeToString(pub[:])
}

func (d *Device) SetWUSPHandler(handler func(*wgdevice.Peer, []byte)) {
	d.mu.Lock()
	d.wuspHook = handler
	d.mu.Unlock()
}

func (d *Device) SetPunchHandler(handler func(*wgdevice.Peer, []byte)) {
	d.mu.Lock()
	d.punchHook = handler
	d.mu.Unlock()
}

// addRoute adds a system route dynamically
func (d *Device) addRoute(network string) error {
	return addRouteOS(d.tunName, network)
}

// removeRoute removes a system route dynamically
func (d *Device) removeRoute(network string) error {
	return removeRouteOS(d.tunName, network)
}

// addPeerRoute adds a route for a dynamically discovered P2P peer
func (d *Device) addPeerRoute(ip net.IP) {
	if d.UsesNetstack() {
		return // the netstack routes every overlay address into WireGuard
	}
	route := fmt.Sprintf("%s/32", ip.String())
	d.mu.Lock()
	defer d.mu.Unlock()

	// Dedup check to prevent infinite OS route addition loops
	for _, existing := range d.systemRoutes {
		if existing == route {
			return
		}
	}

	if err := d.addRoute(route); err != nil {
		log.Printf("[TUN] Failed adding P2P peer route %s: %v", route, err)
	} else {
		log.Printf("[TUN] Added P2P peer route: %s", route)
		// We add it to system routes so it gets cleaned up properly
		d.systemRoutes = append(d.systemRoutes, route)
	}
}

// SendTUNControl sends a Message Type 7 control payload to a specific peer
func (d *Device) SendTUNControl(peerPubKey string, data []byte) error {
	pk, err := base64ToHex(peerPubKey)
	if err != nil {
		return fmt.Errorf("invalid pubkey encoding: %w", err)
	}

	pkBytes, err := hex.DecodeString(pk)
	if err != nil || len(pkBytes) != 32 {
		return fmt.Errorf("invalid pubkey format/length: %w", err)
	}

	var noiseKey [32]byte
	copy(noiseKey[:], pkBytes)

	d.mu.RLock()
	wd := d.device
	d.mu.RUnlock()

	if wd == nil {
		return fmt.Errorf("device not started")
	}

	peer := wd.LookupPeer(noiseKey)
	if peer == nil {
		return fmt.Errorf("peer not found: %s", peerPubKey)
	}

	peer.SendTUNControl(data)
	return nil
}

// SendWUSP sends an encrypted Message Type 8 payload to a specific peer.
func (d *Device) SendWUSP(peerPubKey string, data []byte) error {
	pk, err := base64ToHex(peerPubKey)
	if err != nil {
		return fmt.Errorf("invalid pubkey encoding: %w", err)
	}

	pkBytes, err := hex.DecodeString(pk)
	if err != nil || len(pkBytes) != 32 {
		return fmt.Errorf("invalid pubkey format/length: %w", err)
	}

	var noiseKey [32]byte
	copy(noiseKey[:], pkBytes)

	d.mu.RLock()
	wd := d.device
	d.mu.RUnlock()

	if wd == nil {
		return fmt.Errorf("device not started")
	}

	peer := wd.LookupPeer(noiseKey)
	if peer == nil {
		return fmt.Errorf("peer not found: %s", peerPubKey)
	}

	if err := peer.SendWUSP(data); err != nil {
		return fmt.Errorf("send WUSP to peer %s: %w", peerPubKey, err)
	}
	return nil
}

// SendWUSPToServer sends an encrypted Message Type 8 payload to the configured server peer.
func (d *Device) SendWUSPToServer(data []byte) error {
	if d.config.Server.PublicKey == "" {
		return fmt.Errorf("server public key not configured")
	}
	return d.SendWUSP(d.config.Server.PublicKey, data)
}

// IsServerConnected reports whether there is an active (recent) WireGuard
// handshake with the server peer. Satisfies the agent's uspTransport interface.
func (d *Device) IsServerConnected() bool {
	return d.HasActiveHandshake()
}

func (d *Device) GetStats() (map[string]any, error) {
	return map[string]any{
		"id":        d.config.DeviceID,
		"connected": d.HasActiveHandshake(),
	}, nil
}

// activeHandshakeWindow is how old the last WireGuard handshake can be and still
// be considered "active". Must be >= RejectAfterTime (300s in this build) so
// that a session which hasn't re-keyed yet is not falsely declared dead.
// We use 8 minutes: one full session (300s) plus one RekeyAfterTime (120s) of
// slack so a delayed re-handshake doesn't trip the USP re-announce gate.
const activeHandshakeWindow = 8 * time.Minute

func (d *Device) HasActiveHandshake() bool {
	d.mu.RLock()
	wd := d.device
	d.mu.RUnlock()
	if wd == nil {
		log.Printf("[WG] HasActiveHandshake: device not started")
		return false
	}

	res, err := wd.IpcGet()
	if err != nil {
		log.Printf("[WG] HasActiveHandshake: IpcGet error: %v", err)
		return false
	}
	lines := strings.Split(res, "\n")
	peerCount := 0
	for _, line := range lines {
		if strings.HasPrefix(line, "public_key=") {
			peerCount++
		}
		if strings.HasPrefix(line, "last_handshake_time_sec=") {
			parts := strings.Split(line, "=")
			if len(parts) == 2 {
				ts, _ := strconv.ParseInt(strings.TrimSpace(parts[1]), 10, 64)
				age := time.Since(time.Unix(ts, 0))
				if ts > 0 && age < activeHandshakeWindow {
					diaglog.Printf("[WG] HasActiveHandshake: active (last handshake %s ago)", age.Round(time.Second))
					return true
				}
				log.Printf("[WG] HasActiveHandshake: peer handshake ts=%d age=%s (window=%s)",
					ts, age.Round(time.Second), activeHandshakeWindow)
			}
		}
	}
	if peerCount == 0 {
		log.Printf("[WG] HasActiveHandshake: no peers configured in WireGuard device")
	}
	return false
}

func (d *Device) GetTransferStats() (uint64, uint64, error) {
	d.mu.RLock()
	wd := d.device
	d.mu.RUnlock()
	if wd == nil {
		return 0, 0, fmt.Errorf("device not started")
	}

	res, err := wd.IpcGet()
	if err != nil {
		return 0, 0, err
	}

	var rx, tx uint64
	lines := strings.SplitSeq(res, "\n")
	for line := range lines {
		if strings.HasPrefix(line, "rx_bytes=") {
			parts := strings.Split(line, "=")
			if n, err := strconv.ParseUint(parts[1], 10, 64); err == nil {
				rx += n
			}
		}
		if strings.HasPrefix(line, "tx_bytes=") {
			parts := strings.Split(line, "=")
			if n, err := strconv.ParseUint(parts[1], 10, 64); err == nil {
				tx += n
			}
		}
	}
	return rx, tx, nil
}

// netstackUnsupportedReason is what features that need host routing report
// while the tunnel runs on the userspace netstack.
const netstackUnsupportedReason = "requires a system TUN device; this device runs the tunnel on the userspace netstack (no host routes)"

// errNetstackUnsupported is returned by features that need host routing.
var errNetstackUnsupported = errors.New(netstackUnsupportedReason)

// Seams for tests: creating a system TUN needs privileges, the netstack none.
var (
	createNativeTUN   = tun.CreateTUN
	createNetstackTUN = virtstack.CreateNetTUN
)

// UsesNetstack reports whether the tunnel runs on the userspace netstack
// instead of a system TUN. The mode follows Interface.TUNMode: a system TUN
// is only used when it is asked for, and a failure to create it is an error,
// never a silent fallback (a desktop would otherwise show "connected" with no
// host routes or DNS). Devices that never set TUNMode (fiberagent) always
// use the netstack.
func (d *Device) UsesNetstack() bool {
	return !d.config.Interface.TUNMode
}

// createTunnelDevice creates the tun.Device WireGuard runs on: a system TUN
// when Interface.TUNMode is set, otherwise the userspace netstack.
func (d *Device) createTunnelDevice(addrs []netip.Addr) (tun.Device, error) {
	// Fit the tunnel to the link that reaches the hub (lower only).
	if linkMTU, outerIPv6 := hubLinkMTU(d.hubEndpoint(), d.config.Server.Port); linkMTU > 0 {
		if mtu := effectiveTunnelMTU(d.config.Interface.MTU, linkMTU, outerIPv6); mtu != d.config.Interface.MTU {
			log.Printf("Tunnel MTU %d -> %d to fit the %d-byte link to the hub", d.config.Interface.MTU, mtu, linkMTU)
			d.mu.Lock() // NetworkSettings reads it from another goroutine
			d.config.Interface.MTU = mtu
			d.mu.Unlock()
		}
	}
	if h := embedded.Load(); h != nil {
		return d.startEmbeddedTUN(h)
	}
	if d.config.Interface.TUNMode {
		return d.startTUNMode(addrs)
	}
	log.Printf("TUN unavailable (tun_mode disabled in config); using userspace netstack")
	return d.startNetstackMode(addrs)
}

// startNetstackMode runs WireGuard on a gVisor userspace stack holding the
// overlay addresses. No interface, route, firewall rule or resolver is
// installed on the host; the agent reaches tunnel addresses through
// DialContext/DialTunnel.
func (d *Device) startNetstackMode(addrs []netip.Addr) (tun.Device, error) {
	mtu := d.config.Interface.MTU
	if mtu <= 0 {
		mtu = 1420
		d.mu.Lock()
		d.config.Interface.MTU = mtu
		d.mu.Unlock()
	}
	dns := parseDNSAddrs(d.config.Interface.DNS)
	tdev, ns, err := createNetstackTUN(addrs, dns, mtu)
	if err != nil {
		return nil, fmt.Errorf("create userspace netstack: %w", err)
	}
	d.mu.Lock()
	d.netstack = ns
	d.tunName = ""
	d.mu.Unlock()
	d.exitGuard.setTenant(d.config.Interface.Addresses, d.config.Server.AllowedIPs)
	log.Printf("Userspace netstack up: addresses=%v dns=%v mtu=%d", addrs, dns, mtu)
	return tdev, nil
}

// parseDNSAddrs keeps the IP literals of a DNS server list ("ip" or "ip:port").
func parseDNSAddrs(servers []string) []netip.Addr {
	var out []netip.Addr
	for _, s := range servers {
		s = strings.TrimSpace(s)
		if a, err := netip.ParseAddr(s); err == nil {
			out = append(out, a.Unmap())
		} else if ap, err := netip.ParseAddrPort(s); err == nil {
			out = append(out, ap.Addr().Unmap())
		}
	}
	return out
}

// tunnelNetstack is the netstack WireGuard runs on, or nil in system TUN mode
// (the TUN-mode helper stack is not attached to WireGuard and cannot carry
// traffic) and while stopped.
func (d *Device) tunnelNetstack() *virtstack.Net {
	if !d.UsesNetstack() {
		return nil
	}
	d.mu.RLock()
	defer d.mu.RUnlock()
	if !d.running {
		return nil
	}
	return d.netstack
}

// tunnelPrefixes are the destinations carried by the tunnel: this device's
// overlay subnets, the server's AllowedIPs (bar the default route) and
// tenant local-access routes.
func (d *Device) tunnelPrefixes() []netip.Prefix {
	var out []netip.Prefix
	for _, a := range d.config.Interface.Addresses {
		out = append(out, a.Masked())
	}
	add := func(s string) {
		if p, err := netip.ParsePrefix(strings.TrimSpace(s)); err == nil && p.Bits() > 0 {
			out = append(out, p.Masked())
		}
	}
	for _, s := range d.config.Server.AllowedIPs {
		add(s)
	}
	d.mu.RLock()
	for _, routes := range d.localAccessByOwner {
		for _, s := range routes {
			add(s)
		}
	}
	d.mu.RUnlock()
	return out
}

// InTunnel reports whether ip is reached through the tunnel.
func (d *Device) InTunnel(ip netip.Addr) bool {
	return prefixesContain(d.tunnelPrefixes(), ip.Unmap())
}

// DialContext dials address the way the host would reach it with the tunnel
// up: in netstack mode, destinations inside the tunnel go through the
// userspace stack (the host has no route to them); everything else, and
// everything in system TUN mode, uses the host network. Hostnames are
// resolved by the host resolver first. With a protect hook (Android,
// docs/embed-core-contract.md §6) host-network sockets are protected, so
// they stay out of the VPN, while tunnel destinations in system TUN mode
// (the VPN's own TUN) are dialed unprotected and enter it.
func (d *Device) DialContext(ctx context.Context, network, address string) (net.Conn, error) {
	// Same as http.DefaultTransport's dialer, so system TUN mode is unchanged.
	tunnel := &net.Dialer{Timeout: 30 * time.Second, KeepAlive: 30 * time.Second}
	host := sockprotect.Dialer(tunnel)
	ns := d.tunnelNetstack()
	if ns == nil && !sockprotect.Enabled() {
		return host.DialContext(ctx, network, address)
	}
	inTunnel := func(ctx context.Context, network, address string) (net.Conn, error) {
		if ns != nil {
			return ns.DialContext(ctx, network, address)
		}
		return tunnel.DialContext(ctx, network, address)
	}
	h, port, err := net.SplitHostPort(address)
	if err != nil {
		return host.DialContext(ctx, network, address)
	}
	if ip, err := netip.ParseAddr(h); err == nil {
		if d.InTunnel(ip) {
			return inTunnel(ctx, network, address)
		}
		return host.DialContext(ctx, network, address)
	}
	if ips, err := net.DefaultResolver.LookupNetIP(ctx, "ip", h); err == nil {
		for _, ip := range ips {
			if d.InTunnel(ip) {
				return inTunnel(ctx, network, net.JoinHostPort(ip.Unmap().String(), port))
			}
		}
	}
	return host.DialContext(ctx, network, address)
}

// DialTunnel dials through the userspace netstack (networks "tcp", "udp",
// "ping4", "ping6"; address "host:port", or a bare IP for ping). It fails
// in system TUN mode, where the host's own sockets reach the tunnel.
func (d *Device) DialTunnel(ctx context.Context, network, address string) (net.Conn, error) {
	ns := d.tunnelNetstack()
	if ns == nil {
		return nil, errors.New("tunnel netstack is not active")
	}
	return ns.DialContext(ctx, network, address)
}

// startTUNMode creates a native system TUN device for exit node functionality
// This allows the system to route all traffic through the WireGuard tunnel
func (d *Device) startTUNMode(addrs []netip.Addr) (tun.Device, error) {
	log.Printf("Initializing system TUN mode for exit node functionality...")

	tunName := d.config.Interface.TUNName
	if tunName == "" {
		tunName = "wantastic0"
	}

	// Create native TUN device
	nativeTun, err := createNativeTUN(tunName, d.config.Interface.MTU)
	if err != nil {
		return nil, fmt.Errorf("create native TUN device: %w", err)
	}

	d.nativeTun = nativeTun
	actualName, _ := nativeTun.Name()
	d.exitGuard.setTenant(d.config.Interface.Addresses, d.config.Server.AllowedIPs)
	d.tunName = actualName
	log.Printf("Created TUN interface: %s", actualName)

	if err := setupTUNInterface(actualName, d.config.Interface.Addresses); err != nil {
		log.Printf("Warning: failed to setup TUN interface networking: %v", err)
	}
	if mtu, err := nativeTun.MTU(); err == nil {
		if err := setTUNMTUOS(actualName, mtu); err != nil {
			log.Printf("Warning: failed to set MTU %d on %s: %v", mtu, actualName, err)
		}
	}

	// Create a parallel Userspace Netstack bound to the native TUN IP
	// This ensures P2P hole-punching and internal WireGuard routing is accelerated in Go userspace
	ns, err := d.createMinimalNetstack(addrs)
	if err != nil {
		log.Printf("Warning: hybrid virtstack creation failed: %v", err)
	} else {
		d.netstack = ns
		log.Printf("Initialized secondary userspace virtstack for P2P acceleration")
	}

	log.Printf("TUN mode initialized successfully on %s", actualName)
	return &exitGuardTUN{Device: nativeTun, guard: d.exitGuard}, nil
}

// cleanupTUNMode cleans up system routes and TUN interface
func (d *Device) cleanupTUNMode() {
	if d.nativeTun == nil {
		return // userspace netstack: closed with the WireGuard device
	}
	log.Printf("Cleaning up TUN mode...")
	d.nativeTun.Close()
	d.nativeTun = nil
	log.Printf("TUN mode cleanup complete")
}

// createMinimalNetstack creates a minimal netstack for DNS resolution in TUN mode
// This is needed because some code paths expect a netstack for DNS lookups
func (d *Device) createMinimalNetstack(addrs []netip.Addr) (*virtstack.Net, error) {
	// We create a minimal netstack that can forward DNS queries, using virtstack
	// We bind it strictly to the TUN interface's IP payload for any DNS requests
	// made by the CLI. CreateNetTUN returns the TUN interface and the Netstack.
	// Since we already created a TUN interface organically in startTUNMode, building another
	// overlapping structure will result in 2 interfaces, but we discard the extra one for now:
	_, ns, err := virtstack.CreateNetTUN(addrs, nil, d.config.Interface.MTU)
	if err != nil {
		return nil, fmt.Errorf("could not create virtstack: %v", err)
	}
	return ns, nil
}

// GetTUNName returns the name of the TUN interface (if in TUN mode)
func (d *Device) GetTUNName() string {
	d.mu.RLock()
	defer d.mu.RUnlock()
	return d.tunName
}

func base64ToHex(b64 string) (string, error) {
	db, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return "", err
	}
	return hex.EncodeToString(db), nil
}

type PeerInfo struct {
	PublicKey     string `json:"public_key"`
	AssignedIP    string `json:"assigned_ip"` // VPN IP (e.g. "172.16.0.12")
	Hostname      string `json:"hostname"`
	Endpoint      string `json:"endpoint"`
	RxBytes       uint64 `json:"rx_bytes"`
	TxBytes       uint64 `json:"tx_bytes"`
	IsP2P         bool   `json:"is_p2p"`
	P2PState      string `json:"p2p_state"` // "discovered"|"trying"|"established"|"failed"|""
	LastHandshake int64  `json:"last_handshake"`
}

// GetDetailedPeers returns live peer topology: WireGuard IPC data merged with
// P2P-discovered peers so the systray always shows all network participants,
// even before a P2P punch succeeds (relay-only peers).
func (d *Device) GetDetailedPeers() []PeerInfo {
	d.mu.RLock()
	wd := d.device
	srvHex, _ := base64ToHex(d.config.Server.PublicKey)
	d.mu.RUnlock()

	if wd == nil {
		return nil
	}

	// --- Phase 1: read WireGuard IPC state (server + punched P2P peers) ---
	byPubKey := make(map[string]*PeerInfo)

	if ipcState, err := wd.IpcGet(); err == nil {
		var cur *PeerInfo
		scanner := bufio.NewScanner(strings.NewReader(ipcState))
		for scanner.Scan() {
			line := scanner.Text()
			parts := strings.SplitN(line, "=", 2)
			if len(parts) != 2 {
				continue
			}
			key, val := parts[0], parts[1]
			switch key {
			case "public_key":
				if cur != nil {
					byPubKey[cur.PublicKey] = cur
				}
				cur = &PeerInfo{
					PublicKey: val,
					Hostname:  d.getPeerHostname(val),
				}
				if val != srvHex {
					cur.IsP2P = true
					cur.P2PState = "established"
				}
			case "endpoint":
				if cur != nil {
					cur.Endpoint = val
				}
			case "rx_bytes":
				if cur != nil {
					cur.RxBytes, _ = strconv.ParseUint(val, 10, 64)
				}
			case "tx_bytes":
				if cur != nil {
					cur.TxBytes, _ = strconv.ParseUint(val, 10, 64)
				}
			case "last_handshake_time_sec":
				if cur != nil {
					cur.LastHandshake, _ = strconv.ParseInt(val, 10, 64)
				}
			case "allowed_ip":
				// First /32 allowed_ip on a non-server peer is its VPN IP
				if cur != nil && cur.IsP2P && cur.AssignedIP == "" {
					if strings.HasSuffix(val, "/32") {
						cur.AssignedIP = strings.TrimSuffix(val, "/32")
					}
				}
			}
		}
		if cur != nil {
			byPubKey[cur.PublicKey] = cur
		}
	}

	// --- Phase 2: merge P2P-discovered peers (pre-punch and relay peers) ---
	p2pClient := wd.GetP2PClient()
	if p2pClient != nil {
		for _, dp := range p2pClient.GetDiscoveredPeers() {
			pubHex := fmt.Sprintf("%x", dp.PublicKey[:])
			if pubHex == srvHex {
				continue // skip the server
			}

			stateStr := p2pStateString(dp.State)
			assignedIP := ""
			if len(dp.AssignedIP) == 4 {
				assignedIP = dp.AssignedIP.String()
			}

			if info, ok := byPubKey[pubHex]; ok {
				// Already in WireGuard IPC — just enrich with P2P state and IP
				info.P2PState = stateStr
				if info.AssignedIP == "" {
					info.AssignedIP = assignedIP
				}
				if info.Endpoint == "" {
					info.Endpoint = p2pObservedEndpoint(dp)
				}
				if info.Hostname == "" {
					info.Hostname = d.getPeerHostname(pubHex)
				}
			} else {
				// Relay-only peer: not yet in WireGuard, add it
				byPubKey[pubHex] = &PeerInfo{
					PublicKey:  pubHex,
					AssignedIP: assignedIP,
					Hostname:   d.getPeerHostname(pubHex),
					Endpoint:   p2pObservedEndpoint(dp),
					IsP2P:      true,
					P2PState:   stateStr,
				}
			}
		}
	}

	// Collect and return — server first, then peers sorted by VPN IP
	infos := make([]PeerInfo, 0, len(byPubKey))
	for _, info := range byPubKey {
		infos = append(infos, *info)
	}
	sort.Slice(infos, func(i, j int) bool {
		return peerInfoSortLess(infos[i], infos[j])
	})
	return infos
}

// p2pObservedEndpoint is the peer's public address as the coordinator sees
// it, shown while no direct WireGuard endpoint exists yet.
func p2pObservedEndpoint(dp *wgdevice.DiscoveredPeer) string {
	addr := dp.ObservedAddr
	if addr.Port <= 0 || addr.IP == nil || addr.IP.IsUnspecified() {
		return ""
	}
	return addr.String()
}

// getPeerHostname names a peer by its hex public key: a locally learned
// hostname first, else the device name the coordinator sent with the peer list.
func (d *Device) getPeerHostname(publicKey string) string {
	if publicKey == "" {
		return ""
	}
	d.peerHostnamesMu.RLock()
	name := d.peerHostnames[publicKey]
	d.peerHostnamesMu.RUnlock()
	if name != "" {
		return name
	}
	wd := d.wg.Load()
	if wd == nil {
		return ""
	}
	client := wd.GetP2PClient()
	raw, err := hex.DecodeString(publicKey)
	if client == nil || err != nil || len(raw) != wgdevice.NoisePublicKeySize {
		return ""
	}
	var key wgdevice.NoisePublicKey
	copy(key[:], raw)
	return client.PeerName(key)
}

func (d *Device) setPeerHostname(publicKey, hostname string) {
	hostname = strings.TrimSpace(hostname)
	if publicKey == "" || hostname == "" {
		return
	}
	d.peerHostnamesMu.Lock()
	d.peerHostnames[publicKey] = hostname
	d.peerHostnamesMu.Unlock()
}

func peerInfoSortLess(a, b PeerInfo) bool {
	aAddr, aErr := netip.ParseAddr(a.AssignedIP)
	bAddr, bErr := netip.ParseAddr(b.AssignedIP)
	switch {
	case aErr == nil && bErr == nil:
		if cmp := aAddr.Compare(bAddr); cmp != 0 {
			return cmp < 0
		}
	case aErr == nil:
		return true
	case bErr == nil:
		return false
	}

	if a.Hostname != b.Hostname {
		if a.Hostname == "" {
			return false
		}
		if b.Hostname == "" {
			return true
		}
		return a.Hostname < b.Hostname
	}
	if a.AssignedIP != b.AssignedIP {
		if a.AssignedIP == "" {
			return false
		}
		if b.AssignedIP == "" {
			return true
		}
		return a.AssignedIP < b.AssignedIP
	}
	return a.PublicKey < b.PublicKey
}

func p2pStateString(s wgdevice.P2PState) string {
	switch s {
	case wgdevice.P2PStateDiscovered:
		return "discovered"
	case wgdevice.P2PStateTrying:
		return "trying"
	case wgdevice.P2PStateEstablished:
		return "established"
	case wgdevice.P2PStateFailed:
		return "failed"
	default:
		return ""
	}
}
