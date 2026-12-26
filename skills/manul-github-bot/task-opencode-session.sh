#!/usr/bin/env bash
# Task-scoped OpenCode session discovery and cancellation.
task_opencode_session_from_jsonl() {
  local file="$1"
  [[ -s "$file" ]] || return 1
  jq -Rsr 'split("\n") | [ .[] | try fromjson catch empty | (.sessionID // .session_id // empty) | select(type == "string" and test("^ses_[A-Za-z0-9]+$")) ] | last // empty' "$file" 2>/dev/null
}
task_opencode_session_for_attempt() {
  local log_dir="$1" task_id="$2" attempt="$3" file sid
  [[ "$attempt" =~ ^[1-9][0-9]*$ ]] || return 1
  file="$(manul_task_file_path "$log_dir" "$task_id" "attempt-${attempt}.opencode.current.jsonl")"
  sid="$(task_opencode_session_from_jsonl "$file" || true)"
  if [[ -z "$sid" ]]; then
    file="$(manul_task_file_path "$log_dir" "$task_id" "attempt-${attempt}.opencode.jsonl")"
    sid="$(task_opencode_session_from_jsonl "$file" || true)"
  fi
  [[ -n "$sid" ]] || return 1
  printf '%s\n' "$sid"
}
# 0=confirmed inactive; 1=invalid input; 2=API unavailable; 3=still active.
# This check is read-only so a periodic reconciler can verify a quarantined
# session without repeatedly sending interrupts or delaying task dispatch.
task_opencode_session_verify_inactive() {
  local session_id="$1" opencode_bin="$2" active_output active
  [[ "$session_id" =~ ^ses_[A-Za-z0-9]+$ && -x "$opencode_bin" ]] || return 1
  # The local OpenCode service can take longer than three seconds to answer
  # when its daemon is busy; a timeout must not be mistaken for an unknown session.
  active_output="$(timeout --kill-after=2s 10s "$opencode_bin" api get /api/session/active 217>&- 218>&- 2>/dev/null)" || return 2
  printf '%s' "$active_output" | jq -e 'type == "array" or (.sessions | type == "array") or (.data | type == "object")' >/dev/null 2>&1 || return 2
  active="$(printf '%s' "$active_output" | jq -r --arg sid "$session_id" '
    if type == "array" then
      any(.[]; (.id // .sessionID // "") == $sid)
    elif (.sessions | type) == "array" then
      any(.sessions[]; (.id // .sessionID // "") == $sid)
    elif (.data | type) == "object" then
      (.data | has($sid))
    else
      false
    end
  ' 2>/dev/null)" || return 2
  case "$active" in
    false) return 0 ;;
    true) return 3 ;;
    *) return 2 ;;
  esac
}

task_opencode_abort_and_verify() {
  local session_id="$1" opencode_bin="$2" attempt verify_rc
  [[ "$session_id" =~ ^ses_[A-Za-z0-9]+$ && -x "$opencode_bin" ]] || return 1
  timeout --kill-after=2s 10s "$opencode_bin" api post "/api/session/${session_id}/interrupt" 217>&- 218>&- >/dev/null 2>&1 || true
  for attempt in $(seq 1 20); do
    verify_rc=0
    task_opencode_session_verify_inactive "$session_id" "$opencode_bin" || verify_rc=$?
    case "$verify_rc" in
      0) return 0 ;;
      1|2) return "$verify_rc" ;;
      3) sleep 0.2 ;;
      *) return 2 ;;
    esac
  done
  return 3
}
