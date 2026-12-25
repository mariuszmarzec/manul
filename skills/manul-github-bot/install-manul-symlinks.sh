#!/bin/bash
# install-manul-symlinks.sh — Deploy Manul scripts via symlinks from canonical source
#
# This script creates symlinks from the runtime directory to the canonical
# skill source, enabling a single source of truth for all Manul executable code.
#
# Usage:
#   install-manul-symlinks.sh [--runtime-dir <path>] [--canonical-dir <path>] [--dry-run]
#
# Options:
#   --runtime-dir    Runtime scripts directory (default: ~/.manul)
#   --canonical-dir  Canonical skill source directory (default: the installer script's directory)
#   --dry-run        Show what would be done without making changes
#
# Safety:
#   - Preserves runtime data (config.json, manul.db, logs, workspace)
#   - Only removes regular file copies; never deletes data directories
#   - Creates absolute symlinks pointing to canonical source

set -euo pipefail

# Defaults
RUNTIME_DIR="${MANUL_RUNTIME_DIR:-$HOME/.manul}"
# Self-detect canonical source from this script's own location so the installer
# keeps working even if the skill is moved or the env var is unset. Explicit
# MANUL_CANONICAL_DIR always wins.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
CANONICAL_DIR="${MANUL_CANONICAL_DIR:-$SCRIPT_DIR}"
DRY_RUN=false

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --runtime-dir)
            RUNTIME_DIR="$2"
            shift 2
            ;;
        --canonical-dir)
            CANONICAL_DIR="$2"
            shift 2
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        *)
            echo "Unknown option: $1" >&2
            echo "Usage: $0 [--runtime-dir <path>] [--canonical-dir <path>] [--dry-run]" >&2
            exit 1
            ;;
    esac
done

# Verify canonical directory exists
if [ ! -d "$CANONICAL_DIR" ]; then
    echo "ERROR: Canonical directory not found: $CANONICAL_DIR" >&2
    exit 1
fi
# Canonicalize to an absolute path so every symlink is absolute and survives
# changes of the current working directory (required for systemd/unattended use).
CANONICAL_DIR="$(cd "$CANONICAL_DIR" && pwd)"

# List of scripts to symlink (in executable order)
SCRIPTS=(
    "feedback.sh"
    "github-api-wrapper.sh"
    # manul-agent-wrapper.sh is DEPRECATED and intentionally NOT installed.
    # It is superseded by the AgentExecutor runtime abstraction
    # (openclaw/opencode/codex/claude-code adapters). Kept in source only as a
    # historical reference for the original OpenClaw-only invocation path.
    "manul-comments-remove.sh"
    "migrate-repository-config.sh"
    "migrate-sdd-agent-config.sh"
    "sdd-policy.py"
    "team-policy.py"
    "team-coordinator.py"
    "workflow-state.py"
    "task-progress-updates.py"
    "manul-conversation-linker.sh"
    "manul-conversation.sh"
    "manul-daemon.sh"
    "manul-github-events.sh"
    "manul-pr-review.sh"
    "manul-pr-watcher.sh"
    "manul-result-feedback.sh"
    "manul-result.sh"
    "manul-status.sh"
    "manul-task-kill.sh"
    "manul-doctor.py"
    "manul-feedback.py"
    "manul-monitor.sh"
    "manul-monitor.py"
    "manul-query.sh"
    "manul-zsh-bootstrap.sh"
    "manul-slack-intake.sh"
    "manul-operator-context.py"
    "manul-submit.sh"
    "manul-wait.sh"
    "orchestrator.prompt.md"
    "poll.sh"
    # Generic task-source adapters (added in 9415b99). poll.sh sources
    # task-source.sh at runtime; if the symlinks are missing, every poll cycle
    # dies with `task_source_configured_sources: command not found` and the
    # generic provider path silently degrades to legacy GitHub Issues only.
    "task-source.sh"
    "task-event-store.sh"
    "task-source-github-issues.sh"
    "task-source-jira-tasks.sh"
    "task-source-todo-local.sh"
    "task-source-todo-remote.sh"
    "todo-task-source-utils.sh"
    # Pre-workspace semantic repository routing uses the normal Manul
    # AgentExecutor/OpenCode adapter, so this helper must be installed too.
    "repository-resolver.sh"
    "todo-mcp-client.py"
    "todo-local-mcp-url.sh"
    "start-manul-automation.sh"
    "task-recovery.sh"
    "manul-queue-reset.sh"
    "watchdog.sh"
    "workspace-manager.sh"
    "workspace-gc.sh"
    # Agent execution runtime abstraction (added in runtime isolation refactor)
    "agent-executor.sh"
    "agent-execution-controller.sh"
    "agent-session-state.sh"
    "manul-paths.sh"
    "manul-failure-utils.sh"
    "manul-env.sh"
    "manul-platform.sh"
    "task-opencode-session.sh"
    "task-process-control.sh"
    "openclaw-adapter.sh"
    "opencode-adapter.sh"
    "opencode_agent_list.py"
    "codex-adapter.sh"
    "claude-code-adapter.sh"
    "agent-task-runner.sh"
    "process-runner.sh"
)

echo "=== Manul Symlink Installer ==="
echo "Canonical source: $CANONICAL_DIR"
echo "Runtime target:   $RUNTIME_DIR"
echo "Dry run:          $DRY_RUN"
echo

# Ensure the runtime directory exists. This is the first self-healing step:
# if the runtime was deleted/archived, recreate the directory before touching
# anything inside it. Runtime data (config.json, manul.db, logs, workspaces)
# lives alongside the symlinks and MUST be preserved.
if [ ! -d "$RUNTIME_DIR" ]; then
    if $DRY_RUN; then
        echo "[dry-run] Would create runtime directory: $RUNTIME_DIR"
    else
        mkdir -p "$RUNTIME_DIR"
        echo "Created runtime directory: $RUNTIME_DIR"
    fi
fi

# Deploy each script. Idempotent: only touch entries that are missing, broken,
# or pointing at the wrong target. Never copies canonical source into the
# runtime — every entry is an absolute symlink to $CANONICAL_DIR.
CHANGED=0
DEPLOY_FAILURES=0
for script in "${SCRIPTS[@]}"; do
    canonical_file="$CANONICAL_DIR/$script"
    runtime_path="$RUNTIME_DIR/$script"

    if [ ! -f "$canonical_file" ]; then
        echo "ERROR: Canonical script not found: $canonical_file" >&2
        DEPLOY_FAILURES=$((DEPLOY_FAILURES + 1))
        continue
    fi

    # Determine whether the runtime entry is already correct.
    needs_deploy=false
    if [ -L "$runtime_path" ]; then
        current_target="$(readlink "$runtime_path" 2>/dev/null || true)"
        if [ "$current_target" = "$canonical_file" ] && [ -f "$runtime_path" ]; then
            echo "OK $script: symlink already correct"
            continue
        fi
        needs_deploy=true
        echo "Updating $script: ${current_target:-<broken>} -> $canonical_file"
    elif [ -e "$runtime_path" ]; then
        # A regular file or directory occupies the slot. Only a regular file
        # (or a broken symlink) is safe to replace; a directory would hide data.
        if [ -d "$runtime_path" ]; then
            echo "ERROR: $runtime_path is a directory, refusing to overwrite" >&2
            DEPLOY_FAILURES=$((DEPLOY_FAILURES + 1))
            continue
        fi
        needs_deploy=true
        echo "Converting $script: regular file -> symlink"
    else
        needs_deploy=true
        echo "Creating $script: new symlink"
    fi

    if $DRY_RUN; then
        echo "  [dry-run] Would create symlink: $runtime_path -> $canonical_file"
        CHANGED=$((CHANGED + 1))
        continue
    fi

    # Remove existing entry (regular file or broken symlink only).
    if [ -f "$runtime_path" ] || [ -L "$runtime_path" ]; then
        rm -f "$runtime_path"
    fi
    # Create absolute symlink to canonical source.
    if ! ln -s "$canonical_file" "$runtime_path"; then
        echo "ERROR: failed to create symlink $runtime_path -> $canonical_file" >&2
        DEPLOY_FAILURES=$((DEPLOY_FAILURES + 1))
        continue
    fi
    # Executable entry points must remain executable even if the canonical
    # checkout lost its execute bit. agent-task-runner.sh is invoked directly
    # by setsid and therefore cannot rely on being sourced.
    if [ "$script" = "agent-task-runner.sh" ] || [ "$script" = "manul-queue-reset.sh" ] || [ "$script" = "codex-adapter.sh" ] || [ "$script" = "claude-code-adapter.sh" ] || [ "$script" = "workspace-gc.sh" ]; then
        chmod +x "$canonical_file" "$runtime_path" 2>/dev/null || true
    elif [ -x "$canonical_file" ]; then
        chmod +x "$runtime_path" 2>/dev/null || true
    fi
    CHANGED=$((CHANGED + 1))
done

# The standalone Todo client and endpoint resolver are canonical Manul runtime
# components. Existing helper symlinks are deployed through SCRIPTS above.
# Remove the obsolete task-local Fiteo wrapper symlink left by older installers.
# Only remove a Manul-owned symlink target or a byte-identical copy of the old
# tracked source; preserve unrelated files occupying the same path.
LEGACY_RUNTIME_TOOL="$RUNTIME_DIR/manul_fiteo_create_task.ts"
LEGACY_TOOL_BLOB="b28cb74259fdd9dac5d1b95d6c3c6abf299bdf80"
if [ -L "$LEGACY_RUNTIME_TOOL" ]; then
    legacy_runtime_target="$(readlink -- "$LEGACY_RUNTIME_TOOL" 2>/dev/null || true)"
    case "$legacy_runtime_target" in
        "$CANONICAL_DIR/manul_fiteo_create_task.ts"|"$RUNTIME_DIR/manul_fiteo_create_task.ts")
            if $DRY_RUN; then
                echo "[dry-run] Would remove obsolete Manul runtime tool symlink: $LEGACY_RUNTIME_TOOL"
            else
                rm -f -- "$LEGACY_RUNTIME_TOOL"
                CHANGED=$((CHANGED + 1))
                echo "Removed obsolete Manul runtime tool symlink: $LEGACY_RUNTIME_TOOL"
            fi
            ;;
        *) echo "Preserving unrelated runtime tool symlink: $LEGACY_RUNTIME_TOOL" ;;
    esac
elif [ -f "$LEGACY_RUNTIME_TOOL" ]; then
    legacy_runtime_blob="$(git hash-object --no-filters "$LEGACY_RUNTIME_TOOL" 2>/dev/null || true)"
    if [ "$legacy_runtime_blob" = "$LEGACY_TOOL_BLOB" ]; then
        if $DRY_RUN; then
            echo "[dry-run] Would remove byte-identical obsolete Manul runtime tool: $LEGACY_RUNTIME_TOOL"
        else
            rm -f -- "$LEGACY_RUNTIME_TOOL"
            CHANGED=$((CHANGED + 1))
            echo "Removed byte-identical obsolete Manul runtime tool: $LEGACY_RUNTIME_TOOL"
        fi
    else
        echo "Preserving unrelated runtime file: $LEGACY_RUNTIME_TOOL"
    fi
fi

# Remove the retired task-local Todo remote-create helper from older Manul
# runtimes. The current implementation uses the shared todo-mcp-client.py
# through todo-task-source-utils.sh; this old script has no production callers.
# Only remove a symlink that points at the known legacy canonical/runtime path.
LEGACY_TODO_REMOTE_HELPER="$RUNTIME_DIR/todo-remote-create-task.py"
if [ -L "$LEGACY_TODO_REMOTE_HELPER" ]; then
    legacy_todo_helper_target="$(readlink -- "$LEGACY_TODO_REMOTE_HELPER" 2>/dev/null || true)"
    case "$legacy_todo_helper_target" in
        "$CANONICAL_DIR/todo-remote-create-task.py"|"$RUNTIME_DIR/todo-remote-create-task.py")
            if $DRY_RUN; then
                echo "[dry-run] Would remove retired Todo remote-create helper symlink: $LEGACY_TODO_REMOTE_HELPER"
            else
                rm -f -- "$LEGACY_TODO_REMOTE_HELPER"
                CHANGED=$((CHANGED + 1))
                echo "Removed retired Todo remote-create helper symlink: $LEGACY_TODO_REMOTE_HELPER"
            fi
            ;;
        *) echo "Preserving unrelated Todo runtime symlink: $LEGACY_TODO_REMOTE_HELPER" ;;
    esac
elif [ -e "$LEGACY_TODO_REMOTE_HELPER" ]; then
    echo "Preserving unrelated Todo runtime entry: $LEGACY_TODO_REMOTE_HELPER"
fi

# Remove only the package that the old Manul installer provisioned for its
# now-retired OpenCode plugin. Preserve other packages in the canonical
# node_modules tree and remove parent directories only when they are empty.
LEGACY_PLUGIN_PACKAGE="$CANONICAL_DIR/node_modules/@opencode/plugin"
LEGACY_PLUGIN_PACKAGE_JSON="$LEGACY_PLUGIN_PACKAGE/package.json"
if [ -f "$LEGACY_PLUGIN_PACKAGE_JSON" ] &&
   jq -e '.name == "@opencode/plugin"' "$LEGACY_PLUGIN_PACKAGE_JSON" >/dev/null 2>&1; then
    if $DRY_RUN; then
        echo "[dry-run] Would remove obsolete Manul @opencode/plugin package: $LEGACY_PLUGIN_PACKAGE"
    else
        rm -rf -- "$LEGACY_PLUGIN_PACKAGE"
        rmdir -- "$CANONICAL_DIR/node_modules/@opencode" 2>/dev/null || true
        rmdir -- "$CANONICAL_DIR/node_modules" 2>/dev/null || true
        CHANGED=$((CHANGED + 1))
        echo "Removed obsolete Manul @opencode/plugin package"
    fi
fi

# Older installers registered this Manul-only tool in OpenCode's global
# tools directory. Remove only a link to the old Manul runtime/canonical path
# or an exact copy of the former tracked source. Never touch unrelated files.
OPENCODE_TOOL_SOURCE="$RUNTIME_DIR/manul_fiteo_create_task.ts"
OPENCODE_TOOL_SOURCE_REAL="$(realpath -e -- "$OPENCODE_TOOL_SOURCE" 2>/dev/null || true)"
# This is the immutable Git blob SHA of the removed TypeScript tool.
OPENCODE_CONFIG_CANDIDATES=("$HOME/.config/opencode")
XDG_OPENCODE_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
if [ "$XDG_OPENCODE_CONFIG_DIR" != "$HOME/.config/opencode" ]; then
    OPENCODE_CONFIG_CANDIDATES+=("$XDG_OPENCODE_CONFIG_DIR")
fi
if [ -n "${OPENCODE_CONFIG_DIR:-}" ]; then
    _opencode_config_dir_known=false
    for _known_opencode_config_dir in "${OPENCODE_CONFIG_CANDIDATES[@]}"; do
        if [ "$_known_opencode_config_dir" = "$OPENCODE_CONFIG_DIR" ]; then
            _opencode_config_dir_known=true
            break
        fi
    done
    if ! $_opencode_config_dir_known; then
        OPENCODE_CONFIG_CANDIDATES+=("$OPENCODE_CONFIG_DIR")
    fi
fi
for opencode_config_dir in "${OPENCODE_CONFIG_CANDIDATES[@]}"; do
    legacy_tool="$opencode_config_dir/tools/manul_fiteo_create_task.ts"
    if [ -L "$legacy_tool" ]; then
        legacy_target="$(readlink -- "$legacy_tool" 2>/dev/null || true)"
        legacy_tool_real="$(realpath -e -- "$legacy_tool" 2>/dev/null || true)"
        if [ -n "$OPENCODE_TOOL_SOURCE_REAL" ] && [ "$legacy_tool_real" = "$OPENCODE_TOOL_SOURCE_REAL" ]; then
            remove_legacy_tool=true
        else
            case "$legacy_target" in
                "$RUNTIME_DIR/manul_fiteo_create_task.ts"|"$CANONICAL_DIR/manul_fiteo_create_task.ts") remove_legacy_tool=true ;;
                *) remove_legacy_tool=false ;;
            esac
        fi
        if $remove_legacy_tool; then
            if $DRY_RUN; then
                echo "[dry-run] Would remove obsolete global Manul tool registration: $legacy_tool"
            else
                rm -f -- "$legacy_tool"
                CHANGED=$((CHANGED + 1))
                echo "Removed obsolete global Manul tool registration: $legacy_tool"
            fi
        else
            echo "Preserving unrelated OpenCode tool symlink: $legacy_tool"
        fi
    elif [ -f "$legacy_tool" ]; then
        legacy_tool_blob="$(git hash-object --no-filters "$legacy_tool" 2>/dev/null || true)"
        if [ "$legacy_tool_blob" = "$LEGACY_TOOL_BLOB" ]; then
            if $DRY_RUN; then
                echo "[dry-run] Would remove byte-identical legacy Manul tool copy: $legacy_tool"
            else
                rm -f -- "$legacy_tool"
                CHANGED=$((CHANGED + 1))
                echo "Removed byte-identical legacy Manul tool copy: $legacy_tool"
            fi
        else
            echo "Preserving unrelated OpenCode custom tool: $legacy_tool"
        fi
    elif [ -e "$legacy_tool" ]; then
        echo "Preserving unrelated OpenCode custom tool: $legacy_tool"
    fi
done

# Verify every runtime symlink. A missing or misplaced entry is a hard failure.
echo
echo "=== Verification ==="
VERIFY_FAILURES=0
for script in "${SCRIPTS[@]}"; do
    runtime_path="$RUNTIME_DIR/$script"
    canonical_file="$CANONICAL_DIR/$script"
    if [ ! -f "$canonical_file" ]; then
        continue
    fi
    if [ -L "$runtime_path" ]; then
        target="$(readlink "$runtime_path" 2>/dev/null || true)"
        if [ "$target" = "$canonical_file" ] && [ -f "$runtime_path" ]; then
            echo "OK $script -> $target"
        else
            echo "FAIL $script -> BROKEN: target=$target" >&2
            VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
        fi
    else
        echo "FAIL $script: NOT a symlink" >&2
        VERIFY_FAILURES=$((VERIFY_FAILURES + 1))
    fi
done

# Summary
echo
if $DRY_RUN; then
    echo "Dry run complete. No changes made."
    exit 0
fi

echo "Deployment complete. $CHANGED script(s) updated."
echo
echo "Runtime data preserved (not touched by this installer):"
echo "  - $RUNTIME_DIR/config.json"
echo "  - $RUNTIME_DIR/state/manul.db"
echo "  - $RUNTIME_DIR/state/tasks/"
echo "  - $RUNTIME_DIR/state/locks/"
echo "  - $RUNTIME_DIR/logs/"
echo "  - $RUNTIME_DIR/workspace/"

# Exit non-zero if any declared symlink is missing, broken, or misplaced.
if [ "$DEPLOY_FAILURES" -gt 0 ] || [ "$VERIFY_FAILURES" -gt 0 ]; then
    echo "ERROR: installer finished with $DEPLOY_FAILURES deploy failure(s) and $VERIFY_FAILURES verification failure(s)" >&2
    exit 1
fi
exit 0
