#!/usr/bin/env bash
# Codex CLI adapter for Manul. Process execution always crosses ProcessRunner.
set -o pipefail
MANUL_SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
source "$MANUL_SCRIPT_DIR/manul-paths.sh"
source "$MANUL_SCRIPT_DIR/process-runner.sh"
OPT_TASK_ID="" OPT_PROMPT="" OPT_WORKSPACE="" OPT_AGENT="" OPT_ATTEMPT=1 OPT_TIMEOUT=0 OPT_SESSION_ID="" OPT_STDOUT_FILE="" OPT_STDERR_FILE=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --task-id) OPT_TASK_ID="$2"; shift 2 ;; --prompt) OPT_PROMPT="$2"; shift 2 ;;
    --workspace) OPT_WORKSPACE="$2"; shift 2 ;; --agent) OPT_AGENT="$2"; shift 2 ;;
    --attempt) OPT_ATTEMPT="$2"; shift 2 ;; --timeout) OPT_TIMEOUT="$2"; shift 2 ;;
    --session-id) OPT_SESSION_ID="$2"; shift 2 ;; --stdout-file) OPT_STDOUT_FILE="$2"; shift 2 ;;
    --stderr-file) OPT_STDERR_FILE="$2"; shift 2 ;; *) echo "ERROR: unknown option: $1" >&2; exit 2 ;;
  esac
done
fail() {
  code="$1"; summary="$2"
  jq -cn --arg task "$OPT_TASK_ID" --arg summary "$summary" --argjson code "$code" '{status:"FAILED",task_id:$task,exit_code:$code,summary:$summary,session_id:"",duration_s:0,diagnostics:{runtime:"codex"}}'
  exit "$code"
}
[ -n "$OPT_TASK_ID" ] && [ -n "$OPT_PROMPT" ] && [ -n "$OPT_WORKSPACE" ] && [ -n "$OPT_STDOUT_FILE" ] && [ -n "$OPT_STDERR_FILE" ] || fail 2 "Missing required adapter arguments"
if [ "${MANUL_TASK_EXECUTION_KIND:-repository}" = "operator_query" ]; then
  # Codex currently has no verified per-invocation tool-free mode in this adapter.
  # Fail closed instead of exposing host paths through a read-only sandbox.
  fail 2 "Codex operator-query mode is disabled until the runtime can guarantee zero tool access"
fi
[ -f "$OPT_PROMPT" ] || fail 66 "Prompt file not found"
[ -d "$OPT_WORKSPACE" ] || fail 66 "Workspace directory not found"
CODEX_BIN_RESOLVED=""
if [ -n "$CODEX_BIN" ] && [ -x "$CODEX_BIN" ]; then CODEX_BIN_RESOLVED="$CODEX_BIN"; fi
if [ -z "$CODEX_BIN_RESOLVED" ]; then CODEX_BIN_RESOLVED="$(command -v codex 2>/dev/null || true)"; fi
if [ -z "$CODEX_BIN_RESOLVED" ] || [ ! -x "$CODEX_BIN_RESOLVED" ]; then
  for candidate in "$HOME/.local/bin/codex" "$HOME/.npm-global/bin/codex" "$HOME"/.nvm/versions/node/*/bin/codex /usr/local/bin/codex /usr/bin/codex /bin/codex; do
    if [ -x "$candidate" ]; then CODEX_BIN_RESOLVED="$candidate"; break; fi
  done
fi
[ -n "$CODEX_BIN_RESOLVED" ] || fail 127 "Codex CLI not found (set CODEX_BIN or add codex to PATH)"
CODEX_BIN="$CODEX_BIN_RESOLVED"
AGENT_TIMEOUT="$OPT_TIMEOUT"
if ! [[ "$AGENT_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$AGENT_TIMEOUT" -lt 1 ]; then AGENT_TIMEOUT="${MANUL_CODEX_AGENT_TIMEOUT:-43200}"; fi
if ! [[ "$AGENT_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$AGENT_TIMEOUT" -lt 1 ]; then fail 2 "Invalid Codex timeout"; fi
AGENT_IDLE_TIMEOUT="${MANUL_CODEX_NO_PROGRESS_TIMEOUT:-}"
if ! [[ "$AGENT_IDLE_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$AGENT_IDLE_TIMEOUT" -lt 1 ]; then AGENT_IDLE_TIMEOUT="$(jq -r '.automation.agentNoProgressTimeoutSeconds // 900' "$MANUL_CONFIG" 2>/dev/null)"; fi
if ! [[ "$AGENT_IDLE_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$AGENT_IDLE_TIMEOUT" -lt 1 ]; then AGENT_IDLE_TIMEOUT=900; fi
AGENT_TOOL_IDLE_TIMEOUT="${MANUL_CODEX_TOOL_NO_PROGRESS_TIMEOUT:-}"
if ! [[ "$AGENT_TOOL_IDLE_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$AGENT_TOOL_IDLE_TIMEOUT" -lt 1 ]; then
  AGENT_TOOL_IDLE_TIMEOUT="$(jq -r '.automation.agentToolNoProgressTimeoutSeconds // 3600' "$MANUL_CONFIG" 2>/dev/null)"
fi
if ! [[ "$AGENT_TOOL_IDLE_TIMEOUT" =~ ^[0-9]+$ ]] || [ "$AGENT_TOOL_IDLE_TIMEOUT" -lt 1 ]; then AGENT_TOOL_IDLE_TIMEOUT=3600; fi
LOG_DIR="$MANUL_TASK_LOG_DIR"
[ -n "$LOG_DIR" ] || LOG_DIR="$(dirname "$OPT_STDOUT_FILE")"
mkdir -p "$LOG_DIR" "$(dirname "$OPT_STDOUT_FILE")" "$(dirname "$OPT_STDERR_FILE")" 2>/dev/null || true
RAW_STDOUT_FILE="$(manul_task_file_path "$LOG_DIR" "$OPT_TASK_ID" "attempt-$OPT_ATTEMPT.codex.jsonl")"
RAW_STDERR_FILE="$(manul_task_file_path "$LOG_DIR" "$OPT_TASK_ID" "attempt-$OPT_ATTEMPT.codex.stderr")"
CURRENT_PROMPT_FILE="$(manul_task_file_path "$LOG_DIR" "$OPT_TASK_ID" "attempt-$OPT_ATTEMPT.codex.prompt")"
ROLE_BODY_FILE="$(manul_task_file_path "$LOG_DIR" "$OPT_TASK_ID" "attempt-$OPT_ATTEMPT.codex.role")"
progress_watcher_pid=""
cleanup_codex_adapter() {
  if [ -n "${progress_watcher_pid:-}" ]; then
    kill "$progress_watcher_pid" 2>/dev/null || true
    wait "$progress_watcher_pid" 2>/dev/null || true
    progress_watcher_pid=""
  fi
  rm -f -- "$ROLE_BODY_FILE"
}
trap cleanup_codex_adapter EXIT HUP INT TERM
if [ -n "$OPT_AGENT" ]; then
  ROLE_DIR="$MANUL_AGENT_DEFINITIONS_DIR"; [ -n "$ROLE_DIR" ] || ROLE_DIR="$HOME/.agents/agents"
  ROLE_FILE="$ROLE_DIR/$OPT_AGENT.md"
  if [ -r "$ROLE_FILE" ]; then
    awk 'NR == 1 && $0 == "---" { front=1; next } front && $0 == "---" { front=0; next } !front { print }' "$ROLE_FILE" > "$ROLE_BODY_FILE"
    { printf 'Use canonical Manul role %s; preserve the lifecycle protocol in the task prompt.\n\n' "$OPT_AGENT"; cat "$ROLE_BODY_FILE"; printf '\n\n--- Original Manul task prompt ---\n'; cat "$OPT_PROMPT"; } > "$CURRENT_PROMPT_FILE" || fail 1 "Could not prepare role prompt"
  else
    printf '[%s] codex-adapter: WARN: canonical role %s is unavailable; using the selected backend default\n' "$(date -Is)" "$OPT_AGENT" >> "$OPT_STDERR_FILE"
    cp -- "$OPT_PROMPT" "$CURRENT_PROMPT_FILE" || fail 1 "Could not stage task prompt"
  fi
else
  cp -- "$OPT_PROMPT" "$CURRENT_PROMPT_FILE" || fail 1 "Could not stage task prompt"
fi

if [ "${MANUL_TASK_EXECUTION_KIND:-repository}" = "repository" ]; then
  {
    printf '\n\n%s\n' '## Manul progress checkpoints'
    printf '%s\n' 'At meaningful work milestones, emit one standalone line exactly as:'
    printf '%s\n' 'MANUL_PROGRESS: {"completed":"...","doing":"...","blockers":"...","next":"..."}'
    printf '%s\n' 'Use concise factual statements based only on work actually performed. Empty strings mean unknown/not applicable. Do not emit routine updates, invent progress, or treat heartbeat/elapsed time as progress. Emit a new checkpoint after a substantial milestone or material blocker.'
  } >> "$CURRENT_PROMPT_FILE"
fi

: > "$RAW_STDOUT_FILE"; : > "$RAW_STDERR_FILE"
ProcessRunner_TmpStdout="$RAW_STDOUT_FILE"; ProcessRunner_TmpStderr="$RAW_STDERR_FILE"
printf '[%s] codex-adapter: task=%s attempt=%s session=%s role=%s binary=%s\n' "$(date -Is)" "$OPT_TASK_ID" "$OPT_ATTEMPT" "${OPT_SESSION_ID:-new}" "${OPT_AGENT:-automatic}" "$CODEX_BIN" >> "$OPT_STDERR_FILE"
progress_watcher_pid=""
if [ "${MANUL_TASK_EXECUTION_KIND:-repository}" = "repository" ] && [ -n "${MANUL_TASK_DB:-}" ] && [ -f "$MANUL_SCRIPT_DIR/task-progress-updates.py" ]; then
  python3 "$MANUL_SCRIPT_DIR/task-progress-updates.py" --db "$MANUL_TASK_DB" --task-id "$OPT_TASK_ID" --attempt "$OPT_ATTEMPT" --event-file "$RAW_STDOUT_FILE" --config "$MANUL_CONFIG" --mode "${MANUL_MODE:-bot}" >>"$OPT_STDERR_FILE" 2>&1 &
  progress_watcher_pid=$!
fi
PR_RESULT="$(ProcessRunner.run --timeout "$AGENT_TIMEOUT" --idle-timeout "$AGENT_IDLE_TIMEOUT" --idle-jsonl-file "$RAW_STDOUT_FILE" --idle-tool-timeout "$AGENT_TOOL_IDLE_TIMEOUT" --pid-file "$(manul_task_file_path "$MANUL_TASKS_DIR" "$OPT_TASK_ID" "runtime.pid")" --cwd "$OPT_WORKSPACE" --env "MANUL_PROMPT_FILE=$CURRENT_PROMPT_FILE" --env "MANUL_WORKDIR=$OPT_WORKSPACE" --env "MANUL_SESSION_ID=$OPT_SESSION_ID" --env "CODEX_MODEL=$CODEX_MODEL" -- bash -c '
  bin="$1"
  set -- "$bin" exec --json --cd "$MANUL_WORKDIR" --sandbox workspace-write --ask-for-approval never
  if [ -n "$CODEX_MODEL" ]; then set -- "$@" --model "$CODEX_MODEL"; fi
  if [ -n "$MANUL_SESSION_ID" ]; then set -- "$@" resume "$MANUL_SESSION_ID"; fi
  set -- "$@" -
  exec "$@" < "$MANUL_PROMPT_FILE"
' manul-codex "$CODEX_BIN")"
if [ -n "$progress_watcher_pid" ]; then
  kill "$progress_watcher_pid" 2>/dev/null || true
  wait "$progress_watcher_pid" 2>/dev/null || true
  progress_watcher_pid=""
fi
PR_HEADER="$(printf '%s\n' "$PR_RESULT" | head -1)"
PR_RC="$(printf '%s' "$PR_HEADER" | cut -d'|' -f1)"; PR_DURATION="$(printf '%s' "$PR_HEADER" | cut -d'|' -f2)"
PR_TIMED_OUT="$(printf '%s' "$PR_HEADER" | cut -d'|' -f4)"; PR_TIMEOUT_REASON="$(printf '%s' "$PR_HEADER" | cut -d'|' -f5)"
[ -n "$PR_RC" ] || PR_RC=127; [ -n "$PR_DURATION" ] || PR_DURATION=0; [ -n "$PR_TIMED_OUT" ] || PR_TIMED_OUT=false
FINAL_TEXT="$(jq -sr '[.[] | select(.type == "item.completed" and .item.type == "agent_message") | (.item.text // empty)] | if length > 0 then .[-1] else "" end' "$RAW_STDOUT_FILE" 2>/dev/null || true)"
SESSION_ID="$(jq -sr '[.[] | select(.type == "thread.started") | (.thread_id // empty) | select(length > 0)] | last // ""' "$RAW_STDOUT_FILE" 2>/dev/null || true)"
RUNTIME_ERROR="$(jq -sr '[.[] | select(.type == "turn.failed") | (.error.message // .error.code // "Codex turn failed") | tostring] | last // ""' "$RAW_STDOUT_FILE" 2>/dev/null || true)"
[ -n "$SESSION_ID" ] || SESSION_ID="$OPT_SESSION_ID"
printf '%s' "$FINAL_TEXT" > "$OPT_STDOUT_FILE"
STATUS="FAILED"; EXIT_CODE="$PR_RC"; SUMMARY=""; CAUSE="RUNTIME_FAILURE"
if [ "$PR_TIMED_OUT" = "true" ] || [ "$PR_RC" -eq 124 ]; then
  STATUS="TIMEOUT"; EXIT_CODE=124
  if [ "$PR_TIMEOUT_REASON" = "idle_timeout" ]; then
    SUMMARY="Codex produced no output progress for ${AGENT_IDLE_TIMEOUT}s"; CAUSE="AGENT_NO_PROGRESS_TIMEOUT"
  elif [ "$PR_TIMEOUT_REASON" = "tool_idle_timeout" ]; then
    SUMMARY="Codex tool call produced no completion/progress for ${AGENT_TOOL_IDLE_TIMEOUT}s"; CAUSE="AGENT_TOOL_NO_PROGRESS_TIMEOUT"
  else
    SUMMARY="Codex execution timed out after ${AGENT_TIMEOUT}s"; CAUSE="RUNTIME_TIMEOUT"
  fi
elif [ "$PR_RC" -eq 0 ] && grep -qE '^TASK_NEEDS_USER_BEGIN([[:space:]]|$)' "$OPT_STDOUT_FILE"; then STATUS="BLOCKED"; EXIT_CODE=0; SUMMARY="Codex agent needs user input"; CAUSE="TASK_NEEDS_USER"
elif [ "$PR_RC" -eq 0 ] && grep -qE '^TASK_FAILED([[:space:]:]|$)' "$OPT_STDOUT_FILE"; then STATUS="FAILED"; EXIT_CODE=1; SUMMARY="Codex agent reported TASK_FAILED"; CAUSE="TASK_FAILED"
elif [ "$PR_RC" -eq 0 ] && grep -qE '^TASK_DONE([[:space:]]|$)' "$OPT_STDOUT_FILE"; then STATUS="COMPLETED"; EXIT_CODE=0; SUMMARY="$(grep -E '^TASK_DONE([[:space:]]|$)' "$OPT_STDOUT_FILE" | head -1 | sed -E 's/^TASK_DONE[[:space:]]*//')"; [ -n "$SUMMARY" ] || SUMMARY="Agent completed"; CAUSE="TASK_DONE"
elif [ "$PR_RC" -eq 0 ]; then EXIT_CODE=1; SUMMARY="Codex exited successfully without explicit TASK_DONE"; CAUSE="MISSING_TASK_MARKER"
else if [ -n "$RUNTIME_ERROR" ]; then SUMMARY="Codex runtime failure (details retained in local logs): $RUNTIME_ERROR"; else SUMMARY="Codex CLI exited with code $PR_RC (see local runtime log)"; fi; fi
jq -cn --arg status "$STATUS" --arg task "$OPT_TASK_ID" --arg summary "$SUMMARY" --arg session "$SESSION_ID" --arg duration "$PR_DURATION" --arg cause "$CAUSE" --arg rawLog "$RAW_STDOUT_FILE" --arg rawStderr "$RAW_STDERR_FILE" --arg role "$OPT_AGENT" --argjson exitCode "$EXIT_CODE" '{status:$status,task_id:$task,exit_code:$exitCode,summary:$summary,session_id:$session,duration_s:($duration|tonumber),diagnostics:{runtime:"codex",cause:$cause,raw_log:$rawLog,raw_stderr:$rawStderr,selected_agent:(if $role == "" then null else $role end)}}'
printf '[%s] codex-adapter: exit=%s status=%s duration=%ss cause=%s\n' "$(date -Is)" "$EXIT_CODE" "$STATUS" "$PR_DURATION" "$CAUSE" >> "$OPT_STDERR_FILE"
exit "$EXIT_CODE"
