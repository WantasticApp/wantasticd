package main

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/url"
	"path/filepath"
	"strings"
	"testing"

	"wantastic-agent/internal/wusp/fiberonu"
	"wantastic-agent/internal/wusp/platforms"
)

const testMacroConfig = `var CONFIG_PRODUCT_BRAND = "CyberAntennas";
var CONFIG_HOST_NAME = "CyberAntennas OLT";
//var CONFIG_PRODUCT_MODEL = "PTF-GP4X2G6";
var CONFIG_PRODUCT_MODEL ="PTF-GP8X2G6"
var CONFIG_PRODUCT_NAME = CONFIG_PRODUCT_MODEL;
`

// fakeOLT serves macro_config.js and, when sysStatus is true, the goform
// login + getSysStatus API.
func fakeOLT(t *testing.T, macro string, sysStatus bool) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("/macro_config.js", func(w http.ResponseWriter, r *http.Request) {
		if macro == "" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(macro))
	})
	mux.HandleFunc("/login/Auth", func(w http.ResponseWriter, r *http.Request) {
		if !sysStatus {
			http.Error(w, "no", http.StatusInternalServerError)
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]string{"errCode": "success"})
	})
	mux.HandleFunc("/goform/getSysStatus", func(w http.ResponseWriter, r *http.Request) {
		_ = json.NewEncoder(w).Encode(map[string]string{"deviceName": "GP8X2G6"})
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv
}

func noEnv(string) string { return "" }

func TestResolveDeviceNameOverridePrecedence(t *testing.T) {
	env := func(k string) string {
		if k == deviceNameEnv {
			return "  Env   Name "
		}
		return ""
	}
	src := deviceNameSource{override: " Flag  Name ", getenv: env}
	if got := resolveDeviceName(context.Background(), src); got != "Flag Name" {
		t.Fatalf("flag override: got %q", got)
	}
	src.override = ""
	if got := resolveDeviceName(context.Background(), src); got != "Env Name" {
		t.Fatalf("env override: got %q", got)
	}
}

func TestResolveDeviceNameOLTProxy(t *testing.T) {
	srv := fakeOLT(t, testMacroConfig, true)
	src := deviceNameSource{oltURL: srv.URL, oltUser: "admin", oltPass: "admin", getenv: noEnv}
	if got := resolveDeviceName(context.Background(), src); got != "CyberAntennas OLT GP8X2G6" {
		t.Fatalf("got %q", got)
	}
}

func TestOLTDeviceNameFallsBackToMacroModel(t *testing.T) {
	srv := fakeOLT(t, testMacroConfig, false)
	if got := oltDeviceName(context.Background(), srv.URL, "admin", "admin"); got != "CyberAntennas OLT GP8X2G6" {
		t.Fatalf("got %q", got)
	}
}

func TestOLTDeviceNameBrandOnly(t *testing.T) {
	srv := fakeOLT(t, `var CONFIG_PRODUCT_BRAND = "Acme";`, false)
	if got := oltDeviceName(context.Background(), srv.URL, "", ""); got != "Acme OLT" {
		t.Fatalf("got %q", got)
	}
}

func TestOLTDeviceNameUnreachable(t *testing.T) {
	srv := httptest.NewServer(http.NotFoundHandler())
	base := srv.URL
	srv.Close()
	if got := oltDeviceName(context.Background(), base, "", ""); got != defaultOLTName {
		t.Fatalf("got %q", got)
	}
}

func TestResolveDeviceNameLocalOLTKind(t *testing.T) {
	srv := fakeOLT(t, testMacroConfig, true)
	src := deviceNameSource{
		getenv:   noEnv,
		kind:     func() platforms.Kind { return platforms.KindOLT },
		localOLT: srv.URL,
	}
	if got := resolveDeviceName(context.Background(), src); got != "CyberAntennas OLT GP8X2G6" {
		t.Fatalf("got %q", got)
	}
}

func fakeONU(t *testing.T, body string) fiberonu.Options {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/cgi-bin/getSysteminfo.cgi" {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte(body))
	}))
	t.Cleanup(srv.Close)
	return fiberonu.Options{CGIBaseURL: srv.URL}
}

func TestResolveDeviceNameONU(t *testing.T) {
	opts := fakeONU(t, "<GPON_SN=HWTC12ab34cd><ModelName=EN7528-GPON><Macaddress=00:11:22:33:44:55>")
	src := deviceNameSource{
		getenv: noEnv,
		kind:   func() platforms.Kind { return platforms.KindONU },
		onu:    opts,
	}
	if got := resolveDeviceName(context.Background(), src); got != "CyberAntennas ONU EN7528-GPON AB34CD" {
		t.Fatalf("got %q", got)
	}
}

func TestONUDeviceNameMACFallback(t *testing.T) {
	opts := fakeONU(t, "<ModelName=HG8145><Macaddress=00:11:22:aa:bb:cc>")
	if got := onuDeviceName(context.Background(), opts); got != "CyberAntennas ONU HG8145 AABBCC" {
		t.Fatalf("got %q", got)
	}
}

func TestONUDeviceNameUnreachable(t *testing.T) {
	if got := onuDeviceName(context.Background(), fiberonu.Options{CGIBaseURL: "http://127.0.0.1:1"}); got != defaultONUName {
		t.Fatalf("got %q", got)
	}
}

func TestResolveDeviceNameHostFallback(t *testing.T) {
	src := deviceNameSource{
		getenv:   noEnv,
		kind:     func() platforms.Kind { return platforms.KindLinux },
		hostname: func() (string, error) { return "edge-1.lan", nil },
	}
	if got := resolveDeviceName(context.Background(), src); got != "edge-1" {
		t.Fatalf("got %q", got)
	}
	src.hostname = func() (string, error) { return "", errors.New("x") }
	if got := resolveDeviceName(context.Background(), src); got != "" {
		t.Fatalf("got %q", got)
	}
}

// The derived name lands in the claim link's hostname parameter, which the
// console reads to pre-fill the device name when the claim succeeds; it is
// refreshed on every unclaimed start (reused keys too).
func TestClaimKeyCarriesDeviceName(t *testing.T) {
	path := filepath.Join(t.TempDir(), "claim.json")
	for _, reuse := range []bool{false, true} {
		keyFile, reused, err := loadOrCreateClaimKey(path, "https://console.example", "CyberAntennas OLT GP8X2G6", false)
		if err != nil {
			t.Fatal(err)
		}
		if reused != reuse {
			t.Fatalf("reused = %v, want %v", reused, reuse)
		}
		u, err := url.Parse(keyFile.ClaimURL)
		if err != nil {
			t.Fatal(err)
		}
		_, query, _ := strings.Cut(u.Fragment, "?")
		values, err := url.ParseQuery(query)
		if err != nil {
			t.Fatal(err)
		}
		if got := values.Get("hostname"); got != "CyberAntennas OLT GP8X2G6" {
			t.Fatalf("claim URL %q hostname = %q", keyFile.ClaimURL, got)
		}
	}
}
