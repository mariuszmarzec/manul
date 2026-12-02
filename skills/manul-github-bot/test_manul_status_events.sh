#!/usr/bin/env bash
# test_manul_status_events.sh — read-only lifecycle event CLI regressions.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "\${BASH_SOURCE[0]}")" && pwd)"
TEST_DIR="$(mktemp -d)"
MANUL_DIR="$TEST_DIR/manul"
DB="$MANUL_DIR/state/manul.db"
mkdir -p "$MANUL_DIR/state"
trap 'rm -rf "$TEST_DIR"' EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
assert_contains() {
  local name="$1" output="$2" needle="$3"
  printf '%s' "$output" | grep -F -- "$needle" >/dev/null || fail "$name"
  pass "$name"
}
assert_eq() {
  local name="$1" expected="$2" actual="$3"
  [[ "$expected" == "$actual" ]] || fail "$name: expected=$expected actual=$actual"
  pass "$name"
}
run_status() {
  MANUL_DIR="$MANUL_DIR" DB="$DB" bash "$SCRIPT_DIR/manul-status.sh" "$@"
}

sqlite3 -bail "$DB" <<'SQL'
CREATE TABLE task_events (
  eventId INTEGER PRIMARY KEY,
  taskId TEXT NOT NULL,
  repository TEXT,
  issueNumber INTEGER,
  conversationId TEXT,
  parentTaskId TEXT,
  eventType TEXT NOT NULL,
  fromStatus TEXT,
  toStatus TEXT,
  occurredAt TEXT NOT NULL,
  attempts INTEGER,
  action TEXT,
  agent TEXT,
  taskSourceType TEXT,
  taskSourceId TEXT,
  eventSource TEXT NOT NULL
);
INSERT INTO task_events
  (eventId, taskId, repository, issueNumber, eventType, fromStatus, toStatus, occurredAt, attempts, eventSource)
VALUES
  (1, 'task-one', 'owner/repo', 10, 'TASK_CREATED', NULL, 'queued', '2026-12-01T10:00:00Z', 0, 'test'),
  (2, 'task-one', 'owner/repo', 10, 'TASK_STARTED', 'queued', 'running', '2026-12-01T10:01:00Z', 1, 'test'),
  (3, 'task-two', 'owner/repo', 11, 'TASK_CREATED', NULL, 'queued', '2026-12-01T10:02:00Z', 0, 'test'),
  (4, 'task-one', 'owner/repo', 10, 'TASK_FAILED', 'running', 'failed', '2026-12-01T10:04:00Z', 1, 'test'),
  (5, 'task-two', 'owner/repo', 11, 'TASK_COMPLETED', 'running', 'completed', '2026-12-01T10:05:00Z', 1, 'test'),
  (6, 'task-three', 'other/repo', 12, 'TASK_FAILED', 'running', 'failed', '2026-12-02T10:00:00Z', 2, 'test');
SQL

# The event CLI returns a chronological timeline for one task, including
# task events that are independent of processed_comments row retention.
TASK_JSON="$(run_status --events --task task-one --json)"
printf '%s' "$TASK_JSON" | jq -e '
  length == 3 and
  .[0].eventType == "TASK_CREATED" and
  .[1].eventType == "TASK_STARTED" and
  .[2].eventType == "TASK_FAILED" and
  .[2].fromStatus == "running" and
  .[2].toStatus == "failed"
' >/dev/null || fail "task history is chronological and contains status transitions"
pass "task history is chronological and contains status transitions"

# Repository and event-type filters compose.
FILTERED="$(run_status --events --repo owner/repo --event-type TASK_FAILED --json)"
printf '%s' "$FILTERED" | jq -e 'length == 1 and .[0].taskId == "task-one"' >/dev/null ||
  fail "repository and event-type filters compose"
pass "repository and event-type filters compose"

# Time boundaries are inclusive and timezone-aware.
WINDOW="$(run_status --events --task task-one --event-since 2026-12-01T10:01:00Z --event-until 2026-12-01T10:04:00Z --json)"
printf '%s' "$WINDOW" | jq -e 'length == 2 and .[0].eventType == "TASK_STARTED" and .[1].eventType == "TASK_FAILED"' >/dev/null ||
  fail "event time window includes both boundary events"
pass "event time window includes both boundary events"

# The limit retains the newest matching rows but renders them chronologically.
LIMITED="$(run_status --events --task task-one --limit 2 --json)"
printf '%s' "$LIMITED" | jq -e 'length == 2 and .[0].eventType == "TASK_STARTED" and .[1].eventType == "TASK_FAILED"' >/dev/null ||
  fail "event limit keeps latest events in chronological order"
pass "event limit keeps latest events in chronological order"

TEXT_OUTPUT="$(run_status --events --task task-one)"
assert_contains "text output includes event timeline heading" "$TEXT_OUTPUT" "Task lifecycle events: 3"
assert_contains "text output includes failed transition" "$TEXT_OUTPUT" "TASK_FAILED"

EMPTY="$(run_status --events --task does-not-exist --json)"
assert_eq "no matching events return an empty JSON array" "[]" "$(printf '%s' "$EMPTY" | tr -d '\n')"

# Validate arguments and reject accidental mixing with task-list mode.
set +e
INVALID_DATE="$(run_status --events --event-since yesterday 2>&1)"
INVALID_DATE_STATUS=$?
INVALID_WINDOW="$(run_status --events --event-since 2026-12-02 --event-until 2026-12-01 2>&1)"
INVALID_WINDOW_STATUS=$?
INVALID_LIMIT="$(run_status --events --limit 1001 2>&1)"
INVALID_LIMIT_STATUS=$?
INVALID_COMBINATION="$(run_status --events --list 2>&1)"
INVALID_COMBINATION_STATUS=$?
ORPHAN_OPTION="$(run_status --repo owner/repo 2>&1)"
ORPHAN_OPTION_STATUS=$?
set -e

assert_eq "invalid event date exits with usage error" "2" "$INVALID_DATE_STATUS"
assert_contains "invalid event date has actionable message" "$INVALID_DATE" "valid ISO-8601"
assert_eq "reversed event window exits with usage error" "2" "$INVALID_WINDOW_STATUS"
assert_contains "reversed event window has actionable message" "$INVALID_WINDOW" "at or after"
assert_eq "event limit is capped at 1000" "2" "$INVALID_LIMIT_STATUS"
assert_eq "events mode rejects list mode" "2" "$INVALID_COMBINATION_STATUS"
assert_eq "event filters require events mode" "2" "$ORPHAN_OPTION_STATUS"

# The status command is read-only: it does not alter event history.
assert_eq "event count is unchanged after queries" "6" "$(sqlite3 -readonly "$DB" "SELECT COUNT(*) FROM task_events;")"

NO_STORE="$TEST_DIR/no-store.db"
sqlite3 "$NO_STORE" "CREATE TABLE processed_comments(commentId TEXT PRIMARY KEY);"
set +e
MISSING_STORE="$(MANUL_DIR="$MANUL_DIR" DB="$NO_STORE" bash "$SCRIPT_DIR/manul-status.sh" --events 2>&1)"
MISSING_STORE_STATUS=$?
set -e
assert_eq "missing event store exits non-zero" "1" "$MISSING_STORE_STATUS"
assert_contains "missing event store explains the migration" "$MISSING_STORE" "update and start Manul"

echo "All task event status CLI tests passed."
