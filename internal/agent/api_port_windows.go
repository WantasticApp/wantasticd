//go:build windows

package agent

import (
	"os"
	"path/filepath"
)

// writePortFile writes the port file; on Windows it lives in the service
// account's own temp directory.
func writePortFile(path string, data []byte) error {
	if err := os.MkdirAll(filepath.Dir(path), 0o755); err != nil {
		return err
	}
	return os.WriteFile(path, data, 0o644)
}

func portFileTrusted(fi os.FileInfo) bool { return fi.Mode().IsRegular() }
