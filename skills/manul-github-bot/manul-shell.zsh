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
if [[ -z "${MANUL_INSTANCE_NAME:-}" ]]; then
    _manul_instance_path="${MANUL_RUNTIME_DIR:-${MANUL_DIR:-$HOME/.manul}}"
    _manul_instance_name=""
    case "$_manul_instance_path" in
        "$HOME"/.*) _manul_instance_name="${_manul_instance_path#"$HOME"/.}" ;;
    esac
    [[ "$_manul_instance_name" != */* ]] || _manul_instance_name=""
    if [[ "$_manul_instance_name" =~ ^[a-z][a-z0-9_]{0,30}$ ]]; then
        MANUL_INSTANCE_NAME="$_manul_instance_name"
    else
        MANUL_INSTANCE_NAME="manul"
    fi
    unset _manul_instance_path _manul_instance_name
fi
MANUL_RUNTIME_DIR="${MANUL_RUNTIME_DIR:-$HOME/.$MANUL_INSTANCE_NAME}"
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
    local runtime_dir="${MANUL_RUNTIME_DIR:-${MANUL_DIR:-$HOME/.${MANUL_INSTANCE_NAME:-manul}}}"
    local repair="$MANUL_CANONICAL_DIR/repair-manul-runtime.sh"

    # The total-prune marker deliberately survives deletion of ~/.manul. This
    # guard also protects already-open shells whose functions were sourced
    # before the prune; never invoke self-repair against an intentionally
    # removed runtime.
    if [[ "$runtime_dir" == "$HOME/.manul" && ( -e "$HOME/.manul.disabled" || -L "$HOME/.manul.disabled" ) ]]; then
        echo "ERROR: Manul was intentionally disabled by total prune." >&2
        echo "Restore it explicitly with: bash \"$MANUL_CANONICAL_DIR/install-manul.sh\" --init-state" >&2
        return 1
    fi

    manul-normalize-script-line-endings || {
        echo "ERROR: failed to normalize Manul script line endings" >&2
        return 1
    }

    if [ ! -d "$runtime_dir" ] \
       || [ ! -f "$runtime_dir/manul-daemon.sh" ] \
       || [ ! -f "$runtime_dir/manul-status.sh" ] \
       || [ ! -f "$runtime_dir/manul-query.sh" ] \
       || [ ! -f "$runtime_dir/manul-comments-remove.sh" ] \
       || [ ! -f "$runtime_dir/manul-monitor.sh" ]; then
        local repair_log
        repair_log="$(mktemp "${TMPDIR:-/tmp}/manul-runtime-repair.XXXXXX")" || {
            echo "ERROR: could not create a temporary Manul runtime repair log" >&2
            return 1
        }
        if ! MANUL_INSTANCE_NAME="${MANUL_INSTANCE_NAME:-manul}" MANUL_RUNTIME_DIR="$runtime_dir" MANUL_DIR="$runtime_dir" \
             "$repair" >"$repair_log" 2>&1; then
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
    local instance_name="${MANUL_INSTANCE_NAME:-manul}"
    local runtime_dir="${MANUL_RUNTIME_DIR:-$HOME/.$instance_name}"
    export MANUL_INSTANCE_NAME="$instance_name"
    export MANUL_RUNTIME_DIR="$runtime_dir"
    export MANUL_DIR="$runtime_dir"

    local action="start"
    if (( $# > 0 )); then
        action="$1"
        shift
    fi

    case "$action" in
        --new=*)
            local new_name="${action#--new=}"
            "$MANUL_CANONICAL_DIR/manul-instance-manager.sh" new "$new_name" || return $?
            manul-register-instance-command "$new_name"
            manul-register-instance-status-command "$new_name"
            return $?
            ;;
        --remove=*)
            local remove_name="${action#--remove=}"
            "$MANUL_CANONICAL_DIR/manul-instance-manager.sh" remove "$remove_name" "$@" || return $?
            unfunction "$remove_name" 2>/dev/null || true
            unfunction "${remove_name}-status" 2>/dev/null || true
            return 0
            ;;
        --start) action="start" ;;
        --stop) action="stop" ;;
        --restart) action="restart" ;;
        --status) action="status" ;;
        --update) action="update" ;;
    esac

    if [ "$action" = "doctor" ]; then
        if ! command -v python3 >/dev/null 2>&1; then
            echo "ERROR: python3 is required for manul doctor" >&2
            return 1
        fi
        command python3 "$MANUL_CANONICAL_DIR/manul-doctor.py" "$@"
        return $?
    fi

    if [[ "$action" == "--install" || "$action" == "--uninstall" ]]; then
        local gui_operation="$action"
        local component="${1:-}"
        if [[ "$component" != "gui" ]]; then
            echo "Usage: $instance_name --install gui | --uninstall gui" >&2
            return 2
        fi
        shift
        manul-ensure-runtime || return $?
        if [[ "$gui_operation" == "--install" ]]; then
            "$MANUL_CANONICAL_DIR/manul-gui.sh" install "$@"
        else
            "$MANUL_CANONICAL_DIR/manul-gui.sh" uninstall "$@"
        fi
        return $?
    fi

    if [[ "$action" == "--task-kill" ]]; then
        manul-ensure-runtime || return $?
        "$MANUL_CANONICAL_DIR/manul-task-kill.sh" "$@"
        return $?
    fi

    if [[ "$action" == "--task-remove" ]]; then
        manul-ensure-runtime || return $?
        "$MANUL_CANONICAL_DIR/manul-task-remove.sh" "$@"
        return $?
    fi

    if [[ "$action" == "--prompt" || "$action" == "--agent" || "$action" == "--timeout" || "$action" == "--json" || "$action" == "--help" || "$action" == "-h" ]]; then
        manul-ensure-runtime || return $?
        "$MANUL_CANONICAL_DIR/manul-query.sh" "$action" "$@"
        return $?
    fi

    case "$action" in
        update)
            "$MANUL_CANONICAL_DIR/update-manul.sh" "$@"
            return $?
            ;;
        start|stop|restart|status) ;;
        *)
            echo "Usage: manul [--start|--stop|--restart|--status|--update]" >&2
            echo "       manul --task-kill TASK_ID [--reason TEXT]" >&2
            echo "       manul --task-remove TASK_ID [--execute]" >&2
            echo "       manul [--new=<name>|--remove=<name> [--yes]]" >&2
            echo "       manul --install gui | --uninstall gui" >&2
            echo "       manul [start|stop|restart|status|update]" >&2
            return 2
            ;;
    esac

    manul-ensure-runtime || return $?
    "$MANUL_CANONICAL_DIR/start-manul-automation.sh" "$action" "$@"
}
manul-status() {
    manul-ensure-runtime || return $?
    "$MANUL_CANONICAL_DIR/manul-status.sh" "$@"
}

# Route a named instance's diagnostics through the regular status CLI while
# temporarily switching only the runtime context. Restore the caller context
# even when the status command returns a non-zero exit code.
manul-run-instance-status() {
    local instance="$1"
    shift
    local previous_instance="${MANUL_INSTANCE_NAME:-}"
    local previous_runtime="${MANUL_RUNTIME_DIR:-}"
    local previous_dir="${MANUL_DIR:-}"

    export MANUL_INSTANCE_NAME="$instance"
    export MANUL_RUNTIME_DIR="$HOME/.$instance"
    export MANUL_DIR="$HOME/.$instance"
    manul-status "$@"
    local status_rc=$?

    export MANUL_INSTANCE_NAME="$previous_instance"
    export MANUL_RUNTIME_DIR="$previous_runtime"
    export MANUL_DIR="$previous_dir"
    return "$status_rc"
}

# Named instances expose <name>-status (for example serval-status) so all
# existing status options work against that instance's independent database
# and logs without manually exporting MANUL_* variables.
manul-register-instance-status-command() {
    local instance="$1"
    [[ "$instance" =~ ^[a-z][a-z0-9_]{0,30}$ ]] || return 1
    [[ "$instance" == "manul" ]] && return 0
    unalias "${instance}-status" 2>/dev/null || true
    eval "${instance}-status() { manul-run-instance-status '$instance' \"\$@\"; }"
}

manul-comments-remove() {
    manul-ensure-runtime || return $?
    "$MANUL_CANONICAL_DIR/manul-comments-remove.sh" "$@"
}



manul-monitor() {
    manul-ensure-runtime || return $?
    "$MANUL_CANONICAL_DIR/manul-monitor.sh" "$@"
}
 
# Each registered runtime gets a short command that reuses the normal CLI with
# its own runtime context. Functions are generated only for validated names
# stored in the runtime's ownership marker.
manul-register-instance-command() {
    local instance="$1"
    [[ "$instance" =~ ^[a-z][a-z0-9_]{0,30}$ ]] || return 1
    [[ "$instance" == "manul" ]] && return 0
    eval "$instance() {
        local _manul_previous_instance=\"\$MANUL_INSTANCE_NAME\"
        local _manul_previous_runtime=\"\$MANUL_RUNTIME_DIR\"
        local _manul_previous_dir=\"\$MANUL_DIR\"
        export MANUL_INSTANCE_NAME='$instance'
        export MANUL_RUNTIME_DIR=\"\$HOME/.$instance\"
        export MANUL_DIR=\"\$HOME/.$instance\"
        manul \"\$@\"
        local _manul_status=\$?
        export MANUL_INSTANCE_NAME=\"\$_manul_previous_instance\"
        export MANUL_RUNTIME_DIR=\"\$_manul_previous_runtime\"
        export MANUL_DIR=\"\$_manul_previous_dir\"
        return \$_manul_status
    }"
}

for _manul_marker in "$HOME"/.*"/.manul-instance"(N); do
    _manul_instance="${_manul_marker:h:t}"
    _manul_instance="${_manul_instance#.}"
    if [[ -f "$_manul_marker" ]] && [[ "$(<"$_manul_marker")" == "$_manul_instance" ]]; then
        manul-register-instance-command "$_manul_instance"
        manul-register-instance-status-command "$_manul_instance"
    fi
done
unset _manul_marker _manul_instance
