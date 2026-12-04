package update

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// testKey is a Sparkle-format key: the private key file Sparkle's tools take
// (--ed-key-file) is the base64 of a 32-byte seed (Sparkle 2.10.1
// common_cli/Secret.swift), which is Go's ed25519.NewKeyFromSeed input.
func testKey(t testing.TB, seedByte byte) (ed25519.PublicKey, ed25519.PrivateKey) {
	t.Helper()
	seed := bytes.Repeat([]byte{seedByte}, ed25519.SeedSize)
	priv := ed25519.NewKeyFromSeed(seed)
	return priv.Public().(ed25519.PublicKey), priv
}

func appcastXML(items ...string) []byte {
	return []byte(`<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Wantastic</title>
` + strings.Join(items, "\n") + `
  </channel>
</rss>
`)
}

func itemXML(short, build, minOS, channel, url, sig string, length int64) string {
	ch := ""
	if channel != "" {
		ch = "<sparkle:channel>" + channel + "</sparkle:channel>"
	}
	return fmt.Sprintf(`    <item>
      <title>%s</title>
      <sparkle:version>%s</sparkle:version>
      <sparkle:shortVersionString>%s</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>%s</sparkle:minimumSystemVersion>
      %s
      <enclosure url="%s" length="%d" type="application/octet-stream" sparkle:edSignature="%s"/>
    </item>`, short, build, short, minOS, ch, url, length, sig)
}

func TestSignedFeedRoundTrip(t *testing.T) {
	pub, priv := testKey(t, 1)
	content := appcastXML(itemXML("1.0.105", "100010599", "14.0", "", "https://x/a.zip", "c2ln", 10))
	feed := SignFeed(content, priv)

	// The exact block Sparkle's signAppcast appends.
	if !bytes.Contains(feed, []byte("\n<!-- sparkle-signatures:\nedSignature: ")) && !bytes.Contains(feed, []byte("<!-- sparkle-signatures:\nedSignature: ")) {
		t.Fatalf("no signing block:\n%s", feed)
	}
	if !bytes.HasSuffix(feed, []byte(fmt.Sprintf("\nlength: %d\n-->\n", len(content)))) {
		t.Fatalf("block does not end with the length: %q", feed[len(content):])
	}
	got, err := VerifySignedFeed(feed, pub)
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, content) {
		t.Fatal("content differs")
	}
}

func TestSignedFeedRejects(t *testing.T) {
	pub, priv := testKey(t, 1)
	otherPub, _ := testKey(t, 2)
	content := appcastXML(itemXML("1.0.105", "100010599", "14.0", "", "https://x/a.zip", "c2ln", 10))
	feed := SignFeed(content, priv)

	tampered := bytes.Replace(feed, []byte("100010599"), []byte("100010600"), 1)
	if _, err := VerifySignedFeed(tampered, pub); err == nil {
		t.Fatal("tampered feed verified")
	}
	if _, err := VerifySignedFeed(content, pub); err == nil {
		t.Fatal("unsigned feed verified")
	}
	if _, err := VerifySignedFeed(feed, otherPub); err == nil {
		t.Fatal("feed verified with another key")
	}
	// Content appended in front of the block changes the length.
	padded := append([]byte(" "), feed...)
	if _, err := VerifySignedFeed(padded, pub); err == nil {
		t.Fatal("length mismatch verified")
	}
	// A wrong-length key must fail, not panic.
	if _, err := VerifySignedFeed(feed, ed25519.PublicKey([]byte{1, 2, 3})); err == nil {
		t.Fatal("short key verified")
	}
	// A second, forged block appended after a valid one: the last block
	// wins and must not verify.
	forged := append(append([]byte(nil), feed...), []byte("<!-- sparkle-signatures:\nedSignature: AAAA\nlength: 1\n-->\n")...)
	if _, err := VerifySignedFeed(forged, pub); err == nil {
		t.Fatal("forged trailing block verified")
	}
}

func TestParsePublicEDKey(t *testing.T) {
	if _, err := ParsePublicEDKey(""); err != ErrNoPublicKey {
		t.Fatalf("empty key: %v", err)
	}
	if _, err := ParsePublicEDKey("AAAA"); err == nil {
		t.Fatal("3-byte key accepted")
	}
	pub, _ := testKey(t, 3)
	got, err := ParsePublicEDKey(base64.StdEncoding.EncodeToString(pub))
	if err != nil || !bytes.Equal(got, pub) {
		t.Fatalf("got %v %v", got, err)
	}
	// The shipped default is empty: the migration is off.
	if NativeAppPublicEDKey != "" {
		t.Log("NativeAppPublicEDKey is set in this build")
	}
}

func TestParseAppcastAndSelect(t *testing.T) {
	content := appcastXML(
		itemXML("1.0.104", "100010499", "14.0", "", "https://get.wantastic.app/v1.0.104/Wantastic-macos-1.0.104.zip", "c2ln", 100),
		itemXML("1.0.105", "100010599", "15.0", "", "https://get.wantastic.app/v1.0.105/Wantastic-macos-1.0.105.zip", "c2ln", 100),
		itemXML("1.0.106", "100010601", "14.0", "beta", "https://get.wantastic.app/v1.0.106/Wantastic-macos-1.0.106.zip", "c2ln", 100),
		itemXML("1.0.107", "100010799", "14.0", "", "http://insecure/x.zip", "c2ln", 100),
		itemXML("1.0.108", "100010899", "14.0", "", "https://x/no-sig.zip", "", 100),
		itemXML("1.0.109", "100010999", "14.0", "", "https://x/huge.zip", "c2ln", maxReleaseArchiveBytes+1),
	)
	items, err := ParseAppcast(content)
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != 6 || items[0].BundleVersion != "100010499" || items[0].ShortVersion != "1.0.104" ||
		items[0].MinimumSystemVersion != "14.0" || items[0].Length != 100 || items[0].EdSignature != "c2ln" ||
		items[2].Channel != "beta" {
		t.Fatalf("parsed %+v", items)
	}

	// macOS 14.6: 1.0.105 needs 15, beta is off, the rest are unusable.
	if it, ok := SelectItem(items, "14.6"); !ok || it.ShortVersion != "1.0.104" {
		t.Fatalf("14.6 picked %+v %v", it, ok)
	}
	if it, ok := SelectItem(items, "15.1"); !ok || it.ShortVersion != "1.0.105" {
		t.Fatalf("15.1 picked %+v %v", it, ok)
	}
	// 100010601 (test build 1 of 1.0.106) is above 100010599: beta wins.
	if it, ok := SelectItem(items, "15.1", "beta"); !ok || it.ShortVersion != "1.0.106" {
		t.Fatalf("beta picked %+v %v", it, ok)
	}
	if it, ok := SelectItem(items, "14.6", "beta"); !ok || it.ShortVersion != "1.0.106" {
		t.Fatalf("beta on 14.6 picked %+v %v", it, ok)
	}
	if _, ok := SelectItem(items, "13.6"); ok {
		t.Fatal("macOS 13 got an item")
	}
}

func TestParseAppcastEnclosureVersions(t *testing.T) {
	// Older feeds put the versions on the enclosure.
	content := []byte(`<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle"><channel><item>
<enclosure url="https://x/a.zip" length="5" sparkle:version="100010599" sparkle:shortVersionString="1.0.105" sparkle:edSignature="c2ln"/>
</item></channel></rss>`)
	items, err := ParseAppcast(content)
	if err != nil || len(items) != 1 || items[0].BundleVersion != "100010599" || items[0].ShortVersion != "1.0.105" {
		t.Fatalf("%+v %v", items, err)
	}
	if _, err := ParseAppcast([]byte("<rss><channel><item>")); err == nil {
		t.Fatal("truncated appcast parsed")
	}
}

func TestVerifyArchiveFile(t *testing.T) {
	pub, priv := testKey(t, 4)
	data := []byte("pretend this is Wantastic-macos-1.0.105.zip")
	path := filepath.Join(t.TempDir(), "a.zip")
	if err := os.WriteFile(path, data, 0o600); err != nil {
		t.Fatal(err)
	}
	item := AppcastItem{Length: int64(len(data)), EdSignature: base64.StdEncoding.EncodeToString(ed25519.Sign(priv, data))}
	if err := VerifyArchiveFile(path, item, pub); err != nil {
		t.Fatal(err)
	}
	short := item
	short.Length--
	if err := VerifyArchiveFile(path, short, pub); err == nil {
		t.Fatal("wrong length verified")
	}
	bad := item
	bad.EdSignature = base64.StdEncoding.EncodeToString(ed25519.Sign(priv, []byte("other")))
	if err := VerifyArchiveFile(path, bad, pub); err == nil {
		t.Fatal("wrong signature verified")
	}
	garbage := item
	garbage.EdSignature = "not base64!"
	if err := VerifyArchiveFile(path, garbage, pub); err == nil {
		t.Fatal("garbage signature verified")
	}
}

func TestBundleVersionForTag(t *testing.T) {
	for _, tc := range []struct {
		tag   string
		build int
		want  uint64
	}{
		{"v1.0.105", 99, 100010599},
		{"v1.0.105", 3, 100010503},
		{"1.2.3", 99, 100200399},
		{"v20.999.999", 99, 2099999999},
	} {
		got, err := BundleVersionForTag(tc.tag, tc.build)
		if err != nil || got != tc.want {
			t.Errorf("%s b%d = %d %v, want %d", tc.tag, tc.build, got, err, tc.want)
		}
	}
	for _, bad := range []struct {
		tag   string
		build int
	}{{"v1.0.105", 0}, {"v1.0.105", 100}, {"v1.1000.0", 99}, {"v22.0.0", 99}, {"nope", 99}} {
		if _, err := BundleVersionForTag(bad.tag, bad.build); err == nil {
			t.Errorf("%s b%d accepted", bad.tag, bad.build)
		}
	}
	// A test build of the coming version sorts below its release.
	beta, _ := BundleVersionForTag("v1.0.105", 3)
	rel, _ := BundleVersionForTag("v1.0.105", 99)
	prev, _ := BundleVersionForTag("v1.0.104", 99)
	if !(prev < beta && beta < rel) {
		t.Fatalf("order %d %d %d", prev, beta, rel)
	}
}

func TestCompareDottedVersions(t *testing.T) {
	for _, tc := range []struct {
		a, b string
		want int
	}{{"14.0", "14", 0}, {"14.0.1", "14.0", 1}, {"13.6", "14.0", -1}, {"27.0.1", "14.0", 1}, {"15", "15.0.0", 0}} {
		if got := CompareDottedVersions(tc.a, tc.b); got != tc.want {
			t.Errorf("%s vs %s = %d", tc.a, tc.b, got)
		}
	}
}

func TestRollout(t *testing.T) {
	pub, priv := testKey(t, 5)
	file, err := SignRollout(Rollout{Enabled: true, Percent: 25, IssuedAt: time.Date(2026, 12, 4, 0, 0, 0, 0, time.UTC)}, priv)
	if err != nil {
		t.Fatal(err)
	}
	r, err := ParseRollout(file, pub)
	if err != nil || !r.Enabled || r.Percent != 25 {
		t.Fatalf("%+v %v", r, err)
	}
	if !r.Includes(0) || !r.Includes(24) || r.Includes(25) || r.Includes(99) {
		t.Fatal("bucket bounds")
	}
	off := Rollout{Enabled: false, Percent: 100}
	if off.Includes(0) {
		t.Fatal("disabled rollout includes a device")
	}

	otherPub, _ := testKey(t, 6)
	if _, err := ParseRollout(file, otherPub); err == nil {
		t.Fatal("verified with another key")
	}
	tampered := bytes.Replace(file, []byte(`"payload": "`), []byte(`"payload": "e`), 1)
	if _, err := ParseRollout(tampered, pub); err == nil {
		t.Fatal("tampered payload verified")
	}
	if _, err := SignRollout(Rollout{Percent: 101}, priv); err == nil {
		t.Fatal("percent 101 signed")
	}
	if _, err := ParseRollout([]byte("{}"), pub); err == nil {
		t.Fatal("empty file verified")
	}
}

func TestRolloutBucket(t *testing.T) {
	if b := RolloutBucket("00000000ffff"); b != 0 {
		t.Fatalf("bucket %d", b)
	}
	if b := RolloutBucket("00000063"); b != 99 {
		t.Fatalf("bucket %d", b)
	}
	if b := RolloutBucket("zz"); b != 99 {
		t.Fatalf("short id bucket %d", b)
	}
	seen := map[int]bool{}
	for i := 0; i < 2000; i++ {
		seen[RolloutBucket(fmt.Sprintf("%08x", i*2654435761%(1<<32)))] = true
	}
	if len(seen) < 95 {
		t.Fatalf("buckets poorly spread: %d", len(seen))
	}
}
