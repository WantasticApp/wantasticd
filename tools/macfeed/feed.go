package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"fmt"
	"html"
	"regexp"
	"strings"
	"time"

	"wantastic-agent/internal/update"
)

type itemSpec struct {
	short, build, url, minOS, channel string
	critical                          bool
	phased                            int
	date                              time.Time
}

func makeItem(s itemSpec, archive []byte, priv ed25519.PrivateKey) (string, error) {
	if s.short == "" || s.build == "" || !strings.HasPrefix(s.url, "https://") {
		return "", fmt.Errorf("item needs --short, --build and an https --url")
	}
	sig := base64.StdEncoding.EncodeToString(ed25519.Sign(priv, archive))
	var b strings.Builder
	fmt.Fprintf(&b, "    <item>\n")
	fmt.Fprintf(&b, "      <title>%s</title>\n", html.EscapeString(s.short))
	fmt.Fprintf(&b, "      <pubDate>%s</pubDate>\n", s.date.Format(time.RFC1123Z))
	fmt.Fprintf(&b, "      <sparkle:version>%s</sparkle:version>\n", html.EscapeString(s.build))
	fmt.Fprintf(&b, "      <sparkle:shortVersionString>%s</sparkle:shortVersionString>\n", html.EscapeString(s.short))
	fmt.Fprintf(&b, "      <sparkle:minimumSystemVersion>%s</sparkle:minimumSystemVersion>\n", html.EscapeString(s.minOS))
	if s.channel != "" {
		fmt.Fprintf(&b, "      <sparkle:channel>%s</sparkle:channel>\n", html.EscapeString(s.channel))
	}
	if s.critical {
		fmt.Fprintf(&b, "      <sparkle:criticalUpdate></sparkle:criticalUpdate>\n")
	} else if s.phased > 0 {
		fmt.Fprintf(&b, "      <sparkle:phasedRolloutInterval>%d</sparkle:phasedRolloutInterval>\n", s.phased)
	}
	fmt.Fprintf(&b, "      <enclosure url=\"%s\" length=\"%d\" type=\"application/octet-stream\" sparkle:edSignature=\"%s\"/>\n",
		html.EscapeString(s.url), len(archive), sig)
	fmt.Fprintf(&b, "    </item>\n")
	return b.String(), nil
}

var itemRE = regexp.MustCompile(`(?s)<item>.*?</item>`)
var versionRE = regexp.MustCompile(`<sparkle:version>\s*([^<\s]+)\s*</sparkle:version>`)

// buildAppcast puts item first, keeps the current feed's other items (a
// rebuilt tag replaces its own item), keeps `keep` in total and signs the
// result in Sparkle's signed-feed format. The current feed is re-signed
// only after it verifies with pub, which must be the signing key's public
// half: whoever can write the CDN object but has no key cannot get edited
// items signed this way.
func buildAppcast(current []byte, item string, keep int, priv ed25519.PrivateKey, pub ed25519.PublicKey) ([]byte, error) {
	newVersion := versionRE.FindStringSubmatch(item)
	if newVersion == nil {
		return nil, fmt.Errorf("item has no sparkle:version")
	}
	items := []string{"    " + strings.TrimSpace(item)}
	if len(current) > 0 {
		if len(pub) != ed25519.PublicKeySize || !pub.Equal(priv.Public()) {
			return nil, fmt.Errorf("the public key does not belong to SPARKLE_ED_PRIVATE_KEY")
		}
		content, err := update.VerifySignedFeed(current, pub)
		if err != nil {
			return nil, fmt.Errorf("the live appcast does not verify, refusing to sign its items again: %w", err)
		}
		for _, old := range itemRE.FindAllString(string(content), -1) {
			if v := versionRE.FindStringSubmatch(old); v != nil && v[1] == newVersion[1] {
				continue
			}
			items = append(items, "    "+strings.TrimSpace(old))
		}
	}
	if keep > 0 && len(items) > keep {
		items = items[:keep]
	}
	content := []byte(`<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <title>Wantastic</title>
    <link>https://get.wantastic.app/mac/appcast.xml</link>
` + strings.Join(items, "\n") + `
  </channel>
</rss>
`)
	// The result must parse, with the new item in it.
	parsed, err := update.ParseAppcast(content)
	if err != nil {
		return nil, err
	}
	if len(parsed) == 0 || parsed[0].BundleVersion != newVersion[1] {
		return nil, fmt.Errorf("appcast does not lead with the new item")
	}
	return update.SignFeed(content, priv), nil
}

func signRollout(enabled bool, percent int, channel string, priv ed25519.PrivateKey) ([]byte, error) {
	return update.SignRollout(update.Rollout{Enabled: enabled, Percent: percent, Channel: channel, IssuedAt: time.Now().UTC().Truncate(time.Second)}, priv)
}

func verify(cmd string, data []byte, pubB64 string) (string, error) {
	pub, err := update.ParsePublicEDKey(pubB64)
	if err != nil {
		return "", err
	}
	if cmd == "verify-rollout" {
		r, err := update.ParseRollout(data, pub)
		if err != nil {
			return "", err
		}
		return fmt.Sprintf("ok: enabled=%v percent=%d channel=%q", r.Enabled, r.Percent, r.Channel), nil
	}
	content, err := update.VerifySignedFeed(data, pub)
	if err != nil {
		return "", err
	}
	items, err := update.ParseAppcast(content)
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("ok: %d items", len(items)), nil
}

func bundleVersion(tag string, build int) (uint64, error) {
	return update.BundleVersionForTag(tag, build)
}
