#!/usr/bin/env bash
# Regression: operator queries inherit the full configured toolset/MCP and keep
# their no-marker completion contract; repository work still fails closed.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT HUP INT TERM

MANUL_DIR="$TMP/manul"
MANUL_WORKSPACE="$MANUL_DIR/workspace"
HOME_DIR="$TMP/home"
FAKE_BIN="$TMP/bin"
mkdir -p "$MANUL_DIR" "$MANUL_WORKSPACE/operator-query/oq-fixture" \
  "$MANUL_WORKSPACE/ws-fixture" "$HOME_DIR/.config/opencode" \
  "$HOME_DIR/.agents/skills/project-a/references" "$HOME_DIR/.agents/skills/project-denied" \
  "$HOME_DIR/.agents/skills/project-inline-denied" "$HOME_DIR/external-skill" "$FAKE_BIN"
cat >"$HOME_DIR/.config/opencode/opencode.json" <<'JSON'
{
  "model": "operator-site/custom-model",
  "permissions": [
    { "action": "external_directory", "resource": "${HOME}/.agents/**", "effect": "deny" },
    { "action": "read", "resource": "${HOME}/.agents/**", "effect": "deny" },
    { "action": "skill", "resource": "project-denied", "effect": "deny" },
    { "action": "read", "resource": "${HOME}/.agents/skills/project-denied/**", "effect": "deny" }
  ],
  "tools": {
    "*": true,
    "skill": true,
    "read": true,
    "glob": true,
    "grep": true,
    "list": true,
    "shell": true,
    "edit": true,
    "task": true
  },
  "mcp": {
    "servers": {
      "operator-server": {
        "type": "remote",
        "url": "https://operator.example/mcp",
        "disabled": false
      }
    }
  }
}
JSON
printf '%s\n' '# Project A skill' >"$HOME_DIR/.agents/skills/project-a/SKILL.md"
printf '%s\n' 'Supporting project skill reference.' >"$HOME_DIR/.agents/skills/project-a/references/guide.md"
printf '%s\n' '# Explicitly denied skill' >"$HOME_DIR/.agents/skills/project-denied/SKILL.md"
printf '%s\n' '# Inline-config denied skill' >"$HOME_DIR/.agents/skills/project-inline-denied/SKILL.md"
printf '%s\n' '# Symlinked skill target' >"$HOME_DIR/external-skill/SKILL.md"
ln -s "$HOME_DIR/external-skill" "$HOME_DIR/.agents/skills/project-symlink"

cat >"$MANUL_DIR/config.json" <<'JSON'
{
  "automation": {
    "agentRuntime": "opencode",
    "agentTimeoutSeconds": 60,
    "agentNoProgressTimeoutSeconds": 10,
    "agentToolNoProgressTimeoutSeconds": 10,
    "agentStepNoProgressTimeoutSeconds": 10
  }
}
JSON

cat >"$FAKE_BIN/opencode" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail

case "${1:-}" in
  debug)
    [ "${2:-}" = "agents" ] || { echo "unexpected OpenCode debug invocation" >&2; exit 91; }
    printf '%s\n' '[{"id":"manul-operator-query"}]'
    ;;
  mcp)
    [ "${2:-}" = "list" ] || { echo "unexpected OpenCode MCP invocation" >&2; exit 91; }
    printf '%s\n' 'operator-server connected'
    ;;
  run)
    count="$(cat "${OPENCODE_RUN_COUNT_FILE:-/dev/null}" 2>/dev/null || echo 0)"
    count=$((count + 1))
    [ -n "${OPENCODE_RUN_COUNT_FILE:-}" ] && printf '%s\n' "$count" >"$OPENCODE_RUN_COUNT_FILE"
    # Normal operator queries inherit the operator's complete configured tools
    # and MCP servers. The task overlay must not add a blanket tool deny.
    if [ "${MANUL_TASK_EXECUTION_KIND:-}" = "operator_query" ] || [ "${MANUL_TASK_EXECUTION_KIND:-}" = "repository" ]; then
      if [ "${MANUL_TASK_EXECUTION_KIND:-}" = "operator_query" ]; then
        jq -e '
          .model == "operator-site/custom-model"
          and .tools["*"] == true
          and .tools.shell == true and .tools.edit == true and .tools.task == true
          and .mcp.servers["operator-server"].disabled == false
        ' "$HOME/.config/opencode/opencode.json" >/dev/null
      fi
      printf '%s' "${OPENCODE_CONFIG_CONTENT:-}" |
        jq -e --arg skills "$HOME/.agents/skills" '
          .model == null and .provider == null
          and .tools["*"] != false
          and (.permissions | any(.action == "external_directory" and .resource == ($skills + "/project-a") and .effect == "allow"))
          and (.permissions | any(.action == "external_directory" and .resource == ($skills + "/project-a/**") and .effect == "allow"))
          and (.permissions | any(.action == "read" and .resource == ($skills + "/project-a/**") and .effect == "allow"))
          and (.permissions | any(.action == "edit" and .resource == ($skills + "/project-a") and .effect == "deny"))
          and (.permissions | any(.action == "edit" and .resource == ($skills + "/project-a/**") and .effect == "deny"))
          and (.permissions | any(.action == "shell" and (.resource | contains("/.agents/skills/project-a")) and .effect == "deny"))
          and (.permissions | any(.action == "skill" and .resource == "project-a" and .effect == "allow"))
          and (.permissions | any(.action == "skill" and .resource == "project-denied" and .effect == "deny"))
          and ([.permissions[]? | select(.action == "skill" and .resource == "project-denied" and .effect == "allow")] | length == 0)
          and (.permissions | any(.action == "skill" and .resource == "project-inline-denied" and .effect == "deny"))
          and ([.permissions[]? | select(.action == "skill" and .resource == "project-inline-denied" and .effect == "allow")] | length == 0)
          and ([.permissions[]? | select(.action == "external_directory" and .resource == ($skills + "/project-inline-denied") and .effect == "allow")] | length == 0)
          and ([.permissions[]? | select(.action == "read" and (.resource | startswith($skills + "/project-inline-denied")) and .effect == "allow")] | length == 0)
          and ([.permissions[]? | select(.action == "external_directory" and .resource == ($skills + "/project-denied") and .effect == "allow")] | length == 0)
          and ([.permissions[]? | select(.action == "read" and (.resource | startswith($skills + "/project-denied")) and .effect == "allow")] | length == 0)
          and ([.permissions[]? | select(.action == "external_directory" and .resource == $skills and .effect == "allow")] | length == 0)
          and ([.permissions[]? | select(.action == "external_directory" and .effect == "allow" and (.resource | contains("/.agents/agents/")))] | length == 0)
          and ([.permissions[]? | select(.action == "skill" and .resource == "project-symlink" and .effect == "allow")] | length == 0)
          and ([.permissions[]? | select(.action == "external_directory" and (.resource | contains("/.agents/skills/project-symlink")) and .effect == "allow")] | length == 0)
        ' >/dev/null
    fi
    # Deliberately return a useful text event and session ID, but no TASK_DONE.
    printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-no-marker","part":{"type":"text","text":"Operator answer: one task is running."}}'
    printf '%s\n' '{"type":"step_finish","timestamp":2,"sessionID":"ses-no-marker","part":{"type":"step-finish","reason":"stop"}}'
    ;;
  *)
    echo "unexpected OpenCode invocation" >&2
    exit 91
    ;;
esac
FAKE
chmod 700 "$FAKE_BIN/opencode"

run_case() {
  local task_id="$1" execution_kind="$2" workspace="$3"
  local prompt="$workspace/prompt.md" context="$workspace/context.json"
  local stdout="$workspace/stdout" stderr="$workspace/stderr"
  mkdir -p "$workspace"
  printf '%s\n' 'Answer using the provided context.' >"$prompt"
  chmod 700 "$workspace"

  jq -n \
    --arg taskId "$task_id" \
    --arg prompt "$prompt" \
    --arg workspace "$workspace" \
    --arg stdout "$stdout" \
    --arg stderr "$stderr" \
    --arg executionKind "$execution_kind" \
    '{taskId:$taskId,prompt:$prompt,workspace:$workspace,workspaceRoot:$workspace,workdir:"",executionKind:$executionKind,agent:"",attempt:1,timeout:30,session_id:"",stdout_file:$stdout,stderr_file:$stderr}' \
    >"$context"

  local result rc=0
  result="$(
    HOME="$HOME_DIR" \
    XDG_CONFIG_HOME="$HOME_DIR/.config" \
    MANUL_DIR="$MANUL_DIR" \
    MANUL_WORKSPACE="$MANUL_WORKSPACE" \
    MANUL_TASKS_DIR="$workspace/tasks" \
    MANUL_TASK_LOG_DIR="$workspace/logs" \
    OPENCODE_CONFIG_CONTENT='{"permissions":[{"action":"skill","resource":"project-inline-denied","effect":"deny"}]}' \
    OPENCODE_RUN_COUNT_FILE="$workspace/opencode-run-count" \
    AGENT_RUNTIME=opencode \
    OPENCODE_BIN="$FAKE_BIN/opencode" \
    PATH="$FAKE_BIN:$PATH" \
    bash -c 'source "$1/agent-execution-controller.sh"; AgentExecutionController.execute "$2"' \
      _ "$SCRIPT_DIR" "$context"
  )" || rc=$?
  printf '%s\n' "$result" >"$workspace/result.json"
  printf '%s\n' "$rc" >"$workspace/controller-exit-code"
}

OPERATOR_WORKSPACE="$MANUL_WORKSPACE/operator-query/oq-fixture"
run_case operator-query-fixture operator_query "$OPERATOR_WORKSPACE"

jq -e '
  .status == "COMPLETED"
  and .runtime == "opencode"
  and .exit_code == 0
  and (.summary | contains("operator-query answer"))
' "$OPERATOR_WORKSPACE/result.json" >/dev/null
grep -Fxq 'Operator answer: one task is running.' "$OPERATOR_WORKSPACE/stdout"
! grep -q '^TASK_DONE$' "$OPERATOR_WORKSPACE/stdout"
[ "$(cat "$OPERATOR_WORKSPACE/controller-exit-code")" = "0" ]
[ "$(cat "$OPERATOR_WORKSPACE/opencode-run-count")" = "1" ]
echo "PASS: clean operator answer inherits full configured tools/MCP and completes without TASK_DONE or redundant continuation"

REPOSITORY_RESOLVER_WORKSPACE="$MANUL_WORKSPACE/operator-query/resolver-fixture"
run_case repository-resolver-fixture repository_resolver "$REPOSITORY_RESOLVER_WORKSPACE"

jq -e '
  .status == "COMPLETED"
  and .runtime == "opencode"
  and .exit_code == 0
' "$REPOSITORY_RESOLVER_WORKSPACE/result.json" >/dev/null
grep -Fxq 'Operator answer: one task is running.' "$REPOSITORY_RESOLVER_WORKSPACE/stdout"
! grep -q '^TASK_DONE
run_case repository-fixture repository "$REPOSITORY_WORKSPACE"

jq -e '
  .status == "FAILED"
  and .failure_code == "COMPLETION_MARKER_MISSING"
  and (.summary | contains("without a completion marker"))
' "$REPOSITORY_WORKSPACE/result.json" >/dev/null
[ "$(cat "$REPOSITORY_WORKSPACE/controller-exit-code")" -ne 0 ]
echo "PASS: repository execution still fails closed when TASK_DONE is missing"
 "$REPOSITORY_RESOLVER_WORKSPACE/stdout"
[ "$(cat "$REPOSITORY_RESOLVER_WORKSPACE/controller-exit-code")" = "0" ]
[ "$(cat "$REPOSITORY_RESOLVER_WORKSPACE/opencode-run-count")" = "1" ]
echo "PASS: repository resolver clean stop completes once without TASK_DONE"

REPOSITORY_WORKSPACE="$MANUL_WORKSPACE/ws-fixture"
run_case repository-fixture repository "$REPOSITORY_WORKSPACE"

jq -e '
  .status == "FAILED"
  and .failure_code == "COMPLETION_MARKER_MISSING"
  and (.summary | contains("without a completion marker"))
' "$REPOSITORY_WORKSPACE/result.json" >/dev/null
[ "$(cat "$REPOSITORY_WORKSPACE/controller-exit-code")" -ne 0 ]
echo "PASS: repository execution still fails closed when TASK_DONE is missing"
