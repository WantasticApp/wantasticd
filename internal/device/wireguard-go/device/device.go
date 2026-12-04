/* SPDX-License-Identifier: MIT
 *
 * Copyright (C) 2017-2025 WireGuard LLC. All Rights Reserved.
 */

package device

import (
	"net"
	"net/netip"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"wantastic-agent/internal/device/wireguard-go/conn"
	"wantastic-agent/internal/device/wireguard-go/ratelimiter"
	"wantastic-agent/internal/device/wireguard-go/rwcancel"
	"wantastic-agent/internal/device/wireguard-go/tun"
)

type Device struct {
	state struct {
		// state holds the device's state. It is accessed atomically.
		// Use the device.deviceState method to read it.
		// device.deviceState does not acquire the mutex, so it captures only a snapshot.
		// During state transitions, the state variable is updated before the device itself.
		// The state is thus either the current state of the device or
		// the intended future state of the device.
		// For example, while executing a call to Up, state will be deviceStateUp.
		// There is no guarantee that that intended future state of the device
		// will become the actual state; Up can fail.
		// The device can also change state multiple times between time of check and time of use.
		// Unsynchronized uses of state must therefore be advisory/best-effort only.
		state atomic.Uint32 // actually a deviceState, but typed uint32 for convenience
		// stopping blocks until all inputs to Device have been closed.
		stopping sync.WaitGroup
		// mu protects state changes.
		sync.Mutex
	}

	net struct {
		stopping sync.WaitGroup
		sync.RWMutex
		bind          conn.Bind // bind interface
		netlinkCancel *rwcancel.RWCancel
		port          uint16 // listening port
		fwmark        uint32 // mark value (0 = disabled)
		brokenRoaming bool
	}

	staticIdentity struct {
		sync.RWMutex
		privateKey NoisePrivateKey
		publicKey  NoisePublicKey
	}

	peers struct {
		sync.RWMutex // protects keyMap
		keyMap       map[NoisePublicKey]*Peer
	}

	rate struct {
		underLoadUntil atomic.Int64
		limiter        ratelimiter.Ratelimiter
	}

	allowedips    AllowedIPs
	indexTable    IndexTable
	cookieChecker CookieChecker

	pool struct {
		inboundElementsContainer  *WaitPool
		outboundElementsContainer *WaitPool
		messageBuffers            *WaitPool
		inboundElements           *WaitPool
		outboundElements          *WaitPool
	}

	queue struct {
		encryption *outboundQueue
		decryption *inboundQueue
		handshake  *handshakeQueue
	}

	tun struct {
		device tun.Device
		mtu    atomic.Int32
	}

	ipcMutex      sync.RWMutex
	closed        chan struct{}
	log           *Logger
	wuspHandler   func(*Peer, []byte)
	punchHandler  func(*Peer, []byte)
	wuspFragments struct {
		sync.Mutex
		nextID  atomic.Uint64
		pending map[wuspFragmentKey]*wuspFragmentAssembly
		// bytesByPeer is the per-peer memory held by pending assemblies.
		bytesByPeer map[*Peer]int
	}
	p2pMu               sync.Mutex
	p2pClient           atomic.Pointer[P2PClient]
	tunControlHandler   func(*Peer, []byte) // Handler for P2P TUN mode coordination (message type 7)
	addPeerRouteHandler func(net.IP)        // Handler for dynamically adding P2P peer routes to TUN

	// ownAddrs are the tunnel's own overlay addresses (SetOwnAddresses),
	// which are never P2P candidates.
	ownAddrs atomic.Pointer[[]netip.Addr]
	// p2pIdleSweep lets the P2P client run the idle sweep
	// (SetP2PIdleSweep).
	p2pIdleSweep atomic.Bool

	// aclReceiverDeny is the phase-3 receiver-side ACL backstop: the hub-computed
	// set of source overlay /32s this client must drop inbound from, even over a
	// direct P2P tunnel. nil ⇒ no filtering and no per-packet cost (the empty /
	// non-strict case). The source IP checked against it is crypto-authenticated
	// by allowedips.Lookup in the receive path, so it cannot be spoofed.
	aclReceiverDeny atomic.Pointer[receiverDenySet]
}

// receiverDenySet is an immutable, atomically-swapped snapshot of the deny set.
// m is keyed by the raw big-endian address bytes (4 for v4, 16 for v6) so the
// hot path can test membership with an allocation-free m[string(src)] lookup.
// serverKey carves out the hub/relay peer: traffic arriving via the coordinator
// peer is already authoritatively filtered hub-side and is never dropped here.
type receiverDenySet struct {
	m         map[string]struct{}
	serverKey NoisePublicKey
}

// SetReceiverACLDenySet installs (or clears, with an empty set) the receiver deny
// set. Called from the outer device on an ApplyReceiverACL control message. An
// empty set stores nil so the hot path stays a single nil check.
func (device *Device) SetReceiverACLDenySet(addrs [][]byte, serverKey NoisePublicKey) {
	if len(addrs) == 0 {
		device.aclReceiverDeny.Store(nil)
		return
	}
	m := make(map[string]struct{}, len(addrs))
	for _, a := range addrs {
		m[string(a)] = struct{}{}
	}
	device.aclReceiverDeny.Store(&receiverDenySet{m: m, serverKey: serverKey})
}

// receiverACLDrop reports whether a decrypted inbound packet must be dropped by
// the phase-3 receiver ACL. src is the crypto-authenticated source overlay
// address (4 or 16 bytes). Hot path: one atomic load + nil check when no deny
// set is installed. Carve-out: traffic arriving via the hub/relay (coordinator)
// peer is never dropped — the hub already filtered it authoritatively, and the
// deny set only names other peers' overlay /32s so control/return traffic from
// the server peer can never match anyway.
func (device *Device) receiverACLDrop(peer *Peer, src []byte) bool {
	ds := device.aclReceiverDeny.Load()
	if ds == nil {
		return false
	}
	if !ds.serverKey.IsZero() && peer != nil && ds.serverKey.Equals(peer.handshake.remoteStatic) {
		return false
	}
	_, denied := ds.m[string(src)]
	return denied
}

// receiverDenyContains reports whether key (raw big-endian address bytes) is in
// the installed receiver deny set. Lockless (one atomic load). Used by the P2P
// promotion paths to refuse a direct tunnel to a denied target — independent of
// the per-packet drop (no server-peer carve-out: this tests a target IP, not a
// received packet's arrival peer).
func (device *Device) receiverDenyContains(key string) bool {
	if key == "" {
		return false
	}
	ds := device.aclReceiverDeny.Load()
	if ds == nil {
		return false
	}
	_, ok := ds.m[key]
	return ok
}

func (device *Device) SetWUSPHandler(handler func(*Peer, []byte)) {
	device.wuspHandler = handler
}

// SetPunchHandler is kept for callers; the handler is never invoked since the
// unauthenticated 56-byte punch was removed. Punches are the MAC'd 45-byte
// packets the P2P client handles.
func (device *Device) SetPunchHandler(handler func(*Peer, []byte)) {
	device.punchHandler = handler
}

func (device *Device) SetTUNControlHandler(handler func(*Peer, []byte)) {
	device.tunControlHandler = handler
}

func (device *Device) SetAddPeerRouteHandler(handler func(net.IP)) {
	device.addPeerRouteHandler = handler
}

// deviceState represents the state of a Device.
// There are three states: down, up, closed.
// Transitions:
//
//	down -----+
//	  ↑↓      ↓
//	  up -> closed
type deviceState uint32

//go:generate go run golang.org/x/tools/cmd/stringer -type deviceState -trimprefix=deviceState
const (
	deviceStateDown deviceState = iota
	deviceStateUp
	deviceStateClosed
)

// deviceState returns device.state.state as a deviceState
// See those docs for how to interpret this value.
func (device *Device) deviceState() deviceState {
	return deviceState(device.state.state.Load())
}

// isClosed reports whether the device is closed (or is closing).
// See device.state.state comments for how to interpret this value.
func (device *Device) isClosed() bool {
	return device.deviceState() == deviceStateClosed
}

// isUp reports whether the device is up (or is attempting to come up).
// See device.state.state comments for how to interpret this value.
func (device *Device) isUp() bool {
	return device.deviceState() == deviceStateUp
}

// Must hold device.peers.Lock()
func removePeerLocked(device *Device, peer *Peer, key NoisePublicKey) {
	// stop routing and processing of packets
	device.allowedips.RemoveByPeer(peer)
	peer.Stop()

	// remove from peer map
	delete(device.peers.keyMap, key)
}

// changeState attempts to change the device state to match want.
func (device *Device) changeState(want deviceState) (err error) {
	device.state.Lock()
	defer device.state.Unlock()
	old := device.deviceState()
	if old == deviceStateClosed {
		// once closed, always closed
		device.log.Verbosef("Interface closed, ignored requested state %s", want)
		return nil
	}
	switch want {
	case old:
		return nil
	case deviceStateUp:
		device.state.state.Store(uint32(deviceStateUp))
		err = device.upLocked()
		if err == nil {
			break
		}
		fallthrough // up failed; bring the device all the way back down
	case deviceStateDown:
		device.state.state.Store(uint32(deviceStateDown))
		errDown := device.downLocked()
		if err == nil {
			err = errDown
		}
	}
	device.log.Verbosef("Interface state was %s, requested %s, now %s", old, want, device.deviceState())
	return
}

// upLocked attempts to bring the device up and reports whether it succeeded.
// The caller must hold device.state.mu and is responsible for updating device.state.state.
func (device *Device) upLocked() error {
	if err := device.BindUpdate(); err != nil {
		device.log.Errorf("Unable to update bind: %v", err)
		return err
	}

	// The IPC set operation waits for peers to be created before calling Start() on them,
	// so if there's a concurrent IPC set request happening, we should wait for it to complete.
	device.ipcMutex.Lock()
	defer device.ipcMutex.Unlock()

	device.peers.RLock()
	for _, peer := range device.peers.keyMap {
		peer.Start()
		if peer.persistentKeepaliveInterval.Load() > 0 {
			peer.SendKeepalive()
		}
	}
	device.peers.RUnlock()
	return nil
}

// downLocked attempts to bring the device down.
// The caller must hold device.state.mu and is responsible for updating device.state.state.
func (device *Device) downLocked() error {
	err := device.BindClose()
	if err != nil {
		device.log.Errorf("Bind close failed: %v", err)
	}

	device.peers.RLock()
	for _, peer := range device.peers.keyMap {
		peer.Stop()
	}
	device.peers.RUnlock()
	return err
}

func (device *Device) Up() error {
	return device.changeState(deviceStateUp)
}

func (device *Device) Down() error {
	return device.changeState(deviceStateDown)
}

func (device *Device) IsUnderLoad() bool {
	// check if currently under load
	now := time.Now()
	underLoad := len(device.queue.handshake.c) >= QueueHandshakeSize/8
	if underLoad {
		device.rate.underLoadUntil.Store(now.Add(UnderLoadAfterTime).UnixNano())
		return true
	}
	// check if recently under load
	return device.rate.underLoadUntil.Load() > now.UnixNano()
}

func (device *Device) SetPrivateKey(sk NoisePrivateKey) error {
	// lock required resources

	device.staticIdentity.Lock()
	defer device.staticIdentity.Unlock()

	if sk.Equals(device.staticIdentity.privateKey) {
		return nil
	}

	device.peers.Lock()
	defer device.peers.Unlock()

	lockedPeers := make([]*Peer, 0, len(device.peers.keyMap))
	for _, peer := range device.peers.keyMap {
		peer.handshake.mutex.RLock()
		lockedPeers = append(lockedPeers, peer)
	}

	// remove peers with matching public keys

	publicKey := sk.publicKey()
	for key, peer := range device.peers.keyMap {
		if peer.handshake.remoteStatic.Equals(publicKey) {
			peer.handshake.mutex.RUnlock()
			removePeerLocked(device, peer, key)
			peer.handshake.mutex.RLock()
		}
	}

	// update key material

	device.staticIdentity.privateKey = sk
	device.staticIdentity.publicKey = publicKey
	device.cookieChecker.Init(publicKey)

	// do static-static DH pre-computations

	expiredPeers := make([]*Peer, 0, len(device.peers.keyMap))
	for _, peer := range device.peers.keyMap {
		handshake := &peer.handshake
		handshake.precomputedStaticStatic, _ = device.staticIdentity.privateKey.sharedSecret(handshake.remoteStatic)
		expiredPeers = append(expiredPeers, peer)
	}

	for _, peer := range lockedPeers {
		peer.handshake.mutex.RUnlock()
	}
	for _, peer := range expiredPeers {
		peer.ExpireCurrentKeypairs()
	}

	return nil
}

func NewDevice(tunDevice tun.Device, bind conn.Bind, logger *Logger) *Device {
	device := new(Device)
	device.state.state.Store(uint32(deviceStateDown))
	device.closed = make(chan struct{})
	device.log = logger
	device.net.bind = bind
	device.tun.device = tunDevice
	mtu, err := device.tun.device.MTU()
	if err != nil {
		device.log.Errorf("Trouble determining MTU, assuming default: %v", err)
		mtu = DefaultMTU
	}
	device.tun.mtu.Store(int32(mtu))
	device.peers.keyMap = make(map[NoisePublicKey]*Peer)
	device.wuspFragments.pending = make(map[wuspFragmentKey]*wuspFragmentAssembly)
	device.wuspFragments.bytesByPeer = make(map[*Peer]int)
	device.rate.limiter.Init()
	device.indexTable.Init()

	device.PopulatePools()

	// create queues

	device.queue.handshake = newHandshakeQueue()
	device.queue.encryption = newOutboundQueue()
	device.queue.decryption = newInboundQueue()

	// start workers

	cpus := runtime.NumCPU()
	device.state.stopping.Wait()
	device.queue.encryption.wg.Add(cpus) // One for each RoutineHandshake
	for i := 0; i < cpus; i++ {
		go device.RoutineEncryption(i + 1)
		go device.RoutineDecryption(i + 1)
		go device.RoutineHandshake(i + 1)
	}

	device.state.stopping.Add(1)      // RoutineReadFromTUN
	device.queue.encryption.wg.Add(1) // RoutineReadFromTUN
	go device.RoutineReadFromTUN()
	go device.RoutineTUNEventReader()

	return device
}

// StartP2P initializes and starts the P2P client subsystem. Passing the
// configured coordinator key avoids guessing the coordinator after direct
// peers have been added to the WireGuard device.
func (device *Device) StartP2P(serverKeys ...NoisePublicKey) {
	device.p2pMu.Lock()
	defer device.p2pMu.Unlock()
	if device.p2pClient.Load() != nil || device.isClosed() {
		return
	}
	client := NewP2PClient(device, serverKeys...)
	device.p2pClient.Store(client)
	client.Start()
	device.log.Verbosef("[P2P] Client subsystem started")
}

// SetP2PIdleSweep allows the P2P client's idle sweep (p2p_sweep.go): only
// embedded mode (the app extension) sets it; daemons punch idle peers only
// to pre-warm the exit node and recently direct peers. The hub must allow
// it too (HubCaps). Call it before StartP2P; a running client follows as
// well.
func (device *Device) SetP2PIdleSweep(on bool) {
	device.p2pIdleSweep.Store(on)
	if c := device.p2pClient.Load(); c != nil {
		c.sweepLocal.Store(on)
	}
}

// SetOwnAddresses records the tunnel's own overlay addresses (the
// configured interface addresses). The P2P client never announces them as
// candidates. Call it before StartP2P, whose first Register goes out at once.
func (device *Device) SetOwnAddresses(prefixes []netip.Prefix) {
	addrs := make([]netip.Addr, 0, len(prefixes))
	for _, p := range prefixes {
		if p.IsValid() {
			addrs = append(addrs, p.Addr().Unmap())
		}
	}
	device.ownAddrs.Store(&addrs)
}

// RefreshIPv6Source asks the bind (unwrapping wrappers such as the hub's
// TCP fallback) to re-pin its macOS IPv6 source address if the pinned one is
// stale; announced is this device's IPv6 P2P candidates, or nil to re-pin
// only a source that left its interface (conn.StdNetBind.RefreshIPv6Source).
// It reports whether the pin changed; a bind without a pin does nothing.
func (device *Device) RefreshIPv6Source(announced []netip.Addr) bool {
	device.net.RLock()
	bind := device.net.bind
	device.net.RUnlock()
	for bind != nil {
		if r, ok := bind.(interface {
			RefreshIPv6Source([]netip.Addr) bool
		}); ok {
			return r.RefreshIPv6Source(announced)
		}
		u, ok := bind.(interface{ Unwrap() conn.Bind })
		if !ok {
			return false
		}
		bind = u.Unwrap()
	}
	return false
}

// ListenPort returns the UDP port the device is bound to (0 before Up).
func (device *Device) ListenPort() uint16 {
	device.net.RLock()
	defer device.net.RUnlock()
	return device.net.port
}

// GetP2PClient returns the P2P client instance if started
func (device *Device) GetP2PClient() *P2PClient {
	return device.p2pClient.Load()
}

// BatchSize returns the BatchSize for the device as a whole which is the max of
// the bind batch size and the tun batch size. The batch size reported by device
// is the size used to construct memory pools, and is the allowed batch size for
// the lifetime of the device.
func (device *Device) BatchSize() int {
	size := device.net.bind.BatchSize()
	dSize := device.tun.device.BatchSize()
	if size < dSize {
		size = dSize
	}
	return size
}

func (device *Device) LookupPeer(pk NoisePublicKey) *Peer {
	device.peers.RLock()
	defer device.peers.RUnlock()

	return device.peers.keyMap[pk]
}

func (device *Device) LookupPeerByEndpoint(endpoint conn.Endpoint) *Peer {
	if endpoint == nil {
		return nil
	}
	endpointStr := endpoint.DstToString()

	device.peers.RLock()
	defer device.peers.RUnlock()

	for _, peer := range device.peers.keyMap {
		peer.endpoint.Lock()
		ep := peer.endpoint.val
		peer.endpoint.Unlock()

		if ep != nil && ep.DstToString() == endpointStr {
			return peer
		}
	}
	return nil
}

func (device *Device) RemovePeer(key NoisePublicKey) {
	device.peers.Lock()
	defer device.peers.Unlock()
	// stop peer and remove from routing

	peer, ok := device.peers.keyMap[key]
	if ok {
		removePeerLocked(device, peer, key)
	}
}

func (device *Device) RemoveAllPeers() {
	device.peers.Lock()
	defer device.peers.Unlock()

	for key, peer := range device.peers.keyMap {
		removePeerLocked(device, peer, key)
	}

	device.peers.keyMap = make(map[NoisePublicKey]*Peer)
}

func (device *Device) Close() {
	device.state.Lock()
	defer device.state.Unlock()
	if device.isClosed() {
		return
	}
	device.state.state.Store(uint32(deviceStateClosed))
	device.log.Verbosef("Device closing")

	// Stop P2P workers before taking ipcMutex. Promotion workers can be inside
	// IpcSet, so the inverse order can deadlock shutdown.
	device.p2pMu.Lock()
	p2pClient := device.p2pClient.Swap(nil)
	device.p2pMu.Unlock()
	if p2pClient != nil {
		p2pClient.Close()
	}

	device.ipcMutex.Lock()
	defer device.ipcMutex.Unlock()

	device.tun.device.Close()
	device.downLocked()

	// Remove peers before closing queues,
	// because peers assume that queues are active.
	device.RemoveAllPeers()

	// We kept a reference to the encryption and decryption queues,
	// in case we started any new peers that might write to them.
	// No new peers are coming; we are done with these queues.
	device.queue.encryption.wg.Done()
	device.queue.decryption.wg.Done()
	device.queue.handshake.wg.Done()
	device.state.stopping.Wait()

	device.rate.limiter.Close()

	device.log.Verbosef("Device closed")
	close(device.closed)
}

func (device *Device) Wait() chan struct{} {
	return device.closed
}

func (device *Device) SendKeepalivesToPeersWithCurrentKeypair() {
	if !device.isUp() {
		return
	}

	device.peers.RLock()
	for _, peer := range device.peers.keyMap {
		peer.keypairs.RLock()
		sendKeepalive := peer.keypairs.current != nil && !peer.keypairs.current.created.Add(RejectAfterTime).Before(time.Now())
		peer.keypairs.RUnlock()
		if sendKeepalive {
			peer.SendKeepalive()
		}
	}
	device.peers.RUnlock()
}

// closeBindLocked closes the device's net.bind.
// The caller must hold the net mutex.
func closeBindLocked(device *Device) error {
	var err error
	netc := &device.net
	if netc.netlinkCancel != nil {
		netc.netlinkCancel.Cancel()
	}
	if netc.bind != nil {
		err = netc.bind.Close()
	}
	netc.stopping.Wait()
	return err
}

func (device *Device) Bind() conn.Bind {
	device.net.Lock()
	defer device.net.Unlock()
	return device.net.bind
}

func (device *Device) BindSetMark(mark uint32) error {
	device.net.Lock()
	defer device.net.Unlock()

	// check if modified
	if device.net.fwmark == mark {
		return nil
	}

	// update fwmark on existing bind
	device.net.fwmark = mark
	if device.isUp() && device.net.bind != nil {
		if err := device.net.bind.SetMark(mark); err != nil {
			return err
		}
	}

	// clear cached source addresses
	device.peers.RLock()
	for _, peer := range device.peers.keyMap {
		peer.markEndpointSrcForClearing()
	}
	device.peers.RUnlock()

	return nil
}

func (device *Device) BindUpdate() error {
	device.net.Lock()
	defer device.net.Unlock()

	// close existing sockets
	if err := closeBindLocked(device); err != nil {
		return err
	}

	// open new sockets
	if !device.isUp() {
		return nil
	}

	// bind to new port
	var err error
	var recvFns []conn.ReceiveFunc
	netc := &device.net

	recvFns, netc.port, err = netc.bind.Open(netc.port)
	if err != nil {
		netc.port = 0
		return err
	}

	netc.netlinkCancel, err = device.startRouteListener(netc.bind)
	if err != nil {
		netc.bind.Close()
		netc.port = 0
		return err
	}

	// set fwmark
	if netc.fwmark != 0 {
		err = netc.bind.SetMark(netc.fwmark)
		if err != nil {
			return err
		}
	}

	// clear cached source addresses
	device.peers.RLock()
	for _, peer := range device.peers.keyMap {
		peer.markEndpointSrcForClearing()
	}
	device.peers.RUnlock()

	// start receiving routines
	device.net.stopping.Add(len(recvFns))
	device.queue.decryption.wg.Add(len(recvFns)) // each RoutineReceiveIncoming goroutine writes to device.queue.decryption
	device.queue.handshake.wg.Add(len(recvFns))  // each RoutineReceiveIncoming goroutine writes to device.queue.handshake
	batchSize := netc.bind.BatchSize()
	for _, fn := range recvFns {
		go device.RoutineReceiveIncoming(batchSize, fn)
	}

	device.log.Verbosef("UDP bind has been updated")
	return nil
}

func (device *Device) BindClose() error {
	device.net.Lock()
	err := closeBindLocked(device)
	device.net.Unlock()
	return err
}
