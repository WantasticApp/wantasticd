package embedcore

import (
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"

	"golang.org/x/crypto/curve25519"

	"wantastic-agent/internal/config"
)

// state.check validates a state directory the way the core reads it,
// without writing anything: the macOS direct app's system extension runs it
// (migrate.check, docs/macos-native-migration.md 2.4 step 3.2) on the
// daemon's directory before the handover, while the daemon still owns the
// files. Sessionless: it works before wt_start.
//
//	{"op":"state.check","state_dir":"/Library/Application Support/Wantastic"}
//	-> {"ok":true,"signed_in":true,"accounts":2,"device_id":true,"public_key":"..."}
func init() {
	coreOps["state.check"] = stateCheck
}

func stateCheck(req map[string]json.RawMessage) []byte {
	var a struct {
		StateDir string `json:"state_dir"`
	}
	if err := decodeArgs(req, &a); err != nil {
		return errorReply(err.Error())
	}
	dir := strings.TrimSpace(a.StateDir)
	if dir == "" {
		return errorReply("state_dir is required")
	}
	reply, err := checkStateDir(dir)
	if err != nil {
		return errorReply(err.Error())
	}
	reply["ok"] = true
	return mustJSON(reply)
}

func checkStateDir(dir string) (map[string]any, error) {
	out := map[string]any{"signed_in": false, "accounts": 0, "device_id": false}
	if id, err := os.ReadFile(filepath.Join(dir, ".device-id")); err == nil && strings.TrimSpace(string(id)) != "" {
		out["device_id"] = true
	}
	confPath := filepath.Join(dir, "config.conf")
	data, err := os.ReadFile(confPath)
	switch {
	case errors.Is(err, os.ErrNotExist) || (err == nil && len(strings.TrimSpace(string(data))) == 0):
		return out, nil
	case err != nil:
		return nil, fmt.Errorf("config.conf: %w", err)
	}
	cfg, err := config.LoadFromFile(confPath)
	if err != nil {
		return nil, fmt.Errorf("config.conf: %w", err)
	}
	out["signed_in"] = true
	if pub, err := publicKeyOf(cfg.PrivateKey); err == nil {
		out["public_key"] = pub
	}

	idxData, err := os.ReadFile(filepath.Join(dir, "accounts", "index.json"))
	if errors.Is(err, os.ErrNotExist) {
		out["accounts"] = 1
		return out, nil
	}
	if err != nil {
		return nil, fmt.Errorf("accounts: %w", err)
	}
	var idx struct {
		Accounts []struct {
			ID      string `json:"id"`
			Pending bool   `json:"pending"`
		} `json:"accounts"`
	}
	if err := json.Unmarshal(idxData, &idx); err != nil {
		return nil, fmt.Errorf("accounts/index.json: %w", err)
	}
	for _, e := range idx.Accounts {
		ext := ".conf"
		if e.Pending {
			ext = ".key"
		}
		p := filepath.Join(dir, "accounts", e.ID+ext)
		b, err := os.ReadFile(p)
		if err != nil {
			// The active account may live only in config.conf.
			continue
		}
		if e.Pending {
			if !json.Valid(b) {
				return nil, fmt.Errorf("accounts/%s.key is not valid", e.ID)
			}
			continue
		}
		if _, err := config.LoadFromFile(p); err != nil {
			return nil, fmt.Errorf("accounts/%s.conf: %w", e.ID, err)
		}
	}
	out["accounts"] = len(idx.Accounts)
	return out, nil
}

// publicKeyOf is the WireGuard public key of a base64 private key: the
// device key the hub knows this Mac by.
func publicKeyOf(privB64 string) (string, error) {
	priv, err := base64.StdEncoding.DecodeString(strings.TrimSpace(privB64))
	if err != nil || len(priv) != 32 {
		return "", fmt.Errorf("private key: invalid")
	}
	pub, err := curve25519.X25519(priv, curve25519.Basepoint)
	if err != nil {
		return "", err
	}
	return base64.StdEncoding.EncodeToString(pub), nil
}
