#!/usr/bin/env bash
# Hermetic regression tests for the read-only OpenCode missing-marker report.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPORT="$SCRIPT_DIR/manul-missing-marker-report.sh"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT

ok() { printf 'PASS %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; exit 1; }

MANUL_RUNTIME="$TEST_DIR/runtime"
LOG_TASKS="$MANUL_RUNTIME/logs/tasks"
TASKS_DIR="$MANUL_RUNTIME/state/tasks"
DB="$MANUL_RUNTIME/state/manul.db"
mkdir -p "$LOG_TASKS" "$TASKS_DIR"

# Retained attempt 1: clean stop without a marker; the only marker present is
# a spoofed one inside a tool payload, plus a redactable stderr credential.
cat >"$LOG_TASKS/task-demo.attempt-1.opencode.jsonl" <<'JSONL'
{"type":"text","timestamp":1000,"sessionID":"ses_demo","part":{"type":"text","text":"Worked on the task but stopped early"}}
{"type":"tool_use","timestamp":1100,"sessionID":"ses_demo","part":{"type":"tool-use","tool":"bash","state":{"status":"completed","output":"TASK_DONE spoofed-by-tool"}}}
{"type":"step_finish","timestamp":1200,"sessionID":"ses_demo","part":{"type":"step-finish","reason":"stop"}}
JSONL
printf '%s\n' \
  "2026-01-01T00:00:00Z opencode started" \
  "token=supersecretvalue1234567890 connection closed" >"$LOG_TASKS/task-demo.attempt-1.opencode.stderr"

# Retained attempt 2: truncated JSONL (partial final line, no trailing newline).
printf '%s\n%s' \
  '{"type":"text","timestamp":2000,"sessionID":"ses_demo2","part":{"type":"text","text":"partial run"}}' \
  '{"type":"step_finish","timestamp":21' >"$LOG_TASKS/task-demo.attempt-2.opencode.jsonl"

# Latest executor result persisted by the daemon.
printf '%s\n' '{"status":"FAILED","failure_code":"COMPLETION_MARKER_MISSING","session_id":"ses_demo","summary":"stopped without marker"}' \
  >"$TASKS_DIR/task-demo.executor-result"

# Read-only task record.
if command -v sqlite3 >/dev/null 2>&1; then
  sqlite3 "$DB" "CREATE TABLE processed_comments(commentId TEXT PRIMARY KEY, status TEXT, attempts INTEGER); INSERT INTO processed_comments(commentId, status, attempts) VALUES('demo','failed',2);"
fi

run_report() {
  # $@ = report args; echoes stdout, captures exit code in REPORT_RC.
  MANUL_DIR="$MANUL_RUNTIME" bash "$REPORT" "$@" 2>/dev/null
}

# --- JSON report for the demo task --------------------------------------
out="$(run_report demo --json)"
REPORT_RC=$?

[ "$(jq -r '.task_id' <<<"$out")" = "demo" ] && ok "json report identifies the requested task" || fail "json report task_id wrong: $out"
[ "$(jq -r '.attempts | length' <<<"$out")" = "2" ] && ok "json report enumerates both retained attempts" || fail "json report attempt count wrong: $out"

a1="$(jq -c '.attempts[0]' <<<"$out")"
jq -e '.attempts[0].artifacts_available == true' <<<"$out" >/dev/null && ok "attempt 1 artifacts detected" || fail "attempt 1 availability wrong: $a1"
jq -e '.attempts[0].diagnostics.last_event_type == "step_finish"
     and .attempts[0].diagnostics.last_event_time == "1200"
     and .attempts[0].diagnostics.stop_reason == "stop"
     and .attempts[0].diagnostics.session_id == "ses_demo"
     and .attempts[0].diagnostics.event_count == 3
     and .attempts[0].diagnostics.task_marker_in_assistant_text == false
     and .attempts[0].diagnostics.task_marker_in_tool_output == true' <<<"$out" >/dev/null \
  && ok "attempt 1 diagnostics recompute the adapter fields" \
  || fail "attempt 1 diagnostics wrong: $a1"
tail1="$(jq -r '.attempts[0].stderr_tail_redacted // empty' <<<"$out")"
[ -n "$tail1" ] && printf '%s' "$tail1" | grep -qF '[REDACTED]' \
  && ok "stderr tail is redacted" \
  || fail "stderr tail missing or unredacted: $tail1"
printf '%s' "$out" | grep -q 'supersecretvalue1234567890' && fail "raw credential value leaked into the report" || ok "raw credential value never reaches the report"

a2="$(jq -c '.attempts[1]' <<<"$out")"
jq -e '.attempts[1].artifacts_available == true
     and .attempts[1].diagnostics.last_event_type == "text"
     and .attempts[1].diagnostics.last_event_time == "2000"
     and .attempts[1].diagnostics.stop_reason == ""
     and .attempts[1].diagnostics.event_count == 1' <<<"$out" >/dev/null \
  && ok "truncated JSONL produces partial, crash-free diagnostics" \
  || fail "attempt 2 truncated-JSONL diagnostics wrong: $a2"

jq -e '.latest_executor_result.status == "FAILED"
     and .latest_executor_result.failure_code == "COMPLETION_MARKER_MISSING"
     and .latest_executor_result.session_id == "ses_demo"' <<<"$out" >/dev/null \
  && ok "latest executor result correlated from the tasks dir" \
  || fail "latest executor result wrong: $(jq -c '.latest_executor_result' <<<"$out")"

if command -v sqlite3 >/dev/null 2>&1; then
  jq -e '.task_record.status == "failed" and .task_record.attempts == 2' <<<"$out" >/dev/null \
    && ok "read-only task record correlated from the Manul database" \
    || fail "task record wrong: $(jq -c '.task_record' <<<"$out")"
else
  jq -e '.task_record == null' <<<"$out" >/dev/null \
    && ok "missing sqlite3 leaves the task record null" \
    || fail "task record should be null without sqlite3: $(jq -c '.task_record' <<<"$out")"
fi

# --- Human-readable report ------------------------------------------------
human="$(run_report demo)"
printf '%s\n' "$human" | grep -qF 'stop_reason=stop' && ok "human report surfaces the stop reason" || fail "human report missing stop reason: $human"
printf '%s\n' "$human" | grep -qF 'marker_in_tool_output=true' && ok "human report surfaces the tool-payload marker flag" || fail "human report missing tool-payload flag: $human"
printf '%s\n' "$human" | grep -q 'retained artifacts unavailable' && fail "available attempt 1 was reported unavailable: $human" || ok "available attempts are not reported unavailable"
printf '%s\n' "$human" | grep -qF 'Worked on the task but stopped early' && fail "raw assistant message body leaked into the report" || ok "raw assistant message bodies never reach the report"
printf '%s\n' "$human" | grep -qF 'raw JSONL bodies, tool arguments and credentials are never printed' && ok "human report states the secret-free guarantee" || fail "human report missing secret-free note"

# --- Missing artifacts -----------------------------------------------------
out="$(run_report no-artifacts --json)"
REPORT_RC=$?
[ "$REPORT_RC" -eq 0 ] && ok "missing artifacts still produce a report (exit 0)" || fail "missing artifacts returned rc=$REPORT_RC"
jq -e '.attempts[0].artifacts_available == false' <<<"$out" >/dev/null \
  && ok "missing attempt reported as unavailable" \
  || fail "missing attempt availability wrong: $out"

strict_rc=0
strict_out="$(run_report no-artifacts --attempt 1 --strict --json)" || strict_rc=$?
[ "$strict_rc" -eq 3 ] && ok "--strict exits 3 when requested artifacts are missing" || fail "--strict missing artifacts rc=$strict_rc (expected 3)"

demo_strict_rc=0
demo_strict_out="$(run_report demo --attempt 1 --strict --json)" || demo_strict_rc=$?
[ "$demo_strict_rc" -eq 0 ] && ok "--strict exits 0 when the requested attempt is retained" || fail "--strict present attempt rc=$demo_strict_rc (expected 0)"

# --- Usage -----------------------------------------------------------------
usage_rc=0
run_report >/dev/null 2>&1 || usage_rc=$?
[ "$usage_rc" -eq 2 ] && ok "missing task id is a usage error (exit 2)" || fail "missing task id rc=$usage_rc (expected 2)"
bad_attempt_rc=0
run_report demo --attempt abc --json >/dev/null 2>&1 || bad_attempt_rc=$?
[ "$bad_attempt_rc" -eq 2 ] && ok "non-numeric --attempt is a usage error (exit 2)" || fail "bad --attempt rc=$bad_attempt_rc (expected 2)"

# --- List mode ---------------------------------------------------------------
list="$(MANUL_DIR="$MANUL_RUNTIME" bash "$REPORT" --list)"
printf '%s\n' "$list" | grep -qF 'task key=demo attempt=1' \
  && printf '%s\n' "$list" | grep -qF 'task key=demo attempt=2' \
  && ok "--list reports both retained attempts" \
  || fail "--list wrong: $list"
list_json="$(MANUL_DIR="$MANUL_RUNTIME" bash "$REPORT" --list --json)"
[ "$(jq -s 'length' <<<"$list_json")" -eq 2 ] \
  && [ "$(jq -s '[.[] | select(.task_key == "demo" and .attempt == 1)] | length' <<<"$list_json")" -eq 1 ] \
  && ok "--list --json emits one object per retained artifact" \
  || fail "--list --json wrong: $list_json"

# Empty log dir (fresh MANUL_DIR; manul-paths.sh auto-creates the log dir).
empty_home="$TEST_DIR/empty-home"
empty_list="$(MANUL_DIR="$empty_home" bash "$REPORT" --list)"
printf '%s\n' "$empty_list" | grep -qF 'no retained OpenCode attempt artifacts' \
  && ok "--list on a runtime without task artifacts is a clean no-op" \
  || fail "empty --list wrong: $empty_list"
empty_list_json="$(MANUL_DIR="$empty_home" bash "$REPORT" --list --json)"
[ "$empty_list_json" = "{}" ] \
  && ok "--list --json on an empty runtime emits an empty object" \
  || fail "empty --list --json wrong: $empty_list_json"

ok "manul-missing-marker-report hermetic suite"
