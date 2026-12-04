// Command macfeed makes and checks the direct Mac app's update feed and the
// migration switch (docs/macos-native-migration.md 3.2, 4.1): the appcast
// item for a notarized archive, the appcast itself (signed in Sparkle's
// format) and mac/migration.json. The private key is Sparkle's EdDSA key
// (base64 of the 32-byte seed, as `generate_keys -x` exports it), read from
// the SPARKLE_ED_PRIVATE_KEY environment variable and never written to disk.
//
//	macfeed item --short 1.0.105 --build 100010599 --url URL --archive FILE [--min-os 14.0] [--channel beta] [--critical] [--phased 21600]
//	macfeed appcast --current FEED --pub B64 --item ITEM [--keep 10] > appcast.xml   (signed)
//	macfeed rollout --enabled --percent 5 [--channel ""] > migration.json  (signed)
//	macfeed verify-feed --pub B64 FILE | verify-rollout --pub B64 FILE
//	macfeed bundle-version --tag v1.0.105 [--build 99]
package main

import (
	"crypto/ed25519"
	"encoding/base64"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"strings"
	"time"

	"wantastic-agent/internal/update"
)

func main() {
	if err := run(os.Args[1:], os.Stdout, os.Getenv); err != nil {
		fmt.Fprintln(os.Stderr, "macfeed:", err)
		os.Exit(1)
	}
}

func run(args []string, out io.Writer, getenv func(string) string) error {
	if len(args) == 0 {
		return errors.New("usage: macfeed item|appcast|rollout|verify-feed|verify-rollout|bundle-version ...")
	}
	cmd, args := args[0], args[1:]
	fs := flag.NewFlagSet(cmd, flag.ContinueOnError)
	switch cmd {
	case "item":
		short := fs.String("short", "", "CFBundleShortVersionString")
		build := fs.String("build", "", "CFBundleVersion")
		url := fs.String("url", "", "archive URL (https)")
		archive := fs.String("archive", "", "archive file")
		minOS := fs.String("min-os", "14.0", "sparkle:minimumSystemVersion")
		channel := fs.String("channel", "", "sparkle:channel (beta for test builds)")
		critical := fs.Bool("critical", false, "sparkle:criticalUpdate")
		phased := fs.Int("phased", 0, "sparkle:phasedRolloutInterval seconds (0: none)")
		if err := fs.Parse(args); err != nil {
			return err
		}
		priv, err := privateKey(getenv)
		if err != nil {
			return err
		}
		data, err := os.ReadFile(*archive)
		if err != nil {
			return err
		}
		item, err := makeItem(itemSpec{*short, *build, *url, *minOS, *channel, *critical, *phased, time.Now().UTC()}, data, priv)
		if err != nil {
			return err
		}
		_, err = io.WriteString(out, item)
		return err
	case "appcast":
		current := fs.String("current", "", "the live appcast (absent only for the first release)")
		itemFile := fs.String("item", "", "the new item")
		keep := fs.Int("keep", 10, "items kept")
		pubB64 := fs.String("pub", "", "SUPublicEDKey (base64): the live appcast must verify with it")
		if err := fs.Parse(args); err != nil {
			return err
		}
		priv, err := privateKey(getenv)
		if err != nil {
			return err
		}
		item, err := os.ReadFile(*itemFile)
		if err != nil {
			return err
		}
		var cur []byte
		if *current != "" {
			cur, err = os.ReadFile(*current)
			if err != nil && !errors.Is(err, os.ErrNotExist) {
				return err
			}
		}
		var pub ed25519.PublicKey
		if len(cur) > 0 {
			if pub, err = update.ParsePublicEDKey(*pubB64); err != nil {
				return fmt.Errorf("--pub: the live appcast must be verified before its items are signed again: %w", err)
			}
		}
		feed, err := buildAppcast(cur, string(item), *keep, priv, pub)
		if err != nil {
			return err
		}
		_, err = out.Write(feed)
		return err
	case "rollout":
		enabled := fs.Bool("enabled", false, "migration on")
		percent := fs.Int("percent", 0, "devices included (0-100)")
		channel := fs.String("channel", "", "appcast channel daemons install from")
		if err := fs.Parse(args); err != nil {
			return err
		}
		priv, err := privateKey(getenv)
		if err != nil {
			return err
		}
		file, err := signRollout(*enabled, *percent, *channel, priv)
		if err != nil {
			return err
		}
		_, err = out.Write(append(file, '\n'))
		return err
	case "verify-feed", "verify-rollout":
		pubB64 := fs.String("pub", "", "SUPublicEDKey (base64)")
		if err := fs.Parse(args); err != nil {
			return err
		}
		if fs.NArg() != 1 {
			return errors.New(cmd + " needs one file")
		}
		data, err := os.ReadFile(fs.Arg(0))
		if err != nil {
			return err
		}
		msg, err := verify(cmd, data, *pubB64)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(out, msg)
		return err
	case "bundle-version":
		tag := fs.String("tag", "", "release tag vX.Y.Z")
		build := fs.Int("build", 99, "99 for the release, 1-98 for test builds of the coming version")
		if err := fs.Parse(args); err != nil {
			return err
		}
		v, err := bundleVersion(*tag, *build)
		if err != nil {
			return err
		}
		_, err = fmt.Fprintln(out, v)
		return err
	}
	return fmt.Errorf("unknown command %q", cmd)
}

// privateKey reads Sparkle's exported private key: base64 of the 32-byte
// seed (Sparkle 2's current format; the older 96-byte form cannot be used
// by crypto/ed25519 and is refused).
func privateKey(getenv func(string) string) (ed25519.PrivateKey, error) {
	b64 := strings.TrimSpace(getenv("SPARKLE_ED_PRIVATE_KEY"))
	if b64 == "" {
		return nil, errors.New("SPARKLE_ED_PRIVATE_KEY is not set")
	}
	seed, err := base64.StdEncoding.DecodeString(b64)
	if err != nil {
		return nil, fmt.Errorf("SPARKLE_ED_PRIVATE_KEY: %w", err)
	}
	if len(seed) != ed25519.SeedSize {
		return nil, fmt.Errorf("SPARKLE_ED_PRIVATE_KEY: %d bytes, want the 32-byte seed", len(seed))
	}
	return ed25519.NewKeyFromSeed(seed), nil
}
