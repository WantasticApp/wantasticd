package main

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"wantastic-agent/internal/update"
)

func env(seed []byte) func(string) string {
	return func(k string) string {
		if k == "SPARKLE_ED_PRIVATE_KEY" {
			return base64.StdEncoding.EncodeToString(seed)
		}
		return ""
	}
}

func TestFeedPipeline(t *testing.T) {
	seed := bytes.Repeat([]byte{7}, 32)
	pub := ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey)
	pubB64 := base64.StdEncoding.EncodeToString(pub)
	dir := t.TempDir()
	archive := filepath.Join(dir, "Wantastic-macos-1.0.105.zip")
	os.WriteFile(archive, []byte("zip bytes"), 0o644)

	mkItem := func(short, build string, extra ...string) string {
		var out bytes.Buffer
		args := append([]string{"item", "--short", short, "--build", build, "--url", "https://get.wantastic.app/v" + short + "/Wantastic-macos-" + short + ".zip", "--archive", archive}, extra...)
		if err := run(args, &out, env(seed)); err != nil {
			t.Fatal(err)
		}
		p := filepath.Join(dir, build+".item")
		os.WriteFile(p, out.Bytes(), 0o644)
		return p
	}
	feed := filepath.Join(dir, "appcast.xml")
	for i, b := range []string{"100010199", "100010299", "100010399"} {
		var out bytes.Buffer
		item := mkItem("1.0."+string(rune('1'+i)), b, "--phased", "21600")
		if err := run([]string{"appcast", "--current", feed, "--pub", pubB64, "--item", item, "--keep", "2"}, &out, env(seed)); err != nil {
			t.Fatal(err)
		}
		os.WriteFile(feed, out.Bytes(), 0o644)
	}
	data, _ := os.ReadFile(feed)
	content, err := update.VerifySignedFeed(data, pub)
	if err != nil {
		t.Fatal(err)
	}
	items, _ := update.ParseAppcast(content)
	if len(items) != 2 || items[0].BundleVersion != "100010399" || items[1].BundleVersion != "100010299" {
		t.Fatalf("items %+v", items)
	}
	if strings.Count(string(data), "sparkle-signatures") != 1 {
		t.Fatal("old signature block kept")
	}
	// The archive signature in the item verifies with the public key.
	if err := update.VerifyArchiveFile(archive, items[0], pub); err != nil {
		t.Fatal(err)
	}
	var out bytes.Buffer
	if err := run([]string{"verify-feed", "--pub", pubB64, feed}, &out, env(seed)); err != nil || !strings.HasPrefix(out.String(), "ok: 2 items") {
		t.Fatalf("%v %s", err, out.String())
	}
	// Rebuilding a tag replaces its item.
	out.Reset()
	if err := run([]string{"appcast", "--current", feed, "--pub", pubB64, "--item", mkItem("1.0.3", "100010399", "--critical")}, &out, env(seed)); err != nil {
		t.Fatal(err)
	}
	content, _ = update.VerifySignedFeed(out.Bytes(), pub)
	items, _ = update.ParseAppcast(content)
	if len(items) != 2 || !items[0].Critical {
		t.Fatalf("rebuild %+v", items)
	}

	// The live feed is re-signed only when it verifies with the right key.
	next := mkItem("1.0.4", "100010499")
	tampered := filepath.Join(dir, "tampered.xml")
	os.WriteFile(tampered, bytes.Replace(data, []byte("<sparkle:minimumSystemVersion>14.0"), []byte("<sparkle:minimumSystemVersion>11.0"), 1), 0o644)
	unsigned := filepath.Join(dir, "unsigned.xml")
	os.WriteFile(unsigned, content, 0o644)
	otherPub := base64.StdEncoding.EncodeToString(ed25519.NewKeyFromSeed(bytes.Repeat([]byte{9}, 32)).Public().(ed25519.PublicKey))
	for name, args := range map[string][]string{
		"no --pub":      {"appcast", "--current", feed, "--item", next},
		"tampered feed": {"appcast", "--current", tampered, "--pub", pubB64, "--item", next},
		"unsigned feed": {"appcast", "--current", unsigned, "--pub", pubB64, "--item", next},
		"other key":     {"appcast", "--current", feed, "--pub", otherPub, "--item", next},
	} {
		out.Reset()
		if err := run(args, &out, env(seed)); err == nil {
			t.Errorf("%s: signed", name)
		}
	}
	// No live feed (the first release): no key needed.
	out.Reset()
	if err := run([]string{"appcast", "--current", filepath.Join(dir, "absent.xml"), "--item", next}, &out, env(seed)); err != nil {
		t.Fatalf("first release: %v", err)
	}
}

func TestRolloutAndKeys(t *testing.T) {
	seed := bytes.Repeat([]byte{8}, 32)
	pub := ed25519.NewKeyFromSeed(seed).Public().(ed25519.PublicKey)
	var out bytes.Buffer
	if err := run([]string{"rollout", "--enabled", "--percent", "5"}, &out, env(seed)); err != nil {
		t.Fatal(err)
	}
	r, err := update.ParseRollout(out.Bytes(), pub)
	if err != nil || !r.Enabled || r.Percent != 5 {
		t.Fatalf("%+v %v", r, err)
	}
	if err := run([]string{"rollout", "--percent", "5"}, &out, func(string) string { return "" }); err == nil {
		t.Fatal("signed without a key")
	}
	if err := run([]string{"rollout", "--percent", "5"}, &out, env(make([]byte, 96))); err == nil {
		t.Fatal("legacy 96-byte key accepted")
	}
	out.Reset()
	if err := run([]string{"bundle-version", "--tag", "v1.0.105"}, &out, env(seed)); err != nil || strings.TrimSpace(out.String()) != "100010599" {
		t.Fatalf("%v %q", err, out.String())
	}
}
