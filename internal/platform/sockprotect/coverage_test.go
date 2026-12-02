package sockprotect

import (
	"bufio"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"testing"
)

// rawSocket matches the socket constructors that bypass this package: a
// socket made by one of them is never handed to the protect hook. http.Client
// literals are not listed: one without a Transport uses http.DefaultTransport,
// which a hook covers (installDefaults); a Transport literal is listed.
var rawSocket = regexp.MustCompile(`\bnet\.(Dial|DialTimeout|DialUDP|DialTCP|DialIP|DialUnix|Listen|ListenUDP|ListenTCP|ListenPacket|ListenIP|ListenUnix|ListenUnixgram|ListenMulticastUDP)\(` +
	`|\bnet\.(Dialer|ListenConfig|Resolver)\{|\bnew\(net\.Dialer\)` +
	`|\btls\.Dial\(|\btls\.Dialer\{` +
	`|\bhttp\.Transport\{|http\.DefaultTransport\.\(\*http\.Transport\)\.Clone\(` +
	`|\bwebsocket\.(DefaultDialer|Dialer\{)` +
	`|\bicmp\.ListenPacket\(` +
	`|\b(unix|syscall)\.Socket\(`)

// The socket sites of the Android core (this module and every third-party
// package it links) that do not go through this package, keyed by file
// (this module's: relative to the module; others': by import path) and
// constructor, with the reason. A new site fails TestCoreSocketsAreProtected
// until it uses sockprotect (Dialer, ListenConfig, Control, Transport,
// Resolver, Protect or ProtectConn) or is listed here.
//
// "pending" sites open sockets that can reach the internet unprotected and
// must be converted (or their feature kept off in the app) before the
// Android core ships; "third-party" ones are inside a library that takes no
// dialer from us. docs/embed-core-contract.md §6 lists both.
var allowed = map[string]string{
	// Local and kernel sockets: never routed, so never into the tunnel.
	"internal/agent/api.go net.Listen(":                                "local: loopback API listener",
	"internal/auth/pkce.go net.Listen(":                                "local: loopback PKCE callback (desktop sign-in)",
	"internal/device/wireguard-go/ipc/uapi_unix.go net.Dial(":          "local: unix UAPI socket",
	"internal/device/wireguard-go/tun/tun_linux.go unix.Socket(":       "kernel: netlink and tun ioctl sockets",
	"internal/device/wireguard-go/device/sticky_linux.go unix.Socket(": "kernel: netlink route socket",
	"internal/netctl/netlink_linux.go syscall.Socket(":                 "kernel: netlink route socket",
	"internal/qcaspectral/native_linux.go unix.Socket(":                "kernel: ioctl and netlink sockets (Qualcomm radios)",
	"internal/iwinfo/vendor_linux.go unix.Socket(":                     "kernel: wireless ioctl sockets, no traffic",
	"internal/linkdiscovery/listeners_linux.go unix.Socket(":           "kernel: AF_PACKET LLDP/CDP listener (root only, never in an app)",
	"internal/wusp/platforms/firewall_native_linux.go unix.Socket(":    "kernel: raw socket for iptables queries (root only)",
	"internal/device/device.go net.ListenPacket(":                      "local: listen-port probe, bound and closed without sending",

	"internal/device/wireguard-go/ipc/uapi_unix.go net.ListenUnix(": "local: unix UAPI socket",
	"internal/iwinfo/hostapd_linux.go net.ListenUnixgram(":          "local: hostapd control socket",

	// Covered another way.
	"internal/device/wireguard-go/conn/controlfns.go net.ListenConfig{":    "covered: StdNetBind runs controlFns, where internal/device adds Control",
	"internal/agent/usp.go http.DefaultTransport.(*http.Transport).Clone(": "covered: cloned per transfer, then dials through Device.DialContext or the default transport's protected dialer",
	"internal/auth/auth.go http.Transport{":                                "dev only: SetInsecureSkipVerify",
	"internal/device/wireguard-go/device/p2p_stun.go net.ListenConfig{":    "covered: Control is p2pControl, the SetP2PSocketControl hook internal/device sets to sockprotect.Control",
	"internal/device/wireguard-go/device/p2p_phase2.go net.Dialer{":        "covered: Control is p2pControl, the SetP2PSocketControl hook internal/device sets to sockprotect.Control",
	"internal/auth/claim_ws.go websocket.DefaultDialer":                    "covered: copied, with NetDialContext set to sockprotect.Dialer",
	"internal/platform/dns/dns.go net.Resolver{":                           "covered: its Dial is sockprotect.Dialer",
	"internal/device/exitnode_userspace_icmp_unix.go icmp.ListenPacket(":   "covered: sockprotect.ProtectConn before the echo is sent (the capability check sends nothing)",
	"internal/wifiprobe/icmp.go icmp.ListenPacket(":                        "covered: sockprotect.ProtectConn in protect before any echo",
	"golang.org/x/net/icmp/listen_posix.go syscall.Socket(":                "covered: every icmp.ListenPacket caller protects the socket with sockprotect.ProtectConn",
	"golang.org/x/net/icmp/listen_posix.go net.ListenPacket(":              "covered: every icmp.ListenPacket caller protects the socket with sockprotect.ProtectConn",
	"github.com/gorilla/websocket/client.go net.Dialer{":                   "covered: used only without NetDial/NetDialContext; the core's websocket dialer (claim_ws.go) sets NetDialContext",
	"github.com/gorilla/websocket/x_net_proxy.go net.Dial(":                "covered: the proxy package's direct dialer, never reached with NetDialContext set",

	// Inside the tunnel by design.
	"internal/device/wireguard-go/tun/netstack/tun.go net.DialUDP(": "tunnel: netstack's own address space",
	"internal/device/device.go net.Dialer{":                         "tunnel: Device.DialContext's dialer for tunnel destinations in system TUN mode (the rest goes through sockprotect.Dialer)",
	"internal/device/exitnode.go net.DialTimeout(":                  "tunnel: probeInternet tests the internet through the exit node's routes, so it must enter the tunnel",

	// LAN-only device management, never in an app.
	"internal/linkdiscovery/listeners_linux.go net.ListenUDP(": "LAN: MNDP listener",
	"internal/wusp/fiberolt/cli.go net.DialTimeout(":           "LAN: OLT CLI",
	"internal/wusp/fiberolt/transport.go net.Dialer{":          "LAN: OLT transport",

	// Third-party local and kernel sockets: unix, loopback and netlink
	// services of routers and Linux desktops, none of which exists on
	// Android.
	"github.com/godbus/dbus/v5/transport_unix.go net.DialUnix(":       "local: D-Bus unix socket",
	"github.com/godbus/dbus/v5/transport_tcp.go net.Dial(":            "local: D-Bus over TCP, only for a tcp: bus address (none on Android)",
	"github.com/godbus/dbus/v5/transport_nonce_tcp.go net.Dial(":      "local: D-Bus over nonce-TCP, only for a nonce-tcp: bus address (none on Android)",
	"github.com/mdlayher/socket/conn.go unix.Socket(":                 "kernel: netlink sockets (mdlayher/netlink)",
	"github.com/stratoberry/go-gpsd/gpsd.go net.Dial(":                "local: gpsd on a router (127.0.0.1:2947); no gpsd on Android",
	"github.com/stratoberry/go-gpsd/gpsd.go net.DialTimeout(":         "local: gpsd on a router (127.0.0.1:2947); no gpsd on Android",
	"github.com/honeybbq/goubus/transport/socket.go net.DialTimeout(": "local: OpenWrt ubus unix socket",

	// Third-party sockets that are not protected: the library opens them
	// itself and takes no dialer or control from us.
	"github.com/huin/goupnp/httpu/httpu.go net.ListenPacket(":                "third-party: UPnP SSDP discovery (portmap); multicast on the LAN, unprotected",
	"github.com/huin/goupnp/httpu/serve.go net.ListenMulticastUDP(":          "third-party: UPnP SSDP server, never started by the core",
	"github.com/huin/goupnp/httpu/serve.go net.ListenUDP(":                   "third-party: UPnP SSDP server, never started by the core",
	"github.com/showwin/speedtest-go/speedtest/speedtest.go net.Dialer{":     "third-party: speedtest's own TCP/UDP dialers (agent/network_speed.go, on a timer), unprotected",
	"github.com/showwin/speedtest-go/speedtest/speedtest.go http.Transport{": "third-party: speedtest's own transport (agent/network_speed.go, on a timer), unprotected",
	"github.com/showwin/speedtest-go/speedtest/loss.go net.Dialer{":          "third-party: speedtest packet-loss test, unprotected",

	// Pending conversion (see the comment above).
}

// TestCoreSocketsAreProtected scans the packages the Android core links
// (go list -deps of internal/libwantastic for android/arm64) for socket
// constructors that bypass the protect hook and are not in allowed.
func TestCoreSocketsAreProtected(t *testing.T) {
	if testing.Short() {
		t.Skip("runs go list")
	}
	root, err := moduleRoot()
	if err != nil {
		t.Skip(err)
	}
	cmd := exec.Command("go", "list", "-deps", "-json=ImportPath,Dir,Standard,GoFiles,CgoFiles", "./internal/libwantastic")
	cmd.Dir = root
	cmd.Env = append(os.Environ(), "GOOS=android", "GOARCH=arm64", "CGO_ENABLED=1")
	out, err := cmd.Output()
	if err != nil {
		t.Fatalf("go list: %v", err)
	}
	dec := json.NewDecoder(strings.NewReader(string(out)))
	seen := map[string]bool{}
	var unlisted []string
	files := 0
	for dec.More() {
		var p struct {
			ImportPath string
			Dir        string
			Standard   bool
			GoFiles    []string
			CgoFiles   []string
		}
		if err := dec.Decode(&p); err != nil {
			t.Fatal(err)
		}
		if p.Standard || p.ImportPath == self {
			continue
		}
		for _, name := range append(p.GoFiles, p.CgoFiles...) {
			path := filepath.Join(p.Dir, name)
			// The module's files by their path in the repository, other
			// modules' by import path (their directory is in the module
			// cache, which differs between machines).
			rel := p.ImportPath + "/" + name
			if mod, ok := strings.CutPrefix(p.ImportPath, module+"/"); ok {
				rel = mod + "/" + name
			}
			files++
			for _, hit := range scanFile(t, path) {
				key := rel + " " + hit.token
				if _, ok := allowed[key]; ok {
					seen[key] = true
					continue
				}
				unlisted = append(unlisted, rel+":"+hit.line+": "+hit.token)
			}
		}
	}
	if files == 0 {
		t.Fatal("no files scanned")
	}
	if len(unlisted) > 0 {
		t.Errorf("sockets that bypass the protect hook; use sockprotect or list them in allowed with a reason:\n  %s", strings.Join(unlisted, "\n  "))
	}
	var stale []string
	for key := range allowed {
		if !seen[key] {
			stale = append(stale, key)
		}
	}
	sort.Strings(stale)
	for _, key := range stale {
		// Pending sites are converted in files other work owns; the entry
		// is dropped with the conversion, so a stale one only logs.
		if strings.HasPrefix(allowed[key], "pending:") {
			t.Logf("pending entry no longer matches (converted? drop it): %s", key)
			continue
		}
		t.Errorf("allowed entry no longer matches (converted or moved; drop it): %s", key)
	}
}

// module is this module's path; self is this package, whose own
// constructors are the protected ones.
const (
	module = "wantastic-agent"
	self   = module + "/internal/platform/sockprotect"
)

type socketHit struct{ line, token string }

// scanFile returns the raw socket constructors of a Go file, skipping
// comment lines and lines that also use sockprotect.
func scanFile(t *testing.T, path string) []socketHit {
	t.Helper()
	f, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	var hits []socketHit
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 0, 64<<10), 1<<20)
	for n := 1; sc.Scan(); n++ {
		line := strings.TrimSpace(sc.Text())
		if strings.HasPrefix(line, "//") || strings.Contains(line, "sockprotect.") {
			continue
		}
		for _, m := range rawSocket.FindAllString(line, -1) {
			hits = append(hits, socketHit{line: itoa(n), token: m})
		}
	}
	if err := sc.Err(); err != nil {
		t.Fatal(err)
	}
	return hits
}

func itoa(n int) string {
	b := []byte{}
	for n > 0 || len(b) == 0 {
		b = append([]byte{byte('0' + n%10)}, b...)
		n /= 10
	}
	return string(b)
}

// moduleRoot is the directory of go.mod above this package.
func moduleRoot() (string, error) {
	dir, err := os.Getwd()
	if err != nil {
		return "", err
	}
	for {
		if _, err := os.Stat(filepath.Join(dir, "go.mod")); err == nil {
			return dir, nil
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			return "", os.ErrNotExist
		}
		dir = parent
	}
}
