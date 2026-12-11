#!/usr/bin/env bash
# Regression tests for watchdog recovery of claims lost before agent startup.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
DB="$TEST_DIR/manul.db"
LOG="$TEST_DIR/watchdog.log"
SIDE_EFFECTS="$TEST_DIR/side-effects.log"
FEEDBACK="$TEST_DIR/feedback.log"
MAX_ATTEMPTS=3
MAX_PRE_EXECUTION_FAILURES=2
RETRY_DELAY_SECONDS=1
: >"$LOG"
: >"$SIDE_EFFECTS"
: >"$FEEDBACK"

log() { printf '%s\n' "$*" >>"$LOG"; }
terminate_task_heartbeat_for_claim() { printf 'heartbeat:%s\n' "$1" >>"$SIDE_EFFECTS"; }
terminate_task_executor() { printf 'executor:%s\n' "$1" >>"$SIDE_EFFECTS"; }
post_terminal_failure_feedback() { printf '%s\n' "$4" >>"$FEEDBACK"; }

# Load the production helper without executing the watchdog bootstrap/cron flow.
eval "$(sed -n '/^watchdog_recover_stale_task() {/,/^}/p' "$SCRIPT_DIR/watchdog.sh")"

sqlite3 "$DB" <<'SQL'
CREATE TABLE processed_comments (
    commentId TEXT PRIMARY KEY,
    repository TEXT NOT NULL,
    issueNumber INTEGER NOT NULL,
    status TEXT NOT NULL,
    attempts INTEGER NOT NULL DEFAULT 0,
    heartbeatAt TEXT,
    leaseExpiresAt TEXT,
    workerPid INTEGER,
    claimToken TEXT,
    agentStartedAt TEXT,
    preExecutionFailures INTEGER NOT NULL DEFAULT 0,
    nextAttemptAt TEXT,
    processedAt TEXT
);
SQL

assert_eq() {
    local expected="$1" actual="$2" label="$3"
    if [ "$expected" != "$actual" ]; then
        echo "FAIL: $label (expected=$expected actual=$actual)" >&2
        exit 1
    fi
    echo "PASS: $label"
}

insert_running() {
    local id="$1" attempts="$2" failures="$3" started="$4" token="$5"
    sqlite3 "$DB" "INSERT INTO processed_comments
      (commentId,repository,issueNumber,status,attempts,heartbeatAt,leaseExpiresAt,workerPid,claimToken,agentStartedAt,preExecutionFailures)
      VALUES('$id','owner/repo',1,'running',$attempts,'2026-12-04 20:00:00','2026-12-04 20:00:00',999999,'$token',$(if [ -n "$started" ]; then printf "'%s'" "$started"; else printf "NULL"; fi),$failures);"
}

call_recovery() {
    local id="$1" attempts="$2" failures="$3" started="$4" token="$5"
    watchdog_recover_stale_task "$id" "owner/repo" 1 "$attempts" \
        "2026-12-04 20:00:00" "2026-12-04 20:00:00" 999999 "$token" \
        "$started" "$failures"
}

# A claim can reach attempts=3 without ever starting the agent. The watchdog
# must refund that claim increment and use only the independent infra budget.
insert_running pre-agent-retry 3 0 "" pre-agent-retry-token
call_recovery pre-agent-retry 3 0 "" pre-agent-retry-token
assert_eq queued "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='pre-agent-retry';")" "pre-agent failure requeues instead of consuming agent budget"
assert_eq 2 "$(sqlite3 "$DB" "SELECT attempts FROM processed_comments WHERE commentId='pre-agent-retry';")" "pre-agent recovery refunds claim-time attempt"
assert_eq 1 "$(sqlite3 "$DB" "SELECT preExecutionFailures FROM processed_comments WHERE commentId='pre-agent-retry';")" "pre-agent recovery increments infrastructure failures"
assert_eq 1 "$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE commentId='pre-agent-retry' AND nextAttemptAt IS NOT NULL;")" "pre-agent retry is schedulable after backoff"

# The independent pre-execution budget is finite and produces accurate feedback.
insert_running pre-agent-terminal 3 1 "" pre-agent-terminal-token
call_recovery pre-agent-terminal 3 1 "" pre-agent-terminal-token
assert_eq failed "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='pre-agent-terminal';")" "pre-agent budget exhaustion is terminal"
assert_eq 2 "$(sqlite3 "$DB" "SELECT attempts FROM processed_comments WHERE commentId='pre-agent-terminal';")" "terminal pre-agent failure still refunds agent attempt"
assert_eq 2 "$(sqlite3 "$DB" "SELECT preExecutionFailures FROM processed_comments WHERE commentId='pre-agent-terminal';")" "terminal pre-agent failure records infra budget"
grep -q 'pre-execution infrastructure failures before the agent started' "$FEEDBACK"
echo "PASS: pre-agent terminal feedback identifies infrastructure failure"

# Once agentStartedAt exists, the regular agent-attempt budget remains authoritative.
insert_running agent-started-terminal 3 0 "2026-12-05 10:00:00" agent-started-token
call_recovery agent-started-terminal 3 0 "2026-12-05 10:00:00" agent-started-token
assert_eq failed "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='agent-started-terminal';")" "started agent execution exhausts regular attempt budget"
assert_eq 3 "$(sqlite3 "$DB" "SELECT attempts FROM processed_comments WHERE commentId='agent-started-terminal';")" "started agent execution does not refund attempt"
assert_eq 0 "$(sqlite3 "$DB" "SELECT preExecutionFailures FROM processed_comments WHERE commentId='agent-started-terminal';")" "started execution does not consume infra budget"
grep -q 'agent execution attempts' "$FEEDBACK"
echo "PASS: agent-started terminal feedback uses execution budget"

# Race guard: if agentStartedAt appears after watchdog's SELECT, the snapshot
# no longer matches and the watchdog must neither change state nor kill it.
insert_running agent-start-race 3 0 "2026-12-05 10:00:00" agent-start-race-token
before_side_effects="$(wc -l <"$SIDE_EFFECTS")"
if call_recovery agent-start-race 3 0 "" agent-start-race-token; then
    echo "FAIL: stale pre-start snapshot incorrectly recovered a now-started agent" >&2
    exit 1
fi
assert_eq running "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='agent-start-race';")" "agent-start race leaves current claim untouched"
after_side_effects="$(wc -l <"$SIDE_EFFECTS")"
assert_eq "$before_side_effects" "$after_side_effects" "agent-start race does not signal executor processes"
grep -q 'RECOVERY_SKIPPED' "$LOG"
echo "PASS: agent-start race is rejected by compare-and-swap"

echo "All watchdog pre-execution recovery tests passed."
