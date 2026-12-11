#!/usr/bin/env bash
# Regression tests for task-start progress summary formatting.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
eval "$(sed -n '/^task_progress_summary() {/,/^}/p' "$SCRIPT_DIR/manul-daemon.sh")"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "FAIL: $1" >&2; }

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    ok "$label"
  else
    fail "$label (expected='$expected', actual='$actual')"
  fi
}

# Reproduces the reported GitHub issue summary that was cut after 80 chars
# in the middle of the word "from".
issue_prompt='if task is in md file and have link like [title](url) i open links by button from task list items on subtasks list or task list, they are open as url). we need to remove it ) in such cases'
assert_eq "keeps the complete reported task line" "$issue_prompt" "$(task_progress_summary "$issue_prompt")"

# Todo MCP prompts include a generated header before the user's real task.
todo_prompt=$'## Todo task\n\n**Todo task ID:** 112\n\nFix Markdown links in the task list.'
assert_eq "skips generated Todo prompt metadata" "Fix Markdown links in the task list." "$(task_progress_summary "$todo_prompt")"

# Long previews must end on a complete word and carry an explicit ellipsis.
long_prompt=""
for i in $(seq 1 50); do
  long_prompt+="description${i} "
done
long_summary="$(task_progress_summary "$long_prompt")"
case "$long_summary" in
  *"…") ok "long summary indicates that the preview continues" ;;
  *) fail "long summary has an explicit truncation marker" ;;
esac
last_word="${long_summary%…}"
last_word="${last_word##* }"
if [[ " $long_prompt " == *" $last_word "* ]]; then
  ok "long summary truncates on a word boundary"
else
  fail "long summary truncates on a word boundary"
fi
if [ "${#long_summary}" -le 240 ]; then
  ok "long summary respects the preview limit"
else
  fail "long summary respects the preview limit"
fi

echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
