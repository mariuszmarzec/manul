#!/usr/bin/env bash
# manul-missing-marker-report.sh — Read-only operator report for OpenCode
# missing-marker (COMPLETION_MARKER_MISSING) and step-limit failures.
#
# Correlates a Manul task with the retained per-attempt OpenCode artifacts:
#   $MANUL_TASK_LOG_DIR/task-<key>.attempt-N.opencode.jsonl
#   $MANUL_TASK_LOG_DIR/task-<key>.attempt-N.opencode.stderr
# plus the latest executor result ($MANUL_TASKS_DIR/task-<key>.executor-result)
# and, when available, the read-only task record in $MANUL_DB.
#
# Output is intentionally structured and secret-free: only event type,
# timestamps, the runtime stop reason, marker-presence flags, session IDs and
# redacted stderr tails are printed. Raw JSONL bodies, assistant message text,
# tool arguments/results and credential material are never printed.

set -u

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
source "$SCRIPT_DIR/manul-paths.sh"
source "$SCRIPT_DIR/manul-failure-utils.sh"

REPORT_TASK_ID=""
REPORT_ATTEMPT=""
JSON_OUTPUT=false
LIST_ONLY=false
STRICT=false

usage() {
  cat <<'HELP'
Usage: manul-missing-marker-report.sh TASK_ID [--attempt N] [--json] [--strict]
       manul-missing-marker-report.sh --list

Read-only correlation report for OpenCode missing-marker failures.
It recomputes the adapter's structured secret-free diagnostics from the
retained attempt artifacts and, when present, joins them with the latest
executor result and the task record. Nothing is written.

Arguments:
  TASK_ID          Manul task/comment ID (same key used for task files)
  --attempt N      Report a single attempt N (default: all retained attempts)
  --json           Machine-readable output
  --strict         Exit 3 when the requested attempt artifacts are unavailable
  --list           List tasks that have retained OpenCode attempt artifacts
HELP
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --json) JSON_OUTPUT=true; shift ;;
    --list) LIST_ONLY=true; shift ;;
    --strict) STRICT=true; shift ;;
    --attempt)
      [ "$#" -ge 2 ] || { echo "ERROR: --attempt requires N" >&2; exit 2; }
      REPORT_ATTEMPT="$2"; shift 2 ;;
    --help|-h) usage; exit 0 ;;
    -*) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
    *)
      [ -z "$REPORT_TASK_ID" ] || { echo "ERROR: unexpected argument: $1" >&2; exit 2; }
      REPORT_TASK_ID="$1"; shift ;;
  esac
done

if [ "$LIST_ONLY" = true ]; then
  if [ ! -d "$MANUL_TASK_LOG_DIR" ]; then
    echo "no retained OpenCode attempt artifacts ($MANUL_TASK_LOG_DIR does not exist)"
    exit 0
  fi
  found=0
  for jsonl in "$MANUL_TASK_LOG_DIR"/task-*.attempt-*.opencode.jsonl; do
    [ -e "$jsonl" ] || continue
    found=1
    key="$(basename "$jsonl" | sed -E 's/^task-(.*)\.attempt-[0-9]+\.opencode\.jsonl$/\1/')"
    attempt="$(basename "$jsonl" | sed -nE 's/.*\.attempt-([0-9]+)\.opencode\.jsonl$/\1/p')"
    [ -n "$attempt" ] || continue
    found=1
    if [ "$JSON_OUTPUT" = true ]; then
      jq -cn --arg key "$key" --argjson attempt "$attempt" '{task_key:$key, attempt:$attempt}'
    else
      echo "task key=$key attempt=$attempt"
    fi
  done
  if [ "$found" -eq 0 ]; then
    if [ "$JSON_OUTPUT" = true ]; then
      echo '{}'
    else
      echo "no retained OpenCode attempt artifacts in $MANUL_TASK_LOG_DIR"
    fi
  fi
  exit 0
fi

if [ -z "$REPORT_TASK_ID" ]; then
  usage >&2
  exit 2
fi
if [ -n "$REPORT_ATTEMPT" ] && ! [[ "$REPORT_ATTEMPT" =~ ^[0-9]+$ ]]; then
  echo "ERROR: --attempt must be a positive integer" >&2
  exit 2
fi

task_key="$(manul_task_file_key "$REPORT_TASK_ID")"
log_dir="$MANUL_TASK_LOG_DIR"

# Recompute the same structured, secret-free fields the OpenCode adapter
# publishes. Truncated or partial JSONL lines are skipped, never fatal.
diagnostics_for_jsonl() {
  local jsonl_file="$1"
  local last_event_type="" last_event_time="" stop_reason="" session_id=""
  local marker_text="false" marker_tool="false" event_count=0
  if [ -s "$jsonl_file" ]; then
    event_count="$(jq -Rr 'try fromjson catch empty | "x"' "$jsonl_file" 2>/dev/null | grep -cx 'x' || true)"
    last_event_type="$(jq -Rr 'try fromjson catch empty | .type // empty' "$jsonl_file" 2>/dev/null | awk 'length { value=$0 } END { print value }')"
    last_event_time="$(jq -Rr 'try fromjson catch empty | (.timestamp // .time // empty | tostring)' "$jsonl_file" 2>/dev/null | awk 'length { value=$0 } END { print value }')"
    stop_reason="$(jq -Rr '
        try fromjson catch empty
        | select(.type == "step_finish" or .type == "step-finish")
        | (.part.reason // .reason // empty)
        | tostring
    ' "$jsonl_file" 2>/dev/null | awk 'length { value=$0 } END { print value }')"
    session_id="$(jq -Rr 'try fromjson catch empty | .sessionID // empty' "$jsonl_file" 2>/dev/null | awk 'length { value=$0 } END { print value }')"
    local text_events tool_payloads
    text_events="$(jq -Rr 'try fromjson catch empty | select(.type == "text") | (.part.text // .text // empty)' "$jsonl_file" 2>/dev/null || true)"
    if printf '%s\n' "$text_events" | grep -qE '^TASK_(DONE|COMPLETED|FAILED|WAITING_FOR_TEAM|NEEDS_USER_BEGIN|NEEDS_USER_END)([[:space:]:]|$)' 2>/dev/null; then
      marker_text="true"
    fi
    tool_payloads="$(jq -Rr '
        try fromjson catch empty
        | select(.type == "tool_use")
        | (.part.state.output // .part.state.error // .part.state.result // empty)
        | tostring
    ' "$jsonl_file" 2>/dev/null || true)"
    if printf '%s\n' "$tool_payloads" | grep -qE '(^|[[:space:]])TASK_(DONE|COMPLETED|FAILED|WAITING_FOR_TEAM|NEEDS_USER_BEGIN|NEEDS_USER_END)([[:space:]:]|$)' 2>/dev/null; then
      marker_tool="true"
    fi
  fi
  jq -cn \
    --arg last_event_type "$last_event_type" \
    --arg last_event_time "$last_event_time" \
    --arg stop_reason "$stop_reason" \
    --arg session_id "$session_id" \
    --arg event_count "$event_count" \
    --arg marker_text "$marker_text" \
    --arg marker_tool "$marker_tool" \
    '{last_event_type:$last_event_type,last_event_time:$last_event_time,stop_reason:$stop_reason,session_id:$session_id,event_count:(if ($event_count|test("^[0-9]+$")) then ($event_count|tonumber) else 0 end),task_marker_in_assistant_text:($marker_text=="true"),task_marker_in_tool_output:($marker_tool=="true")}'
}

redacted_stderr_tail() {
  local stderr_file="$1"
  [ -s "$stderr_file" ] || return 0
  manul_redact_failure_details "$(tail -n 3 "$stderr_file" 2>/dev/null || true)"
}

attempts_json_array="[]"
max_attempt_seen=0
any_requested_missing=false

collect_attempt_entry() {
  # $1 = attempt number; appends one entry to attempts_json_array.
  local attempt_num="$1"
  local jsonl_file stderr_file entry
  jsonl_file="$(manul_task_file_path "$log_dir" "$REPORT_TASK_ID" "attempt-${attempt_num}.opencode.jsonl")"
  stderr_file="$(manul_task_file_path "$log_dir" "$REPORT_TASK_ID" "attempt-${attempt_num}.opencode.stderr")"
  local available="false"
  [ -s "$jsonl_file" ] && available="true"
  if [ "$available" = "false" ]; then
    any_requested_missing=true
  fi
  entry="$(jq -cn \
    --argjson attempt "$attempt_num" \
    --arg jsonl_path "$jsonl_file" \
    --arg stderr_path "$stderr_file" \
    --arg available "$available" \
    '{attempt:$attempt,jsonl_path:$jsonl_path,stderr_path:$stderr_path,artifacts_available:($available=="true")}' )"
  if [ "$available" = "true" ]; then
    entry="$(printf '%s' "$entry" | jq -c --argjson diag "$(diagnostics_for_jsonl "$jsonl_file")" '. + {diagnostics:$diag}')"
    if [ -s "$stderr_file" ]; then
      local tail_text
      tail_text="$(redacted_stderr_tail "$stderr_file" | head -n 3 | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
      [ -n "$tail_text" ] && entry="$(printf '%s' "$entry" | jq -c --arg tail "$tail_text" '. + {stderr_tail_redacted:$tail}')"
    fi
  fi
  attempts_json_array="$(printf '%s' "$attempts_json_array" | jq -c --argjson entry "$entry" '. + [$entry]')"
}

if [ -n "$REPORT_ATTEMPT" ]; then
  collect_attempt_entry "$REPORT_ATTEMPT"
else
  if [ -d "$log_dir" ]; then
    for jsonl in "$log_dir"/"task-${task_key}".attempt-*.opencode.jsonl; do
      [ -e "$jsonl" ] || continue
      attempt_num="$(basename "$jsonl" | sed -nE 's/.*\.attempt-([0-9]+)\.opencode\.jsonl$/\1/p')"
      [ -n "$attempt_num" ] || continue
      [ "$attempt_num" -gt "$max_attempt_seen" ] && max_attempt_seen="$attempt_num"
    done
    if [ "$max_attempt_seen" -eq 0 ]; then
      collect_attempt_entry 1
    else
      n=1
      while [ "$n" -le "$max_attempt_seen" ]; do
        collect_attempt_entry "$n"
        n=$((n + 1))
      done
    fi
  else
    collect_attempt_entry 1
  fi
fi

# Latest executor result (written by the daemon for the most recent attempt).
executor_result_path="$(manul_task_file_path "$MANUL_TASKS_DIR" "$REPORT_TASK_ID" "executor-result")"
latest_executor_result="null"
if [ -s "$executor_result_path" ]; then
  latest_executor_result="$(jq -c '{status:(.status // empty),failure_code:(.failure_code // empty),session_id:(.session_id // empty)}' "$executor_result_path" 2>/dev/null || echo null)"
fi

# Read-only task record correlation. The database connection is opened in
# read-only mode; a missing table or missing sqlite3 CLI is not an error.
task_record="null"
if [ -f "$MANUL_DB" ] && command -v sqlite3 >/dev/null 2>&1; then
  sql_task_id="${REPORT_TASK_ID//\'/''}"
  db_row="$(sqlite3 "file:$MANUL_DB?mode=ro" "SELECT status, attempts FROM processed_comments WHERE commentId='$sql_task_id' LIMIT 1;" 2>/dev/null | head -n 1 || true)"
  if [ -n "$db_row" ]; then
    db_status="${db_row%%|*}"
    db_attempts="${db_row#*|}"
    task_record="$(jq -cn --arg status "$db_status" --arg attempts "$db_attempts" '{status:$status,attempts:(if ($attempts|test("^[0-9]+$")) then ($attempts|tonumber) else null end)}')"
  fi
fi

final_report="$(jq -cn \
  --arg task_id "$REPORT_TASK_ID" \
  --arg task_key "$task_key" \
  --arg log_dir "$log_dir" \
  --argjson attempts "$attempts_json_array" \
  --argjson executor "$latest_executor_result" \
  --argjson record "$task_record" \
  '{task_id:$task_id,task_key:$task_key,log_dir:$log_dir,attempts:$attempts,latest_executor_result:$executor,task_record:$record}')"

if [ "$JSON_OUTPUT" = true ]; then
  printf '%s\n' "$final_report"
else
  printf 'OpenCode missing-marker report for task %s\n' "$REPORT_TASK_ID"
  printf '  task key: %s\n' "$task_key"
  printf '  log dir:  %s\n' "$log_dir"
  for entry in $(seq 1 "$(printf '%s' "$final_report" | jq '.attempts | length')"); do
    attempt_num="$(printf '%s' "$final_report" | jq -r ".attempts[$((entry - 1))].attempt")"
    available="$(printf '%s' "$final_report" | jq -r ".attempts[$((entry - 1))].artifacts_available")"
    if [ "$available" = "true" ]; then
      printf '  attempt %s:\n' "$attempt_num"
      printf '%s' "$final_report" | jq -r ".attempts[$((entry - 1))].diagnostics |
        \"    jsonl: \(.event_count) parseable events, last_event=\(.last_event_type // \"none\"), last_event_time=\(.last_event_time // \"n/a\"), stop_reason=\(.stop_reason // \"n/a\"), session=\(.session_id // \"none\")\",
        \"    marker_in_assistant_text=\(.task_marker_in_assistant_text), marker_in_tool_output=\(.task_marker_in_tool_output)\""
      tail_text="$(printf '%s' "$final_report" | jq -r ".attempts[$((entry - 1))].stderr_tail_redacted // empty")"
      [ -n "$tail_text" ] && printf '    stderr tail (redacted): %s\n' "$tail_text"
    else
      printf '  attempt %s: retained artifacts unavailable\n' "$attempt_num"
    fi
  done
  executor_status="$(printf '%s' "$final_report" | jq -r '.latest_executor_result.status // empty')"
  if [ -n "$executor_status" ]; then
    printf '  latest executor result: status=%s failure_code=%s session=%s\n' \
      "$executor_status" \
      "$(printf '%s' "$final_report" | jq -r '.latest_executor_result.failure_code // "n/a"')" \
      "$(printf '%s' "$final_report" | jq -r '.latest_executor_result.session_id // "n/a"')"
  fi
  record_status="$(printf '%s' "$final_report" | jq -r '.task_record.status // empty')"
  if [ -n "$record_status" ]; then
    printf '  task record: status=%s attempts=%s\n' "$record_status" "$(printf '%s' "$final_report" | jq -r '.task_record.attempts // "n/a"')"
  fi
  printf '  Note: structured secret-free fields only; raw JSONL bodies, tool arguments and credentials are never printed.\n'
fi

if [ "$STRICT" = true ] && [ "$any_requested_missing" = true ]; then
  exit 3
fi
exit 0
