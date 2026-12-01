#!/usr/bin/env bash
# auto-update-whatsmeow.sh — keep the bridge's WhatsApp library aligned with upstream.
#
# WhatsApp periodically rejects old client versions ("client outdated"), which
# silently stops all message flow. This script:
#   1. stages a copy of the bridge source and upgrades go.mau.fi/whatsmeow to @latest
#   2. exits quietly if nothing changed (unless --force)
#   3. runs go vet, go test and go build on the staged copy
#   4. backs up the live go.mod/go.sum/binary, installs the new build, restarts the service
#   5. verifies the bridge is connected and STAYS connected; rolls back automatically if not
#   6. reports the outcome (log always; macOS notification; optional WhatsApp DM)
#
# Idempotent: safe to run any number of times; a lock prevents concurrent runs.
# Schedule it daily (cron/launchd) and/or call it with --force on a client_outdated event.
#
# Usage: scripts/auto-update-whatsmeow.sh [--force] [--check-only]
#
# Environment overrides:
#   BRIDGE_DIR      repo root (default: parent of this script)
#   BRIDGE_API      bridge API base URL (default: http://127.0.0.1:8080)
#   SERVICE_LABEL   launchd label (default: com.eva.whatsapp-bridge, as in install-service.sh)
#   RESTART_CMD     command to restart the bridge (default: launchctl kickstart -k ...)
#   NOTIFY_JID      optional JID to DM the outcome to via the bridge

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BRIDGE_DIR="${BRIDGE_DIR:-$(dirname "$SCRIPT_DIR")}"
SRC_DIR="$BRIDGE_DIR/bridge"
BIN="$BRIDGE_DIR/bin/whatsapp-bridge"
DATA_DIR="$BRIDGE_DIR/data"
API="${BRIDGE_API:-http://127.0.0.1:8080}"
SERVICE_LABEL="${SERVICE_LABEL:-com.eva.whatsapp-bridge}"
RESTART_CMD="${RESTART_CMD:-launchctl kickstart -k gui/$(id -u)/$SERVICE_LABEL}"
STAGE_ROOT="$BRIDGE_DIR/tmp/whatsmeow-update"
BACKUP_DIR="$BRIDGE_DIR/bin/backups"
LOG="$BRIDGE_DIR/logs/auto-update.log"
LOCK="$STAGE_ROOT.lock"
NOTIFY_JID="${NOTIFY_JID:-}"
KEEP_BACKUPS=5
CONNECT_WAIT=120   # seconds to wait for a connection after restart
STABLE_WAIT=60     # seconds the connection must then survive (outdated arrives post-connect)

export GOFLAGS="-mod=mod"
export CGO_ENABLED=1

FORCE=0
CHECK_ONLY=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --check-only) CHECK_ONLY=1 ;;
    *) echo "unknown argument: $arg" >&2; exit 64 ;;
  esac
done

mkdir -p "$(dirname "$LOG")" "$BACKUP_DIR" "$(dirname "$STAGE_ROOT")"

log() { printf '%s %s\n' "$(date '+%Y-%m-%dT%H:%M:%S%z')" "$*" | tee -a "$LOG"; }

notify() {
  local text="$1"
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"${text//\"/\'}\" with title \"whatsapp-bridge updater\"" >/dev/null 2>&1 || true
  fi
  if [ -n "$NOTIFY_JID" ]; then
    curl -s --max-time 10 -X POST "$API/api/send" \
      -H 'Content-Type: application/json' \
      --data "$(jq -n --arg to "$NOTIFY_JID" --arg text "$text" '{to:$to,text:$text}')" >/dev/null 2>&1 || true
  fi
}

# ---- single-instance lock (mkdir is atomic) ----
if ! mkdir "$LOCK" 2>/dev/null; then
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null)" ]; then
    rm -rf "$LOCK"
    mkdir "$LOCK"
  else
    log "another update is running; exiting"
    exit 0
  fi
fi
trap 'rm -rf "$LOCK"' EXIT

current_lib() { awk '$1=="go.mau.fi/whatsmeow"{print $2; exit}' "$1/go.mod"; }
status_json() { curl -s --max-time 5 "$API/api/status" 2>/dev/null || echo '{}'; }
is_connected() { [ "$(status_json | jq -r '.is_connected // false')" = "true" ]; }

# ---- 1. stage + upgrade ----
STAGE="$STAGE_ROOT/src"
rm -rf "$STAGE"
mkdir -p "$STAGE"
rsync -a --delete --exclude '*.bak*' "$SRC_DIR/" "$STAGE/"

OLD_LIB="$(current_lib "$SRC_DIR")"
log "start (force=$FORCE check_only=$CHECK_ONLY) live whatsmeow=$OLD_LIB"

( cd "$STAGE" && go get go.mau.fi/whatsmeow@latest >>"$LOG" 2>&1 && go mod tidy >>"$LOG" 2>&1 ) || {
  log "FAILED: go get/tidy"
  notify "Bridge updater: could not fetch the latest whatsmeow (see $LOG)."
  exit 1
}
NEW_LIB="$(current_lib "$STAGE")"

if cmp -s "$SRC_DIR/go.mod" "$STAGE/go.mod" && cmp -s "$SRC_DIR/go.sum" "$STAGE/go.sum"; then
  CHANGED=0
else
  CHANGED=1
fi

if [ "$CHECK_ONLY" = 1 ]; then
  log "check-only: changed=$CHANGED latest whatsmeow=$NEW_LIB"
  exit 0
fi

if [ "$CHANGED" = 0 ] && [ "$FORCE" = 0 ]; then
  log "already up to date ($OLD_LIB); nothing to do"
  exit 0
fi

# ---- 2. verify the staged build ----
NEW_BIN="$STAGE_ROOT/whatsapp-bridge"
if ! ( cd "$STAGE" && go vet ./... >>"$LOG" 2>&1 && go test ./... >>"$LOG" 2>&1 && go build -o "$NEW_BIN" . >>"$LOG" 2>&1 ); then
  log "FAILED: vet/test/build against whatsmeow $NEW_LIB; live bridge untouched"
  notify "Bridge updater: whatsmeow $NEW_LIB does not build/test cleanly. Live bridge NOT changed. Manual fix needed."
  exit 1
fi

# ---- 3. backup + install ----
TS="$(date +%Y%m%d-%H%M%S)"
cp "$BIN" "$BACKUP_DIR/whatsapp-bridge.$TS"
cp "$SRC_DIR/go.mod" "$BACKUP_DIR/go.mod.$TS"
cp "$SRC_DIR/go.sum" "$BACKUP_DIR/go.sum.$TS"

rollback() {
  log "ROLLBACK to backup $TS"
  cp "$BACKUP_DIR/go.mod.$TS" "$SRC_DIR/go.mod"
  cp "$BACKUP_DIR/go.sum.$TS" "$SRC_DIR/go.sum"
  cp "$BACKUP_DIR/whatsapp-bridge.$TS" "$BIN.tmp" && mv "$BIN.tmp" "$BIN"
  $RESTART_CMD || true
}

cp "$STAGE/go.mod" "$SRC_DIR/go.mod"
cp "$STAGE/go.sum" "$SRC_DIR/go.sum"
cp "$NEW_BIN" "$BIN.tmp" && mv "$BIN.tmp" "$BIN"
rm -f "$DATA_DIR/client_outdated"
log "installed whatsmeow $NEW_LIB (was $OLD_LIB); restarting bridge"
$RESTART_CMD

# ---- 4. verify connection and stability ----
ok=0
for _ in $(seq 1 $((CONNECT_WAIT / 5))); do
  sleep 5
  if is_connected; then ok=1; break; fi
done
if [ "$ok" = 1 ]; then
  sleep "$STABLE_WAIT"
  if ! is_connected || [ -f "$DATA_DIR/client_outdated" ]; then ok=0; fi
fi

if [ "$ok" = 1 ]; then
  WA_VER="$(status_json | jq -r '.wa_version // "?"')"
  log "SUCCESS: connected and stable on whatsmeow $NEW_LIB (WA web $WA_VER)"
  for kind in whatsapp-bridge go.mod go.sum; do
    ls -1t "$BACKUP_DIR/$kind".* 2>/dev/null | tail -n +$((KEEP_BACKUPS + 1)) | xargs rm -f 2>/dev/null || true
  done
  if [ "$CHANGED" = 1 ]; then
    notify "Bridge auto-updated: whatsmeow $OLD_LIB -> $NEW_LIB. Connected and stable."
  fi
  exit 0
fi

log "FAILED: bridge not connected/stable after update"
rollback
sleep 30
if is_connected; then
  notify "Bridge updater: whatsmeow $NEW_LIB failed to stay connected; rolled back to $OLD_LIB."
else
  notify "URGENT: Bridge updater rolled back whatsmeow $NEW_LIB but the bridge is still NOT connected."
fi
exit 1
