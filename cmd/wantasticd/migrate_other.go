//go:build !darwin

package main

import (
	"context"
	"fmt"
	"io"
)

// The move to the native app exists only on macOS.

func setupMigration() error { return nil }

func runMigrate(args []string, out io.Writer) int {
	fmt.Fprintln(out, "migrate is only available on macOS.")
	return 1
}

func holdTunnel(ctx context.Context, why error) bool { <-ctx.Done(); return false }
