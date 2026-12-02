#!/usr/bin/env zsh
# manul-shell.zsh — Manul CLI entrypoints for interactive shells.
#
# Source this from ~/.zshrc:
#   source "$HOME/.manul-repo/skills/manul-github-bot/manul-shell.zsh"
#
# All three CLI entrypoints point at the CANONICAL source scripts, never at the
# runtime dir. This means deleting/archiving ~/.manul can never
# permanently break `manul`, `manul-status`, or `manul-comments-remove`.
#
# Self-healing: manul-ensure-runtime() runs the repair path when the
# runtime is missing or any CLI entrypoint is not a usable file. Repair is
# fail-closed: it restores an existing DB from backup/archive and never
# fabricates a fresh application DB during self-healing. All three CLI
# entrypoints are checked, not just manul-daemon.sh.
#
# The `.enabled` marker is the lifecycle contract:
#   - install-manul.sh prepares the runtime but does NOT start anything and does
#     NOT create the marker.
#   - the `manul` alias / start-manul-automation.sh start (intentional start)
#     CREATE it.
#   - start-manul-automation.sh stop / manul-daemon.sh stop REMOVE it.
#   - watchdog.sh only restarts the daemon when it is present, so crash recovery
#     never re-enables automation.

MANUL_CANONICAL_DIR="${MANUL_CANONICAL_DIR:-$HOME/.manul-repo/skills/manul-github-bot}"
MANUL_RUNTIME_DIR="${MANUL_RUNTIME_DIR:-$HOME/.manul}"
MANUL_INSTALLER="$MANUL_CANONICAL_DIR/install-manul.sh"
MANUL_REPAIR="$MANUL_CANONICAL_DIR/repair-manul-runtime.sh"
MANUL_AUTOMATION="$MANUL_CANONICAL_DIR/start-manul-automation.sh"
MANUL_UPDATER="$MANUL_CANONICAL_DIR/update-manul.sh"

# This file is sourced by the operator's existing ~/.zshrc. Export the
# environment needed by Bash scripts and detached workers; do not maintain a
# second PATH/provider configuration in Manul.
MANUL_DIR="${MANUL_DIR:-$MANUL_RUNTIME_DIR}"
export MANUL_ZSH_ENV_READY=1
export MANUL_CANONICAL_DIR MANUL_RUNTIME_DIR MANUL_DIR
[[ -n "${MANUL_CANONICAL_ROOT:-}" ]] && export MANUL_CANONICAL_ROOT
[[ -n "${MANUL_CANONICAL_BRANCH:-}" ]] && export MANUL_CANONICAL_BRANCH

# Git checkouts on Windows-backed filesystems can materialize CRLF even when
# the canonical Manul source is executed from WSL. Normalize only Manul-owned
# source scripts; runtime entries are symlinks to these canonical files.
manul-normalize-script-line-endings() {
    local normalizer="$MANUL_CANONICAL_DIR/normalize-script-line-endings.py"
    [ -f "$normalizer" ] || return 0

    if ! command -v python3 >/dev/null 2>&1; then
        echo "ERROR: python3 is required to repair Manul script line endings" >&2
        return 1
    fi

    command python3 "$normalizer" "$MANUL_CANONICAL_DIR"
}

manul-ensure-runtime() {
    # Repair CRLF before executing any script with an env/bash shebang. This
    # specifically protects the status path, which executes manul-daemon.sh
    # directly and otherwise fails with an interpreter named "bash\r".
    manul-normalize-script-line-endings || {
        echo "ERROR: failed to normalize Manul script line endings" >&2
        return 1
    }

    if [ ! -d "$MANUL_RUNTIME_DIR" ] \
       || [ ! -f "$MANUL_RUNTIME_DIR/manul-daemon.sh" ] \
       || [ ! -f "$MANUL_RUNTIME_DIR/manul-status.sh" ] \
       || [ ! -f "$MANUL_RUNTIME_DIR/manul-query.sh" ] \
       || [ ! -f "$MANUL_RUNTIME_DIR/manul-comments-remove.sh" ] \
       || [ ! -f "$MANUL_RUNTIME_DIR/manul-monitor.sh" ]; then
        # Keep repair output off this function's stdout. CLI callers commonly
        # pipe status through head/grep; a closed stdout pipe must not SIGPIPE
        # the installer halfway through deployment.
        local repair_log
        repair_log="$(mktemp "${TMPDIR:-/tmp}/manul-runtime-repair.XXXXXX")" || {
            echo "ERROR: could not create a temporary Manul repair log" >&2
            return 1
        }

        if ! "$MANUL_REPAIR" >"$repair_log" 2>&1; then
            echo "ERROR: failed to repair Manul runtime without risking task state" >&2
            echo "Repair log retained at: $repair_log" >&2
            echo "Run the installer explicitly for a first-time initialization." >&2
            return 1
        fi

        rm -f "$repair_log"
    fi
}

# Remove legacy aliases before defining the canonical functions.
unalias manul manul-status manul-comments-remove manul-monitor 2>/dev/null || true

# manul is the intentional lifecycle entrypoint.
# With no arguments it starts Manul; explicit subcommands are passed through.
manul() {
    # Doctor is deliberately dispatched without manul-ensure-runtime: it must
    # remain read-only and report missing/broken runtime links instead of
    # repairing them as a side effect.
    if (( $# > 0 )) && [[ "$1" == "doctor" ]]; then
        shift
        if ! command -v python3 >/dev/null 2>&1; then
            echo "ERROR: python3 is required for manul doctor" >&2
            return 1
        fi
        command python3 "$MANUL_CANONICAL_DIR/manul-doctor.py" "$@"
        return $?
    fi

    # Informational operator queries are one-shot agent turns, not daemon actions.
    if (( $# > 0 )) && [[ "$1" == "--prompt" || "$1" == "--agent" || "$1" == "--timeout" || "$1" == "--json" || "$1" == "--help" || "$1" == "-h" ]]; then
        manul-ensure-runtime || return $?
        "$MANUL_CANONICAL_DIR/manul-query.sh" "$@"
        return $?
    fi

    local action="start"
    if (( $# > 0 )); then
        action="$1"
        shift
    fi

    # Accept both readable subcommands and convenient long-option flags.
    case "$action" in
        --start) action="start" ;;
        --stop) action="stop" ;;
        --restart) action="restart" ;;
        --status) action="status" ;;
        --update) action="update" ;;
    esac

    case "$action" in
        update)
            # Updating must not require or repair the runtime first: the updater
            # validates the existing DB and invokes the canonical installer.
            "$MANUL_UPDATER" "$@"
            return $?
            ;;
        start|stop|restart|status)
            ;;
        *)
            echo "Usage: manul [--start|--stop|--restart|--status|--update]" >&2
            echo "       manul [start|stop|restart|status|update]" >&2
            return 2
            ;;
    esac

    manul-ensure-runtime || return $?
    "$MANUL_AUTOMATION" "$action" "$@"
}

manul-status() {
    manul-ensure-runtime || return $?
    "$MANUL_CANONICAL_DIR/manul-status.sh" "$@"
}

manul-comments-remove() {
    manul-ensure-runtime || return $?
    "$MANUL_CANONICAL_DIR/manul-comments-remove.sh" "$@"
}


manul-monitor() {
    manul-ensure-runtime || return $?
    "$MANUL_CANONICAL_DIR/manul-monitor.sh" "$@"
}
