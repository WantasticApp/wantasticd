package main

import (
	"context"
	"io"
	"net/http"
	"os"
	"regexp"
	"strings"
	"time"

	"wantastic-agent/internal/auth"
	"wantastic-agent/internal/wusp/fiberolt"
	"wantastic-agent/internal/wusp/fiberonu"
	"wantastic-agent/internal/wusp/platforms"
)

// The console names a device once, when it is claimed, from the claim
// link's hostname parameter (it pre-fills the claim form and is never
// re-applied, so a rename made in the console sticks). fiberagent therefore
// derives a meaningful name before building the claim link.

const (
	deviceNameEnv     = "WANTASTIC_DEVICE_NAME"
	defaultOLTName    = "CyberAntennas OLT"
	defaultONUName    = "CyberAntennas ONU"
	deviceNameTimeout = 8 * time.Second
)

// deviceNameSource holds what the name derivation reads; the function
// fields are replaceable in tests.
type deviceNameSource struct {
	override string // -device-name
	oltURL   string // -olt-url (proxy mode)
	oltUser  string
	oltPass  string

	getenv   func(string) string
	kind     func() platforms.Kind
	hostname func() (string, error)
	onu      fiberonu.Options
	localOLT string // OLT web API base when the agent runs on the OLT
}

func newDeviceNameSource(override, oltURL, oltUser, oltPass string) deviceNameSource {
	return deviceNameSource{
		override: override,
		oltURL:   oltURL,
		oltUser:  oltUser,
		oltPass:  oltPass,
		getenv:   os.Getenv,
		kind:     func() platforms.Kind { return platforms.DetectKind(platforms.Options{}) },
		hostname: os.Hostname,
		localOLT: "http://127.0.0.1",
	}
}

// resolveDeviceName picks the claim name: -device-name, then
// WANTASTIC_DEVICE_NAME, then one derived from the managed OLT/ONU, then
// the host name. It is bounded by deviceNameTimeout and never fails.
func resolveDeviceName(ctx context.Context, src deviceNameSource) string {
	if name := cleanDeviceName(src.override); name != "" {
		return name
	}
	if src.getenv != nil {
		if name := cleanDeviceName(src.getenv(deviceNameEnv)); name != "" {
			return name
		}
	}
	ctx, cancel := context.WithTimeout(ctx, deviceNameTimeout)
	defer cancel()
	if strings.TrimSpace(src.oltURL) != "" {
		return oltDeviceName(ctx, src.oltURL, src.oltUser, src.oltPass)
	}
	if src.kind != nil {
		switch src.kind() {
		case platforms.KindOLT:
			return oltDeviceName(ctx, src.localOLT, src.oltUser, src.oltPass)
		case platforms.KindONU:
			return onuDeviceName(ctx, src.onu)
		}
	}
	if src.hostname != nil {
		if host, err := src.hostname(); err == nil {
			return auth.ClaimHostname(host)
		}
	}
	return ""
}

// oltDeviceName is "<OLT host name> <model>", e.g. "CyberAntennas OLT
// GP8X2G6". The host name comes from the web UI's macro_config.js
// (CONFIG_HOST_NAME, served without login); the model from getSysStatus
// (deviceName), else CONFIG_PRODUCT_MODEL. Read-only.
func oltDeviceName(ctx context.Context, baseURL, user, pass string) string {
	macro := fetchOLTMacroConfig(ctx, baseURL)
	host := macro["CONFIG_HOST_NAME"]
	if host == "" && macro["CONFIG_PRODUCT_BRAND"] != "" {
		host = macro["CONFIG_PRODUCT_BRAND"] + " OLT"
	}
	if host == "" {
		host = defaultOLTName
	}

	model := ""
	client := fiberolt.NewClient(baseURL, user, pass)
	if err := client.EnsureLogin(ctx); err == nil {
		if status, err := client.SysStatus(ctx); err == nil {
			model = strings.TrimSpace(status.DeviceName)
		}
	}
	if model == "" {
		model = trimOLTModelPrefix(macro["CONFIG_PRODUCT_MODEL"])
	}
	return joinDeviceName(host, model)
}

// macroVarPattern matches uncommented `var CONFIG_X = "value"` lines.
var macroVarPattern = regexp.MustCompile(`(?m)^\s*var\s+(CONFIG_[A-Z0-9_]+)\s*=\s*"([^"]*)"`)

func fetchOLTMacroConfig(ctx context.Context, baseURL string) map[string]string {
	values := map[string]string{}
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, strings.TrimRight(baseURL, "/")+"/macro_config.js", nil)
	if err != nil {
		return values
	}
	resp, err := (&http.Client{Timeout: 5 * time.Second}).Do(req)
	if err != nil {
		return values
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return values
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, 256<<10))
	if err != nil {
		return values
	}
	for _, m := range macroVarPattern.FindAllStringSubmatch(string(body), -1) {
		if v := strings.TrimSpace(m[2]); v != "" {
			if _, seen := values[m[1]]; !seen {
				values[m[1]] = v
			}
		}
	}
	return values
}

// trimOLTModelPrefix turns the vendor product code "PTF-GP8X2G6" into the
// model the web UI header shows ("GP8X2G6").
func trimOLTModelPrefix(model string) string {
	model = strings.TrimSpace(model)
	if len(model) > 4 && strings.EqualFold(model[:4], "PTF-") {
		return model[4:]
	}
	return model
}

// onuDeviceName is "CyberAntennas ONU <model> <short serial>" from the ONU's
// loopback getSysteminfo.cgi.
func onuDeviceName(ctx context.Context, opts fiberonu.Options) string {
	info := fiberonu.Identity(ctx, opts)
	model := strings.TrimSpace(info["ModelName"])
	serial := shortSerial(info["GPON_SN"])
	if serial == "" {
		serial = shortSerial(strings.NewReplacer(":", "", "-", "").Replace(info["Macaddress"]))
	}
	name := defaultONUName
	if model != "" && !strings.Contains(strings.ToLower(name), strings.ToLower(model)) {
		name += " " + model
	}
	if serial != "" {
		name += " " + serial
	}
	return name
}

// shortSerial is the last 6 characters of a serial, upper-cased.
func shortSerial(serial string) string {
	serial = strings.ToUpper(strings.TrimSpace(serial))
	if len(serial) > 6 {
		serial = serial[len(serial)-6:]
	}
	return serial
}

func joinDeviceName(host, model string) string {
	host, model = strings.TrimSpace(host), strings.TrimSpace(model)
	if model == "" || strings.Contains(strings.ToLower(host), strings.ToLower(model)) {
		return host
	}
	return host + " " + model
}

func cleanDeviceName(name string) string {
	return strings.Join(strings.Fields(name), " ")
}
