#!/usr/bin/env bash
# Force-kill one Manul task without a confirmation prompt.
set -euo pipefail

MANUL_DIR="${MANUL_DIR:-$HOME/.manul}"
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
source "$SCRIPT_DIR/manul-paths.sh"
DB="${DB:-$MANUL_DB}"
LOG="${LOG:-$MANUL_LOG_DIR/daemon.log}"
LIFECYCLE_LOG="${LIFECYCLE_LOG:-$MANUL_LOG_DIR/lifecycle.log}"
mkdir -p "$MANUL_LOCKS_DIR" "$MANUL_STATE_DIR" "$MANUL_LOG_DIR"

log() { printf '[%s] %s\n' "$(date -Is)" "$*" >>"$LOG"; }
lc_log() { printf '[%s] %s %s\n' "$(date -Is)" "$1" "${*:2}" >>"$LIFECYCLE_LOG"; }
sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }

usage() {
  cat >&2 <<'EOF'
Usage: manul-task-kill.sh TASK_ID [--reason TEXT]

Immediately revoke a task's claim and terminate its owning worker and runner
process trees. No confirmation is requested. Killed tasks are never retried.
EOF
}

TASK_ID=""
REASON="Stopped by operator."
while [[ $# -gt 0 ]]; do
  case "$1" in
    --reason)
      [[ $# -ge 2 && -n "$2" ]] || { echo "ERROR: --reason requires text" >&2; exit 2; }
      REASON="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    -*)
      echo "ERROR: unknown option: $1" >&2; usage; exit 2 ;;
    *)
      [[ -z "$TASK_ID" ]] || { echo "ERROR: only one TASK_ID may be supplied" >&2; usage; exit 2; }
      TASK_ID="$1"; shift ;;
  esac
done

[[ -n "$TASK_ID" ]] || { usage; exit 2; }
[[ -f "$DB" ]] || { echo "ERROR: Manul database not found: $DB" >&2; exit 1; }
[[ "$TASK_ID" != *$'\n'* && "$TASK_ID" != *$'\r'* ]] || { echo "ERROR: invalid task ID" >&2; exit 2; }

source "$SCRIPT_DIR/task-event-store.sh"
source "$SCRIPT_DIR/task-process-control.sh"
source "$SCRIPT_DIR/task-opencode-session.sh"
source "$SCRIPT_DIR/workspace-manager.sh"

ensure_task_event_store "$DB" || { echo "ERROR: task event store is unavailable" >&2; exit 1; }
workspace_ensure_session_quarantine_schema || { echo "ERROR: workspace quarantine schema is unavailable" >&2; exit 1; }
workspace_ensure_session_quarantine_schema || { echo "ERROR: workspace quarantine schema is unavailable" >&2; exit 1; }

SAFE_ID="$(sql_escape "$TASK_ID")"
SAFE_REASON="$(sql_escape "$REASON")"

# Serialize against a Todo outbox delivery already in flight.
OUTBOX_LOCK="$MANUL_DIR/state/todo-result-outbox.lock"
exec 217>"$OUTBOX_LOCK"
flock 217

# The same short critical-section lock is used by preflight/executor startup.
# Holding it over the status transition prevents a new runner from appearing
# after we have decided to kill the task.
task_control_lock_acquire "$TASK_ID" || { echo "ERROR: could not acquire task control lock" >&2; exit 1; }
ROW="$(sqlite3 -readonly "$DB" "SELECT json_object(
  'status',status,
  'workerPid',COALESCE(workerPid,0),
  'workspaceId',COALESCE(workspaceId,''),
  'claimToken',COALESCE(claimToken,''),
  'sessionId',COALESCE(session_id,''),
  'attempts',COALESCE(attempts,0)
) FROM processed_comments WHERE commentId='$SAFE_ID' LIMIT 1;" 2>>"$LOG" || true)"
if [[ -z "$ROW" ]]; then
  task_control_lock_release
  flock -u 217 || true
  exec 217>&-
  echo "ERROR: task not found: $TASK_ID" >&2
  exit 1
fi

STATUS="$(jq -r '.status' <<<"$ROW")"
WORKER_PID="$(jq -r '.workerPid // 0' <<<"$ROW")"
WORKSPACE_ID="$(jq -r '.workspaceId // ""' <<<"$ROW")"
CLAIM_TOKEN="$(jq -r '.claimToken // ""' <<<"$ROW")"
SESSION_ID="$(jq -r '.sessionId // ""' <<<"$ROW")"
if [[ -z "$SESSION_ID" && -n "$WORKSPACE_ID" ]]; then
  SESSION_ID="$(sqlite3 "$DB" "SELECT COALESCE(sessionStopUnconfirmedSessionId,'') FROM workspaces WHERE workspaceId='$(sql_escape "$WORKSPACE_ID")' LIMIT 1;" 2>/dev/null || true)"
fi
ATTEMPTS="$(jq -r '.attempts // 0' <<<"$ROW")"
SESSION_ABORT_RESULT="not_required"

if [[ "$STATUS" == "completed" ]]; then
  task_control_lock_release
  flock -u 217 || true
  exec 217>&-
  echo "ERROR: task '$TASK_ID' is already completed; refusing to rewrite successful history" >&2
  exit 1
fi

case "$STATUS" in
  queued|running|waiting_children|blocked_user|delivery_pending|failed|stale|killed) ;;
  *)
    task_control_lock_release
    flock -u 217 || true
    exec 217>&-
    echo "ERROR: task '$TASK_ID' has unsupported status '$STATUS'" >&2
    exit 1 ;;
esac

if [[ -z "$SESSION_ID" ]] && [[ "$ATTEMPTS" =~ ^[1-9][0-9]*$ ]]; then
  SESSION_ID="$(task_opencode_session_for_attempt "${MANUL_TASK_LOG_DIR:-$MANUL_LOG_DIR/tasks}" "$TASK_ID" "$ATTEMPTS" 2>/dev/null || true)"
fi
if [[ -n "$SESSION_ID" ]]; then
  # Pin the workspace before making the API call: stale-workspace cleanup can
  # run concurrently with operator cancellation.
  if [[ -n "$WORKSPACE_ID" ]]; then
    sqlite3 "$DB" "UPDATE workspaces SET sessionStopUnconfirmed=1, sessionStopUnconfirmedSessionId='$SESSION_ID' WHERE workspaceId='$(sql_escape "$WORKSPACE_ID")' AND currentTaskId='$SAFE_ID';" 2>>"$LOG" || log "WARN: could not pre-quarantine workspace $WORKSPACE_ID for task $TASK_ID"
  fi
  OPENCODE_CLI="${OPENCODE_BIN:-}"
  [[ -n "$OPENCODE_CLI" ]] || OPENCODE_CLI="$(command -v opencode 2>/dev/null || true)"
  if [[ -n "$OPENCODE_CLI" ]] && task_opencode_abort_and_verify "$SESSION_ID" "$OPENCODE_CLI"; then
    SESSION_ABORT_RESULT="confirmed"
    lc_log "OPENCODE_SESSION_ABORTED" "task=$TASK_ID session=$SESSION_ID verified=inactive"
  else
    abort_rc=$?
    SESSION_ABORT_RESULT="unconfirmed"
    lc_log "OPENCODE_SESSION_ABORT_UNCONFIRMED" "task=$TASK_ID session=$SESSION_ID result=$abort_rc"
    log "WARN: OpenCode session $SESSION_ID for task $TASK_ID could not be confirmed stopped (result=$abort_rc); process-tree cleanup will still run"
  fi
fi
if [[ "$STATUS" != "killed" ]]; then
  case "$STATUS" in
    queued|running|waiting_children|blocked_user|delivery_pending|failed|stale) ;;
    *)
      task_control_lock_release
      flock -u 217 || true
      exec 217>&-
      echo "ERROR: task '$TASK_ID' has unsupported status '$STATUS'" >&2
      exit 1 ;;
  esac

  CHANGED="$(sqlite3 -bail "$DB" "
    BEGIN IMMEDIATE;
    UPDATE processed_comments
    SET status='killed',
        processedAt=datetime('now'),
        resultSummary='Operator force-killed: $SAFE_REASON',
        heartbeatAt=NULL,
        leaseExpiresAt=NULL,
        workerPid=NULL,
        claimToken=NULL,
        nextAttemptAt=NULL,
        agentStartedAt=NULL,
        session_id=NULL
    WHERE commentId='$SAFE_ID'
      AND status IN ('queued','running','waiting_children','blocked_user','delivery_pending','failed','stale');
    SELECT changes();
    COMMIT;
  " 2>>"$LOG" | tail -n 1)"

  if [[ "$CHANGED" != "1" ]]; then
    CURRENT_STATUS="$(sqlite3 -readonly "$DB" "SELECT status FROM processed_comments WHERE commentId='$SAFE_ID' LIMIT 1;" 2>/dev/null || true)"
    if [[ "$CURRENT_STATUS" != "killed" ]]; then
      task_control_lock_release
      flock -u 217 || true
      exec 217>&-
      echo "ERROR: task state changed concurrently (current status: ${CURRENT_STATUS:-missing}); no process was signalled" >&2
      exit 1
    fi
  fi
  lc_log "TASK_KILL_REQUESTED" "task=$TASK_ID previous_status=$STATUS reason=$REASON"
else
  log "task $TASK_ID was already killed; completing any remaining process cleanup"
fi

# A worker marker exists from before the queued->running claim CAS. For
# pre-marker installations, create it only when the heartbeat proves both the
# exact worker PID and the exact Manul loop process.
if [[ "$WORKER_PID" =~ ^[1-9][0-9]*$ ]]; then
  WORKER_MARKER="$(task_worker_marker_path "$WORKER_PID")"
  # Only synthesize a legacy marker when no newer task marker already exists.
  if [[ ! -e "$WORKER_MARKER" ]] && task_heartbeat_is_alive "$TASK_ID" "$WORKER_PID"; then
    printf '%s\n' "$TASK_ID" >"$WORKER_MARKER"
  fi
fi

# Queued claims can be killed between the consumer's marker write and its DB
# claim. Resolve that task-specific marker even though workerPid is still NULL.
if ! [[ "$WORKER_PID" =~ ^[1-9][0-9]*$ ]]; then
  for marker in "$MANUL_STATE_DIR"/worker-*.task; do
    [[ -f "$marker" ]] || continue
    [[ "$(cat "$marker" 2>/dev/null || true)" == "$TASK_ID" ]] || continue
    marker_name="${marker##*/}"
    candidate="${marker_name#worker-}"
    candidate="${candidate%.task}"
    if [[ "$candidate" =~ ^[1-9][0-9]*$ ]]; then WORKER_PID="$candidate"; break; fi
  done
fi

# Kill detached agent trees first. They live in their own sessions and are not
# descendants of the consumer after setsid, so the PID/argv checks are exact.
terminate_task_preflight "$TASK_ID" || log "WARN: preflight process tree cleanup reported an error for $TASK_ID"
terminate_task_executor "$TASK_ID"

# Stop heartbeat before its worker. New-version worker markers and the
# heartbeat identity fallback ensure the consumer PID cannot be confused with
# a recycled PID or another worker.
if [[ "$WORKER_PID" =~ ^[1-9][0-9]*$ ]]; then
  if ! task_worker_owns_task "$WORKER_PID" "$TASK_ID"; then
    WORKER_MARKER="$(task_worker_marker_path "$WORKER_PID")"
    if [[ ! -e "$WORKER_MARKER" ]] && task_heartbeat_is_alive "$TASK_ID" "$WORKER_PID"; then
      printf '%s\n' "$TASK_ID" >"$WORKER_MARKER"
    fi
  fi
  terminate_task_heartbeat_for_claim "$TASK_ID" "$WORKER_PID" || log "WARN: heartbeat cleanup reported an error for $TASK_ID"
  terminate_task_worker_for_task "$WORKER_PID" "$TASK_ID" || log "ERROR: consumer worker cleanup reported an error for $TASK_ID"
fi

# Keep reconciliation out until all task-scoped process trees have been stopped.
task_control_lock_release

# Drop only undelivered external result payloads. Already-delivered receipts
# are immutable evidence and cannot be retracted from the external system.
if [[ "$(sqlite3 -readonly "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='manul_todo_result_outbox';" 2>/dev/null || true)" == "1" ]]; then
  sqlite3 "$DB" "DELETE FROM manul_todo_result_outbox WHERE taskId='$SAFE_ID' AND deliveredAt IS NULL;" 2>>"$LOG" || true
fi
if [[ "$(sqlite3 -readonly "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='manul_terminal_lifecycle_outbox';" 2>/dev/null || true)" == "1" ]]; then
  sqlite3 "$DB" "DELETE FROM manul_terminal_lifecycle_outbox WHERE taskId='$SAFE_ID' AND postedAt IS NULL;" 2>>"$LOG" || true
fi

if [[ -n "$WORKSPACE_ID" ]]; then
  if [[ "$SESSION_ABORT_RESULT" == "unconfirmed" ]]; then
    log "WARN: retaining BUSY workspace $WORKSPACE_ID for task $TASK_ID because its OpenCode session stop was not confirmed"
  else
    sqlite3 "$DB" "UPDATE workspaces SET sessionStopUnconfirmed=0, sessionStopUnconfirmedSessionId=NULL WHERE workspaceId='$(sql_escape "$WORKSPACE_ID")' AND currentTaskId='$SAFE_ID';" 2>>"$LOG" || true
    workspace_release "$WORKSPACE_ID" "$TASK_ID" >/dev/null 2>>"$LOG" || log "WARN: workspace $WORKSPACE_ID was not released for killed task $TASK_ID"
  fi
fi
rm -f "$(manul_task_file_path "$MANUL_DIR" "$TASK_ID" "heartbeat.pid")" \
      "$(manul_task_file_path "$MANUL_DIR" "$TASK_ID" "preflight.pid")" \
      "$(manul_task_file_path "$MANUL_DIR" "$TASK_ID" "executor.pid")" 2>/dev/null || true

if [[ "$SESSION_ABORT_RESULT" == "unconfirmed" ]]; then
  sqlite3 "$DB" "INSERT INTO task_events (taskId,repository,issueNumber,eventType,occurredAt,attempts,eventSource)
    SELECT commentId,repository,issueNumber,'TASK_KILL_UNCONFIRMED',strftime('%Y-%m-%dT%H:%M:%fZ','now'),attempts,'operator_task_kill'
    FROM processed_comments WHERE commentId='$SAFE_ID';" 2>>"$LOG" || log "WARN: could not append TASK_KILL_UNCONFIRMED event for $TASK_ID"
fi

if [[ "$SESSION_ABORT_RESULT" == "unconfirmed" ]]; then
  lc_log "TASK_KILL_UNCONFIRMED" "task=$TASK_ID session=$SESSION_ID worker_pid=${WORKER_PID:-0}"
elif [[ "$STATUS" == "killed" && "$SESSION_ABORT_RESULT" == "confirmed" ]]; then
  lc_log "TASK_KILL_VERIFIED" "task=$TASK_ID session=$SESSION_ID workspace_quarantine_cleared=true"
else
  lc_log "TASK_KILLED" "task=$TASK_ID previous_status=$STATUS worker_pid=${WORKER_PID:-0} session_abort=$SESSION_ABORT_RESULT"
fi
flock -u 217 || true
exec 217>&-
if [[ "$SESSION_ABORT_RESULT" == "unconfirmed" ]]; then
  printf 'Task %s: kill requested (previous status: %s), but OpenCode session %s could not be confirmed stopped. Worker trees were terminated; inspect the OpenCode service before assuming execution has ceased. No automatic retry will occur.\n' "$TASK_ID" "$STATUS" "$SESSION_ID"
else
  printf 'Task %s: killed (previous status: %s). Worker and task runners were stopped; no automatic retry will occur.\n' "$TASK_ID" "$STATUS"
fi
