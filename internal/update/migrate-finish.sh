#!/bin/sh
# migrate-finish.sh STATE_DIR
#
# The last step of the macOS daemon-to-native-app migration
# (docs/macos-native-migration.md 2.4 step 7). The daemon starts it detached
# (own session, output to /Library/Logs/Wantastic/migrate-finish.log) after
# it has verified the native app's takeover and written state "committed".
# It removes the daemon and its tray and keeps the state directory, which is
# now the native system extension's. Idempotent: a crash part-way is safe to
# repeat, and the daemon reruns it when it starts in "committed".
#
# WT_ROOT prefixes every system path (tests run it in a temp root with fake
# launchctl and pkgutil on PATH).

set -u
ROOT="${WT_ROOT:-}"
STATE_DIR="${1:-$ROOT/Library/Application Support/Wantastic}"
STATE="$STATE_DIR/migration/state.json"

log() { echo "$(date -u +%Y-%m-%dT%H:%M:%SZ) migrate-finish: $*"; }

if ! grep -q '"state":"committed"' "$STATE" 2>/dev/null && ! grep -q '"state":"done"' "$STATE" 2>/dev/null; then
  log "state is not committed; nothing to do"
  exit 1
fi
log "finishing the move to the Wantastic app"

# 1. The menu-bar tray of every GUI session, then its launch agent.
for uid in $(ps -axo uid=,comm= 2>/dev/null | awk '$2 ~ /loginwindow$/ { print $1 }' | sort -u); do
  launchctl bootout "gui/$uid/com.wantastic.tray" >/dev/null 2>&1 || true
done
rm -f "$ROOT/Library/LaunchAgents/com.wantastic.tray.plist"

# 2. The daemon: plist first, so nothing loads it again, then stop it. This
#    ends the daemon; this script runs in its own session and survives.
rm -f "$ROOT/Library/LaunchDaemons/com.wantastic.wantasticd.plist"
launchctl bootout system/com.wantastic.wantasticd >/dev/null 2>&1 || true

# 3. The binary (owner decision D7: removed, no shim) and its receipt.
rm -f "$ROOT/usr/local/bin/wantasticd" "$ROOT/usr/local/bin/wantasticd.previous"
pkgutil --forget app.wantastic.wantasticd >/dev/null 2>&1 || true

# 4. Keep the state directory: it holds the device identity the system
#    extension now uses. Remove only the daemon's leftovers. Logs stay.
rm -f "$STATE_DIR/no-tray" "$STATE_DIR/migration/token" "$ROOT/tmp/wantasticd_ipc_port"
rm -rf "$STATE_DIR/migration/download"

# 5. done: the app leaves migration mode when it reads this.
if grep -q '"state":"committed"' "$STATE"; then
  sed 's/"state":"committed"/"state":"done"/' "$STATE" > "$STATE.tmp" &&
    chmod 644 "$STATE.tmp" && mv -f "$STATE.tmp" "$STATE"
fi
log "done"
exit 0
