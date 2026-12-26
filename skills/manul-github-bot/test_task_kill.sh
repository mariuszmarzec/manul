#!/usr/bin/env bash
# End-to-end force-kill regressions: terminal state, process shutdown and outbox cancellation.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'for pid in "${WORKER_PID:-}" "${OTHER_WORKER_PID:-}" "${LOCK_HOLDER_PID:-}"; do if [[ -n "$pid" ]]; then kill -KILL "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; fi; done; rm -rf "$TEST_DIR"' EXIT

export HOME="$TEST_DIR/home"
export MANUL_DIR="$HOME/.manul"
export MANUL_STATE_DIR="$MANUL_DIR/state"
export MANUL_LOCKS_DIR="$MANUL_STATE_DIR/locks"
export MANUL_LOG_DIR="$MANUL_DIR/logs"
export MANUL_TASKS_DIR="$MANUL_STATE_DIR/tasks"
export MANUL_WORKSPACE="$MANUL_DIR/workspace"
export DB="$MANUL_STATE_DIR/manul.db"
export LOG="$MANUL_LOG_DIR/daemon.log"
export LIFECYCLE_LOG="$MANUL_LOG_DIR/lifecycle.log"
mkdir -p "$MANUL_LOCKS_DIR" "$MANUL_LOG_DIR" "$MANUL_TASKS_DIR"
touch "$DB"
source "$SCRIPT_DIR/manul-paths.sh"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }
assert_eq() {
  local expected="$1" actual="$2" message="$3"
  [[ "$expected" == "$actual" ]] || fail "$message (expected=$expected actual=$actual)"
  pass "$message"
}

sqlite3 "$DB" <<'SQL'
CREATE TABLE processed_comments (
  commentId TEXT PRIMARY KEY,
  repository TEXT NOT NULL,
  issueNumber INTEGER NOT NULL,
  status TEXT NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  createdAt TEXT DEFAULT (datetime('now')),
  processedAt TEXT,
  heartbeatAt TEXT,
  leaseExpiresAt TEXT,
  nextAttemptAt TEXT,
  workerPid INTEGER,
  claimToken TEXT,
  agentStartedAt TEXT,
  session_id TEXT,
  workspaceId TEXT,
  resultSummary TEXT
);
CREATE TABLE workspaces (
  workspaceId TEXT PRIMARY KEY,
  workspacePath TEXT NOT NULL,
  status TEXT NOT NULL DEFAULT 'IDLE',
  currentTaskId TEXT,
  lastUsedAt TEXT,
  sessionStopUnconfirmed INTEGER NOT NULL DEFAULT 0,
  sessionStopUnconfirmedSessionId TEXT
);
CREATE TABLE manul_todo_result_outbox (
  id INTEGER PRIMARY KEY,
  taskId TEXT NOT NULL,
  sourceType TEXT NOT NULL,
  sourceId TEXT NOT NULL,
  resultStatus TEXT NOT NULL,
  summary TEXT NOT NULL,
  attempts INTEGER DEFAULT 0,
  nextAttemptAt TEXT DEFAULT (datetime('now')),
  deliveredAt TEXT
);
CREATE TABLE manul_terminal_lifecycle_outbox (
  id INTEGER PRIMARY KEY,
  taskId TEXT NOT NULL,
  attempt INTEGER NOT NULL,
  eventType TEXT NOT NULL,
  body TEXT NOT NULL,
  postedAt TEXT
);
INSERT INTO processed_comments(commentId,repository,issueNumber,status,attempts)
VALUES ('queued-kill','owner/repo',1,'queued',0),
       ('session-kill','owner/repo',5,'queued',1),
       ('session-unconfirmed','owner/repo',6,'queued',1);
INSERT INTO workspaces(workspaceId,workspacePath,status,currentTaskId)
VALUES ('ws-unconfirmed','/tmp/ws-unconfirmed','BUSY','session-unconfirmed');
UPDATE processed_comments SET workspaceId='ws-unconfirmed' WHERE commentId='session-unconfirmed';
INSERT INTO processed_comments(commentId,repository,issueNumber,status,attempts,workerPid,claimToken,heartbeatAt,leaseExpiresAt)
VALUES ('running-kill','owner/repo',2,'running',1,0,'run-token',datetime('now'),datetime('now','+900 seconds'));
INSERT INTO processed_comments(commentId,repository,issueNumber,status,attempts)
VALUES ('completed-keep','owner/repo',3,'completed',1);
INSERT INTO manul_todo_result_outbox(id,taskId,sourceType,sourceId,resultStatus,summary,deliveredAt)
VALUES (1,'running-kill','todo_local_mcp','123@abcdef','completed','pending',NULL),
       (2,'running-kill','todo_local_mcp','123@abcdef','failed','delivered','2026-12-01T10:00:00Z');
INSERT INTO manul_terminal_lifecycle_outbox(id,taskId,attempt,eventType,body,postedAt)
VALUES (1,'running-kill',1,'TASK_DONE','pending',NULL),
       (2,'running-kill',1,'TASK_FAILED','delivered','2026-12-01T10:00:00Z');
SQL
mkdir -p "$MANUL_WORKSPACE/ws-unconfirmed"
sqlite3 "$DB" "UPDATE workspaces SET workspacePath='$MANUL_WORKSPACE/ws-unconfirmed' WHERE workspaceId='ws-unconfirmed';"

# OpenCode sessions live in the shared service, outside the executor process tree.
FAKE_OPENCODE="$TEST_DIR/opencode"
cat >"$FAKE_OPENCODE" <<'MOCK'
#!/usr/bin/env bash
case "$*" in
  "api post /api/session/ses_killconfirmed/interrupt") echo '{"interrupted":true}' ;;
  "api post /api/session/ses_killunconfirmed/interrupt") echo '{"interrupted":true}' ;;
  api\ post\ /api/session/*/interrupt)
    if [[ "${EXPECT_CONTROL_FD_CLOSED:-false}" == "true" && -e "/proc/$BASHPID/fd/217" ]]; then
      echo "Todo outbox lock descriptor 217 leaked into OpenCode interrupt process" >&2
      exit 93
    fi
    if [[ "${EXPECT_CONTROL_FD_CLOSED:-false}" == "true" && -e "/proc/$BASHPID/fd/218" ]]; then
      echo "task-control descriptor 218 leaked into OpenCode interrupt process" >&2
      exit 91
    fi
    echo '{"interrupted":true}'
    ;;
  "api get /api/session/active")
    if [[ "${EXPECT_CONTROL_FD_CLOSED:-false}" == "true" && -e "/proc/$BASHPID/fd/217" ]]; then
      echo "Todo outbox lock descriptor 217 leaked into OpenCode API process" >&2
      exit 94
    fi
    if [[ "${EXPECT_CONTROL_FD_CLOSED:-false}" == "true" && -e "/proc/$BASHPID/fd/218" ]]; then
      echo "task-control descriptor 218 leaked into OpenCode API process" >&2
      exit 92
    fi
    [[ "${FAKE_API_UNAVAILABLE:-false}" != "true" ]] || exit 7
    if [[ "${FAKE_API_DELAY_SECONDS:-0}" != "0" ]]; then
      sleep "$FAKE_API_DELAY_SECONDS"
    fi
    case "${FAKE_API_RESPONSE_FORMAT:-data}" in
      data)
        if [[ -n "${FAKE_ACTIVE_SESSION:-}" ]]; then
          printf '{"data":{"%s":{"type":"running"}}}\n' "$FAKE_ACTIVE_SESSION"
        else
          echo '{"data":{}}'
        fi
        ;;
      array)
        if [[ -n "${FAKE_ACTIVE_SESSION:-}" ]]; then
          printf '[{"id":"%s"}]\n' "$FAKE_ACTIVE_SESSION"
        else
          echo '[]'
        fi
        ;;
      *) exit 2 ;;
    esac
    ;;
  *) echo "unexpected OpenCode API call: $*" >&2; exit 2 ;;
esac
MOCK
chmod +x "$FAKE_OPENCODE"
mkdir -p "$MANUL_LOG_DIR/tasks"
printf '%s\n' '{"type":"step_start","sessionID":"ses_killconfirmed"}' >"$MANUL_LOG_DIR/tasks/task-session-kill.attempt-1.opencode.jsonl"
printf '%s\n' '{"type":"step_start","sessionID":"ses_killunconfirmed"}' >"$MANUL_LOG_DIR/tasks/task-session-unconfirmed.attempt-1.opencode.jsonl"
OPENCODE_BIN="$FAKE_OPENCODE" bash "$SCRIPT_DIR/manul-task-kill.sh" session-kill --reason "stop OpenCode session" >/dev/null
assert_eq "1" "$(grep -c 'OPENCODE_SESSION_ABORTED task=session-kill' "$LIFECYCLE_LOG")" "kill interrupts and verifies the exact OpenCode session"
assert_eq killed "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='session-kill';")" "OpenCode session task becomes terminal killed"
FAKE_ACTIVE_SESSION="ses_killunconfirmed" OPENCODE_BIN="$FAKE_OPENCODE" bash "$SCRIPT_DIR/manul-task-kill.sh" session-unconfirmed --reason "stop uncertain OpenCode session" >"$TEST_DIR/unconfirmed.out"
grep -q 'could not be confirmed stopped' "$TEST_DIR/unconfirmed.out" && pass "unconfirmed OpenCode session is not reported as fully stopped" || fail "unconfirmed session warning missing"
assert_eq "1" "$(grep -c 'OPENCODE_SESSION_ABORT_UNCONFIRMED task=session-unconfirmed' "$LIFECYCLE_LOG")" "unconfirmed session outcome is recorded"
assert_eq "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='session-unconfirmed' AND eventType='TASK_KILL_UNCONFIRMED';")" "unconfirmed session outcome is retained in the task event ledger"
assert_eq BUSY "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "workspace stays quarantined while OpenCode session stop is unconfirmed"
assert_eq session-unconfirmed "$(sqlite3 "$DB" "SELECT currentTaskId FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "unconfirmed session retains exclusive workspace ownership"
assert_eq "1" "$(sqlite3 "$DB" "SELECT sessionStopUnconfirmed FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "workspace quarantine flag is persisted"
assert_eq ses_killunconfirmed "$(sqlite3 "$DB" "SELECT sessionStopUnconfirmedSessionId FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "orphaned session ID survives task session_id clearing"
source "$SCRIPT_DIR/workspace-manager.sh"

# The task-control and Todo outbox flocks are held across OpenCode API calls.
# Neither lock descriptor may be inherited by a detached OpenCode service.
exec 217>"$TEST_DIR/outbox-lock-inheritance.lock"
flock 217
exec 218>"$TEST_DIR/task-control-inheritance.lock"
flock 218
EXPECT_CONTROL_FD_CLOSED=true task_opencode_abort_and_verify "ses_lockfdprobe" "$FAKE_OPENCODE" \
  || fail "OpenCode API children inherited a Manul lock descriptor"
pass "OpenCode interrupt and verification children do not inherit Manul lock FDs 217/218"
flock -u 218
exec 218>&-
flock -u 217
exec 217>&-

workspace_cleanup_stale 0
assert_eq BUSY "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "stale cleanup cannot reclaim an unconfirmed OpenCode workspace"
rm -f "$MANUL_LOG_DIR/tasks/task-session-unconfirmed.attempt-1.opencode.jsonl"
OPENCODE_BIN="$FAKE_OPENCODE" bash "$SCRIPT_DIR/manul-task-kill.sh" session-unconfirmed --reason "retry session stop verification" >/dev/null
assert_eq IDLE "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "a confirmed repeated kill releases the quarantined workspace"
assert_eq "0" "$(sqlite3 "$DB" "SELECT sessionStopUnconfirmed FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "confirmed retry clears workspace quarantine"
assert_eq "" "$(sqlite3 "$DB" "SELECT COALESCE(sessionStopUnconfirmedSessionId,'') FROM workspaces WHERE workspaceId='ws-unconfirmed';")" "confirmed retry clears the persisted session ID"
assert_eq "1" "$(grep -c 'TASK_KILL_VERIFIED task=session-unconfirmed' "$LIFECYCLE_LOG")" "confirmed retry is recorded as verification, not a second kill"

# A quarantined workspace is retried automatically by the GC/dispatch path.
# API failures and sessions that remain active must not release the lease.
mkdir -p "$MANUL_WORKSPACE/ws-auto-recovery"
sqlite3 "$DB" "
  INSERT INTO processed_comments(commentId,repository,issueNumber,status,attempts)
  VALUES ('session-auto-recovery','owner/repo',7,'killed',1);
  INSERT INTO workspaces(
    workspaceId,workspacePath,status,currentTaskId,lastUsedAt,
    sessionStopUnconfirmed,sessionStopUnconfirmedSessionId
  ) VALUES (
    'ws-auto-recovery','$MANUL_WORKSPACE/ws-auto-recovery','BUSY',
    'session-auto-recovery',datetime('now'),1,'ses_killauto'
  );
"
FAKE_API_UNAVAILABLE=true OPENCODE_BIN="$FAKE_OPENCODE" workspace_reconcile_quarantined_sessions
assert_eq BUSY "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "API unavailability preserves workspace quarantine"
FAKE_ACTIVE_SESSION=ses_killauto OPENCODE_BIN="$FAKE_OPENCODE" workspace_reconcile_quarantined_sessions
assert_eq BUSY "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "current OpenCode data-map response preserves quarantine for an active session"
FAKE_API_DELAY_SECONDS=4 OPENCODE_BIN="$FAKE_OPENCODE" task_opencode_session_verify_inactive ses_killauto "$FAKE_OPENCODE"
assert_eq 0 "$?" "session verification tolerates a busy OpenCode API taking four seconds"
FAKE_API_RESPONSE_FORMAT=array FAKE_ACTIVE_SESSION=ses_killauto OPENCODE_BIN="$FAKE_OPENCODE" workspace_reconcile_quarantined_sessions
assert_eq BUSY "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "legacy array response remains supported for an active session"
LOCK_HELD_MARKER="$TEST_DIR/task-control-lock-held"
LOCK_FILE="$(task_control_lock_path session-auto-recovery)"
flock -Fn "$LOCK_FILE" bash -c 'touch "$1"; sleep 1' lock-holder "$LOCK_HELD_MARKER" &
LOCK_HOLDER_PID=$!
for attempt in $(seq 1 50); do
  [[ -f "$LOCK_HELD_MARKER" ]] && break
  sleep 0.02
done
[[ -f "$LOCK_HELD_MARKER" ]] || { echo "FAIL: task control lock holder did not start" >&2; exit 1; }
if flock -n "$LOCK_FILE" true >/dev/null 2>&1; then
  fail "task control lock fixture did not retain the kernel lock"
fi
FAKE_ACTIVE_SESSION= OPENCODE_BIN="$FAKE_OPENCODE" workspace_reconcile_quarantined_sessions
assert_eq BUSY "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "reconciliation skips a task while its kill lock is held by another process"
# Let the lock-holder command finish naturally; do not signal it from this
# test shell. Cache BASHPID before command substitution so the marker refers
# to this live shell, not the short-lived subshell used to compute its path.
wait "$LOCK_HOLDER_PID"
LOCK_HOLDER_PID=""
LIVE_WORKER_PID="$BASHPID"
LIVE_WORKER_MARKER="$(task_worker_marker_path "$LIVE_WORKER_PID")"
printf '%s\n' session-auto-recovery >"$LIVE_WORKER_MARKER"
FAKE_ACTIVE_SESSION= OPENCODE_BIN="$FAKE_OPENCODE" workspace_reconcile_quarantined_sessions
assert_eq BUSY "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "live task worker prevents release after OpenCode session becomes inactive"
rm -f "$LIVE_WORKER_MARKER"
FAKE_ACTIVE_SESSION= OPENCODE_BIN="$FAKE_OPENCODE" workspace_reconcile_quarantined_sessions
assert_eq IDLE "$(sqlite3 "$DB" "SELECT status FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "inactive session and stopped local processes automatically release workspace"
assert_eq "" "$(sqlite3 "$DB" "SELECT COALESCE(currentTaskId,'') FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "automatic recovery clears task ownership"
assert_eq "0" "$(sqlite3 "$DB" "SELECT sessionStopUnconfirmed FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "automatic recovery clears quarantine flag"
assert_eq "" "$(sqlite3 "$DB" "SELECT COALESCE(sessionStopUnconfirmedSessionId,'') FROM workspaces WHERE workspaceId='ws-auto-recovery';")" "automatic recovery clears stored session ID"
assert_eq "1" "$(grep -c 'WORKSPACE_QUARANTINE_RELEASED task=session-auto-recovery' "$LIFECYCLE_LOG")" "automatic recovery is recorded in lifecycle log"

if ! timeout --kill-after=2s 15s bash -x "$SCRIPT_DIR/manul-task-kill.sh" queued-kill --reason "cancel queued work" > /dev/null 2>"$TEST_DIR/killer.stderr"; then
  echo "FAIL: queued task kill command returned non-zero" >&2
  cat "$TEST_DIR/killer.stderr" >&2 || true
  cat "$LOG" >&2 || true
  cat "$LIFECYCLE_LOG" >&2 || true
  exit 1
fi
assert_eq killed "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='queued-kill';")" "queued task becomes terminal killed"
assert_eq "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='queued-kill' AND eventType='TASK_KILLED';")" "queued kill is recorded in task event history"
if sqlite3 "$DB" "UPDATE processed_comments SET status='queued' WHERE commentId='queued-kill';" >/dev/null 2>&1; then
  fail "a killed task must not be requeued"
fi
pass "database prevents killed task resurrection"

FAKE_DAEMON="$TEST_DIR/manul-daemon.sh"
cat >"$FAKE_DAEMON" <<'WORKER'
#!/usr/bin/env bash
while true; do
  sleep 30 &
  wait "$!"
done
WORKER
chmod +x "$FAKE_DAEMON"
bash "$FAKE_DAEMON" loop --worker=17 &
WORKER_PID=$!
sleep 0.1
printf '%s\n' running-kill >"$MANUL_STATE_DIR/worker-$WORKER_PID.task"
sqlite3 "$DB" "UPDATE processed_comments SET workerPid=$WORKER_PID,claimToken='run-token' WHERE commentId='running-kill';"

bash "$SCRIPT_DIR/manul-task-kill.sh" running-kill --reason "stop active worker" >/dev/null
assert_eq killed "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='running-kill';")" "running task becomes terminal killed"
assert_eq "0" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM manul_todo_result_outbox WHERE taskId='running-kill' AND deliveredAt IS NULL;")" "pending Todo result payload is discarded"
assert_eq "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM manul_todo_result_outbox WHERE taskId='running-kill' AND deliveredAt IS NOT NULL;")" "delivered Todo receipt is retained"
assert_eq "0" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM manul_terminal_lifecycle_outbox WHERE taskId='running-kill' AND postedAt IS NULL;")" "pending GitHub terminal comment is discarded"
assert_eq "1" "$(sqlite3 "$DB" "SELECT COUNT(*) FROM manul_terminal_lifecycle_outbox WHERE taskId='running-kill' AND postedAt IS NOT NULL;")" "posted GitHub terminal receipt is retained"
source "$SCRIPT_DIR/task-process-control.sh"
if task_process_is_running "$WORKER_PID"; then
  fail "force kill left the task consumer worker running"
fi
wait "$WORKER_PID" 2>/dev/null || true
WORKER_PID=""
pass "force kill terminates only the owning consumer worker"
assert_eq "3" "$(grep -c 'TASK_KILLED' "$LIFECYCLE_LOG")" "all confirmed operator kills are written to lifecycle log"

# A stale DB workerPid must not allow an old heartbeat to kill a consumer that
# has already moved on to another task. The live task marker is authoritative.
sqlite3 "$DB" "INSERT INTO processed_comments(commentId,repository,issueNumber,status,attempts,workerPid,claimToken) VALUES ('running-stale-owner','owner/repo',4,'running',1,0,'old-worker-token');"
bash "$FAKE_DAEMON" loop --worker=18 &
OTHER_WORKER_PID=$!
sleep 0.1
printf '%s\n' another-task >"$MANUL_STATE_DIR/worker-$OTHER_WORKER_PID.task"
sqlite3 "$DB" "UPDATE processed_comments SET workerPid=$OTHER_WORKER_PID WHERE commentId='running-stale-owner';"
bash "$SCRIPT_DIR/manul-task-kill.sh" running-stale-owner --reason "stale PID must not stop another task" >/dev/null
assert_eq killed "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='running-stale-owner';")" "stale ownership claim is still force-killed"
if ! task_process_is_running "$OTHER_WORKER_PID"; then
  fail "force kill stopped a consumer now marked as running another task"
fi
assert_eq another-task "$(cat "$MANUL_STATE_DIR/worker-$OTHER_WORKER_PID.task")" "unrelated worker task marker is preserved"
kill -TERM "$OTHER_WORKER_PID" 2>/dev/null || true
wait "$OTHER_WORKER_PID" 2>/dev/null || true
OTHER_WORKER_PID=""
pass "force kill never terminates a worker whose marker belongs to another task"

bash "$SCRIPT_DIR/manul-task-kill.sh" queued-kill >/dev/null
if bash "$SCRIPT_DIR/manul-task-kill.sh" completed-keep >/dev/null 2>&1; then
  fail "force kill must not rewrite a successful completed task"
fi
assert_eq completed "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='completed-keep';")" "completed task stays completed"

if task_launch_runner "$DB" queued-kill "old-token" "$$" /bin/true "$TEST_DIR/context.json" "$TEST_DIR/runner.pid" "$TEST_DIR/runner.out" "$TEST_DIR/runner.err"; then
  fail "runner launch unexpectedly succeeded for a killed task"
else
  assert_eq 2 "$?" "runner launch is rejected after claim revocation"
fi
[[ ! -e "$TEST_DIR/runner.pid" ]] || fail "rejected runner launch wrote a PID marker"

echo "All task force-kill tests passed."
