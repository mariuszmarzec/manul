#!/usr/bin/env bash
# manul-task-remove.sh — safely remove one inactive task from the local queue.
set -euo pipefail

MANUL_DIR="${MANUL_DIR:-$HOME/.manul}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/manul-paths.sh"
DB="${DB:-$MANUL_DB}"

usage() {
  cat <<'EOF'
Usage:
  manul-task-remove.sh TASK_ID                 # preview only
  manul-task-remove.sh TASK_ID --execute       # backup, confirm, then remove

Only terminal tasks (completed, failed, stale, killed) can be removed.
Active tasks, including delivery_pending, are deliberately rejected.
The lifecycle event ledger is retained and records TASK_PURGED.
EOF
}

TASK_ID=""
EXECUTE=false
while (($#)); do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --execute) EXECUTE=true; shift ;;
    --*) echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    *) [[ -z "$TASK_ID" ]] || { echo "Only one TASK_ID may be supplied" >&2; exit 2; }; TASK_ID="$1"; shift ;;
  esac
done
[[ -n "$TASK_ID" ]] || { usage >&2; exit 2; }
[[ -s "$DB" ]] || { echo "Manul database not found: $DB" >&2; exit 1; }
command -v sqlite3 >/dev/null 2>&1 || { echo "sqlite3 is required" >&2; exit 1; }

sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
SAFE_ID="$(sql_escape "$TASK_ID")"
TASK_ROW="$(sqlite3 -readonly -separator $'\t' "$DB" "SELECT status, COALESCE(repository,''), COALESCE(issueNumber,''), COALESCE(parentTaskId,'') FROM processed_comments WHERE commentId='$SAFE_ID' LIMIT 1;")"
[[ -n "$TASK_ROW" ]] || { echo "Task not found: $TASK_ID" >&2; exit 1; }
IFS=$'\t' read -r STATUS REPOSITORY ISSUE PARENT <<< "$TASK_ROW"

case "$STATUS" in
  completed|failed|stale|killed) ;;
  *) echo "Refusing to remove task '$TASK_ID' with status '$STATUS'. Active states (including delivery_pending) must be resolved first." >&2; exit 1 ;;
esac

CHILD_COUNT="$(sqlite3 -readonly "$DB" "SELECT COUNT(*) FROM processed_comments WHERE parentTaskId='$SAFE_ID';")"
if [[ "$CHILD_COUNT" != "0" ]]; then
  echo "Refusing to remove parent task '$TASK_ID': it still has $CHILD_COUNT child task(s)." >&2
  exit 1
fi

printf 'Task:       %s\nStatus:     %s\nRepository: %s\nIssue:      %s\nParent:     %s\n' "$TASK_ID" "$STATUS" "${REPOSITORY:--}" "${ISSUE:--}" "${PARENT:--}"
printf 'Todo outbox rows to remove: '
sqlite3 -readonly "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='manul_todo_result_outbox';" | grep -qx 1 \
  && sqlite3 -readonly "$DB" "SELECT COUNT(*) FROM manul_todo_result_outbox WHERE taskId='$SAFE_ID';" \
  || echo 0

if [[ "$EXECUTE" != true ]]; then
  echo "Preview only. Re-run with --execute to remove this task."
  exit 0
fi

[[ -t 0 ]] || { echo "Interactive confirmation is required; run this command in a terminal." >&2; exit 2; }
read -r -p "Type exactly 'DELETE TASK $TASK_ID' to continue: " CONFIRM
[[ "$CONFIRM" == "DELETE TASK $TASK_ID" ]] || { echo "Confirmation did not match; nothing changed."; exit 1; }

mkdir -p "$MANUL_DIR/state/backups"
STAMP="$(date -u '+%Y%m%dT%H%M%S%N')"
BACKUP="$MANUL_DIR/state/backups/manul-before-task-remove-$STAMP.db"
sqlite3 "$DB" ".timeout 10000" ".backup '$BACKUP'"
[[ "$(sqlite3 "$BACKUP" 'PRAGMA integrity_check;')" == "ok" ]] || { rm -f "$BACKUP"; echo "Backup integrity check failed; nothing changed." >&2; exit 1; }
chmod 600 "$BACKUP"

# The BEFORE DELETE trigger appends TASK_PURGED to task_events. Keep that
# audit trail, but remove pending/delivered Todo result payloads for this task.
OUTBOX_EXISTS="$(sqlite3 -readonly "$DB" "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='manul_todo_result_outbox';")"
if [[ "$OUTBOX_EXISTS" == "1" ]]; then
  DELETE_OUTBOX_SQL="DELETE FROM manul_todo_result_outbox WHERE taskId='$SAFE_ID' AND EXISTS (SELECT 1 FROM processed_comments WHERE commentId='$SAFE_ID' AND status IN ('completed','failed','stale','killed'));"
else
  DELETE_OUTBOX_SQL=""
fi
CHANGES="$(sqlite3 -bail "$DB" <<SQL
.timeout 10000
BEGIN IMMEDIATE;
$DELETE_OUTBOX_SQL
DELETE FROM processed_comments
WHERE commentId='$SAFE_ID' AND status IN ('completed','failed','stale','killed');
SELECT changes();
COMMIT;
SQL
)"
if [[ "$CHANGES" != "1" ]]; then
  echo "Task changed or is no longer removable; no task row was deleted. Backup retained at: $BACKUP" >&2
  exit 1
fi

echo "Removed task '$TASK_ID'. Lifecycle history was retained."
echo "Verified backup: $BACKUP"
