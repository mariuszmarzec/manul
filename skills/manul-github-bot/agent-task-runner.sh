#!/usr/bin/env bash
# agent-task-runner.sh — isolated process boundary for one Manul agent task.
#
# The daemon invokes this script through setsid so the executor gets its own
# process group. The PID is written to a task-local state file, allowing the
# watchdog to terminate a hung executor without killing the long-lived worker.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# This runner is also invoked directly by detached monitor runs. Do not rely
# on the supervisor or caller to have installed GNU utilities in PATH.
source "$SCRIPT_DIR/manul-platform.sh"
manul_platform_prepare || exit 1
manul_platform_reexec_if_needed "$SCRIPT_DIR/agent-task-runner.sh" "$@"

MANUL_DIR="${MANUL_DIR:-${MANUL_RUNTIME_DIR:-$HOME/.manul}}"
PID_FILE="${2:-}"

source "$SCRIPT_DIR/manul-env.sh"
if ! manul_env_load "$MANUL_DIR"; then
  echo "ERROR: failed to load $MANUL_DIR/.env" >&2
  exit 1
fi
source "$SCRIPT_DIR/manul-paths.sh"
source "$SCRIPT_DIR/process-runner.sh"
source "$SCRIPT_DIR/agent-executor.sh"
source "$SCRIPT_DIR/agent-execution-controller.sh"
source "$SCRIPT_DIR/task-process-control.sh"

CTX_FILE="${1:-}"
if [ -z "$CTX_FILE" ] || [ ! -f "$CTX_FILE" ]; then
  echo "ERROR: missing execution context file" >&2
  exit 2
fi

# Carry the durable task identity through every adapter/ProcessRunner call.
TASK_ID="$(jq -r '.taskId // .task_id // empty' "$CTX_FILE" 2>/dev/null || true)"
if [ -n "$TASK_ID" ]; then
  export MANUL_TASK_ID="$TASK_ID"
  export MANUL_TASK_DB="$MANUL_DB"
fi

if [ -n "$PID_FILE" ]; then
  mkdir -p "$(dirname "$PID_FILE")"
  printf '%s\n' "$BASHPID" > "$PID_FILE"
fi

# Standard task contexts carry the DB claim identity. A revoked claim means
# this runner must never invoke the model/runtime, even if it was spawned by a
# worker that was concurrently force-killed.
TASK_ID="$(jq -r '.taskId // empty' "$CTX_FILE" 2>/dev/null || true)"
TASK_DB="$(jq -r '.database // empty' "$CTX_FILE" 2>/dev/null || true)"
TASK_CLAIM_TOKEN="$(jq -r '.claimToken // empty' "$CTX_FILE" 2>/dev/null || true)"
TASK_WORKER_PID="$(jq -r '.workerPid // 0' "$CTX_FILE" 2>/dev/null || true)"
if [ -n "$TASK_ID" ] && [ -n "$TASK_DB" ] && [ -n "$TASK_CLAIM_TOKEN" ] &&
   [[ "$TASK_WORKER_PID" =~ ^[1-9][0-9]*$ ]] &&
   ! task_claim_is_current "$TASK_DB" "$TASK_ID" "$TASK_CLAIM_TOKEN" "$TASK_WORKER_PID"; then
  printf '{"status":"CANCELLED","summary":"Task claim was revoked before the agent runtime started."}\n'
  exit 0
fi

AgentExecutionController.execute "$CTX_FILE"
exit $?
