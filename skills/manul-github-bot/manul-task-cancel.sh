#!/usr/bin/env bash
# Cancel every active Manul task scoped to one repository/issue and prevent
# future poll cycles from recreating work for the same target.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)"
DB=""
RUNTIME_DIR=""
REPO=""
ISSUE=""
COMMENT_ID=""
ACTOR=""

while (($#)); do
  case "$1" in
    --db) DB="${2:-}"; shift 2 ;;
    --runtime-dir) RUNTIME_DIR="${2:-}"; shift 2 ;;
    --repo) REPO="${2:-}"; shift 2 ;;
    --issue) ISSUE="${2:-}"; shift 2 ;;
    --comment-id) COMMENT_ID="${2:-}"; shift 2 ;;
    --actor) ACTOR="${2:-}"; shift 2 ;;
    *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done

[[ "$REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { echo "ERROR: invalid repository" >&2; exit 2; }
[[ "$ISSUE" =~ ^[1-9][0-9]*$ ]] || { echo "ERROR: issue must be a positive issue/PR number" >&2; exit 2; }
[ -n "$COMMENT_ID" ] || { echo "ERROR: missing source comment id" >&2; exit 2; }
[ -n "$DB" ] || { echo "ERROR: missing database path" >&2; exit 2; }
[ -n "$RUNTIME_DIR" ] || RUNTIME_DIR="${MANUL_DIR:-${MANUL_RUNTIME_DIR:-$HOME/.manul}}"
export MANUL_DIR="$RUNTIME_DIR"
source "$SCRIPT_DIR/manul-paths.sh"

sql_escape() { printf '%s' "${1:-}" | sed "s/'/''/g"; }
safe_repo="$(sql_escape "${REPO,,}")"
safe_comment="$(sql_escape "$COMMENT_ID")"
safe_actor="$(sql_escape "$ACTOR")"

mkdir -p "$(dirname -- "$DB")" "$MANUL_TASKS_DIR"
# The tombstone and task-state transition are committed together. A concurrent
# poller either enqueues before this transaction (and is cancelled here), or
# sees the tombstone and refuses to enqueue afterward.
task_ids="$(sqlite3 -bail "$DB" <<SQL
.timeout 5000
PRAGMA busy_timeout=5000;
BEGIN IMMEDIATE;
CREATE TABLE IF NOT EXISTS task_cancellations (
  repository TEXT NOT NULL,
  issueNumber INTEGER NOT NULL,
  sourceCommentId TEXT NOT NULL,
  actor TEXT,
  cancelledAt TEXT NOT NULL DEFAULT (datetime('now')),
  PRIMARY KEY(repository, issueNumber)
);
CREATE UNIQUE INDEX IF NOT EXISTS idx_task_cancellations_repo_issue
  ON task_cancellations(lower(repository), issueNumber);
CREATE TABLE IF NOT EXISTS manul_control_commands (
  commentId TEXT PRIMARY KEY,
  repository TEXT NOT NULL,
  issueNumber INTEGER NOT NULL,
  command TEXT NOT NULL,
  actor TEXT,
  status TEXT NOT NULL,
  createdAt TEXT NOT NULL DEFAULT (datetime('now'))
);
INSERT OR IGNORE INTO manul_control_commands(commentId, repository, issueNumber, command, actor, status)
VALUES('$safe_comment', '$safe_repo', $ISSUE, 'cancel', '$safe_actor', 'accepted');
CREATE TRIGGER IF NOT EXISTS prevent_enqueue_cancelled_issue
BEFORE INSERT ON processed_comments
FOR EACH ROW
WHEN NEW.issueNumber > 0 AND EXISTS (
  SELECT 1 FROM task_cancellations
  WHERE lower(repository)=lower(NEW.repository) AND issueNumber=NEW.issueNumber
)
BEGIN
  SELECT RAISE(IGNORE);
END;
INSERT OR IGNORE INTO task_cancellations(repository, issueNumber, sourceCommentId, actor)
VALUES('$safe_repo', $ISSUE, '$safe_comment', '$safe_actor');
SELECT commentId
FROM processed_comments
WHERE lower(repository)=lower('$safe_repo')
  AND issueNumber=$ISSUE
  AND status IN ('queued','running','blocked_user','waiting_children','delivery_pending','cancelled')
ORDER BY rowid;
UPDATE processed_comments
SET status='cancelled',
    processedAt=datetime('now'),
    heartbeatAt=NULL,
    leaseExpiresAt=NULL,
    workerPid=NULL,
    claimToken=NULL,
    agentStartedAt=NULL,
    nextAttemptAt=NULL
WHERE lower(repository)=lower('$safe_repo')
  AND issueNumber=$ISSUE
  AND status IN ('queued','running','blocked_user','waiting_children','delivery_pending');
COMMIT;
SQL
)"

process_group_has_live_members() {
  local target_pgid="$1"
  ps -eo pgid=,stat= 2>/dev/null | awk -v target="$target_pgid" '
    $1 == target && $2 !~ /^[ZX]/ { found=1 }
    END { exit(found ? 0 : 1) }
  '
}

stopped_groups=0
for task_id in $task_ids; do
  [ -n "$task_id" ] || continue
  pid_file="$(manul_task_file_path "$MANUL_TASKS_DIR" "$task_id" "runtime.pid")"
  [ -f "$pid_file" ] || continue

  record="$(cat "$pid_file" 2>/dev/null || true)"
  IFS='|' read -r pid pgid started <<<"$record"
  [[ "${pid:-}" =~ ^[0-9]+$ ]] && [ "$pid" -gt 1 ] || continue
  [[ "${pgid:-}" =~ ^[0-9]+$ ]] && [ "$pgid" -gt 1 ] || continue
  [ "$pgid" = "$pid" ] || continue
  [ -n "${started:-}" ] || continue

  current_pgid="$(ps -o pgid= -p "$pid" 2>/dev/null | tr -d '[:space:]' || true)"
  current_started="$(ps -o lstart= -p "$pid" 2>/dev/null | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//' || true)"
  # Only signal a process group whose leader, PGID and start timestamp still
  # match the exact record written by ProcessRunner. Never use pkill -f.
  [ "$current_pgid" = "$pgid" ] && [ "$current_started" = "$started" ] || continue

  if kill -TERM -- "-$pgid" 2>/dev/null; then
    for _ in {1..30}; do
      process_group_has_live_members "$pgid" || break
      sleep 0.1
    done
    if process_group_has_live_members "$pgid"; then
      kill -KILL -- "-$pgid" 2>/dev/null || true
      sleep 0.1
    fi
    if ! process_group_has_live_members "$pgid"; then
      stopped_groups=$((stopped_groups + 1))
      [ "$(cat "$pid_file" 2>/dev/null || true)" != "$record" ] || rm -f -- "$pid_file"
    else
      echo "WARN: runtime process group $pgid for task $task_id still exists after TERM/KILL" >&2
    fi
  fi
done

active_count="$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE lower(repository)=lower('$safe_repo') AND issueNumber=$ISSUE AND status='cancelled';" 2>/dev/null || echo 0)"
printf 'cancelled issue %s#%s: %s task(s), stopped %s runtime process group(s)\n' "$REPO" "$ISSUE" "${active_count:-0}" "$stopped_groups"
