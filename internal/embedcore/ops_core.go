package embedcore

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"log"
	"os"
	"runtime"
	"strings"
	"sync"
	"time"

	"wantastic-agent/internal/auth"
	"wantastic-agent/internal/config"
	"wantastic-agent/internal/platform/sockprotect"
	"wantastic-agent/pkg/version"
)

// coreOps are the requests the core answers itself: they have no local API
// endpoint, because the daemon has no host to hear them from
// (docs/embed-core-contract.md §9). Only network.changed needs a running
// core; the others also work before wt_start, such as a claim during
// onboarding.
var coreOps = map[string]func(req map[string]json.RawMessage) []byte{
	opNetworkChanged:    networkChanged,
	"diagnostics":       diagnostics,
	"power.changed":     powerChanged,
	"version":           versionOp,
	"claim.wait":        claimWait,
	"config.from_claim": configFromClaim,
	"budget":            budgetOp,
}

// opNetworkChanged is sent by the host when the system reports a new network
// path (NWPathMonitor, ConnectivityManager).
const opNetworkChanged = "network.changed"

// networkChanged has P2P gather and register its candidates at once; on a
// real move (device.Device.NetworkChanged decides) the tunnel's sockets also
// reopen on the new path (through the protect hook again), the hub learns
// the new address and direct paths are punched again. The fields of
// the underlying network, net_handle (which network new sockets are bound
// to) and dns_servers (which servers resolve the core's own names), are kept
// even when the core is not running, so a sessionless claim.wait uses them;
// a field left out keeps its value. Without a running agent there is
// nothing to move, which is not an error.
func networkChanged(req map[string]json.RawMessage) []byte {
	var a struct {
		Reason     string    `json:"reason"`
		NetHandle  *int64    `json:"net_handle"`
		Transport  string    `json:"transport"`
		Metered    bool      `json:"metered"`
		DNSServers *[]string `json:"dns_servers"`
		HasIPv6    bool      `json:"has_ipv6"`
	}
	if err := decodeArgs(req, &a); err != nil {
		return errorReply(err.Error())
	}
	if a.NetHandle != nil {
		sockprotect.SetNetwork(*a.NetHandle)
	}
	if a.DNSServers != nil {
		if err := sockprotect.SetDNSServers(*a.DNSServers); err != nil {
			log.Printf("Network changed: %v", err)
		}
	}
	if core.session() == nil {
		return errorReply("the core is not running")
	}
	noteNetworkChanged(a.Reason)
	power.networkEpoch(powerNow())
	if a.Reason != "" || a.Transport != "" {
		log.Printf("Network changed (%s): transport %s, metered %t, IPv6 %t", a.Reason, a.Transport, a.Metered, a.HasIPv6)
	}
	agt := running()
	if agt == nil {
		return mustJSON(map[string]any{"ok": true})
	}
	if err := agt.NetworkChanged(); err != nil {
		return errorReply(err.Error())
	}
	return mustJSON(map[string]any{"ok": true})
}

// wakeEpochAfter is how long the device must have been idle (Android Doze)
// for the wake to count as a new network epoch: in Doze the core's
// keepalives stop, so NAT mappings and P2P sessions have likely expired
// meanwhile. A screen that was only off does not count: the device kept its
// keepalives going and its paths alive, and a phone is unlocked dozens of
// times a day.
const wakeEpochAfter = 60 * time.Second

// wakeEpochQuiet skips the wake epoch when a network.changed ran this
// recently (it already started one: a wake from Doze usually brings a
// connectivity callback too); wakeEpochEvery spaces wake epochs at least
// this far apart.
const (
	wakeEpochQuiet = 2 * time.Second
	wakeEpochEvery = 5 * time.Minute
)

// powerState is the host's last power.changed report.
type powerState struct {
	mu         sync.Mutex
	screenOn   bool
	idle       bool
	powerSave  bool
	sleptSince time.Time
	// lastEpoch is when the last network epoch started (network.changed);
	// lastWake when the last wake epoch did.
	lastEpoch time.Time
	lastWake  time.Time
}

var power = &powerState{screenOn: true}

// networkEpoch records that a network epoch started at now.
func (p *powerState) networkEpoch(now time.Time) {
	p.mu.Lock()
	p.lastEpoch = now
	p.mu.Unlock()
}

// powerNow and powerEpoch are replaced by tests.
var (
	powerNow   = time.Now
	powerEpoch = func() error {
		if agt := running(); agt != nil {
			return agt.WokeFromSleep()
		}
		return nil
	}
)

// powerChanged records the host's power state: screen_on, idle (Android
// Doze) and power_save. The device is asleep while idle; a wake after more
// than wakeEpochAfter starts a network epoch at once rather than waiting for
// a timer to notice the dead paths (device.Device.WokeFromSleep: keepalives
// and a P2P epoch even when nothing moved, since NAT mappings expire during
// Doze; the sockets reopen only for a move or a new net_handle), unless a network.changed just started
// one or a wake epoch ran within wakeEpochEvery. The P2P engine reading the
// state to slow its pre-warming and polling while asleep is the P2P side's
// to add.
func powerChanged(req map[string]json.RawMessage) []byte {
	a := struct {
		ScreenOn  *bool `json:"screen_on"`
		Idle      *bool `json:"idle"`
		PowerSave *bool `json:"power_save"`
	}{}
	if err := decodeArgs(req, &a); err != nil {
		return errorReply(err.Error())
	}
	power.mu.Lock()
	wasAsleep := power.idle
	if a.ScreenOn != nil {
		power.screenOn = *a.ScreenOn
	}
	if a.Idle != nil {
		power.idle = *a.Idle
	}
	if a.PowerSave != nil {
		power.powerSave = *a.PowerSave
	}
	asleep := power.idle
	now := powerNow()
	woke := wasAsleep && !asleep && now.Sub(power.sleptSince) > wakeEpochAfter &&
		now.Sub(power.lastEpoch) > wakeEpochQuiet && now.Sub(power.lastWake) > wakeEpochEvery
	if asleep && !wasAsleep {
		power.sleptSince = now
	}
	live := core.session() != nil
	if woke && live {
		power.lastWake = now
	}
	state := map[string]any{"screen_on": power.screenOn, "idle": power.idle, "power_save": power.powerSave, "asleep": asleep}
	power.mu.Unlock()

	if woke && live {
		log.Printf("Power: awake after a long sleep; starting a new network epoch")
		if err := powerEpoch(); err != nil {
			return errorReply(err.Error())
		}
		power.networkEpoch(now)
		state["epoch"] = true
	}
	state["ok"] = true
	return mustJSON(state)
}

// versionOp reports the core's build.
func versionOp(map[string]json.RawMessage) []byte {
	return mustJSON(map[string]any{
		"ok":         true,
		"version":    version.Version,
		"commit":     version.Commit,
		"build_date": version.BuildDate,
		"go":         runtime.Version(),
		"os":         runtime.GOOS,
		"arch":       runtime.GOARCH,
	})
}

// claimTimeoutMax caps claim.wait: the call blocks the host's thread.
const claimTimeoutMax = 300 * time.Second

// claimWait waits up to timeout_s (default 60) for the console to approve
// public_key on server, then asks once more with a signed request (the
// websocket may be unavailable or have timed out). It answers
// {"ok": true, "claimed": false} until approved and then the claim, which
// config.from_claim turns into an account configuration. The device
// identity behind the signature lives in the state directory: state_dir
// names it when the core is not running (a running core uses its own).
func claimWait(req map[string]json.RawMessage) []byte {
	var a struct {
		Server    string `json:"server"`
		PublicKey string `json:"public_key"`
		TimeoutS  int    `json:"timeout_s"`
		StateDir  string `json:"state_dir"`
	}
	if err := decodeArgs(req, &a); err != nil {
		return errorReply(err.Error())
	}
	if strings.TrimSpace(a.Server) == "" || strings.TrimSpace(a.PublicKey) == "" {
		return errorReply("server and public_key are required")
	}
	if err := useStateDir(a.StateDir); err != nil {
		return errorReply(err.Error())
	}
	deviceID, err := auth.HashedDeviceID()
	if err != nil {
		return errorReply(err.Error())
	}
	timeout := time.Duration(a.TimeoutS) * time.Second
	if timeout <= 0 {
		timeout = 60 * time.Second
	}
	timeout = min(timeout, claimTimeoutMax)
	ctx, cancel := context.WithTimeout(context.Background(), timeout)
	claim, waitErr := auth.WaitClaimConfig(ctx, a.Server, deviceID, a.PublicKey)
	cancel()
	if waitErr != nil || claim == nil || !claim.Claimed {
		fetchCtx, fetchCancel := context.WithTimeout(context.Background(), 20*time.Second)
		claim, err = auth.FetchClaimConfig(fetchCtx, a.Server, deviceID, a.PublicKey)
		fetchCancel()
		if err != nil {
			return errorReply(err.Error())
		}
	}
	if claim == nil || !claim.Claimed {
		return mustJSON(map[string]any{"ok": true, "claimed": false})
	}
	return mustJSON(map[string]any{"ok": true, "claimed": true, "claim": claim})
}

// useStateDir points the device identity at dir for a sessionless op, as a
// session does at wt_start. A running core keeps its own directory.
func useStateDir(dir string) error {
	dir = strings.TrimSpace(dir)
	if dir == "" || core.session() != nil {
		return nil
	}
	if err := os.MkdirAll(dir, 0o700); err != nil {
		return fmt.Errorf("state directory: %w", err)
	}
	os.Setenv("WANTASTIC_STATE_DIR", dir)
	os.Setenv("WANTASTIC_CONFIG_DIR", dir)
	return nil
}

// configFromClaim builds the account configuration from a claim (the object
// claim.wait returned, or the same as a JSON string) and this device's key
// pair, as the daemon does after its claim. The reply's config is what
// wt_start and accounts.add take.
func configFromClaim(req map[string]json.RawMessage) []byte {
	var a struct {
		Server     string          `json:"server"`
		PrivateKey string          `json:"private_key"`
		PublicKey  string          `json:"public_key"`
		Claim      json.RawMessage `json:"claim"`
	}
	if err := decodeArgs(req, &a); err != nil {
		return errorReply(err.Error())
	}
	raw := bytes.TrimSpace(a.Claim)
	var s string
	if json.Unmarshal(raw, &s) == nil {
		raw = []byte(s)
	}
	if len(raw) == 0 {
		return errorReply("claim is required")
	}
	var claim auth.ClaimConfig
	if err := json.Unmarshal(raw, &claim); err != nil {
		return errorReply("claim: " + err.Error())
	}
	cfg, err := config.LoadFromClaimConfig(a.Server, a.PrivateKey, a.PublicKey, &claim)
	if err != nil {
		return errorReply(err.Error())
	}
	b, err := json.Marshal(cfg)
	if err != nil {
		return errorReply(err.Error())
	}
	return mustJSON(map[string]any{"ok": true, "config": json.RawMessage(b)})
}

// decodeArgs decodes the request's fields (op included, ignored) into v.
func decodeArgs(req map[string]json.RawMessage, v any) error {
	b, err := json.Marshal(req)
	if err != nil {
		return err
	}
	if err := json.Unmarshal(b, v); err != nil {
		var te *json.UnmarshalTypeError
		if errors.As(err, &te) && te.Field != "" {
			return fmt.Errorf("%s: must be a %s", te.Field, te.Type)
		}
		return err
	}
	return nil
}
