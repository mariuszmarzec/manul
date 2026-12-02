#!/bin/bash
# manul-status.sh - Query task status from the Manul queue
#
# Usage:
#   manul-status.sh [OPTIONS] [TASK_ID]
#
# Options:
#   --task ID        Task/comment ID to query (required if no positional arg)
#   --json           Output JSON format
#   --list           Compact list of active tasks plus recent terminal tasks
#   --wide           Show the full diagnostic table with all columns (use with --list)
#   --history        List terminal task history retained for the longer window
#   --events          Show durable SQLite task lifecycle events (optionally with --task ID)
#   --repo REPO       Filter lifecycle events by repository (use with --events)
#   --event-type TYPE Filter lifecycle events by exact event type
#   --event-since D   Inclusive lifecycle event start time (ISO-8601; date-only is UTC midnight)
#   --event-until D   Inclusive lifecycle event end time (ISO-8601; date-only is UTC midnight)
#   --limit N         Maximum lifecycle events to show (default: 100; max: 1000)
#   --status S       Filter by status (queued, running, waiting_children, blocked_user, delivery_pending, completed, failed, stale)
#   --log            Show daemon.log instead of task status
#   --tail N         Number of log lines to show (default: 100)
#   --tail=N         Same as --tail N
#   --feedback       Generate a read-only post-update feedback report
#   --out PATH       Report output path (default: timestamped file in current directory)
#   --no-llm         Skip the read-only LLM investigation
#   --update-id ID   Generate feedback for a specific deployment
#   --since DATE    Override the feedback window start (ISO-8601; date-only means 00:00 UTC)
#   --until DATE    Set the feedback window end (ISO-8601; date-only means 00:00 UTC)
#
# Returns:
#   JSON with task details or list of tasks
#   Exit code 0 on success, 1 on failure
#
# Examples:
#   manul-status.sh cli-abc123
#   manul-status.sh --task cli-abc123 --json
#   manul-status.sh --list --status queued
#   manul-status.sh --list --json
#   manul-status.sh --history --json
#   manul-status.sh --events --task cli-abc123
#   manul-status.sh --events --repo owner/repo --event-type TASK_FAILED --json
#   manul-status.sh --events --event-since 2026-12-01 --event-until 2026-12-02 --limit 250
#   manul-status.sh --log --tail=200
#
# JSON Output Schema:
#   {
#     "taskId": "string",
#     "conversationId": "string",
#     "status": "queued|running|waiting_children|blocked_user|delivery_pending|completed|failed|stale",
#     "repo": "string",
#     "issue": number,
#     "attempts": number,
#     "preExecutionFailures": number,
#     "agentStartedAt": "ISO8601|null",
#     "createdAt": "ISO8601",
#     "startedAt": "ISO8601|null",
#     "completedAt": "ISO8601|null",
#     "workerId": "number|null",
#     "workspaceId": "string|null",
#     "nextAttemptAt": "ISO8601|null",
#     "prompt": "string"
#   }

set -euo pipefail

# Configuration
MANUL_DIR="${MANUL_DIR:-$HOME/.manul}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
source "$SCRIPT_DIR/manul-paths.sh"
DB="${DB:-$MANUL_DB}"
OUTPUT_FORMAT="text"
LIST_MODE=false
FILTER_STATUS=""
TASK_ID=""
LOG_MODE=false
HISTORY_MODE=false
WIDE_MODE=false
LOG_TAIL=100
FEEDBACK_MODE=false
FEEDBACK_OUT=""
FEEDBACK_NO_LLM=false
FEEDBACK_UPDATE_ID=""
FEEDBACK_SINCE=""
FEEDBACK_UNTIL=""
FEEDBACK_OPTION_USED=false
EVENT_MODE=false
EVENT_OPTION_USED=false
EVENT_REPO=""
EVENT_TYPE=""
EVENT_SINCE=""
EVENT_UNTIL=""
EVENT_LIMIT=100

TASK_RETENTION_DEFAULT_LIST_DAYS=7
TASK_RETENTION_DEFAULT_HISTORY_DAYS=14
TASK_LIST_RETENTION_DAYS="$TASK_RETENTION_DEFAULT_LIST_DAYS"
TASK_HISTORY_RETENTION_DAYS="$TASK_RETENTION_DEFAULT_HISTORY_DAYS"

# Parse arguments
while [[ $# -gt 0 ]]; do
  case $1 in
    --task)
      [ $# -ge 2 ] || { echo "Error: --task requires an ID" >&2; exit 1; }
      TASK_ID="$2"; shift 2 ;;
    --json) OUTPUT_FORMAT="json"; shift ;;
    --list) LIST_MODE=true; shift ;;
    --wide) WIDE_MODE=true; shift ;;
    --feedback) FEEDBACK_MODE=true; shift ;;
    --out)
      [ $# -ge 2 ] || { echo "Error: --out requires a path" >&2; exit 1; }
      FEEDBACK_OUT="$2"; FEEDBACK_OPTION_USED=true; shift 2 ;;
    --out=*) FEEDBACK_OUT="${1#--out=}"; FEEDBACK_OPTION_USED=true; shift ;;
    --no-llm) FEEDBACK_NO_LLM=true; FEEDBACK_OPTION_USED=true; shift ;;
    --update-id)
      [ $# -ge 2 ] || { echo "Error: --update-id requires an ID" >&2; exit 1; }
      FEEDBACK_UPDATE_ID="$2"; FEEDBACK_OPTION_USED=true; shift 2 ;;
    --since)
      [ $# -ge 2 ] || { echo "Error: --since requires a date or timestamp" >&2; exit 1; }
      FEEDBACK_SINCE="$2"; FEEDBACK_OPTION_USED=true; shift 2 ;;
    --since=*) FEEDBACK_SINCE="${1#--since=}"; FEEDBACK_OPTION_USED=true; shift ;;
    --until)
      [ $# -ge 2 ] || { echo "Error: --until requires a date or timestamp" >&2; exit 1; }
      FEEDBACK_UNTIL="$2"; FEEDBACK_OPTION_USED=true; shift 2 ;;
    --until=*) FEEDBACK_UNTIL="${1#--until=}"; FEEDBACK_OPTION_USED=true; shift ;;
    --history) HISTORY_MODE=true; LIST_MODE=true; shift ;;
    --events) EVENT_MODE=true; shift ;;
    --repo)
      [ $# -ge 2 ] || { echo "Error: --repo requires a repository (owner/name)" >&2; exit 1; }
      EVENT_REPO="$2"; EVENT_OPTION_USED=true; shift 2 ;;
    --repo=*) EVENT_REPO="${1#--repo=}"; EVENT_OPTION_USED=true; shift ;;
    --event-type)
      [ $# -ge 2 ] || { echo "Error: --event-type requires a value" >&2; exit 1; }
      EVENT_TYPE="$2"; EVENT_OPTION_USED=true; shift 2 ;;
    --event-type=*) EVENT_TYPE="${1#--event-type=}"; EVENT_OPTION_USED=true; shift ;;
    --event-since)
      [ $# -ge 2 ] || { echo "Error: --event-since requires a date or timestamp" >&2; exit 1; }
      EVENT_SINCE="$2"; EVENT_OPTION_USED=true; shift 2 ;;
    --event-since=*) EVENT_SINCE="${1#--event-since=}"; EVENT_OPTION_USED=true; shift ;;
    --event-until)
      [ $# -ge 2 ] || { echo "Error: --event-until requires a date or timestamp" >&2; exit 1; }
      EVENT_UNTIL="$2"; EVENT_OPTION_USED=true; shift 2 ;;
    --event-until=*) EVENT_UNTIL="${1#--event-until=}"; EVENT_OPTION_USED=true; shift ;;
    --limit)
      [ $# -ge 2 ] || { echo "Error: --limit requires a number" >&2; exit 1; }
      EVENT_LIMIT="$2"; EVENT_OPTION_USED=true; shift 2 ;;
    --limit=*) EVENT_LIMIT="${1#--limit=}"; EVENT_OPTION_USED=true; shift ;;
    --status)
      [ $# -ge 2 ] || { echo "Error: --status requires a value" >&2; exit 1; }
      FILTER_STATUS="$2"; shift 2 ;;
    --log) LOG_MODE=true; shift ;;
    --tail)
      [ $# -ge 2 ] || { echo "Error: --tail requires a number" >&2; exit 1; }
      LOG_TAIL="$2"; shift 2 ;;
    --tail=*) LOG_TAIL="${1#--tail=}"; shift ;;
    -*) echo "Unknown option: $1" >&2; exit 1 ;;
    *) TASK_ID="$1"; shift ;;
  esac
done

if ! [[ "$LOG_TAIL" =~ ^[0-9]+$ ]] || [ "$LOG_TAIL" -lt 1 ]; then
  echo "Error: --tail must be a positive integer" >&2
  exit 1
fi

if [ "$FEEDBACK_MODE" = true ]; then
  if [ "$LIST_MODE" = true ] || [ "$LOG_MODE" = true ] || [ "$HISTORY_MODE" = true ] || [ "$WIDE_MODE" = true ] || [ "$EVENT_MODE" = true ] || [ "$EVENT_OPTION_USED" = true ] || [ -n "$TASK_ID" ] || [ -n "$FILTER_STATUS" ] || [ "$OUTPUT_FORMAT" != "text" ]; then
    echo "Error: --feedback cannot be combined with task, list, log, status, history, wide, or JSON output options" >&2
    exit 2
  fi
  [ -f "$SCRIPT_DIR/manul-feedback.py" ] || {
    echo "Error: manul-feedback.py is missing from the runtime; run manul --update" >&2
    exit 1
  }
  command -v python3 >/dev/null 2>&1 || {
    echo "Error: python3 is required for feedback reports" >&2
    exit 1
  }
  FEEDBACK_ARGS=(--db "$DB" --runtime-dir "$MANUL_DIR")
  [ -n "$FEEDBACK_OUT" ] && FEEDBACK_ARGS+=(--out "$FEEDBACK_OUT")
  [ "$FEEDBACK_NO_LLM" = true ] && FEEDBACK_ARGS+=(--no-llm)
  [ -n "$FEEDBACK_UPDATE_ID" ] && FEEDBACK_ARGS+=(--update-id "$FEEDBACK_UPDATE_ID")
  [ -n "$FEEDBACK_SINCE" ] && FEEDBACK_ARGS+=(--since "$FEEDBACK_SINCE")
  [ -n "$FEEDBACK_UNTIL" ] && FEEDBACK_ARGS+=(--until "$FEEDBACK_UNTIL")
  exec python3 "$SCRIPT_DIR/manul-feedback.py" "${FEEDBACK_ARGS[@]}"
fi

if [ "$EVENT_MODE" = true ]; then
  if [ "$LIST_MODE" = true ] || [ "$LOG_MODE" = true ] || [ "$HISTORY_MODE" = true ] ||
     [ "$WIDE_MODE" = true ] || [ -n "$FILTER_STATUS" ] || [ "$FEEDBACK_OPTION_USED" = true ]; then
    echo "Error: --events cannot be combined with list, log, status, history, wide, or feedback options" >&2
    exit 2
  fi
  if ! [[ "$EVENT_LIMIT" =~ ^[0-9]+$ ]] || [ "$EVENT_LIMIT" -lt 1 ] || [ "$EVENT_LIMIT" -gt 1000 ]; then
    echo "Error: --limit must be an integer between 1 and 1000" >&2
    exit 2
  fi
elif [ "$EVENT_OPTION_USED" = true ]; then
  echo "Error: --repo, --event-type, --event-since, --event-until, and --limit require --events" >&2
  exit 2
fi

if [ "$FEEDBACK_OPTION_USED" = true ]; then
  echo "Error: --out, --no-llm, --update-id, --since, and --until require --feedback" >&2
  exit 2
fi

if [ "$LOG_MODE" = true ]; then
  LOG_FILE="$MANUL_LOG_DIR/daemon.log"
  if [ ! -f "$LOG_FILE" ]; then
    echo "Error: Manul daemon log not found at $LOG_FILE" >&2
    exit 1
  fi
  tail -n "$LOG_TAIL" "$LOG_FILE"
  exit 0
fi

# Ensure database exists
# Status is a read-only operation. Refuse missing/empty files before
# invoking sqlite3, and use SQLite's read-only mode below so diagnostics can
# never create or mutate the queue database.
if [ ! -s "$DB" ]; then
  echo "Error: Manul database not found or empty at $DB" >&2
  exit 1
fi

# Escape strings for SQL
sql_escape() {
  printf '%s' "$1" | sed "s/'/''/g"
}

if [ "$EVENT_MODE" = true ]; then
  command -v jq >/dev/null 2>&1 || {
    echo "Error: jq is required for lifecycle event output" >&2
    exit 1
  }

  EVENT_TABLE_EXISTS="$(sqlite3 -readonly "$DB" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='task_events' LIMIT 1;" 2>/dev/null || true)"
  if [ "$EVENT_TABLE_EXISTS" != "1" ]; then
    echo "Error: task lifecycle history is not installed in this database; update and start Manul to apply the event-store migration" >&2
    exit 1
  fi

  WHERE_CLAUSE="WHERE 1=1"
  [ -n "$TASK_ID" ] && WHERE_CLAUSE="$WHERE_CLAUSE AND taskId='$(sql_escape "$TASK_ID")'"
  [ -n "$EVENT_REPO" ] && WHERE_CLAUSE="$WHERE_CLAUSE AND repository='$(sql_escape "$EVENT_REPO")'"
  [ -n "$EVENT_TYPE" ] && WHERE_CLAUSE="$WHERE_CLAUSE AND eventType='$(sql_escape "$EVENT_TYPE")'"

  if [ -n "$EVENT_SINCE" ]; then
    ESCAPED_EVENT_SINCE="$(sql_escape "$EVENT_SINCE")"
    EVENT_SINCE_VALID="$(sqlite3 -readonly "$DB" "SELECT CASE WHEN julianday('$ESCAPED_EVENT_SINCE') IS NULL THEN 0 ELSE 1 END;" 2>/dev/null || echo 0)"
    if [ "$EVENT_SINCE_VALID" != "1" ]; then
      echo "Error: --event-since must be a valid ISO-8601 date or timestamp" >&2
      exit 2
    fi
    WHERE_CLAUSE="$WHERE_CLAUSE AND julianday(occurredAt) >= julianday('$ESCAPED_EVENT_SINCE')"
  fi

  if [ -n "$EVENT_UNTIL" ]; then
    ESCAPED_EVENT_UNTIL="$(sql_escape "$EVENT_UNTIL")"
    EVENT_UNTIL_VALID="$(sqlite3 -readonly "$DB" "SELECT CASE WHEN julianday('$ESCAPED_EVENT_UNTIL') IS NULL THEN 0 ELSE 1 END;" 2>/dev/null || echo 0)"
    if [ "$EVENT_UNTIL_VALID" != "1" ]; then
      echo "Error: --event-until must be a valid ISO-8601 date or timestamp" >&2
      exit 2
    fi
    WHERE_CLAUSE="$WHERE_CLAUSE AND julianday(occurredAt) <= julianday('$ESCAPED_EVENT_UNTIL')"
  fi

  if [ -n "$EVENT_SINCE" ] && [ -n "$EVENT_UNTIL" ]; then
    EVENT_WINDOW_INVALID="$(sqlite3 -readonly "$DB" "SELECT CASE WHEN julianday('$(sql_escape "$EVENT_SINCE")') > julianday('$(sql_escape "$EVENT_UNTIL")') THEN 1 ELSE 0 END;" 2>/dev/null || echo 1)"
    if [ "$EVENT_WINDOW_INVALID" = "1" ]; then
      echo "Error: --event-until must be at or after --event-since" >&2
      exit 2
    fi
  fi

  EVENT_SQL="
    SELECT eventId, taskId, repository, issueNumber, conversationId, parentTaskId,
           eventType, fromStatus, toStatus, occurredAt, attempts, action, agent,
           taskSourceType, taskSourceId, eventSource
    FROM (
      SELECT eventId, taskId, repository, issueNumber, conversationId, parentTaskId,
             eventType, fromStatus, toStatus, occurredAt, attempts, action, agent,
             taskSourceType, taskSourceId, eventSource
      FROM task_events
      $WHERE_CLAUSE
      ORDER BY occurredAt DESC, eventId DESC
      LIMIT $EVENT_LIMIT
    )
    ORDER BY occurredAt ASC, eventId ASC;
  "
  EVENT_RESULTS="$(sqlite3 -readonly -json "$DB" "$EVENT_SQL" 2>/dev/null)" || {
    echo "Error: Failed to query task lifecycle history" >&2
    exit 1
  }

  EVENT_COUNT="$(printf '%s' "$EVENT_RESULTS" | jq 'length')"
  if [ "$OUTPUT_FORMAT" = "json" ]; then
    if [ -n "$EVENT_RESULTS" ]; then
      printf '%s\n' "$EVENT_RESULTS" | jq .
    else
      echo "[]"
    fi
  elif [ "$EVENT_COUNT" -eq 0 ]; then
    echo "No task lifecycle events found"
  else
    printf 'Task lifecycle events: %s (showing up to %s)\n' "$EVENT_COUNT" "$EVENT_LIMIT"
    printf '%-20s %-32s %-28s %-24s %-7s %s\n' "TIME (UTC)" "TASK" "EVENT" "TRANSITION" "ATTEMPT" "REPOSITORY"
    printf '%s\n' "$(printf '%s' "$EVENT_RESULTS" | jq -r '.[] | [.occurredAt, .taskId, .eventType, ((.fromStatus // "—") + " -> " + (.toStatus // "—")), (if .attempts == null then "—" else (.attempts | tostring) end), ((.repository // "") + (if .issueNumber == null then "" else "#" + (.issueNumber | tostring) end))] | @tsv')" |
      while IFS=  local column="$1"
  sqlite3 -readonly "$DB" "PRAGMA table_info(processed_comments);" 2>/dev/null |
    awk -F'|' -v column="$column" '$2 == column { found=1 } END { exit !found }'
}

# Older databases may not have recovery diagnostics yet. Render safe defaults
# until the daemon's normal schema migration adds these columns.
PRE_EXECUTION_FAILURES_SQL="0"
AGENT_STARTED_AT_SQL="''"
if db_has_column preExecutionFailures; then
  PRE_EXECUTION_FAILURES_SQL="COALESCE(preExecutionFailures,0)"
fi
if db_has_column agentStartedAt; then
  AGENT_STARTED_AT_SQL="COALESCE(agentStartedAt,'')"
fi

task_source_label() {
  case "$1" in
    github_issues) printf 'GitHub' ;;
    jira_tasks) printf 'Jira' ;;
    todo_local_mcp) printf 'Todo Local' ;;
    todo_remote_mcp) printf 'Todo Remote' ;;
    "") printf 'CLI / Manual' ;;
    *) printf '%s' "$1" ;;
  esac
}

task_source_record_id() {
  local source_type="$1" source_id="$2"
  case "$source_type" in
    todo_local_mcp|todo_remote_mcp)
      # The stored identity is "<root task id>@<structural fingerprint>".
      # The CLI shows the stable provider task ID, not the internal fingerprint.
      printf '%s' "$source_id" | cut -d'@' -f1
      ;;
    *)
      printf '%s' "$source_id"
      ;;
  esac
}
load_task_retention() {
  local list_days history_days
  list_days="$(jq -r '.retention.listDays // empty' "$MANUL_DIR/config.json" 2>/dev/null || true)"
  history_days="$(jq -r '.retention.historyDays // empty' "$MANUL_DIR/config.json" 2>/dev/null || true)"

  if ! [[ "$list_days" =~ ^[0-9]+$ ]] || [ "$list_days" -lt 1 ] || \
     ! [[ "$history_days" =~ ^[0-9]+$ ]] || [ "$history_days" -lt 1 ] || \
     [ "$history_days" -lt $((list_days * 2)) ]; then
    TASK_LIST_RETENTION_DAYS="$TASK_RETENTION_DEFAULT_LIST_DAYS"
    TASK_HISTORY_RETENTION_DAYS="$TASK_RETENTION_DEFAULT_HISTORY_DAYS"
  else
    TASK_LIST_RETENTION_DAYS="$list_days"
    TASK_HISTORY_RETENTION_DAYS="$history_days"
  fi
}


if [ "$LIST_MODE" = true ]; then
  # List mode: query multiple tasks
  # Active tasks are always shown, including waiting_children and blocked_user tasks. Terminal tasks
  # are limited by the configured retention window. --history uses the longer window.
  load_task_retention
  local_retention_days="$TASK_LIST_RETENTION_DAYS"
  if [ "$HISTORY_MODE" = true ]; then
    local_retention_days="$TASK_HISTORY_RETENTION_DAYS"
  fi

  if [ -n "$FILTER_STATUS" ]; then
    if [ "$FILTER_STATUS" = "queued" ] || [ "$FILTER_STATUS" = "running" ] || [ "$FILTER_STATUS" = "waiting_children" ] || [ "$FILTER_STATUS" = "blocked_user" ] || [ "$FILTER_STATUS" = "delivery_pending" ]; then
      WHERE_CLAUSE="WHERE status='$(sql_escape "$FILTER_STATUS")'"
    else
      WHERE_CLAUSE="WHERE status='$(sql_escape "$FILTER_STATUS")' AND COALESCE(processedAt, createdAt) >= datetime('now', '-$local_retention_days days')"
    fi
  elif [ "$HISTORY_MODE" = true ]; then
    WHERE_CLAUSE="WHERE status IN ('completed', 'failed', 'stale') AND COALESCE(processedAt, createdAt) >= datetime('now', '-$local_retention_days days')"
  else
    WHERE_CLAUSE="WHERE (status IN ('queued', 'running', 'waiting_children', 'blocked_user', 'delivery_pending') OR (status IN ('completed', 'failed', 'stale') AND COALESCE(processedAt, createdAt) >= datetime('now', '-$local_retention_days days')))"
  fi

  # Source columns were added with task-source support. Keep status readable
  # against an older DB that has not yet gone through the normal migration.
  SOURCE_TYPE_SQL="''"
  SOURCE_ID_SQL="''"
  if db_has_column taskSourceType; then
    SOURCE_TYPE_SQL="COALESCE(taskSourceType,'')"
  fi
  if db_has_column taskSourceId; then
    SOURCE_ID_SQL="COALESCE(taskSourceId,'')"
  fi

  RESULTS="$(sqlite3 -readonly "$DB" "
    SELECT commentId, repository, issueNumber, status, conversationId,
           attempts, $PRE_EXECUTION_FAILURES_SQL AS preExecutionFailures,
           $AGENT_STARTED_AT_SQL AS agentStartedAt,
           createdAt, processedAt, workerPid, workspaceId, nextAttemptAt,
           $SOURCE_TYPE_SQL AS taskSourceType, $SOURCE_ID_SQL AS taskSourceId
    FROM processed_comments $WHERE_CLAUSE
    ORDER BY createdAt DESC
    LIMIT 100;
  " 2>/dev/null)" || {
    echo "Error: Failed to query task status" >&2
    exit 1
  }

  if [ -z "$RESULTS" ]; then
    if [ "$OUTPUT_FORMAT" = "json" ]; then
      echo "[]"
    else
      echo "No tasks found"
    fi
    exit 0
  fi

  if [ "$OUTPUT_FORMAT" = "json" ]; then
    echo "["
    FIRST=true
    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      if [ "$FIRST" = true ]; then
        FIRST=false
      else
        printf ',\n'
      fi

      source_name="$(task_source_label "$task_source_type")"
      source_record_id="$(task_source_record_id "$task_source_type" "$task_source_id")"
      json_object="$(jq -cn \
        --arg taskId "$tid" \
        --arg repo "$repo" \
        --arg issue "$issue" \
        --arg status "$status" \
        --arg conversationId "$conv" \
        --arg attempts "$attempts" \
        --arg preExecutionFailures "$pre_execution_failures" \
        --arg agentStartedAt "$agent_started_at" \
        --arg createdAt "$created" \
        --arg startedAt "$started" \
        --arg workerId "$worker" \
        --arg workspaceId "$ws" \
        --arg nextAttemptAt "$next" \
        --arg taskSourceType "$task_source_type" \
        --arg taskSourceId "$task_source_id" \
        --arg source "$source_name" \
        --arg sourceId "$source_record_id" \
        '{
          taskId: $taskId,
          repo: $repo,
          issue: ($issue | tonumber),
          status: $status,
          conversationId: $conversationId,
          attempts: ($attempts | tonumber),
          preExecutionFailures: ($preExecutionFailures | tonumber),
          agentStartedAt: (if $agentStartedAt == "" then null else $agentStartedAt end),
          createdAt: $createdAt,
          startedAt: (if $startedAt == "" then null else $startedAt end),
          workerId: (if $workerId == "" then null else ($workerId | tonumber) end),
          workspaceId: (if $workspaceId == "" then null else $workspaceId end),
          nextAttemptAt: (if $nextAttemptAt == "" then null else $nextAttemptAt end),
          source: $source,
          sourceId: (if $sourceId == "" then null else $sourceId end),
          taskSourceType: (if $taskSourceType == "" then null else $taskSourceType end),
          taskSourceId: (if $taskSourceId == "" then null else $taskSourceId end)
        }')"
      printf '  %s' "$json_object"
    done <<< "$RESULTS"
    printf '\n]\n'
  elif [ "$WIDE_MODE" = true ]; then
    # Calculate widths from all rendered values. printf field widths are minimums,
    # not maximums, so fixed widths let long task IDs/repository names shift columns.
    header_task_id="TASK_ID"
    header_repo_issue="REPO#ISSUE"
    header_source="SOURCE"
    header_source_id="SOURCE_ID"
    header_status="STATUS"
    header_attempts="ATTEMPTS"
    header_pre_execution_failures="PRE-EXEC"
    header_agent_started_at="AGENT-STARTED"
    header_created="CREATED"

    task_id_width=${#header_task_id}
    repo_issue_width=${#header_repo_issue}
    source_width=${#header_source}
    source_id_width=${#header_source_id}
    status_width=${#header_status}
    attempts_width=${#header_attempts}
    pre_execution_failures_width=${#header_pre_execution_failures}
    agent_started_at_width=${#header_agent_started_at}
    created_width=${#header_created}

    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      source_name="$(task_source_label "$task_source_type")"
      source_record_id="$(task_source_record_id "$task_source_type" "$task_source_id")"
      repo_reference="$repo"
      if [ "$issue" != "0" ]; then
        repo_reference="$repo#$issue"
      fi

      [ ${#tid} -le "$task_id_width" ] || task_id_width=${#tid}
      [ ${#repo_reference} -le "$repo_issue_width" ] || repo_issue_width=${#repo_reference}
      [ ${#source_name} -le "$source_width" ] || source_width=${#source_name}
      [ ${#source_record_id} -le "$source_id_width" ] || source_id_width=${#source_record_id}
      [ ${#status} -le "$status_width" ] || status_width=${#status}
      [ ${#attempts} -le "$attempts_width" ] || attempts_width=${#attempts}
      [ ${#pre_execution_failures} -le "$pre_execution_failures_width" ] || pre_execution_failures_width=${#pre_execution_failures}
      [ ${#agent_started_at} -le "$agent_started_at_width" ] || agent_started_at_width=${#agent_started_at}
      [ ${#created} -le "$created_width" ] || created_width=${#created}
    done <<< "$RESULTS"

    printf "%-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %s\n" \
      "$task_id_width" "$header_task_id" \
      "$repo_issue_width" "$header_repo_issue" \
      "$source_width" "$header_source" \
      "$source_id_width" "$header_source_id" \
      "$status_width" "$header_status" \
      "$attempts_width" "$header_attempts" \
      "$pre_execution_failures_width" "$header_pre_execution_failures" \
      "$agent_started_at_width" "$header_agent_started_at" "$header_created"
    printf "%s  %s  %s  %s  %s  %s  %s  %s  %s\n" \
      "$(printf '%*s' "$task_id_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$repo_issue_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$source_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$source_id_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$status_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$attempts_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$pre_execution_failures_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$agent_started_at_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$created_width" '' | tr ' ' '-')"

    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      source_name="$(task_source_label "$task_source_type")"
      source_record_id="$(task_source_record_id "$task_source_type" "$task_source_id")"
      repo_reference="$repo"
      if [ "$issue" != "0" ]; then
        repo_reference="$repo#$issue"
      fi
      printf "%-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %s\n" \
        "$task_id_width" "$tid" \
        "$repo_issue_width" "$repo_reference" \
        "$source_width" "$source_name" \
        "$source_id_width" "$source_record_id" \
        "$status_width" "$status" \
        "$attempts_width" "$attempts" \
        "$pre_execution_failures_width" "$pre_execution_failures" \
        "$agent_started_at_width" "$agent_started_at" "$created"
    done <<< "$RESULTS"
  else
    # Compact, terminal-friendly output is the default. Keep every row below
    # 80 columns even when provider IDs or repository names are unusually long.
    compact_value() {
      local value="$1" width="$2"
      if [ "${#value}" -gt "$width" ]; then
        printf '%s~' "${value:0:$((width - 1))}"
      else
        printf '%s' "$value"
      fi
    }

    compact_repo_reference() {
      local value="$1" issue_number="$2"
      if [ "$issue_number" != "0" ]; then
        value="$value#$issue_number"
      fi
      if [ "${#value}" -gt 22 ] && [ "$issue_number" != "0" ]; then
        printf '%s~#%s' "${value:0:17}" "$issue_number"
      else
        compact_value "$value" 22
      fi
    }

    printf '%-6s %-22s %-20s %-4s %-6s %s\n' \
      "STATE" "REPOSITORY#ISSUE" "TASK" "SRC" "INFO" "TIME"

    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      case "$status" in
        completed) short_status="DONE" ;;
        blocked_user) short_status="BLOCKED" ;;
        delivery_pending) short_status="DELIVERY" ;;
        waiting_children) short_status="WAITING" ;;
        queued) short_status="QUEUED" ;;
        running) short_status="RUNNING" ;;
        failed) short_status="FAILED" ;;
        stale) short_status="STALE" ;;
        *) short_status="$status" ;;
      esac

      case "$task_source_type" in
        github_issues) short_source="GH" ;;
        jira_tasks) short_source="JIRA" ;;
        todo_local_mcp) short_source="T-L" ;;
        todo_remote_mcp) short_source="T-R" ;;
        "") short_source="CLI" ;;
        *) short_source="$(compact_value "$task_source_type" 4)" ;;
      esac

      info=""
      if [ "${attempts:-0}" -gt 0 ]; then
        info="a${attempts}"
      fi
      if [ "${pre_execution_failures:-0}" -gt 0 ]; then
        [ -n "$info" ] && info="$info "
        info="${info}p${pre_execution_failures}"
      fi
      [ -n "$info" ] || info="-"

      repo_reference="$(compact_repo_reference "$repo" "$issue")"
      task_reference="$(compact_value "$tid" 20)"
      created_time="${created:11:5}"
      [ -n "$created_time" ] || created_time="-"

      printf '%-6s %-22s %-20s %-4s %-6s %s\n' \
        "$short_status" "$repo_reference" "$task_reference" "$short_source" "$info" "$created_time"
    done <<< "$RESULTS"
  fi
else
  # Single task mode
  if [ -z "$TASK_ID" ]; then
    echo "Error: TASK_ID is required (use --list to see all tasks)" >&2
    exit 1
  fi

  ESCAPED_TASK_ID="$(sql_escape "$TASK_ID")"
  
  RESULT="$(sqlite3 -readonly "$DB" "
    SELECT commentId, repository, issueNumber, status, conversationId,
           parentTaskId, agent, attempts,
           $PRE_EXECUTION_FAILURES_SQL AS preExecutionFailures,
           $AGENT_STARTED_AT_SQL AS agentStartedAt,
           createdAt, processedAt, workerPid, workspaceId, nextAttemptAt, prompt
    FROM processed_comments
    WHERE commentId='$ESCAPED_TASK_ID';
  " 2>/dev/null)" || {
    echo "Error: Failed to query task status" >&2
    exit 1
  }

  if [ -z "$RESULT" ]; then
    if [ "$OUTPUT_FORMAT" = "json" ]; then
      printf '{"error": "Task not found", "taskId": "%s"}\n' "$TASK_ID"
    else
      echo "Error: Task '$TASK_ID' not found" >&2
    fi
    exit 1
  fi

  IFS='|' read -r tid repo issue status conv parent agent attempts pre_execution_failures agent_started_at created started worker ws next prompt <<< "$RESULT"

  if [ "$OUTPUT_FORMAT" = "json" ]; then
    # Build JSON output
    JSON="{\"taskId\": \"$tid\""
    JSON+=", \"conversationId\": \"$conv\""
    JSON+=", \"status\": \"$status\""
    JSON+=", \"repo\": \"$repo\""
    JSON+=", \"issue\": $issue"
    [ -n "$agent" ] && JSON+=", \"agent\": \"$agent\""
    [ -n "$parent" ] && JSON+=", \"parentTaskId\": \"$parent\""
    JSON+=", \"attempts\": ${attempts:-0}"
    JSON+=", \"preExecutionFailures\": ${pre_execution_failures:-0}"
    if [ -n "$agent_started_at" ]; then
      JSON+=", \"agentStartedAt\": \"$agent_started_at\""
    else
      JSON+=", \"agentStartedAt\": null"
    fi
    JSON+=", \"createdAt\": \"$created\""
    
    # Optional fields
    [ -n "$started" ] && JSON+=", \"startedAt\": \"$started\""
    [ -n "$worker" ] && JSON+=", \"workerId\": $worker"
    [ -n "$ws" ] && JSON+=", \"workspaceId\": \"$ws\""
    [ -n "$next" ] && JSON+=", \"nextAttemptAt\": \"$next\""
    [ -n "$prompt" ] && JSON+=", \"prompt\": \"$(echo "$prompt" | sed 's/"/\\"/g')\""
    
    JSON+="}"
    echo "$JSON"
  else
    echo "Task Status:"
    echo "  taskId:         $tid"
    echo "  conversationId: $conv"
    echo "  status:         $status"
    echo "  repo:           $repo#$issue"
    [ -n "$agent" ] && echo "  agent:          $agent"
    [ -n "$parent" ] && echo "  parentTaskId:   $parent"
    echo "  attempts:       ${attempts:-0}"
    echo "  preExecutionFailures: ${pre_execution_failures:-0}"
    [ -n "$agent_started_at" ] && echo "  agentStartedAt: $agent_started_at"
    echo "  createdAt:      ${created:-}"
    [ -n "$started" ] && echo "  startedAt:      $started"
    [ -n "$worker" ] && echo "  workerId:       $worker"
    [ -n "$ws" ] && echo "  workspaceId:    $ws"
    [ -n "$next" ] && echo "  nextAttemptAt:  $next"
  fi
fi

exit 0
\t' read -r event_time event_task event_type event_transition event_attempt event_repo; do
        printf '%-20.20s %-32.32s %-28.28s %-24.24s %-7s %s\n' \
          "$event_time" "$event_task" "$event_type" "$event_transition" "$event_attempt" "$event_repo"
      done
  fi
  exit 0
fi

db_has_column() {
  local column="$1"
  sqlite3 -readonly "$DB" "PRAGMA table_info(processed_comments);" 2>/dev/null |
    awk -F'|' -v column="$column" '$2 == column { found=1 } END { exit !found }'
}

# Older databases may not have recovery diagnostics yet. Render safe defaults
# until the daemon's normal schema migration adds these columns.
PRE_EXECUTION_FAILURES_SQL="0"
AGENT_STARTED_AT_SQL="''"
if db_has_column preExecutionFailures; then
  PRE_EXECUTION_FAILURES_SQL="COALESCE(preExecutionFailures,0)"
fi
if db_has_column agentStartedAt; then
  AGENT_STARTED_AT_SQL="COALESCE(agentStartedAt,'')"
fi

task_source_label() {
  case "$1" in
    github_issues) printf 'GitHub' ;;
    jira_tasks) printf 'Jira' ;;
    todo_local_mcp) printf 'Todo Local' ;;
    todo_remote_mcp) printf 'Todo Remote' ;;
    "") printf 'CLI / Manual' ;;
    *) printf '%s' "$1" ;;
  esac
}

task_source_record_id() {
  local source_type="$1" source_id="$2"
  case "$source_type" in
    todo_local_mcp|todo_remote_mcp)
      # The stored identity is "<root task id>@<structural fingerprint>".
      # The CLI shows the stable provider task ID, not the internal fingerprint.
      printf '%s' "$source_id" | cut -d'@' -f1
      ;;
    *)
      printf '%s' "$source_id"
      ;;
  esac
}
load_task_retention() {
  local list_days history_days
  list_days="$(jq -r '.retention.listDays // empty' "$MANUL_DIR/config.json" 2>/dev/null || true)"
  history_days="$(jq -r '.retention.historyDays // empty' "$MANUL_DIR/config.json" 2>/dev/null || true)"

  if ! [[ "$list_days" =~ ^[0-9]+$ ]] || [ "$list_days" -lt 1 ] || \
     ! [[ "$history_days" =~ ^[0-9]+$ ]] || [ "$history_days" -lt 1 ] || \
     [ "$history_days" -lt $((list_days * 2)) ]; then
    TASK_LIST_RETENTION_DAYS="$TASK_RETENTION_DEFAULT_LIST_DAYS"
    TASK_HISTORY_RETENTION_DAYS="$TASK_RETENTION_DEFAULT_HISTORY_DAYS"
  else
    TASK_LIST_RETENTION_DAYS="$list_days"
    TASK_HISTORY_RETENTION_DAYS="$history_days"
  fi
}


if [ "$LIST_MODE" = true ]; then
  # List mode: query multiple tasks
  # Active tasks are always shown, including waiting_children and blocked_user tasks. Terminal tasks
  # are limited by the configured retention window. --history uses the longer window.
  load_task_retention
  local_retention_days="$TASK_LIST_RETENTION_DAYS"
  if [ "$HISTORY_MODE" = true ]; then
    local_retention_days="$TASK_HISTORY_RETENTION_DAYS"
  fi

  if [ -n "$FILTER_STATUS" ]; then
    if [ "$FILTER_STATUS" = "queued" ] || [ "$FILTER_STATUS" = "running" ] || [ "$FILTER_STATUS" = "waiting_children" ] || [ "$FILTER_STATUS" = "blocked_user" ] || [ "$FILTER_STATUS" = "delivery_pending" ]; then
      WHERE_CLAUSE="WHERE status='$(sql_escape "$FILTER_STATUS")'"
    else
      WHERE_CLAUSE="WHERE status='$(sql_escape "$FILTER_STATUS")' AND COALESCE(processedAt, createdAt) >= datetime('now', '-$local_retention_days days')"
    fi
  elif [ "$HISTORY_MODE" = true ]; then
    WHERE_CLAUSE="WHERE status IN ('completed', 'failed', 'stale') AND COALESCE(processedAt, createdAt) >= datetime('now', '-$local_retention_days days')"
  else
    WHERE_CLAUSE="WHERE (status IN ('queued', 'running', 'waiting_children', 'blocked_user', 'delivery_pending') OR (status IN ('completed', 'failed', 'stale') AND COALESCE(processedAt, createdAt) >= datetime('now', '-$local_retention_days days')))"
  fi

  # Source columns were added with task-source support. Keep status readable
  # against an older DB that has not yet gone through the normal migration.
  SOURCE_TYPE_SQL="''"
  SOURCE_ID_SQL="''"
  if db_has_column taskSourceType; then
    SOURCE_TYPE_SQL="COALESCE(taskSourceType,'')"
  fi
  if db_has_column taskSourceId; then
    SOURCE_ID_SQL="COALESCE(taskSourceId,'')"
  fi

  RESULTS="$(sqlite3 -readonly "$DB" "
    SELECT commentId, repository, issueNumber, status, conversationId,
           attempts, $PRE_EXECUTION_FAILURES_SQL AS preExecutionFailures,
           $AGENT_STARTED_AT_SQL AS agentStartedAt,
           createdAt, processedAt, workerPid, workspaceId, nextAttemptAt,
           $SOURCE_TYPE_SQL AS taskSourceType, $SOURCE_ID_SQL AS taskSourceId
    FROM processed_comments $WHERE_CLAUSE
    ORDER BY createdAt DESC
    LIMIT 100;
  " 2>/dev/null)" || {
    echo "Error: Failed to query task status" >&2
    exit 1
  }

  if [ -z "$RESULTS" ]; then
    if [ "$OUTPUT_FORMAT" = "json" ]; then
      echo "[]"
    else
      echo "No tasks found"
    fi
    exit 0
  fi

  if [ "$OUTPUT_FORMAT" = "json" ]; then
    echo "["
    FIRST=true
    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      if [ "$FIRST" = true ]; then
        FIRST=false
      else
        printf ',\n'
      fi

      source_name="$(task_source_label "$task_source_type")"
      source_record_id="$(task_source_record_id "$task_source_type" "$task_source_id")"
      json_object="$(jq -cn \
        --arg taskId "$tid" \
        --arg repo "$repo" \
        --arg issue "$issue" \
        --arg status "$status" \
        --arg conversationId "$conv" \
        --arg attempts "$attempts" \
        --arg preExecutionFailures "$pre_execution_failures" \
        --arg agentStartedAt "$agent_started_at" \
        --arg createdAt "$created" \
        --arg startedAt "$started" \
        --arg workerId "$worker" \
        --arg workspaceId "$ws" \
        --arg nextAttemptAt "$next" \
        --arg taskSourceType "$task_source_type" \
        --arg taskSourceId "$task_source_id" \
        --arg source "$source_name" \
        --arg sourceId "$source_record_id" \
        '{
          taskId: $taskId,
          repo: $repo,
          issue: ($issue | tonumber),
          status: $status,
          conversationId: $conversationId,
          attempts: ($attempts | tonumber),
          preExecutionFailures: ($preExecutionFailures | tonumber),
          agentStartedAt: (if $agentStartedAt == "" then null else $agentStartedAt end),
          createdAt: $createdAt,
          startedAt: (if $startedAt == "" then null else $startedAt end),
          workerId: (if $workerId == "" then null else ($workerId | tonumber) end),
          workspaceId: (if $workspaceId == "" then null else $workspaceId end),
          nextAttemptAt: (if $nextAttemptAt == "" then null else $nextAttemptAt end),
          source: $source,
          sourceId: (if $sourceId == "" then null else $sourceId end),
          taskSourceType: (if $taskSourceType == "" then null else $taskSourceType end),
          taskSourceId: (if $taskSourceId == "" then null else $taskSourceId end)
        }')"
      printf '  %s' "$json_object"
    done <<< "$RESULTS"
    printf '\n]\n'
  elif [ "$WIDE_MODE" = true ]; then
    # Calculate widths from all rendered values. printf field widths are minimums,
    # not maximums, so fixed widths let long task IDs/repository names shift columns.
    header_task_id="TASK_ID"
    header_repo_issue="REPO#ISSUE"
    header_source="SOURCE"
    header_source_id="SOURCE_ID"
    header_status="STATUS"
    header_attempts="ATTEMPTS"
    header_pre_execution_failures="PRE-EXEC"
    header_agent_started_at="AGENT-STARTED"
    header_created="CREATED"

    task_id_width=${#header_task_id}
    repo_issue_width=${#header_repo_issue}
    source_width=${#header_source}
    source_id_width=${#header_source_id}
    status_width=${#header_status}
    attempts_width=${#header_attempts}
    pre_execution_failures_width=${#header_pre_execution_failures}
    agent_started_at_width=${#header_agent_started_at}
    created_width=${#header_created}

    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      source_name="$(task_source_label "$task_source_type")"
      source_record_id="$(task_source_record_id "$task_source_type" "$task_source_id")"
      repo_reference="$repo"
      if [ "$issue" != "0" ]; then
        repo_reference="$repo#$issue"
      fi

      [ ${#tid} -le "$task_id_width" ] || task_id_width=${#tid}
      [ ${#repo_reference} -le "$repo_issue_width" ] || repo_issue_width=${#repo_reference}
      [ ${#source_name} -le "$source_width" ] || source_width=${#source_name}
      [ ${#source_record_id} -le "$source_id_width" ] || source_id_width=${#source_record_id}
      [ ${#status} -le "$status_width" ] || status_width=${#status}
      [ ${#attempts} -le "$attempts_width" ] || attempts_width=${#attempts}
      [ ${#pre_execution_failures} -le "$pre_execution_failures_width" ] || pre_execution_failures_width=${#pre_execution_failures}
      [ ${#agent_started_at} -le "$agent_started_at_width" ] || agent_started_at_width=${#agent_started_at}
      [ ${#created} -le "$created_width" ] || created_width=${#created}
    done <<< "$RESULTS"

    printf "%-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %s\n" \
      "$task_id_width" "$header_task_id" \
      "$repo_issue_width" "$header_repo_issue" \
      "$source_width" "$header_source" \
      "$source_id_width" "$header_source_id" \
      "$status_width" "$header_status" \
      "$attempts_width" "$header_attempts" \
      "$pre_execution_failures_width" "$header_pre_execution_failures" \
      "$agent_started_at_width" "$header_agent_started_at" "$header_created"
    printf "%s  %s  %s  %s  %s  %s  %s  %s  %s\n" \
      "$(printf '%*s' "$task_id_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$repo_issue_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$source_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$source_id_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$status_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$attempts_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$pre_execution_failures_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$agent_started_at_width" '' | tr ' ' '-')" \
      "$(printf '%*s' "$created_width" '' | tr ' ' '-')"

    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      source_name="$(task_source_label "$task_source_type")"
      source_record_id="$(task_source_record_id "$task_source_type" "$task_source_id")"
      repo_reference="$repo"
      if [ "$issue" != "0" ]; then
        repo_reference="$repo#$issue"
      fi
      printf "%-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %-*s  %s\n" \
        "$task_id_width" "$tid" \
        "$repo_issue_width" "$repo_reference" \
        "$source_width" "$source_name" \
        "$source_id_width" "$source_record_id" \
        "$status_width" "$status" \
        "$attempts_width" "$attempts" \
        "$pre_execution_failures_width" "$pre_execution_failures" \
        "$agent_started_at_width" "$agent_started_at" "$created"
    done <<< "$RESULTS"
  else
    # Compact, terminal-friendly output is the default. Keep every row below
    # 80 columns even when provider IDs or repository names are unusually long.
    compact_value() {
      local value="$1" width="$2"
      if [ "${#value}" -gt "$width" ]; then
        printf '%s~' "${value:0:$((width - 1))}"
      else
        printf '%s' "$value"
      fi
    }

    compact_repo_reference() {
      local value="$1" issue_number="$2"
      if [ "$issue_number" != "0" ]; then
        value="$value#$issue_number"
      fi
      if [ "${#value}" -gt 22 ] && [ "$issue_number" != "0" ]; then
        printf '%s~#%s' "${value:0:17}" "$issue_number"
      else
        compact_value "$value" 22
      fi
    }

    printf '%-6s %-22s %-20s %-4s %-6s %s\n' \
      "STATE" "REPOSITORY#ISSUE" "TASK" "SRC" "INFO" "TIME"

    while IFS='|' read -r tid repo issue status conv attempts pre_execution_failures agent_started_at created started worker ws next task_source_type task_source_id; do
      case "$status" in
        completed) short_status="DONE" ;;
        blocked_user) short_status="BLOCKED" ;;
        delivery_pending) short_status="DELIVERY" ;;
        waiting_children) short_status="WAITING" ;;
        queued) short_status="QUEUED" ;;
        running) short_status="RUNNING" ;;
        failed) short_status="FAILED" ;;
        stale) short_status="STALE" ;;
        *) short_status="$status" ;;
      esac

      case "$task_source_type" in
        github_issues) short_source="GH" ;;
        jira_tasks) short_source="JIRA" ;;
        todo_local_mcp) short_source="T-L" ;;
        todo_remote_mcp) short_source="T-R" ;;
        "") short_source="CLI" ;;
        *) short_source="$(compact_value "$task_source_type" 4)" ;;
      esac

      info=""
      if [ "${attempts:-0}" -gt 0 ]; then
        info="a${attempts}"
      fi
      if [ "${pre_execution_failures:-0}" -gt 0 ]; then
        [ -n "$info" ] && info="$info "
        info="${info}p${pre_execution_failures}"
      fi
      [ -n "$info" ] || info="-"

      repo_reference="$(compact_repo_reference "$repo" "$issue")"
      task_reference="$(compact_value "$tid" 20)"
      created_time="${created:11:5}"
      [ -n "$created_time" ] || created_time="-"

      printf '%-6s %-22s %-20s %-4s %-6s %s\n' \
        "$short_status" "$repo_reference" "$task_reference" "$short_source" "$info" "$created_time"
    done <<< "$RESULTS"
  fi
else
  # Single task mode
  if [ -z "$TASK_ID" ]; then
    echo "Error: TASK_ID is required (use --list to see all tasks)" >&2
    exit 1
  fi

  ESCAPED_TASK_ID="$(sql_escape "$TASK_ID")"
  
  RESULT="$(sqlite3 -readonly "$DB" "
    SELECT commentId, repository, issueNumber, status, conversationId,
           parentTaskId, agent, attempts,
           $PRE_EXECUTION_FAILURES_SQL AS preExecutionFailures,
           $AGENT_STARTED_AT_SQL AS agentStartedAt,
           createdAt, processedAt, workerPid, workspaceId, nextAttemptAt, prompt
    FROM processed_comments
    WHERE commentId='$ESCAPED_TASK_ID';
  " 2>/dev/null)" || {
    echo "Error: Failed to query task status" >&2
    exit 1
  }

  if [ -z "$RESULT" ]; then
    if [ "$OUTPUT_FORMAT" = "json" ]; then
      printf '{"error": "Task not found", "taskId": "%s"}\n' "$TASK_ID"
    else
      echo "Error: Task '$TASK_ID' not found" >&2
    fi
    exit 1
  fi

  IFS='|' read -r tid repo issue status conv parent agent attempts pre_execution_failures agent_started_at created started worker ws next prompt <<< "$RESULT"

  if [ "$OUTPUT_FORMAT" = "json" ]; then
    # Build JSON output
    JSON="{\"taskId\": \"$tid\""
    JSON+=", \"conversationId\": \"$conv\""
    JSON+=", \"status\": \"$status\""
    JSON+=", \"repo\": \"$repo\""
    JSON+=", \"issue\": $issue"
    [ -n "$agent" ] && JSON+=", \"agent\": \"$agent\""
    [ -n "$parent" ] && JSON+=", \"parentTaskId\": \"$parent\""
    JSON+=", \"attempts\": ${attempts:-0}"
    JSON+=", \"preExecutionFailures\": ${pre_execution_failures:-0}"
    if [ -n "$agent_started_at" ]; then
      JSON+=", \"agentStartedAt\": \"$agent_started_at\""
    else
      JSON+=", \"agentStartedAt\": null"
    fi
    JSON+=", \"createdAt\": \"$created\""
    
    # Optional fields
    [ -n "$started" ] && JSON+=", \"startedAt\": \"$started\""
    [ -n "$worker" ] && JSON+=", \"workerId\": $worker"
    [ -n "$ws" ] && JSON+=", \"workspaceId\": \"$ws\""
    [ -n "$next" ] && JSON+=", \"nextAttemptAt\": \"$next\""
    [ -n "$prompt" ] && JSON+=", \"prompt\": \"$(echo "$prompt" | sed 's/"/\\"/g')\""
    
    JSON+="}"
    echo "$JSON"
  else
    echo "Task Status:"
    echo "  taskId:         $tid"
    echo "  conversationId: $conv"
    echo "  status:         $status"
    echo "  repo:           $repo#$issue"
    [ -n "$agent" ] && echo "  agent:          $agent"
    [ -n "$parent" ] && echo "  parentTaskId:   $parent"
    echo "  attempts:       ${attempts:-0}"
    echo "  preExecutionFailures: ${pre_execution_failures:-0}"
    [ -n "$agent_started_at" ] && echo "  agentStartedAt: $agent_started_at"
    echo "  createdAt:      ${created:-}"
    [ -n "$started" ] && echo "  startedAt:      $started"
    [ -n "$worker" ] && echo "  workerId:       $worker"
    [ -n "$ws" ] && echo "  workspaceId:    $ws"
    [ -n "$next" ] && echo "  nextAttemptAt:  $next"
  fi
fi

exit 0
