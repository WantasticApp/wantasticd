package auth

import (
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"

	"github.com/denisbrodbeck/machineid"
)

// fallbackIDFile is where we persist a generated ID when machineid is
// unavailable, so the fingerprint stays stable across runs. In state
// directory mode it is the device's only identity source.
const fallbackIDFile = ".device-id"

// stateDirIdentity is set when the core runs as a library inside an app
// (internal/embedcore). There the identity must not come from machineid:
// on macOS it runs ioreg, and an App Store sandbox allows no subprocesses.
var stateDirIdentity atomic.Bool

// UseStateDirIdentity switches the device identity of this process to a
// random ID kept in the state directory (WANTASTIC_STATE_DIR), made without
// running anything. The app and its packet tunnel extension share that
// directory (the App Group), so the app's claim and the extension's running
// core present the same device. The daemon never calls this and keeps its
// machineid-based identity.
func UseStateDirIdentity(on bool) {
	stateDirIdentity.Store(on)
}

// HashedDeviceID returns a privacy-preserving, stable device fingerprint.
// It computes HMAC-SHA256(SharedSecret, normalized_hardware_id).
//
// Algorithm:
//  1. Try machineid.ID() (platform-native machine identifier); in state
//     directory mode, use the ID stored at fallbackIDFile instead
//  2. If unavailable, load/generate an ID stored at fallbackIDFile
//  3. Normalize: trim whitespace, lowercase
//  4. Hash: HMAC-SHA256(SharedSecret, normalized_id)
//  5. Encode: hex string
func HashedDeviceID() (string, error) {
	raw, err := rawDeviceID()
	if err != nil {
		return "", err
	}
	normalized := strings.ToLower(strings.TrimSpace(raw))
	mac := hmac.New(sha256.New, []byte(SharedSecret))
	mac.Write([]byte(normalized))
	return hex.EncodeToString(mac.Sum(nil)), nil
}

// ProtectedDeviceID is machineid.ProtectedID(appID) (HMAC-SHA256 of appID
// keyed by the machine ID, hex) for the daemon, and the same keyed by the
// state directory ID in state directory mode.
func ProtectedDeviceID(appID string) (string, error) {
	if !stateDirIdentity.Load() {
		return machineid.ProtectedID(appID)
	}
	id, err := stateDirDeviceID()
	if err != nil {
		return "", err
	}
	mac := hmac.New(sha256.New, []byte(id))
	mac.Write([]byte(appID))
	return hex.EncodeToString(mac.Sum(nil)), nil
}

// rawDeviceID is the identity HashedDeviceID hashes.
func rawDeviceID() (string, error) {
	if stateDirIdentity.Load() {
		return stateDirDeviceID()
	}
	raw, err := machineid.ID()
	if err != nil || strings.TrimSpace(raw) == "" {
		raw, err = persistentFallbackID()
		if err != nil {
			return "", fmt.Errorf("device id unavailable: %w", err)
		}
	}
	return raw, nil
}

// stateDirDeviceID returns the ID stored at fallbackIDFile, creating a
// random one on first use. It runs no command, and fails rather than use an
// ID it could not store: a process on an unsaved ID would not be the same
// device as the next one. A new ID is published with a hard link, so
// processes starting at once never read a half-written file and all end up
// with the ID linked first.
func stateDirDeviceID() (string, error) {
	path := PersistentFilePath(fallbackIDFile)
	if id := strings.TrimSpace(readTextFile(path)); id != "" {
		return id, nil
	}
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("device id: %w", err)
	}
	if err := EnsureParentDir(path, 0o700); err != nil {
		return "", fmt.Errorf("device id: %w", err)
	}
	tmp, err := os.CreateTemp(filepath.Dir(path), fallbackIDFile+".tmp-*")
	if err != nil {
		return "", fmt.Errorf("device id: %w", err)
	}
	defer os.Remove(tmp.Name())
	_, err = tmp.WriteString(hex.EncodeToString(b) + "\n")
	if cerr := tmp.Close(); err == nil {
		err = cerr
	}
	if err == nil {
		err = os.Chmod(tmp.Name(), 0o600)
	}
	if err != nil {
		return "", fmt.Errorf("device id: %w", err)
	}
	if err := os.Link(tmp.Name(), path); err != nil {
		if !errors.Is(err, os.ErrExist) {
			return "", fmt.Errorf("device id: %w", err)
		}
		// Another process stored one first (it wins), or an empty file is in
		// the way (it is replaced).
		if id := strings.TrimSpace(readTextFile(path)); id != "" {
			return id, nil
		}
		if err := os.Rename(tmp.Name(), path); err != nil {
			return "", fmt.Errorf("device id: %w", err)
		}
	}
	if id := strings.TrimSpace(readTextFile(path)); id != "" {
		return id, nil
	}
	return "", fmt.Errorf("device id: %s is empty", path)
}

// persistentFallbackID loads the stored fallback ID or generates and persists
// a new random one.
func persistentFallbackID() (string, error) {
	path := PersistentFilePath(fallbackIDFile)
	if id := strings.TrimSpace(readTextFile(path)); id != "" {
		return id, nil
	}
	if serial, err := PersistentSerialNumber(); err == nil && strings.TrimSpace(serial) != "" {
		id := "serial:" + strings.TrimSpace(serial)
		if writeErr := writePersistentFile(path, id+"\n", 0o600); writeErr == nil {
			return id, nil
		}
		return id, nil
	}

	// Generate 16 random bytes and hex-encode them as a stable identifier.
	b := make([]byte, 16)
	if _, err := rand.Read(b); err != nil {
		return "", fmt.Errorf("generate fallback id: %w", err)
	}
	id := hex.EncodeToString(b)

	// Best-effort persist. If the directory or file isn't writable (e.g.
	// non-root), just use the in-memory value for this session.
	_ = writePersistentFile(path, id+"\n", 0o600)
	return id, nil
}
