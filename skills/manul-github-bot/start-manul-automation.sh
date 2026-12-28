#!/usr/bin/env bash
# start-manul-automation.sh — Manul automation startup/management wrapper
#
# Manages the canonical runtime components:
#   manul-daemon.sh  — background poll loop (polls GitHub, dispatches orchestrator)
#   watchdog.sh      — automatic recovery via cron (daemon liveness + heartbeat/lease)
#
# Does NOT start task-health-check.sh (legacy/deprecated).
# Does NOT create multiple recovery mechanisms.
#
# Usage:
#   start-manul-automation.sh start    — start daemon + install watchdog cron
#   start-manul-automation.sh stop     — stop daemon
#   start-manul-automation.sh status   — show daemon + watchdog status
#   start-manul-automation.sh restart  — stop then start

set -uo pipefail

MANUL_INSTANCE_NAME="${MANUL_INSTANCE_NAME:-manul}"
MANUL_DIR="${MANUL_DIR:-${MANUL_RUNTIME_DIR:-$HOME/.$MANUL_INSTANCE_NAME}}"
MANUL_RUNTIME_DIR="${MANUL_RUNTIME_DIR:-$MANUL_DIR}"
export MANUL_INSTANCE_NAME MANUL_DIR MANUL_RUNTIME_DIR
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# Direct invocations and unattended recovery must use the operator's existing
# Zsh environment. Interactive Manul functions set the marker in manul-shell.zsh
# and therefore do not start a nested shell.
if [ "${MANUL_ZSH_ENV_READY:-}" != "1" ]; then
    BOOTSTRAP="$SCRIPT_DIR/manul-zsh-bootstrap.sh"
    if [ ! -f "$BOOTSTRAP" ]; then
        echo "ERROR: Manul Zsh bootstrap is missing: $BOOTSTRAP" >&2
        exit 127
    fi
    exec bash "$BOOTSTRAP" "$SCRIPT_DIR/start-manul-automation.sh" "$@"
fi

# A shell function may still be loaded from an older manul-shell.zsh in the
# current interactive Zsh. Therefore startup/stop must repair line endings
# itself before directly executing runtime scripts such as manul-daemon.sh.
LINE_ENDING_NORMALIZER="$SCRIPT_DIR/normalize-script-line-endings.py"
if [ ! -f "$LINE_ENDING_NORMALIZER" ]; then
    echo "ERROR: Manul line-ending normalizer is missing: $LINE_ENDING_NORMALIZER" >&2
    exit 1
fi
command -v python3 >/dev/null 2>&1 || {
    echo "ERROR: python3 is required to normalize Manul script line endings" >&2
    exit 1
}
if ! python3 "$LINE_ENDING_NORMALIZER" "$SCRIPT_DIR" "$MANUL_DIR"; then
    echo "ERROR: failed to normalize Manul script line endings before automation control" >&2
    exit 1
fi

source "$SCRIPT_DIR/manul-platform.sh"
manul_platform_prepare || exit 1
manul_platform_reexec_if_needed "$SCRIPT_DIR/start-manul-automation.sh" "$@"

DAEMON="$MANUL_DIR/manul-daemon.sh"
WATCHDOG="$MANUL_DIR/watchdog.sh"
shell_quote() {
    local value="$1"
    printf "'%s'" "$(printf '%s' "$value" | sed "s/'/'\\\\''/g")"
}
WATCHDOG_COMMAND="MANUL_INSTANCE_NAME=$(shell_quote "$MANUL_INSTANCE_NAME") MANUL_RUNTIME_DIR=$(shell_quote "$MANUL_RUNTIME_DIR") MANUL_DIR=$(shell_quote "$MANUL_DIR") MANUL_CANONICAL_DIR=$(shell_quote "${MANUL_CANONICAL_DIR:-$HOME/.manul-repo/skills/manul-github-bot}") $(shell_quote "$WATCHDOG")"
WATCHDOG_CRON="*/5 * * * * $WATCHDOG_COMMAND"

log() { echo "[$(date -Is)] $*"; }

install_watchdog_cron() {
    # Install watchdog cron if not already present
    if crontab -l 2>/dev/null | grep -qF "$WATCHDOG"; then
        log "watchdog cron already installed"
    else
        (crontab -l 2>/dev/null; echo "$WATCHDOG_CRON") | crontab -
        log "watchdog cron installed (every 5 minutes)"
    fi
}

remove_watchdog_cron() {
    if crontab -l 2>/dev/null | grep -qF "$WATCHDOG"; then
        crontab -l 2>/dev/null | grep -vF "$WATCHDOG" | crontab -
        log "watchdog cron removed"
    fi
}

case "${1:-}" in
    start)
        log "Starting manul automation..."
        # The runtime is a symlinked view of the canonical source. Before
        # starting, require that the configured canonical source is a real
        # git checkout and fast-forward it to origin/master when possible.
        CANONICAL_DIR="${MANUL_CANONICAL_DIR:-$HOME/.manul-repo/skills/manul-github-bot}"
        CANONICAL_ROOT="${MANUL_CANONICAL_ROOT:-$(cd "$CANONICAL_DIR/../.." && pwd)}"
        CANONICAL_BRANCH="${MANUL_CANONICAL_BRANCH:-main}"
        if [ -d "$CANONICAL_ROOT/.git" ]; then
            if git -C "$CANONICAL_ROOT" fetch origin "$CANONICAL_BRANCH" --quiet >/dev/null 2>&1; then
                if ! git -C "$CANONICAL_ROOT" merge --ff-only "origin/$CANONICAL_BRANCH" >/dev/null 2>&1; then
                    log "ERROR: canonical Manul checkout is not fast-forwardable to origin/$CANONICAL_BRANCH"
                    exit 1
                fi
            else
                log "ERROR: failed to fetch canonical Manul/$CANONICAL_BRANCH"
                exit 1
            fi
        fi
        SYMLINK_INSTALLER="$CANONICAL_DIR/install-manul-symlinks.sh"
        if [ ! -x "$SYMLINK_INSTALLER" ]; then
            log "ERROR: canonical Manul symlink installer not found: $SYMLINK_INSTALLER"
            exit 1
        fi
        if ! "$SYMLINK_INSTALLER" --runtime-dir "$MANUL_DIR" --canonical-dir "$CANONICAL_DIR" >/dev/null 2>&1; then
            log "ERROR: failed to refresh Manul runtime symlinks from $CANONICAL_DIR"
            exit 1
        fi
        # Ensure direct executable entry points are executable. The task runner
        # is launched by setsid and is not sourced, so enforce its execute bit
        # independently of the canonical file mode.
        chmod +x "$DAEMON" "$WATCHDOG" "$MANUL_DIR/agent-task-runner.sh" 2>/dev/null || true
        # Lifecycle marker: this is an INTENTIONAL start. Touch .enabled
        # unconditionally — even if the daemon is already running (and its
        # start() early-returns before touching the marker), the wrapper is the
        # authoritative start path and must leave the marker present so the
        # watchdog is allowed to recover the daemon.
        touch "$MANUL_DIR/.enabled"
        # Start daemon. Install watchdog even when startup fails so the
        # independent recovery path remains available, but preserve the failure
        # status instead of claiming automation started successfully.
        daemon_rc=0
        # Start daemon detached so the long-lived master survives the wrapper exit.
        # Without this, the master process ends when start() returns, leaving a stale
        # PID file and causing watchdog to restart it in an endless loop.
        setsid nohup "$DAEMON" start >>"$MANUL_DIR/daemon.log" 2>&1 &
        sleep 2
        if ! "$DAEMON" status >/dev/null 2>&1; then
            log "Manul daemon did not stay running after startup; rc=$daemon_rc"
            daemon_rc=1
        fi

        # Install watchdog cron regardless of daemon startup result. The watchdog
        # is the recovery mechanism for exactly this class of failure.
        install_watchdog_cron

        if [ "$daemon_rc" -ne 0 ]; then
            log "Manul automation startup failed (daemon rc=$daemon_rc); watchdog installed for recovery"
            exit "$daemon_rc"
        fi

        # The browser control panel is an explicit per-instance opt-in. The
        # regular installer never enables or starts it.
        if [ -f "$MANUL_DIR/.gui-enabled" ]; then
            if [ ! -x "$MANUL_DIR/manul-gui.sh" ]; then
                log "ERROR: GUI is enabled but its optional entrypoint is missing; run manul --install gui"
                exit 1
            fi
            if ! "$MANUL_DIR/manul-gui.sh" start; then
                log "ERROR: Manul daemon is running, but the installed GUI failed its health check; inspect $MANUL_LOG_DIR/gui.log"
                exit 1
            fi
        fi

        log "Manul automation started (daemon healthy; installed GUI health verified when enabled)"
        ;;
    stop)
        log "Stopping manul automation..."
        # Lifecycle marker: this is an INTENTIONAL stop. Remove .enabled so the
        # watchdog stops trying to restart the daemon. Done before the daemon
        # stop so a "not running" answer still clears a stale marker.
        rm -f "$MANUL_DIR/.enabled"
        if ! "$DAEMON" stop; then
            log "ERROR: Manul daemon did not confirm a complete shutdown"
            exit 1
        fi
        if "$DAEMON" status 2>/dev/null | grep -q '^running'; then
            log "ERROR: Manul daemon is still running after stop"
            exit 1
        fi
        if [ -f "$MANUL_DIR/.gui-enabled" ]; then
            if [ -x "$MANUL_DIR/manul-gui.sh" ]; then
                "$MANUL_DIR/manul-gui.sh" stop || {
                    log "ERROR: optional Manul GUI did not confirm shutdown"
                    exit 1
                }
            else
                log "WARNING: GUI is enabled but its optional entrypoint is missing"
            fi
        fi
        remove_watchdog_cron
        log "Manul automation stopped (daemon shutdown verified)"
        ;;
    status)
        echo "=== Manul Automation Status ==="
        "$DAEMON" status
        if [ -f "$MANUL_DIR/.gui-enabled" ]; then
            echo ""
            echo "Optional GUI:"
            if [ -x "$MANUL_DIR/manul-gui.sh" ]; then
                "$MANUL_DIR/manul-gui.sh" status
            else
                echo "  enabled but entrypoint missing"
            fi
        fi
        echo ""
        echo "Watchdog cron:"
        if crontab -l 2>/dev/null | grep -qF "$WATCHDOG"; then
            echo "  installed (every 5 minutes)"
        else
            echo "  NOT installed"
        fi
        ;;
    restart)
        "$0" stop
        sleep 1
        "$0" start
        ;;
    *)
        echo "Usage: $0 {start|stop|status|restart}" >&2
        exit 1
        ;;
esac
