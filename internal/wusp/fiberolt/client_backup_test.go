package fiberolt

import (
	"context"
	"strings"
	"testing"
)

func TestDownloadConfigRejectsLoginPageAndTruncation(t *testing.T) {
	for _, tc := range []struct {
		name, body string
		wantErr    bool
	}{
		{name: "valid", body: "hostname olt\n"},
		{name: "login page", body: "<!DOCTYPE html><html><body>Login</body></html>", wantErr: true},
		{name: "bom login page", body: "\ufeff  <html><body>Login</body></html>", wantErr: true},
		{name: "expired session reply", body: `{"errCode":"timeout"}`, wantErr: true},
		{name: "empty", body: "  ", wantErr: true},
		{name: "oversized", body: strings.Repeat("x", (8<<20)+1), wantErr: true},
	} {
		t.Run(tc.name, func(t *testing.T) {
			fake := newFakeOLT(t)
			fake.handle("/goform/getExportStatus", map[string]any{"errCode": "0"})
			fake.handle("/cgi-bin/DownloadCfg/olt_config.txt", tc.body)
			got, err := OperateBackupConfig(context.Background(), fake.client())
			if (err != nil) != tc.wantErr {
				t.Fatalf("download error = %v, want error %v", err, tc.wantErr)
			}
			if !tc.wantErr && got != tc.body {
				t.Fatalf("download = %q, want %q", got, tc.body)
			}
		})
	}
}

func TestDownloadConfigRequiresSuccessfulExportStatus(t *testing.T) {
	fake := newFakeOLT(t)
	fake.handle("/cgi-bin/DownloadCfg/olt_config.txt", "stale config\n")
	_, err := fake.client().DownloadConfig(context.Background())
	if err == nil || !strings.Contains(err.Error(), "export status") {
		t.Fatalf("missing export status accepted stale file: %v", err)
	}
	if got := len(fake.callsTo("/cgi-bin/DownloadCfg/olt_config.txt")); got != 0 {
		t.Fatalf("downloaded stale file after status failure: %d requests", got)
	}
}

func TestDownloadConfigRejectsUnconfirmedExportStatus(t *testing.T) {
	fake := newFakeOLT(t)
	fake.handle("/goform/getExportStatus", map[string]any{})
	fake.handle("/cgi-bin/DownloadCfg/olt_config.txt", "stale config\n")
	_, err := fake.client().DownloadConfig(context.Background())
	if err == nil || !strings.Contains(err.Error(), "did not confirm") {
		t.Fatalf("unconfirmed export status accepted stale file: %v", err)
	}
	if got := len(fake.callsTo("/cgi-bin/DownloadCfg/olt_config.txt")); got != 0 {
		t.Fatalf("downloaded stale file after unconfirmed status: %d requests", got)
	}
}

func TestDownloadConfigFileOpensWebSessionAfterHelperStatus(t *testing.T) {
	fake := newFakeOLT(t)
	fake.handle("/cgi-bin/DownloadCfg/olt_config.txt", "hostname olt\n")
	got, err := fake.client().downloadConfigFile(context.Background())
	if err != nil || got != "hostname olt\n" {
		t.Fatalf("web file after helper status = %q, %v", got, err)
	}
	if n := len(fake.callsTo("/login/Auth")); n != 1 {
		t.Fatalf("web login requests = %d, want 1", n)
	}
}
