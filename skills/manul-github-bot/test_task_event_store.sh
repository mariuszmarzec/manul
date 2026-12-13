#!/usr/bin/env bash
# test_task_event_store.sh — database-triggered lifecycle history regressions.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_DIR="$(mktemp -d)"
DB="$TEST_DIR/manul.db"
trap 'rm -rf "$TEST_DIR"' EXIT

pass() { printf 'PASS: %s\n' "$1"; }
fail() { printf 'FAIL: %s\n' "$1" >&2; exit 1; }
assert_eq() {
  local name="$1" expected="$2" actual="$3"
  [[ "$expected" == "$actual" ]] || fail "$name: expected=$expected actual=$actual"
  pass "$name"
}

sqlite3 -bail "$DB" <<'SQL'
CREATE TABLE processed_comments (
  commentId TEXT PRIMARY KEY,
  repository TEXT NOT NULL,
  issueNumber INTEGER NOT NULL,
  conversationId TEXT,
  parentTaskId TEXT,
  status TEXT NOT NULL,
  attempts INTEGER NOT NULL DEFAULT 0,
  action TEXT,
  agent TEXT,
  taskSourceType TEXT,
  taskSourceId TEXT,
  createdAt TEXT,
  processedAt TEXT
);
-- This task existed before event-store installation. It must get only a
-- migration-time baseline snapshot, not fabricated historical transitions.
INSERT INTO processed_comments
  (commentId, repository, issueNumber, status, attempts, createdAt, processedAt)
VALUES
  ('legacy-task', 'owner/repo', 10, 'failed', 2, '2026-11-01T10:00:00Z', '2026-11-01T11:00:00Z');
SQL

# shellcheck source=task-event-store.sh
source "$SCRIPT_DIR/task-event-store.sh"
ensure_task_event_store "$DB"
ensure_task_event_store "$DB"

assert_eq "existing task gets exactly one baseline snapshot" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='legacy-task' AND eventType='TASK_HISTORY_BASELINE';")"

assert_eq "legacy database receives priority column" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM pragma_table_info('processed_comments') WHERE name='priority';")"
assert_eq "existing queued records inherit normal priority 3" "3" \
  "$(sqlite3 "$DB" "SELECT priority FROM processed_comments WHERE commentId='legacy-task';")"

# All update writers (worker, retry, recovery, operator) are covered by DB
# triggers, regardless of which script performs the transition.
sqlite3 -bail "$DB" <<'SQL'
UPDATE processed_comments SET status='queued' WHERE commentId='legacy-task';
UPDATE processed_comments SET attempts=attempts+1 WHERE commentId='legacy-task';

INSERT INTO processed_comments
  (commentId, repository, issueNumber, status, attempts, action, agent,
   taskSourceType, taskSourceId, createdAt)
VALUES
  ('new-task', 'owner/repo', 11, 'queued', 0, 'IMPLEMENT', 'coder',
   'github_issue', '11', '2026-12-02T10:00:00Z');

INSERT INTO processed_comments
  (commentId, repository, issueNumber, status, attempts, action, agent,
   priority, createdAt)
VALUES
  ('urgent-task', 'owner/repo', 12, 'queued', 0, 'IMPLEMENT', 'coder',
   5, '2026-12-02T10:01:00Z');

UPDATE processed_comments SET status='running' WHERE commentId='new-task';
UPDATE processed_comments SET status='completed', processedAt='2026-12-02T10:10:00Z'
  WHERE commentId='new-task';

SQL

assert_eq "failed-to-queued transition is recorded" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='legacy-task' AND fromStatus='failed' AND toStatus='queued' AND eventType='TASK_REQUEUED';")"
assert_eq "attempt counter changes are recorded" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='legacy-task' AND eventType='TASK_ATTEMPT_COUNTER_CHANGED' AND attempts=3;")"
assert_eq "new task defaults to priority 3" "3" \
  "$(sqlite3 "$DB" "SELECT priority FROM processed_comments WHERE commentId='new-task';")"
assert_eq "explicit priority 5 is persisted" "5" \
  "$(sqlite3 "$DB" "SELECT priority FROM processed_comments WHERE commentId='urgent-task';")"

sqlite3 -bail "$DB" "DELETE FROM processed_comments WHERE commentId='new-task';"
assert_eq "new task insertion is recorded" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='new-task' AND eventType='TASK_CREATED' AND toStatus='queued';")"
assert_eq "task start is recorded" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='new-task' AND eventType='TASK_STARTED' AND fromStatus='queued' AND toStatus='running';")"
assert_eq "task completion is recorded" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='new-task' AND eventType='TASK_COMPLETED' AND toStatus='completed';")"

sqlite3 -bail "$DB" <<'SQL'
INSERT INTO processed_comments
  (commentId, repository, issueNumber, status, attempts, createdAt)
VALUES ('killed-task', 'owner/repo', 13, 'queued', 0, '2026-12-02T10:02:00Z');
UPDATE processed_comments SET status='killed', processedAt='2026-12-02T10:03:00Z'
WHERE commentId='killed-task';
SQL
assert_eq "force kill is recorded as TASK_KILLED" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='killed-task' AND eventType='TASK_KILLED' AND fromStatus='queued' AND toStatus='killed';")"
if sqlite3 "$DB" "UPDATE processed_comments SET status='queued' WHERE commentId='killed-task';" >/dev/null 2>&1; then
  fail "killed tasks must reject every status transition back to the queue"
fi
pass "killed tasks are protected from automatic resurrection"

assert_eq "task purge is recorded before row deletion" "1" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='new-task' AND eventType='TASK_PURGED' AND fromStatus='completed';")"
assert_eq "deleted task history remains queryable" "4" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_events WHERE taskId='new-task';")"

if sqlite3 "$DB" "UPDATE task_events SET eventType='TAMPERED' WHERE taskId='legacy-task';" >/dev/null 2>&1; then
  fail "event rows must reject updates"
fi
pass "event rows reject updates"

assert_eq "task_events indexes exist" "4" \
  "$(sqlite3 "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name IN ('idx_task_events_task_time','idx_task_events_repository_time','idx_task_events_type_time','idx_task_events_time');")"

echo "All task event store tests passed."
