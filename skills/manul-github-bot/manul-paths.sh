#!/usr/bin/env bash
# manul-paths.sh — Canonical path resolution for Manul runtime.
#
# This library must be sourced by every Manul component. It establishes the
# single source of truth for MANUL_DIR and derived paths.
#
# Default: $HOME/.manul (clean break from the legacy ~/.openclaw/manul layout).
# Override via the MANUL_DIR environment variable at invocation time.
#
# Derived paths (all relative to MANUL_DIR):
#   MANUL_CONFIG       config.json
#   MANUL_STATE_DIR    state/
#   MANUL_DB           state/manul.db
#   MANUL_LOG_DIR      logs/
#   MANUL_LOCKS_DIR    state/locks/
#   MANUL_TASKS_DIR    state/tasks/
#   MANUL_WORKSPACE    workspace/
#
# Intentionally does NOT define:
#   OPENCLAW_MANUL_DIR  — legacy alias, removed
#   Any OpenClaw/OpenCode-specific paths (those live in their adapters)

if [ -z "${MANUL_INSTANCE_NAME:-}" ]; then
    _instance_path="${MANUL_RUNTIME_DIR:-${MANUL_DIR:-$HOME/.manul}}"
    _instance_name=""
    case "$_instance_path" in
        "$HOME"/.*) _instance_name="${_instance_path#"$HOME"/.}" ;;
    esac
    [[ "$_instance_name" != */* ]] || _instance_name=""
    if [[ "$_instance_name" =~ ^[a-z][a-z0-9_]*$ ]]; then
        MANUL_INSTANCE_NAME="$_instance_name"
    else
        MANUL_INSTANCE_NAME="manul"
    fi
fi
if [ -n "${MANUL_RUNTIME_DIR:-}" ]; then
    MANUL_DIR="${MANUL_DIR:-$MANUL_RUNTIME_DIR}"
elif [ -n "${MANUL_DIR:-}" ]; then
    MANUL_RUNTIME_DIR="$MANUL_DIR"
else
    MANUL_RUNTIME_DIR="$HOME/.$MANUL_INSTANCE_NAME"
    MANUL_DIR="$MANUL_RUNTIME_DIR"
fi
export MANUL_INSTANCE_NAME MANUL_RUNTIME_DIR MANUL_DIR

# Public identity and attribution belong to the selected runtime instance, not
# to the shared Manul source checkout. Keep the default instance backwards
# compatible while allowing named instances to speak and sign for themselves.
manul_instance_display_name() {
    local name="${MANUL_INSTANCE_NAME:-manul}"
    [[ "$name" =~ ^[a-z][a-z0-9_]*$ ]] || name="manul"
    printf '%s' "${name^}"
}

manul_instance_signature() {
    local name="${MANUL_INSTANCE_NAME:-manul}"
    [[ "$name" =~ ^[a-z][a-z0-9_]*$ ]] || name="manul"
    printf '— %s 🐈' "$name"
}
MANUL_CONFIG="${MANUL_CONFIG:-$MANUL_DIR/config.json}"
MANUL_STATE_DIR="${MANUL_STATE_DIR:-$MANUL_DIR/state}"
MANUL_DB="${MANUL_DB:-$MANUL_STATE_DIR/manul.db}"
MANUL_LOG_DIR="${MANUL_LOG_DIR:-$MANUL_DIR/logs}"
MANUL_LOCKS_DIR="${MANUL_LOCKS_DIR:-$MANUL_STATE_DIR/locks}"
MANUL_TASKS_DIR="${MANUL_TASKS_DIR:-$MANUL_STATE_DIR/tasks}"
MANUL_TASK_LOG_DIR="${MANUL_TASK_LOG_DIR:-$MANUL_LOG_DIR/tasks}"
MANUL_WORKSPACE="${MANUL_WORKSPACE:-$MANUL_DIR/workspace}"
MANUL_MONITORS_DIR="${MANUL_MONITORS_DIR:-$MANUL_DIR/monitors}"
export MANUL_MONITORS_DIR

# sqlite3 opens a new connection for every CLI invocation. Keep lock handling
# consistent across dispatch, poller, heartbeat, recovery and helper processes.
MANUL_SQLITE_BUSY_TIMEOUT_MS="${MANUL_SQLITE_BUSY_TIMEOUT_MS:-5000}"
if ! [[ "$MANUL_SQLITE_BUSY_TIMEOUT_MS" =~ ^[1-9][0-9]{0,5}$ ]] ||
   [ "$MANUL_SQLITE_BUSY_TIMEOUT_MS" -gt 300000 ]; then
    MANUL_SQLITE_BUSY_TIMEOUT_MS=5000
fi
export MANUL_SQLITE_BUSY_TIMEOUT_MS

# Wrap the external CLI rather than relying on a PRAGMA in selected SQL batches:
# busy_timeout is connection-local, so each independently launched sqlite3 needs it.
if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3() {
        case "${1:-}" in
            --version|-version|--help|-help|'-?')
                command sqlite3 "$@"
                ;;
            *)
                command sqlite3 -cmd ".timeout ${MANUL_SQLITE_BUSY_TIMEOUT_MS}" "$@"
                ;;
        esac
    }
fi

# Task IDs are business identifiers, not safe filename components. CI task IDs
# include owner/repository (and therefore "/"), while most comment IDs do not.
# Flatten path separators consistently but preserve existing filenames for IDs
# that are already single path components. The "task-" prefix also prevents a
# leading "." or ".." in a source ID from becoming a traversal segment.
manul_task_file_key() {
    local task_id="${1:-}"
    local flat_key
    flat_key="$(printf '%s' "$task_id" | sed 's|/|_|g')"
    if [[ "$task_id" == *"/"* ]]; then
        # Preserve uniqueness when distinct task IDs flatten to the same text.
        # Existing IDs without "/" keep their legacy filenames.
        local task_hash
        task_hash="$(printf '%s' "$task_id" | sha256sum | cut -c1-16)"
        printf '%s--%s' "$flat_key" "$task_hash"
    else
        printf '%s' "$flat_key"
    fi
}

manul_task_file_path() {
    local directory="$1"
    local task_id="$2"
    local suffix="$3"
    printf '%s/task-%s.%s' "$directory" "$(manul_task_file_key "$task_id")" "$suffix"
}

# Manul operating mode (default: bot). Environment overrides config.
# Config key: .mode
_CONFIG_MODE=""
if [ -f "$MANUL_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    _CONFIG_MODE="$(jq -r '.mode // ""' "$MANUL_CONFIG" 2>/dev/null || true)"
fi
MANUL_MODE="${MANUL_MODE:-${_CONFIG_MODE:-bot}}"
export MANUL_MODE

case "$MANUL_MODE" in
    bot|human) ;;
    "") MANUL_MODE="bot" ;;
    *)
        echo "ERROR: Unknown Manul mode '$MANUL_MODE'. Must be 'bot' or 'human'." >&2
        exit 1
        ;;
esac
# Runtime selection (default: openclaw). Environment overrides config.
# Config key: .automation.agentRuntime
_CONFIG_AGENT_RUNTIME=""
if [ -f "$MANUL_CONFIG" ] && command -v jq >/dev/null 2>&1; then
    _CONFIG_AGENT_RUNTIME="$(jq -r '.automation.agentRuntime // ""' "$MANUL_CONFIG" 2>/dev/null || true)"
fi
AGENT_RUNTIME="${AGENT_RUNTIME:-${MANUL_AGENT_RUNTIME:-${_CONFIG_AGENT_RUNTIME:-openclaw}}}"

# Validate runtime selection early so downstream code can assert it.
case "$AGENT_RUNTIME" in
    openclaw|opencode|codex|claude-code) ;;
    "") AGENT_RUNTIME="openclaw" ;;
    *)
        echo "ERROR: Unknown agent runtime '$AGENT_RUNTIME'. Must be 'openclaw', 'opencode', 'codex', or 'claude-code'." >&2
        exit 1
        ;;
esac

# Ensure MANUL_STATE_DIR exists before we need it. Individual components may
# also create subdirs on demand; this is the canonical location guarantee.
mkdir -p "$MANUL_STATE_DIR" \
         "$MANUL_LOG_DIR" \
         "$MANUL_LOCKS_DIR" \
         "$MANUL_TASKS_DIR" \
         "$MANUL_TASK_LOG_DIR" \
         "$MANUL_WORKSPACE" \
         "$MANUL_DIR" \
  2>/dev/null || true
