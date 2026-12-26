#!/usr/bin/env bash
# Total prune of the default ~/.manul runtime, preserving only config.json and .env.
# Stops Manul first, verifies the daemon/watchdog are down, checks quarantined
# OpenCode sessions, then removes all runtime state/workspaces/logs/scripts.
set -Eeuo pipefail

HOME_REAL="$(cd -- "$HOME" && pwd -P)"
MANUL_DIR="$HOME_REAL/.manul"
CANONICAL_DIR="${MANUL_CANONICAL_DIR:-$HOME_REAL/.manul-repo/skills/manul-github-bot}"
DB="$MANUL_DIR/state/manul.db"
DISABLED_MARKER="$HOME_REAL/.manul.disabled"

fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

[[ "$MANUL_DIR" == "$HOME_REAL/.manul" ]] || fail "Unexpected runtime path"
[[ -d "$MANUL_DIR" ]] || fail "Runtime directory not found: $MANUL_DIR"
[[ ! -L "$MANUL_DIR" ]] || fail "Refusing to prune a symlinked runtime directory: $MANUL_DIR"
[[ -f "$MANUL_DIR/config.json" ]] || fail "config.json is missing; refusing to run because there is no configuration to preserve"
[[ ! -L "$MANUL_DIR/config.json" ]] || fail "config.json is a symlink; refusing to risk deleting external configuration"
[[ -f "$CANONICAL_DIR/start-manul-automation.sh" ]] || fail "Canonical stop script missing: $CANONICAL_DIR/start-manul-automation.sh"
[[ -f "$CANONICAL_DIR/manul-daemon.sh" ]] || fail "Canonical daemon script missing: $CANONICAL_DIR/manul-daemon.sh"
[[ -f "$CANONICAL_DIR/manul-platform.sh" ]] || fail "Canonical platform helper missing: $CANONICAL_DIR/manul-platform.sh"
source "$CANONICAL_DIR/manul-platform.sh"
manul_platform_prepare || fail "Could not prepare the host utility environment"
manul_platform_reexec_if_needed "$0" "$@"
[[ ! -e "$MANUL_DIR/.env" || ( -f "$MANUL_DIR/.env" && ! -L "$MANUL_DIR/.env" ) ]] || fail ".env exists but is not a regular, non-symlink file"
[[ ! -e "$DISABLED_MARKER" && ! -L "$DISABLED_MARKER" ]] || \
  [[ -f "$DISABLED_MARKER" && ! -L "$DISABLED_MARKER" ]] || fail "Disabled marker path is not a regular file: $DISABLED_MARKER"
command -v timeout >/dev/null 2>&1 || fail "timeout is required"
command -v sqlite3 >/dev/null 2>&1 || fail "sqlite3 is required"
command -v jq >/dev/null 2>&1 || fail "jq is required"

printf '%s\n' "This will permanently delete the default Manul runtime state under:" \
  "  $MANUL_DIR" \
  "It preserves config.json and .env (when present), plus all ~/.manul-archive-* recovery archives." \
  "It does NOT delete ~/.manul-repo, ~/.zshrc, OpenCode configuration, or named Manul instances (for example ~/.serval)." \
  "It creates ~/.manul.disabled so existing/new Zsh CLI calls fail closed instead of self-repairing." \
  ""
read -r -p 'Type PRUNE MANUL to continue: ' CONFIRM
[[ "$CONFIRM" == "PRUNE MANUL" ]] || { echo "Cancelled."; exit 1; }

export MANUL_INSTANCE_NAME=manul
export MANUL_RUNTIME_DIR="$MANUL_DIR"
export MANUL_DIR
export MANUL_CANONICAL_DIR="$CANONICAL_DIR"

printf '\n=== 1/5 Stop Manul and remove watchdog cron ===\n'
bash "$CANONICAL_DIR/start-manul-automation.sh" stop

[[ ! -e "$MANUL_DIR/.enabled" ]] || fail ".enabled still exists; automation may be re-enabled by watchdog"
if [[ -x "$MANUL_DIR/manul-daemon.sh" ]]; then
  DAEMON_STATUS="$("$MANUL_DIR/manul-daemon.sh" status 2>&1 || true)"
  printf '%s\n' "$DAEMON_STATUS"
  [[ "$DAEMON_STATUS" != running* ]] || fail "daemon still reports running"
fi
if command -v crontab >/dev/null 2>&1 && crontab -l 2>/dev/null | grep -Fq "$MANUL_DIR/watchdog.sh"; then
  fail "Manul watchdog cron entry is still installed"
fi

printf '\n=== 2/5 Verify quarantined OpenCode sessions ===\n'
SESSION_IDS=""
if [[ -f "$DB" ]]; then
  SESSION_IDS="$(sqlite3 -readonly -noheader "$DB" \
    "SELECT DISTINCT sessionStopUnconfirmedSessionId FROM workspaces WHERE status='BUSY' AND COALESCE(sessionStopUnconfirmed,0)=1 AND COALESCE(sessionStopUnconfirmedSessionId,'')<>'' ORDER BY 1;" 2>/dev/null)" \
    || fail "Could not read quarantined session IDs from Manul DB"
fi

if [[ -n "$SESSION_IDS" ]]; then
  OPENCODE_CLI="${OPENCODE_BIN:-}"
  if [[ -z "$OPENCODE_CLI" ]]; then
    OPENCODE_CLI="$(command -v opencode 2>/dev/null || true)"
  elif [[ "$OPENCODE_CLI" != */* ]]; then
    OPENCODE_CLI="$(command -v "$OPENCODE_CLI" 2>/dev/null || true)"
  fi
  [[ -n "$OPENCODE_CLI" && -x "$OPENCODE_CLI" ]] || fail "Quarantined sessions exist but the OpenCode CLI is unavailable; refusing to delete their workspaces"
  ACTIVE_JSON="$(timeout --kill-after=2s 10s "$OPENCODE_CLI" api get /api/session/active 2>/dev/null)" \
    || fail "Could not query OpenCode active sessions; refusing to delete quarantined workspaces"
  echo "$ACTIVE_JSON" | jq -e '
    def valid_session: type == "object" and ((.id // .sessionID // "") | type == "string" and test("^ses_"));
    if (.data|type)=="object" then
      all(.data|keys[]; test("^ses_")) and all(.data[]; type == "object")
    elif (.data|type)=="array" then all(.data[]; valid_session)
    elif type=="array" then all(.[]; valid_session)
    elif (.sessions|type)=="array" then all(.sessions[]; valid_session)
    else false end
  ' >/dev/null \
    || fail "OpenCode returned an unrecognized active-session response; refusing to prune workspaces"

  while IFS= read -r SID; do
    [[ -n "$SID" ]] || continue
    ACTIVE="$(jq -r --arg sid "$SID" '
      if (.data|type)=="object" then ((.data|has($sid))|tostring)
      elif (.data|type)=="array" then (any(.data[]; (.id // .sessionID // "")==$sid)|tostring)
      elif type=="array" then (any(.[]; (.id // .sessionID // "")==$sid)|tostring)
      elif (.sessions|type)=="array" then (any(.sessions[]; (.id // .sessionID // "")==$sid)|tostring)
      else "unknown" end
    ' <<<"$ACTIVE_JSON")"
    [[ "$ACTIVE" == false ]] || fail "OpenCode session $SID is active or could not be verified; refusing to delete workspaces"
    echo "Verified inactive: $SID"
  done <<< "$SESSION_IDS"
else
  echo "No quarantined OpenCode sessions recorded in Manul DB."
fi

printf '\n=== 3/5 Disable shell CLI and remove runtime contents except configuration ===\n'
# The marker is checked by manul-ensure-runtime, including in shells that
# already loaded manul-shell.zsh. It prevents the CLI from attempting to rebuild
# a deliberately pruned runtime. The installer removes it after successful
# explicit reinitialization.
umask 077
printf 'Manul runtime intentionally pruned at %s\n' "$(date -Is)" > "$DISABLED_MARKER"
chmod 600 "$DISABLED_MARKER"

# Keep only the operator's two runtime configuration files; delete every other
# top-level runtime entry (DB, WAL/SHM, locks, queue, events, logs, workspaces,
# monitors, PID files, scripts/symlinks, .enabled marker, and task artifacts).
shopt -s dotglob nullglob
for ENTRY in "$MANUL_DIR"/*; do
  ENTRY_NAME="${ENTRY##*/}"
  [[ "$ENTRY_NAME" == "config.json" || "$ENTRY_NAME" == ".env" ]] && continue
  rm -rf -- "$ENTRY"
done
shopt -u dotglob nullglob

printf '\n=== 4/5 Preserve archived Manul runtime snapshots ===\n'
# Archives may contain the only recoverable database/workspace snapshot. Keep
# them by default; total prune removes the active runtime, not recovery copies.
shopt -s nullglob
ARCHIVE_COUNT=0
for ARCHIVE in "$HOME_REAL"/.manul-archive-*; do
  [[ -d "$ARCHIVE" && ! -L "$ARCHIVE" ]] || continue
  ARCHIVE_COUNT=$((ARCHIVE_COUNT + 1))
  echo "Preserving recovery archive: $ARCHIVE"
done
shopt -u nullglob
[[ "$ARCHIVE_COUNT" -gt 0 ]] || echo "No runtime recovery archives found."

printf '\n=== 5/5 Verify final state ===\n'
[[ -f "$MANUL_DIR/config.json" ]] || fail "config.json was not preserved"
if [[ -e "$MANUL_DIR/.env" ]]; then [[ -f "$MANUL_DIR/.env" ]] || fail ".env is not a regular file after prune"; fi
if [[ -e "$MANUL_DIR/.enabled" ]]; then fail ".enabled unexpectedly remains"; fi
[[ -f "$DISABLED_MARKER" && ! -L "$DISABLED_MARKER" ]] || fail "Manul disabled marker was not preserved"

printf 'Remaining entries in %s:\n' "$MANUL_DIR"
shopt -s dotglob nullglob
for ENTRY in "$MANUL_DIR"/*; do printf '  %s\n' "${ENTRY##*/}"; done | sort
shopt -u dotglob nullglob
printf '\nManul runtime pruned. Automation remains disabled; watchdog cron removed.\n'
printf 'CLI guard marker: %s\n' "$DISABLED_MARKER"
printf 'Preserved: %s/config.json' "$MANUL_DIR"
[[ -f "$MANUL_DIR/.env" ]] && printf ' and %s/.env' "$MANUL_DIR"
printf '\nPreserved source checkout: %s\n' "$HOME_REAL/.manul-repo"
