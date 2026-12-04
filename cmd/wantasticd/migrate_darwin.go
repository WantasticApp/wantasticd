//go:build darwin

package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/denisbrodbeck/machineid"

	"wantastic-agent/internal/agent"
	"wantastic-agent/internal/auth"
	"wantastic-agent/internal/update"
)

// The macOS move to the native app (docs/macos-native-migration.md). Only
// the root daemon takes part; a `connect` run as a user never migrates.

func newMigrator() *update.Migrator {
	m := update.NewMigrator(auth.PersistentDir())
	m.MachineID = machineid.ID
	m.HashedDeviceID = auth.HashedDeviceID
	return m
}

// setupMigration installs the migration into the agent and returns the
// startup hold (F19): non-nil means the daemon must not bring its tunnel up.
func setupMigration() error {
	if os.Geteuid() != 0 {
		return nil
	}
	m := newMigrator()
	hold := m.StartupHold()
	agent.SetMigration(m)
	startupMigrator = m
	return hold
}

// startupMigrator is the migrator setupMigration installed (holdTunnel
// rechecks its startup hold).
var startupMigrator *update.Migrator

func runMigrate(args []string, out io.Writer) int {
	fs := flag.NewFlagSet("migrate", flag.ContinueOnError)
	fs.SetOutput(out)
	now := fs.Bool("now", false, "Install the Wantastic app and start the move now (skips the rollout; root)")
	beta := fs.Bool("beta", false, "With --now: also take test builds (beta channel)")
	status := fs.Bool("status", false, "Show the migration state")
	abort := fs.Bool("abort", false, "Abort a handover in progress; the daemon's tunnel comes back (root)")
	if err := fs.Parse(args); err != nil {
		return 2
	}
	switch {
	case *now:
		if os.Geteuid() != 0 {
			fmt.Fprintln(out, "migrate --now must run as root (sudo).")
			return 1
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Minute)
		defer cancel()
		s, err := newMigrator().MigrateNow(ctx, *beta)
		printMigrationState(out, s)
		if err != nil {
			fmt.Fprintf(out, "Migration not started: %v\n", err)
			return 1
		}
		return 0
	case *abort:
		if os.Geteuid() != 0 {
			fmt.Fprintln(out, "migrate --abort must run as root (sudo).")
			return 1
		}
		return migrateAbort(out)
	default:
		_ = status
		s, err := update.LoadMigrationState(update.StatePath(auth.PersistentDir()))
		if err != nil {
			fmt.Fprintf(out, "Migration state unreadable: %v\n", err)
			return 1
		}
		printMigrationState(out, s)
		return 0
	}
}

func printMigrationState(out io.Writer, s update.MigrationState) {
	fmt.Fprintf(out, "Migration: %s", s.State)
	if !s.Since.IsZero() {
		fmt.Fprintf(out, " since %s", s.Since.Local().Format(time.RFC1123))
	}
	fmt.Fprintln(out)
	if s.AppVersion != "" {
		fmt.Fprintf(out, "App: %s (%s)\n", s.AppVersion, s.AppBundleVersion)
	}
	if s.LastError != "" {
		fmt.Fprintf(out, "Last error: %s\n", s.LastError)
	}
}

// migrateAbort asks the running daemon to abort (it holds the lease and
// the tunnel); the token proves the caller is root.
func migrateAbort(out io.Writer) int {
	tok, err := os.ReadFile(filepath.Join(auth.PersistentDir(), "migration", "token"))
	if err != nil {
		fmt.Fprintf(out, "No handover in progress (%v).\n", err)
		return 1
	}
	req, _ := http.NewRequest(http.MethodPost, "http://127.0.0.1:"+agent.GetIPCPort()+"/api/migration/abort", bytes.NewReader(nil))
	req.Header.Set(update.MigrationTokenHeader, strings.TrimSpace(string(tok)))
	resp, err := (&http.Client{Timeout: 30 * time.Second}).Do(req)
	if err != nil {
		fmt.Fprintf(out, "The daemon did not answer: %v\n", err)
		return 1
	}
	defer resp.Body.Close()
	var reply map[string]any
	_ = json.NewDecoder(io.LimitReader(resp.Body, 1<<16)).Decode(&reply)
	fmt.Fprintf(out, "Daemon: %d %v\n", resp.StatusCode, reply)
	if resp.StatusCode != http.StatusOK {
		return 1
	}
	return 0
}

// holdTunnel keeps the daemon alive without a tunnel while the native app
// owns this device (F19): exiting would make launchd start it again in a
// loop. A hold because a rolled-back handover could not confirm the native
// tunnel stopped is rechecked every 15 s; holdTunnel returns true once it
// clears, and the daemon then starts normally. Other holds last until ctx
// ends (false).
func holdTunnel(ctx context.Context, why error) bool {
	log.Printf("Not starting the tunnel: %v. The Wantastic app in /Applications runs it now; remove the app to use the daemon again.", why)
	if !errors.Is(why, update.ErrNativeStopUnverified) || startupMigrator == nil {
		<-ctx.Done()
		return false
	}
	t := time.NewTicker(15 * time.Second)
	defer t.Stop()
	for {
		select {
		case <-ctx.Done():
			return false
		case <-t.C:
		}
		hold := startupMigrator.StartupHold()
		if hold == nil {
			log.Printf("Migration: the native tunnel is stopped; starting the daemon's tunnel")
			return true
		}
		if !errors.Is(hold, update.ErrNativeStopUnverified) {
			log.Printf("Not starting the tunnel: %v", hold)
			<-ctx.Done()
			return false
		}
	}
}
