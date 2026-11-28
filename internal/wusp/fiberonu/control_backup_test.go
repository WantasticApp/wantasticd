package fiberonu

import (
	"bytes"
	"context"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"wantastic-agent/internal/wusp"
)

func TestConfigBackupPreservesBinaryBytes(t *testing.T) {
	want := []byte{0, 255, 10, 0, 128}
	encoded := encodeConfigBackup(want)
	if !strings.HasPrefix(encoded, "wusp-base64:") {
		t.Fatalf("missing binary backup marker: %q", encoded)
	}
	got, err := base64.StdEncoding.DecodeString(strings.TrimPrefix(encoded, "wusp-base64:"))
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("binary backup changed: %v, %v", got, err)
	}
}

func TestRestoreConfigPreservesBinaryBackup(t *testing.T) {
	dir := t.TempDir()
	command := filepath.Join(dir, "backuprestorecmd")
	if err := os.WriteFile(command, []byte("#!/bin/sh\ncp \"$2\" \"$RESTORE_CAPTURE\"\n"), 0700); err != nil {
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+string(os.PathListSeparator)+os.Getenv("PATH"))
	capture := filepath.Join(dir, "restored.cfg")
	t.Setenv("RESTORE_CAPTURE", capture)
	want := []byte{0, 255, 10, 0, 128}
	msg := wusp.NewMessage()
	msg.Set(wusp.WUSPONUPrefix+"Config", wusp.String(encodeConfigBackup(want)))
	if err := OperateRestoreConfig(context.Background(), Options{}, msg); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(capture)
	if err != nil || !bytes.Equal(got, want) {
		t.Fatalf("restored bytes = %v, %v; want %v", got, err, want)
	}
}

func TestRestoreConfigRejectsMalformedBinary(t *testing.T) {
	msg := wusp.NewMessage()
	msg.Set(wusp.WUSPONUPrefix+"Config", wusp.String("wusp-base64:not-base64"))
	if err := OperateRestoreConfig(context.Background(), Options{}, msg); err == nil {
		t.Fatal("malformed binary backup was sent to the vendor restore command")
	}
	if got, err := decodeConfigBackup("hostname onu\n"); err != nil || string(got) != "hostname onu\n" {
		t.Fatalf("legacy text restore = %q, %v", got, err)
	}
}
