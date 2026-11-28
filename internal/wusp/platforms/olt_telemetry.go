package platforms

import (
	"context"
	"net"
	"strings"

	"wantastic-agent/internal/wusp"
	"wantastic-agent/internal/wusp/fiberolt"
)

// oltClient returns the vendor API client for OLT backends, creating it on
// first use. Proxy deployments set OLTAPIURL/credentials in the backend
// options; otherwise the loopback device API with the vendor default login
// is used (agent running on the OLT itself).
func (b *hostBackend) oltClient() *fiberolt.Client {
	if b.oltAPI == nil {
		b.oltAPI = fiberolt.NewClient(b.oltAPIURL, b.oltAPIUser, b.oltAPIPassword)
	}
	return b.oltAPI
}

// oltEnabled reports whether OLT collection/control is on. Defaults to
// enabled once the OLT platform is detected.
func (b *hostBackend) oltEnabled() bool {
	state, err := b.readState()
	if err != nil {
		return true
	}
	return state.OLTEnabled == nil || *state.OLTEnabled
}

// collectOLTStatic fills Device.WUSP_OLT.* through the shared fiberolt
// collector. Every source failure degrades to Status/StatusDetail; it never
// fails the whole collect.
func (b *hostBackend) collectOLTStatic(ctx context.Context, msg *wusp.Message) {
	id := fiberolt.CollectOLTEnv(ctx, b.oltEnv(), b.oltEnabled(), msg)
	// Proxy mode: this agent stands in for a remote OLT, so the device
	// identity the console shows is the OLT's, not the companion host's.
	if strings.TrimSpace(b.oltAPIURL) != "" && id.DeviceName != "" {
		msg.Set("Device.DeviceInfo.HostName", wusp.String(id.DeviceName))
		friendly := id.DeviceName
		if state, err := b.readState(); err == nil && strings.TrimSpace(state.FriendlyName) != "" {
			friendly = state.FriendlyName
		}
		msg.Set("Device.DeviceInfo.FriendlyName", wusp.String(friendly))
	}
}

// oltCLI returns a FOS command-line client: the OLT's own management port
// (proxy deployments) or loopback when the agent runs on the OLT.
func (b *hostBackend) oltCLI() *fiberolt.CLI {
	if b.oltCLIClient != nil {
		return b.oltCLIClient
	}
	host := "127.0.0.1:23"
	if u := strings.TrimSpace(b.oltAPIURL); u != "" {
		if h := cliHostFromURL(u); h != "" {
			host = net.JoinHostPort(h, "23")
		}
	}
	b.oltCLIClient = fiberolt.NewCLI(host, b.oltAPIUser, b.oltAPIPassword)
	return b.oltCLIClient
}

// cliHostFromURL extracts the host part of an http(s) base URL.
func cliHostFromURL(raw string) string {
	raw = strings.TrimSpace(raw)
	if i := strings.Index(raw, "://"); i >= 0 {
		raw = raw[i+3:]
	}
	if i := strings.IndexAny(raw, "/:"); i >= 0 {
		raw = raw[:i]
	}
	return raw
}

// RefreshOLTPaths re-reads the OLT pages behind an explicit console Get of
// Device.WUSP_OLT subtrees (see fiberolt.RefreshPaths): the collection
// cycle does not read pages the helper does not serve, so this is how a
// console view gets current values on demand. It returns nil when the
// cached values stand.
func (b *hostBackend) RefreshOLTPaths(ctx context.Context, paths []string) (*wusp.Message, []string) {
	if b.kind != KindOLT || !b.oltEnabled() {
		return nil, nil
	}
	return fiberolt.RefreshPaths(ctx, b.oltEnv(), paths)
}
