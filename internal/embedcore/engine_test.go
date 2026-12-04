package embedcore

import (
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/netip"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"

	"golang.org/x/crypto/curve25519"
	"golang.org/x/net/icmp"
	"golang.org/x/net/ipv4"
	"golang.org/x/sys/unix"

	"wantastic-agent/internal/accounts"
	"wantastic-agent/internal/config"
	"wantastic-agent/internal/device"
	"wantastic-agent/internal/device/wireguard-go/conn"
	wgdevice "wantastic-agent/internal/device/wireguard-go/device"
	"wantastic-agent/internal/device/wireguard-go/tun/netstack"
)

func newKey(t *testing.T) (priv, pub [32]byte) {
	t.Helper()
	if _, err := rand.Read(priv[:]); err != nil {
		t.Fatal(err)
	}
	priv[0] &= 248
	priv[31] = priv[31]&127 | 64
	curve25519.ScalarBaseMult(&pub, &priv)
	return priv, pub
}

// startHub runs a plain WireGuard peer on a userspace stack at 10.99.0.1,
// standing in for the Wantastic hub: it accepts the client 10.99.0.2.
func startHub(t *testing.T, clientPub [32]byte) (pub [32]byte, port int, ns *netstack.Net) {
	t.Helper()
	priv, pub := newKey(t)
	tdev, ns, err := netstack.CreateNetTUN([]netip.Addr{netip.MustParseAddr("10.99.0.1")}, nil, 1380)
	if err != nil {
		t.Fatal(err)
	}
	hub := wgdevice.NewDevice(tdev, conn.NewDefaultBind(), wgdevice.NewLogger(wgdevice.LogLevelSilent, "hub "))
	t.Cleanup(hub.Close)
	cfg := fmt.Sprintf("private_key=%s\nlisten_port=0\npublic_key=%s\nallowed_ip=10.99.0.2/32\n",
		hex.EncodeToString(priv[:]), hex.EncodeToString(clientPub[:]))
	if err := hub.IpcSet(cfg); err != nil {
		t.Fatal(err)
	}
	if err := hub.Up(); err != nil {
		t.Fatal(err)
	}
	return pub, int(hub.ListenPort()), ns
}

func call(t *testing.T, req string) map[string]any {
	t.Helper()
	var out map[string]any
	if err := json.Unmarshal(request([]byte(req)), &out); err != nil {
		t.Fatalf("%s: %v", req, err)
	}
	return out
}

func settings(t *testing.T) map[string]any {
	t.Helper()
	var out map[string]any
	b, _ := json.Marshal(networkSettings())
	if err := json.Unmarshal(b, &out); err != nil {
		t.Fatal(err)
	}
	return out
}

func strs(v any) []string {
	var out []string
	for _, x := range v.([]any) {
		out = append(out, x.(string))
	}
	return out
}

// requireEmbeddedPlatform skips a test that starts the core: embedded mode
// exists only where an app hosts the core (internal/device/embedded_other.go
// refuses it elsewhere, e.g. on the Linux CI runner).
func requireEmbeddedPlatform(t *testing.T) {
	t.Helper()
	switch runtime.GOOS {
	case "darwin", "ios", "android":
	default:
		t.Skipf("embedded mode is not available on %s", runtime.GOOS)
	}
}

// TestEmbeddedEngine starts the core in embedded mode on a socketpair that
// stands in for the extension's utun, against a local WireGuard hub, and
// checks the request API, the network settings and the packet path through
// the fd in both directions.
func TestEmbeddedEngine(t *testing.T) {
	requireEmbeddedPlatform(t)
	clientPriv, clientPub := newKey(t)
	hubPub, hubPort, hubNet := startHub(t, clientPub)

	tunFD, hostFD := socketpair(t)

	got := make(chan string, 64)
	events.setHook(func(kind string) {
		select {
		case got <- kind:
		default:
		}
	})
	defer events.setHook(nil)

	accountConfig := func(priv [32]byte, addr string) map[string]any {
		return map[string]any{
			"device_id":   "embedcore-test",
			"private_key": base64.StdEncoding.EncodeToString(priv[:]),
			"server": map[string]any{
				"endpoint":             "127.0.0.1",
				"port":                 hubPort,
				"public_key":           base64.StdEncoding.EncodeToString(hubPub[:]),
				"allowed_ips":          []string{"10.99.0.0/24"},
				"persistent_keepalive": 1,
			},
			"interface": map[string]any{
				"addresses": []string{addr},
				"mtu":       1380,
				"dns":       []string{"10.99.0.1", "1.1.1.1"},
			},
			"disable_port_mapping": true,
		}
	}
	cfg, _ := json.Marshal(accountConfig(clientPriv, "10.99.0.2/32"))
	stateDir := t.TempDir()
	if err := start(string(cfg), tunFD, stateDir); err != nil {
		t.Fatalf("start: %v", err)
	}
	defer stop()
	if err := start(string(cfg), tunFD, t.TempDir()); err == nil {
		t.Fatal("a second start succeeded")
	}

	st := call(t, `{"op":"status"}`)
	if st["ok"] != true || st["running"] != true || st["device_running"] != true || st["tun_mode"] != true {
		t.Fatalf("status = %v", st)
	}
	if ips := strs(st["ips"]); !slices.Equal(ips, []string{"10.99.0.2/32"}) {
		t.Fatalf("status ips = %v", ips)
	}

	ns := settings(t)
	if !slices.Equal(strs(ns["addresses"]), []string{"10.99.0.2/32"}) ||
		ns["mtu"] != float64(1380) ||
		!slices.Equal(strs(ns["included_routes"]), []string{"10.99.0.0/24"}) ||
		!slices.Equal(strs(ns["excluded_routes"]), []string{"127.0.0.1/32"}) ||
		ns["default_route"] != false ||
		// Split DNS: only the tenant resolver, only the account's names
		// (the public fallback would see them outside the tunnel).
		!slices.Equal(strs(ns["dns_servers"]), []string{"10.99.0.1"}) ||
		!slices.Equal(strs(ns["dns_match_domains"]), []string{"wantastic.internal", "0.99.10.in-addr.arpa"}) ||
		ns["tunnel_remote_address"] != "127.0.0.1" {
		t.Fatalf("network settings = %v", ns)
	}
	waitEvent(t, got, eventSettings)

	// Hub -> client: the hub pings 10.99.0.2; the echo request comes out of
	// the fd with the utun header. Client -> hub: the reply written into the
	// fd reaches the hub's ping socket.
	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	ping, err := hubNet.DialContext(ctx, "ping4", "10.99.0.2")
	if err != nil {
		t.Fatal(err)
	}
	defer ping.Close()
	echo, _ := (&icmp.Message{Type: ipv4.ICMPTypeEcho, Body: &icmp.Echo{ID: 7, Seq: 1, Data: []byte("wantastic")}}).Marshal(nil)
	replied := make(chan error, 1)
	go func() {
		buf := make([]byte, 1500)
		for ctx.Err() == nil {
			_ = ping.SetReadDeadline(time.Now().Add(time.Second))
			n, err := ping.Read(buf)
			if err != nil {
				_, _ = ping.Write(echo) // first handshake may still be in flight
				continue
			}
			if m, err := icmp.ParseMessage(1, buf[:n]); err == nil && m.Type == ipv4.ICMPTypeEchoReply {
				replied <- nil
				return
			}
		}
		replied <- ctx.Err()
	}()
	if _, err := ping.Write(echo); err != nil {
		t.Fatal(err)
	}
	pkt := readEcho(t, ctx, hostFD)
	if _, err := unix.Write(hostFD, echoReply(pkt)); err != nil {
		t.Fatal(err)
	}
	if err := <-replied; err != nil {
		t.Fatalf("no echo reply at the hub: %v", err)
	}

	// Disconnect drops the routes; connect works again on a fresh duplicate
	// of the fd, which the core never closes.
	if r := call(t, `{"op":"disconnect"}`); r["ok"] != true || r["connected"] != false {
		t.Fatalf("disconnect = %v", r)
	}
	if routes := settings(t)["included_routes"].([]any); len(routes) != 0 {
		t.Fatalf("routes after disconnect = %v", routes)
	}
	if r := call(t, `{"op":"connect"}`); r["ok"] != true || r["connected"] != true {
		t.Fatalf("connect = %v", r)
	}
	if routes := strs(settings(t)["included_routes"]); !slices.Equal(routes, []string{"10.99.0.0/24"}) {
		t.Fatalf("routes after connect = %v", routes)
	}

	ex := call(t, `{"op":"exitnode.status"}`)
	state, _ := ex["state"].(map[string]any)
	if ex["ok"] != true || state["supported"] != true || state["client_supported"] != true {
		t.Fatalf("exitnode.status = %v", ex)
	}
	if r := call(t, `{"op":"exitnode.offer","enabled":true}`); r["ok"] != true || r["state"].(map[string]any)["offering"] != true {
		t.Fatalf("exitnode.offer on = %v", r)
	}
	if r := call(t, `{"op":"exitnode.offer","enabled":false}`); r["ok"] != true {
		t.Fatalf("exitnode.offer off = %v", r)
	}
	if r := call(t, `{"op":"exitnode.jumpto","ip":"10.99.0.9","wait_ms":0}`); r["ok"] != false || r["error"] == "" {
		t.Fatalf("jumpto an unknown peer = %v", r)
	}
	if r := call(t, `{"op":"exitnode.comeback"}`); r["ok"] != true {
		t.Fatalf("comeback = %v", r)
	}
	if r := call(t, `{"op":"exitnode.offer"}`); r["ok"] != false {
		t.Fatalf("offer without enabled = %v", r)
	}

	acc := call(t, `{"op":"accounts"}`)
	if acc["ok"] != true || len(acc["accounts"].([]any)) != 1 {
		t.Fatalf("accounts = %v", acc)
	}
	if r := call(t, `{"op":"accounts.rename","id":"nope","name":"x"}`); r["ok"] != false {
		t.Fatalf("rename of an unknown account = %v", r)
	}
	if r := call(t, `{"op":"nope"}`); r["ok"] != false || r["error"] != "unknown op nope" {
		t.Fatalf("unknown op = %v", r)
	}

	// Ping goes through WireGuard, not the extension's host sockets: the
	// hub's stack answers on 10.99.0.1.
	pr := call(t, `{"op":"ping","ip":"10.99.0.1","count":3,"interval_ms":100}`)
	if res, _ := pr["results"].([]any); pr["ok"] != true || len(res) != 1 || res[0].(map[string]any)["received"].(float64) < 1 {
		t.Fatalf("ping 10.99.0.1 = %v", pr)
	}

	// Local access shares this host's LANs through the userspace forwarder;
	// a test machine without a private LAN cannot turn it on.
	la := call(t, `{"op":"localaccess","enabled":true}`)
	if la["ok"] != true && !strings.Contains(fmt.Sprint(la["error"]), "no directly connected private IPv4 LAN") {
		t.Fatalf("localaccess on = %v", la)
	}
	if routes := strs(settings(t)["included_routes"]); !slices.Equal(routes, []string{"10.99.0.0/24"}) {
		t.Fatalf("routes with local access on = %v", routes)
	}
	if r := call(t, `{"op":"localaccess","enabled":false}`); r["ok"] != true {
		t.Fatalf("localaccess off = %v", r)
	}

	// Account switches. B is a second claimed account, C one whose saved
	// configuration does not load.
	idA := activeAccount(t)
	privB, _ := newKey(t)
	idB := addAccount(t, stateDir, "B", privB, accountConfig(privB, "10.99.0.3/32"))
	privC, _ := newKey(t)
	bad := accountConfig(privC, "10.99.0.4/32")
	delete(bad["server"].(map[string]any), "endpoint")
	idC := addAccount(t, stateDir, "C", privC, bad)

	switchTo(t, idB)
	if ips := strs(call(t, `{"op":"status"}`)["ips"]); !slices.Equal(ips, []string{"10.99.0.3/32"}) || activeAccount(t) != idB {
		t.Fatalf("after switching to B: ips %v, active %s", ips, activeAccount(t))
	}
	switchTo(t, idC) // fails; B is active and running again
	if st := call(t, `{"op":"status"}`); st["ok"] != true || !slices.Equal(strs(st["ips"]), []string{"10.99.0.3/32"}) || activeAccount(t) != idB {
		t.Fatalf("after the failed switch to C: %v, active %s", st, activeAccount(t))
	}

	// Neither account starts: no agent runs, but the session does; connect
	// starts the active account again.
	failSwitch(t, idA)
	if r := call(t, `{"op":"status"}`); r["ok"] != false || !strings.Contains(fmt.Sprint(r["error"]), "connect to try again") {
		t.Fatalf("status with no account running = %v", r)
	}
	if r := call(t, `{"op":"connect"}`); r["ok"] != true || r["connected"] != true {
		t.Fatalf("connect after a failed switch = %v", r)
	}
	if st := call(t, `{"op":"status"}`); st["ok"] != true || !slices.Equal(strs(st["ips"]), []string{"10.99.0.3/32"}) {
		t.Fatalf("status after connect = %v", st)
	}

	// wt_stop and wt_start still work after a switch that left no agent.
	failSwitch(t, idA)
	stop()
	if device.Embedded() {
		t.Fatal("embedded mode is still on after stop")
	}
	if r := call(t, `{"op":"status"}`); r["ok"] != false || r["error"] != "the core is not running" {
		t.Fatalf("status after stop = %v", r)
	}
	tunFD2, _ := socketpair(t)
	if err := start("", tunFD2, stateDir); err != nil {
		t.Fatalf("start again: %v", err)
	}
	if st := call(t, `{"op":"status"}`); st["ok"] != true || !slices.Equal(strs(st["ips"]), []string{"10.99.0.3/32"}) {
		t.Fatalf("status after the new start = %v", st)
	}

	// wt_stop does not wait for a switch whose configuration is still
	// loading (an unresolvable hub name retries for a minute); that switch
	// then gives up instead of starting an agent.
	entered, release := make(chan struct{}), make(chan struct{})
	loadConfig = func(path string) (*config.Config, error) {
		close(entered)
		<-release
		return config.LoadFromFile(path)
	}
	if r := call(t, fmt.Sprintf(`{"op":"accounts.use","id":%q}`, idA)); r["ok"] != true {
		t.Fatalf("accounts.use = %v", r)
	}
	<-entered
	loadConfig = config.LoadFromFile
	stopped := make(chan struct{})
	go func() { stop(); close(stopped) }()
	select {
	case <-stopped:
	case <-time.After(5 * time.Second):
		t.Fatal("stop waited for the account switch")
	}
	close(release)
	time.Sleep(300 * time.Millisecond)
	if running() != nil || device.Embedded() || core.session() != nil {
		t.Fatal("the abandoned switch started an agent")
	}

	for _, fd := range []int{tunFD, tunFD2} {
		if _, err := unix.FcntlInt(uintptr(fd), unix.F_GETFD, 0); err != nil {
			t.Fatalf("the extension's fd %d was closed: %v", fd, err)
		}
	}
	waitEvent(t, got, eventState)
}

// socketpair returns the two ends of a datagram socketpair: the first
// stands in for the extension's utun fd, the second for the system side.
func socketpair(t *testing.T) (tunFD, hostFD int) {
	t.Helper()
	fds, err := unix.Socketpair(unix.AF_UNIX, unix.SOCK_DGRAM, 0)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { unix.Close(fds[0]); unix.Close(fds[1]) })
	return fds[0], fds[1]
}

// activeAccount returns the id of the active account.
func activeAccount(t *testing.T) string {
	t.Helper()
	r := call(t, `{"op":"accounts"}`)
	list, _ := r["accounts"].([]any)
	for _, a := range list {
		if a := a.(map[string]any); a["active"] == true {
			return a["id"].(string)
		}
	}
	t.Fatalf("no active account: %v", r)
	return ""
}

// addAccount stores a claimed account as the accounts store keeps one and
// returns its id.
func addAccount(t *testing.T, stateDir, name string, priv [32]byte, cfg map[string]any) string {
	t.Helper()
	pub, err := curve25519.X25519(priv[:], curve25519.Basepoint)
	if err != nil {
		t.Fatal(err)
	}
	pubB64 := base64.StdEncoding.EncodeToString(pub)
	id := accounts.ID(pubB64)
	dir := filepath.Join(stateDir, "accounts")
	data, _ := json.Marshal(cfg)
	if err := os.WriteFile(filepath.Join(dir, id+".conf"), data, 0o600); err != nil {
		t.Fatal(err)
	}
	var idx map[string][]map[string]any
	raw, err := os.ReadFile(filepath.Join(dir, "index.json"))
	if err != nil || json.Unmarshal(raw, &idx) != nil {
		t.Fatalf("accounts index: %v", err)
	}
	idx["accounts"] = append(idx["accounts"], map[string]any{"id": id, "name": name, "public_key": pubB64})
	raw, _ = json.Marshal(idx)
	if err := os.WriteFile(filepath.Join(dir, "index.json"), raw, 0o600); err != nil {
		t.Fatal(err)
	}
	return id
}

// switchTo asks for a switch to account id and waits until it is done: a
// different agent runs.
func switchTo(t *testing.T, id string) {
	t.Helper()
	before := running()
	if r := call(t, fmt.Sprintf(`{"op":"accounts.use","id":%q}`, id)); r["ok"] != true {
		t.Fatalf("accounts.use %s = %v", id, r)
	}
	deadline := time.Now().Add(20 * time.Second)
	for a := running(); a == nil || a == before; a = running() {
		if time.Now().After(deadline) {
			t.Fatalf("the switch to %s did not finish", id)
		}
		time.Sleep(20 * time.Millisecond)
	}
}

// failSwitch asks for a switch to account id while no configuration loads,
// so neither that account nor the previous one starts, and waits for both
// attempts.
func failSwitch(t *testing.T, id string) {
	t.Helper()
	tries := make(chan struct{}, 2)
	loadConfig = func(string) (*config.Config, error) {
		tries <- struct{}{}
		return nil, errors.New("test: configuration does not load")
	}
	if r := call(t, fmt.Sprintf(`{"op":"accounts.use","id":%q}`, id)); r["ok"] != true {
		t.Fatalf("accounts.use %s = %v", id, r)
	}
	for range 2 {
		select {
		case <-tries:
		case <-time.After(20 * time.Second):
			t.Fatal("the switch did not try both accounts")
		}
	}
	loadConfig = config.LoadFromFile
	s := core.session()
	for !s.build.TryLock() { // the switch is still finishing
		time.Sleep(10 * time.Millisecond)
	}
	s.build.Unlock()
	if running() != nil {
		t.Fatal("an agent runs after both accounts failed")
	}
}

func waitEvent(t *testing.T, got <-chan string, kind string) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		select {
		case k := <-got:
			if k == kind {
				return
			}
		case <-deadline:
			t.Fatalf("no %q event", kind)
		}
	}
}

// readEcho reads utun frames from the host side of the fd until the hub's
// echo request to 10.99.0.2 arrives, and returns it without the header.
func readEcho(t *testing.T, ctx context.Context, fd int) []byte {
	t.Helper()
	buf := make([]byte, 2048)
	for ctx.Err() == nil {
		_ = unix.SetsockoptTimeval(fd, unix.SOL_SOCKET, unix.SO_RCVTIMEO, &unix.Timeval{Sec: 1})
		n, err := unix.Read(fd, buf)
		if err != nil || n < 4+20 {
			continue
		}
		if binary.BigEndian.Uint32(buf[:4]) != unix.AF_INET {
			t.Fatalf("utun header %x, want AF_INET", buf[:4])
		}
		pkt := append([]byte(nil), buf[4:n]...)
		ihl := int(pkt[0]&0x0f) * 4
		if pkt[0]>>4 != 4 || pkt[9] != 1 || netip.AddrFrom4([4]byte(pkt[16:20])).String() != "10.99.0.2" || len(pkt) < ihl {
			continue
		}
		if m, err := icmp.ParseMessage(1, pkt[ihl:]); err == nil && m.Type == ipv4.ICMPTypeEcho {
			return pkt
		}
	}
	t.Fatal("no echo request came out of the tun fd")
	return nil
}

// echoReply answers an IPv4 echo request, framed for the utun fd. The
// header is built by hand: ipv4.Header.Marshal writes the length in host
// byte order on darwin (raw socket convention).
func echoReply(req []byte) []byte {
	ihl := int(req[0]&0x0f) * 4
	m, _ := icmp.ParseMessage(1, req[ihl:])
	body, _ := (&icmp.Message{Type: ipv4.ICMPTypeEchoReply, Body: m.Body}).Marshal(nil)
	hb := make([]byte, 20)
	hb[0], hb[8], hb[9] = 0x45, 64, 1
	binary.BigEndian.PutUint16(hb[2:], uint16(20+len(body)))
	copy(hb[12:16], req[16:20]) // reply from the pinged address
	copy(hb[16:20], req[12:16])
	binary.BigEndian.PutUint16(hb[10:], ipChecksum(hb))
	out := []byte{0, 0, 0, unix.AF_INET}
	out = append(out, hb...)
	return append(out, body...)
}

func ipChecksum(b []byte) uint16 {
	var sum uint32
	for i := 0; i+1 < len(b); i += 2 {
		sum += uint32(binary.BigEndian.Uint16(b[i:]))
	}
	for sum>>16 != 0 {
		sum = sum&0xffff + sum>>16
	}
	return ^uint16(sum)
}
