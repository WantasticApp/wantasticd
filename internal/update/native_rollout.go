package update

// mac/migration.json: the owner's switch for the daemon-to-native-app
// migration (docs/macos-native-migration.md 2.1, check 3). No file means
// off; so does a file that does not verify. Releases never write it: the
// owner publishes it with .github/workflows/mac-migration.yml, signed with
// the Sparkle key (the same key as the appcast).

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// Rollout is the signed content of mac/migration.json.
type Rollout struct {
	// Enabled false is the kill switch: daemons that have not released
	// their tunnel yet stop at the next tick.
	Enabled bool `json:"enabled"`
	// Percent of devices (by bucket, 0-99) that migrate: bucket < Percent.
	Percent int `json:"percent"`
	// Channel is the appcast channel daemons install from ("" = default).
	Channel string `json:"channel,omitempty"`
	// IssuedAt is when the owner signed the file. The daemon refuses a file
	// without it, one older than RolloutMaxAge, one dated more than a day
	// ahead, and one older than the newest it accepted before (a replayed
	// enabled:true cannot undo a later kill switch).
	IssuedAt time.Time `json:"issued_at,omitempty"`
}

// rolloutEnvelope is the file: the exact signed bytes and their signature.
type rolloutEnvelope struct {
	Payload     string `json:"payload"`
	EdSignature string `json:"ed_signature"`
}

// SignRollout builds mac/migration.json for r (release tooling, tests).
func SignRollout(r Rollout, priv ed25519.PrivateKey) ([]byte, error) {
	if r.Percent < 0 || r.Percent > 100 {
		return nil, fmt.Errorf("percent %d: must be 0-100", r.Percent)
	}
	payload, err := json.Marshal(r)
	if err != nil {
		return nil, err
	}
	return json.MarshalIndent(rolloutEnvelope{
		Payload:     base64.StdEncoding.EncodeToString(payload),
		EdSignature: base64.StdEncoding.EncodeToString(ed25519.Sign(priv, payload)),
	}, "", "  ")
}

// ParseRollout verifies mac/migration.json and returns its content.
func ParseRollout(file []byte, pub ed25519.PublicKey) (Rollout, error) {
	var env rolloutEnvelope
	if err := json.Unmarshal(file, &env); err != nil {
		return Rollout{}, fmt.Errorf("migration.json: %w", err)
	}
	payload, err := base64.StdEncoding.DecodeString(env.Payload)
	if err != nil {
		return Rollout{}, fmt.Errorf("migration.json payload: %w", err)
	}
	if err := verifyEd(pub, payload, env.EdSignature); err != nil {
		return Rollout{}, fmt.Errorf("migration.json: %w", err)
	}
	var r Rollout
	if err := json.Unmarshal(payload, &r); err != nil {
		return Rollout{}, fmt.Errorf("migration.json content: %w", err)
	}
	if r.Percent < 0 || r.Percent > 100 {
		return Rollout{}, fmt.Errorf("migration.json: percent %d out of range", r.Percent)
	}
	return r, nil
}

// RolloutBucket maps a HashedDeviceID (hex HMAC) to 0-99, stable per device.
func RolloutBucket(hashedDeviceID string) int {
	id := strings.TrimSpace(hashedDeviceID)
	if len(id) < 8 {
		return 99
	}
	if _, err := hex.DecodeString(id[:8]); err != nil {
		return 99
	}
	n, err := strconv.ParseUint(id[:8], 16, 32)
	if err != nil {
		return 99
	}
	return int(n % 100)
}

// Includes reports whether the device in bucket takes part.
func (r Rollout) Includes(bucket int) bool {
	return r.Enabled && bucket >= 0 && bucket < r.Percent
}

// RolloutMaxAge: a migration.json signed longer ago than this counts as off.
// While a rollout runs, the owner re-publishes it (mac-migration.yml) at
// least this often; a file nobody renews expires to off.
const RolloutMaxAge = 60 * 24 * time.Hour

// rolloutClockSkew is how far ahead of the daemon's clock issued_at may be.
const rolloutClockSkew = 24 * time.Hour

// Fresh checks IssuedAt against now and the newest issued_at accepted
// before (floor; zero when none).
func (r Rollout) Fresh(now, floor time.Time) error {
	switch {
	case r.IssuedAt.IsZero():
		return errors.New("migration.json has no issued_at")
	case r.IssuedAt.After(now.Add(rolloutClockSkew)):
		return fmt.Errorf("migration.json is dated %s, in the future", r.IssuedAt.UTC().Format(time.RFC3339))
	case now.Sub(r.IssuedAt) > RolloutMaxAge:
		return fmt.Errorf("migration.json is from %s, older than %s", r.IssuedAt.UTC().Format(time.RFC3339), RolloutMaxAge)
	case !floor.IsZero() && r.IssuedAt.Before(floor):
		return fmt.Errorf("migration.json is from %s, older than one already seen (%s)", r.IssuedAt.UTC().Format(time.RFC3339), floor.UTC().Format(time.RFC3339))
	}
	return nil
}

// errRolloutOff is a rollout that does not include this device.
var errRolloutOff = errors.New("migration rollout does not include this device")
