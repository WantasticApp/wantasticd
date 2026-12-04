package update

// The direct Wantastic app's Sparkle feed, read by the macOS daemon for its
// one-time install of the native app (docs/macos-native-migration.md 2.2).
// The daemon is a small Sparkle-feed client: the same appcast, archive and
// EdDSA key as the app's own Sparkle updater, so there is one artifact and
// one key. Nothing here runs a command or touches the disk; the darwin
// migrator (native_darwin.go) does that. Pure Go, so it is tested on every
// platform.

import (
	"bytes"
	"crypto/ed25519"
	"encoding/base64"
	"encoding/xml"
	"errors"
	"fmt"
	"io"
	"os"
	"sort"
	"strconv"
	"strings"
)

// NativeAppPublicEDKey is the direct app's Sparkle EdDSA public key
// (SUPublicEDKey: base64 of the 32-byte Ed25519 key). It verifies the
// appcast, every archive and mac/migration.json.
//
// Empty until the owner creates the Sparkle key (action A4). With no key the
// migration is off on every Mac, `wantasticd migrate --now` included: there
// is nothing to verify a download against. A release can set it with
// -ldflags "-X wantastic-agent/internal/update.NativeAppPublicEDKey=<base64>".
var NativeAppPublicEDKey = ""

// sparkleNS is Sparkle's XML namespace in appcasts.
const sparkleNS = "http://www.andymatuschak.org/xml-namespaces/sparkle"

// maxFeedBytes bounds the appcast and migration.json downloads.
const maxFeedBytes = 1 << 20

// ErrNoPublicKey means the build carries no Sparkle public key: the
// migration is off.
var ErrNoPublicKey = errors.New("no native app public key in this build: migration off")

// ParsePublicEDKey decodes a base64 Ed25519 public key. ed25519.Verify
// panics on a key of the wrong length, so every key passes through here.
func ParsePublicEDKey(b64 string) (ed25519.PublicKey, error) {
	b64 = strings.TrimSpace(b64)
	if b64 == "" {
		return nil, ErrNoPublicKey
	}
	raw, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return nil, fmt.Errorf("public key: %w", err)
	}
	if len(raw) != ed25519.PublicKeySize {
		return nil, fmt.Errorf("public key: %d bytes, want %d", len(raw), ed25519.PublicKeySize)
	}
	return ed25519.PublicKey(raw), nil
}

// verifyEd checks a base64 Ed25519 signature over data. Any malformed input
// is a failure, never a pass.
func verifyEd(pub ed25519.PublicKey, data []byte, sigB64 string) error {
	if len(pub) != ed25519.PublicKeySize {
		return fmt.Errorf("public key has %d bytes", len(pub))
	}
	sig, err := base64.StdEncoding.DecodeString(strings.TrimSpace(sigB64))
	if err != nil {
		return fmt.Errorf("signature: %w", err)
	}
	if len(sig) != ed25519.SignatureSize {
		return fmt.Errorf("signature has %d bytes", len(sig))
	}
	if !ed25519.Verify(pub, data, sig) {
		return errors.New("signature does not verify")
	}
	return nil
}

// Sparkle's signed-feed block (SURequireSignedFeed). generate_appcast and
// sign_update append it to the appcast; the signature covers every byte
// before it. Taken from Sparkle 2.10.1 (common_cli/Signing.swift
// signAppcast, Sparkle/SPUExtractSignedFeed.m SPUExtractAppcastContent):
//
//	<content><!-- sparkle-signatures:\nedSignature: <b64>\nlength: <n>\n-->\n
//
// The last "<!-- sparkle-signatures:\n" starts the block; the content is
// everything before it, and its length must equal <n>.
const (
	feedSigningPrefix = "<!-- sparkle-signatures:\n"
	feedSigningSuffix = "-->"
)

// SplitSignedFeed returns the signed content of a Sparkle appcast and the
// signature and length from its signing block. ok is false when the feed
// carries no complete block.
func SplitSignedFeed(feed []byte) (content []byte, sigB64 string, length int64, ok bool) {
	i := bytes.LastIndex(feed, []byte(feedSigningPrefix))
	if i < 0 {
		return feed, "", 0, false
	}
	rest := feed[i+len(feedSigningPrefix):]
	j := bytes.Index(rest, []byte(feedSigningSuffix))
	if j < 0 {
		return feed, "", 0, false
	}
	length = -1
	for _, line := range strings.Split(string(rest[:j]), "\n") {
		switch {
		case strings.HasPrefix(line, "edSignature:"):
			sigB64 = strings.TrimSpace(strings.TrimPrefix(line, "edSignature:"))
		case strings.HasPrefix(line, "length:"):
			n, err := strconv.ParseInt(strings.TrimSpace(strings.TrimPrefix(line, "length:")), 10, 64)
			if err == nil {
				length = n
			}
		}
	}
	return feed[:i], sigB64, length, sigB64 != "" && length >= 0
}

// SignFeed appends Sparkle's signing block to content (the same bytes
// sign_update produces), for the release tooling and the tests.
func SignFeed(content []byte, priv ed25519.PrivateKey) []byte {
	sig := base64.StdEncoding.EncodeToString(ed25519.Sign(priv, content))
	out := append([]byte(nil), content...)
	return append(out, fmt.Sprintf("%sedSignature: %s\nlength: %d\n%s\n", feedSigningPrefix, sig, len(content), feedSigningSuffix)...)
}

// VerifySignedFeed checks a signed appcast and returns its content.
func VerifySignedFeed(feed []byte, pub ed25519.PublicKey) ([]byte, error) {
	content, sig, length, ok := SplitSignedFeed(feed)
	if !ok {
		return nil, errors.New("appcast is not signed")
	}
	if int64(len(content)) != length {
		return nil, fmt.Errorf("appcast length %d, signed %d", len(content), length)
	}
	if err := verifyEd(pub, content, sig); err != nil {
		return nil, fmt.Errorf("appcast: %w", err)
	}
	return content, nil
}

// AppcastItem is one release in the feed.
type AppcastItem struct {
	Title string
	// BundleVersion is sparkle:version (CFBundleVersion, an integer in our
	// scheme: docs 4.2); ShortVersion is CFBundleShortVersionString.
	BundleVersion        string
	ShortVersion         string
	MinimumSystemVersion string
	// Channel is "" for the default channel, "beta" for test builds.
	Channel  string
	Critical bool
	URL      string
	Length   int64
	// EdSignature is sparkle:edSignature over the archive bytes.
	EdSignature string
}

type xmlAppcast struct {
	Channel struct {
		Items []xmlItem `xml:"item"`
	} `xml:"channel"`
}

type xmlItem struct {
	Title                string    `xml:"title"`
	Version              string    `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle version"`
	ShortVersion         string    `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle shortVersionString"`
	MinimumSystemVersion string    `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle minimumSystemVersion"`
	Channel              string    `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle channel"`
	Critical             *struct{} `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle criticalUpdate"`
	Enclosure            struct {
		URL          string `xml:"url,attr"`
		Length       string `xml:"length,attr"`
		EdSignature  string `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle edSignature,attr"`
		Version      string `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle version,attr"`
		ShortVersion string `xml:"http://www.andymatuschak.org/xml-namespaces/sparkle shortVersionString,attr"`
	} `xml:"enclosure"`
}

// ParseAppcast reads the items of an appcast (its verified content).
// Sparkle allows the versions as elements (current) or as enclosure
// attributes (older feeds); both are read.
func ParseAppcast(content []byte) ([]AppcastItem, error) {
	dec := xml.NewDecoder(bytes.NewReader(content))
	// No external entities or DTDs are fetched by encoding/xml; Strict stays on.
	var feed xmlAppcast
	if err := dec.Decode(&feed); err != nil {
		return nil, fmt.Errorf("appcast: %w", err)
	}
	items := make([]AppcastItem, 0, len(feed.Channel.Items))
	for _, x := range feed.Channel.Items {
		it := AppcastItem{
			Title:                strings.TrimSpace(x.Title),
			BundleVersion:        firstNonEmpty(x.Version, x.Enclosure.Version),
			ShortVersion:         firstNonEmpty(x.ShortVersion, x.Enclosure.ShortVersion),
			MinimumSystemVersion: strings.TrimSpace(x.MinimumSystemVersion),
			Channel:              strings.TrimSpace(x.Channel),
			Critical:             x.Critical != nil,
			URL:                  strings.TrimSpace(x.Enclosure.URL),
			EdSignature:          strings.TrimSpace(x.Enclosure.EdSignature),
		}
		if n, err := strconv.ParseInt(strings.TrimSpace(x.Enclosure.Length), 10, 64); err == nil {
			it.Length = n
		}
		items = append(items, it)
	}
	return items, nil
}

func firstNonEmpty(values ...string) string {
	for _, v := range values {
		if v = strings.TrimSpace(v); v != "" {
			return v
		}
	}
	return ""
}

// SelectItem picks the newest usable item: on an allowed channel ("" always,
// plus the extra channels given), installable on macOS osVersion, with an
// https archive URL, an EdDSA signature, a length within the archive bound
// and an integer bundle version. ok is false when none qualifies.
func SelectItem(items []AppcastItem, osVersion string, channels ...string) (AppcastItem, bool) {
	allowed := map[string]bool{"": true}
	for _, c := range channels {
		allowed[c] = true
	}
	var usable []AppcastItem
	for _, it := range items {
		if !allowed[it.Channel] {
			continue
		}
		if _, err := strconv.ParseUint(it.BundleVersion, 10, 64); err != nil {
			continue
		}
		if it.EdSignature == "" || it.Length <= 0 || it.Length > maxReleaseArchiveBytes {
			continue
		}
		if !strings.HasPrefix(it.URL, "https://") {
			continue
		}
		if it.MinimumSystemVersion != "" && CompareDottedVersions(it.MinimumSystemVersion, osVersion) > 0 {
			continue
		}
		usable = append(usable, it)
	}
	if len(usable) == 0 {
		return AppcastItem{}, false
	}
	sort.SliceStable(usable, func(i, j int) bool {
		a, _ := strconv.ParseUint(usable[i].BundleVersion, 10, 64)
		b, _ := strconv.ParseUint(usable[j].BundleVersion, 10, 64)
		return a > b
	})
	return usable[0], true
}

// CompareDottedVersions compares "14.2.1"-style versions numerically;
// missing components count as 0 and non-numeric ones as 0.
func CompareDottedVersions(a, b string) int {
	pa, pb := strings.Split(strings.TrimSpace(a), "."), strings.Split(strings.TrimSpace(b), ".")
	for i := 0; i < len(pa) || i < len(pb); i++ {
		var x, y uint64
		if i < len(pa) {
			x, _ = strconv.ParseUint(pa[i], 10, 64)
		}
		if i < len(pb) {
			y, _ = strconv.ParseUint(pb[i], 10, 64)
		}
		if x != y {
			if x < y {
				return -1
			}
			return 1
		}
	}
	return 0
}

// VerifyArchiveFile checks an archive's length and its EdDSA signature
// against the appcast item.
func VerifyArchiveFile(path string, item AppcastItem, pub ed25519.PublicKey) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()
	data, err := io.ReadAll(io.LimitReader(f, maxReleaseArchiveBytes+1))
	if err != nil {
		return err
	}
	if int64(len(data)) != item.Length {
		return fmt.Errorf("archive is %d bytes, appcast says %d", len(data), item.Length)
	}
	if err := verifyEd(pub, data, item.EdSignature); err != nil {
		return fmt.Errorf("archive: %w", err)
	}
	return nil
}

// BundleVersionForTag is the CFBundleVersion of tag vX.Y.Z build b (docs
// 4.2): ((X*1000 + Y)*1000 + Z)*100 + b, b = 99 for the release and 1-98 for
// test builds of the coming version. Y and Z must stay below 1000.
func BundleVersionForTag(tag string, build int) (uint64, error) {
	v, err := parseReleaseVersion(tag)
	if err != nil {
		return 0, err
	}
	if v.minor >= 1000 || v.patch >= 1000 {
		return 0, fmt.Errorf("version %q: minor and patch must be below 1000", tag)
	}
	if build < 1 || build > 99 {
		return 0, fmt.Errorf("build %d: must be 1-99", build)
	}
	n := ((v.major*1000+v.minor)*1000+v.patch)*100 + uint64(build)
	if n >= 1<<31 {
		return 0, fmt.Errorf("version %q: CFBundleVersion %d does not fit in 31 bits", tag, n)
	}
	return n, nil
}
