#!/usr/bin/env bash
# test_adapters.sh — isolated tests for Manul's runtime abstraction.
#
# These tests never use the production Manul runtime, OpenClaw state, OpenCode
# state, or GitHub. Runtime CLIs are fake executables in per-test temp dirs.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_HOME="$(mktemp -d)"
trap 'rm -rf -- "$TEST_HOME"' EXIT
export HOME="$TEST_HOME"
# Never let a developer's live runtime, MCP credentials, provider keys, or
# OpenCode config override leak into this suite. Every integration exercised
# here uses explicit fixtures and fake CLI binaries.
ISOLATED_ENV_VARS=(
  MANUL_DIR MANUL_CONFIG MANUL_WORKSPACE MANUL_TASK_WORKSPACE_ROOT
  MANUL_TASK_WORKDIR MANUL_TASK_EXECUTION_KIND MANUL_HOST_SKILLS_DIR MANUL_RUNTIME_DIR MANUL_STATE_DIR
  MANUL_DB MANUL_LOG_DIR MANUL_LOCKS_DIR MANUL_TASKS_DIR MANUL_TASK_LOG_DIR
  MANUL_MODE MANUL_TASK_ID MANUL_TASK_DB MANUL_SQLITE_BUSY_TIMEOUT_MS MANUL_OPENCODE_AGENT_TIMEOUT
  MANUL_OPENCODE_NO_PROGRESS_TIMEOUT MANUL_OPENCODE_TOOL_NO_PROGRESS_TIMEOUT
  MANUL_OPENCODE_STEP_NO_PROGRESS_TIMEOUT MANUL_AGENT_RUNTIME
  MANUL_CANONICAL_DIR MANUL_CANONICAL_ROOT MANUL_CANONICAL_BRANCH
  MANUL_JIRA_USER MANUL_JIRA_PASSWORD
  AGENT_RUNTIME ROLE_RUNTIME MANUL_ROLE_RUNTIME
  OPENCODE_CONFIG OPENCODE_CONFIG_CONTENT OPENCODE_CONFIG_DIR OPENCODE_BIN OPENCODE_API_KEY
  OPENCLAW_BIN CODEX_BIN CLAUDE_BIN CLAUDE_CODE_BIN
  FREELLMAPI_API_KEY FREELLMAPI_BASE_URL LITELLM_API_BASE LITELLM_API_KEY LITELLM_MASTER_KEY
  TODO_LOCAL_MCP_TOKEN TODO_LOCAL_MCP_URL TODO_LOCAL_MCP_AVAILABLE TODO_LOCAL_MCP_CONNECTED
  CARACAL_HOME CARACAL_ENV_FILE CARACAL_MCP_URL CARACAL_ACCESS_TOKEN CARACAL_RESOLVE_LIVE CARACAL_MCP_REQUIRED
  FITEO_BASE_URL FITEO_PAT FITEO_MANUL_PAT FITEO_MANUL_SHARE_USER_ID
  TODO_LOCAL_MCP_PLATFORM_OVERRIDE PYTHONPATH PYTHONHOME
  GITHUB_TOKEN GH_TOKEN GITHUB_PERSONAL_ACCESS_TOKEN
  OPENAI_API_KEY ANTHROPIC_API_KEY OPENROUTER_API_KEY LITELLM_API_KEY GOOGLE_API_KEY
  XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME
)

clear_inherited_runtime_environment() {
  local variable
  for variable in "${ISOLATED_ENV_VARS[@]}"; do
    unset "$variable"
  done
}

assert_runtime_environment_isolated() {
  local variable
  for variable in "${ISOLATED_ENV_VARS[@]}"; do
    if [[ -v "$variable" ]]; then
      printf 'FAIL: inherited runtime variable remains set: %s\n' "$variable" >&2
      return 1
    fi
  done
}

clear_inherited_runtime_environment
if [[ "${1:-}" == "--verify-env-isolation" ]]; then
  assert_runtime_environment_isolated || exit 1
  echo "Test environment isolation verified."
  exit 0
fi

# These local test endpoints are handled by the fake OpenCode binaries below.
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); echo "  PASS: $1"; }
fail() { FAIL=$((FAIL + 1)); echo "  FAIL: $1"; }

run_test() {
  local name="$1"
  shift
  echo
  echo "--- $name ---"
  "$@"
}

assert_json_status() {
  local json="$1" expected="$2" label="$3" adapter_stderr_file="${4:-}"
  local actual raw_log raw_stderr
  actual="$(printf '%s' "$json" | jq -r '.status // empty' 2>/dev/null || true)"
  if [ "$actual" = "$expected" ]; then
    ok "$label"
  else
    fail "$label (status=$actual output=$json)"
    # Preserve the useful runtime evidence before the per-test temp directory
    # is removed by its RETURN trap. The adapter already redacts persisted
    # stderr; keep this diagnostic bounded so CI failures stay readable.
    raw_log="$(printf '%s' "$json" | jq -r '.diagnostics.raw_log // empty' 2>/dev/null || true)"
    raw_stderr="$(printf '%s' "$json" | jq -r '.diagnostics.raw_stderr // empty' 2>/dev/null || true)"
    if [ -n "$adapter_stderr_file" ] && [ -f "$adapter_stderr_file" ]; then
      echo "  adapter stderr tail ($adapter_stderr_file):" >&2
      tail -n 60 "$adapter_stderr_file" >&2
    fi
    if [ -n "$raw_log" ] && [ -f "$raw_log" ]; then
      echo "  runtime JSONL tail ($raw_log):" >&2
      tail -n 40 "$raw_log" >&2
    fi
    if [ -n "$raw_stderr" ] && [ -f "$raw_stderr" ]; then
      echo "  runtime stderr tail ($raw_stderr):" >&2
      tail -n 40 "$raw_stderr" >&2
    fi
  fi
}

# ---------------------------------------------------------------------------
# 0. Inherited runtime and credentials cannot reach adapter tests
# ---------------------------------------------------------------------------
test_inherited_runtime_environment_isolation() {
  local output rc variable value
  local -a inherited_env=()
  # Poison every variable in the isolation allow-list. This makes the test fail
  # if a future edit adds a sensitive variable to the list but forgets to unset
  # it before running fixtures.
  for variable in "${ISOLATED_ENV_VARS[@]}"; do
    case "$variable" in
      *_URL|*_BASE_URL) value="http://operator.invalid" ;;
      *_TOKEN|*_PAT|*_KEY|*_PASSWORD) value="poison-$variable" ;;
      *) value="/operator/test-$variable" ;;
    esac
    inherited_env+=("$variable=$value")
  done
  output="$(env "${inherited_env[@]}" bash "$SCRIPT_DIR/test_adapters.sh" --verify-env-isolation 2>&1)"
  rc=$?
  if [ "$rc" -eq 0 ] && printf '%s' "$output" | grep -Fq "Test environment isolation verified."; then
    ok "adapter tests clear all inherited Manul paths, MCP credentials, provider keys, and OpenCode config"
  else
    fail "adapter test environment isolation failed (rc=$rc): $output"
  fi
}

# ---------------------------------------------------------------------------
# 1. ProcessRunner mock
# ---------------------------------------------------------------------------
test_process_runner_mock() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  local result
  result="$(
    MANUL_DIR="$tmp/runtime" \
    bash -c '
      source "$1/manul-paths.sh"
      source "$1/process-runner.sh"
      ProcessRunner_MockMode=true
      ProcessRunner.fixture 0 2.5 false false
      ProcessRunner.fixture_stdout "TASK_DONE mocked"
      ProcessRunner.run --timeout 60 --cwd "$2" -- fake run
    ' _ "$SCRIPT_DIR" "$tmp"
  )"

  local header
  header="$(printf '%s\n' "$result" | head -1)"
  [ "$header" = "0|2.5|false|false" ] \
    && ok "ProcessRunner mock returns configured fixture" \
    || fail "ProcessRunner mock returned: $header"
  printf '%s\n' "$result" | grep -q 'TASK_DONE mocked' \
    && ok "ProcessRunner mock forwards stdout" \
    || fail "ProcessRunner mock did not forward stdout"
}

# ---------------------------------------------------------------------------
# 2. ProcessRunner production cwd + env
# ---------------------------------------------------------------------------
test_process_runner_cwd_env() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  mkdir -p "$tmp/work"
  local result
  result="$(
    MANUL_DIR="$tmp/runtime" \
    bash -c '
      source "$1/manul-paths.sh"
      source "$1/process-runner.sh"
      ProcessRunner_TmpStdout="$2/out.txt"
      ProcessRunner_TmpStderr="$2/err.txt"
      ProcessRunner.run --cwd "$2/work" --env TEST_MANUL_VALUE=present -- sh -c '"'"'printf "%s\n" "$PWD"; printf "%s\n" "$TEST_MANUL_VALUE"'"'"'
    ' _ "$SCRIPT_DIR" "$tmp"
  )"
  local header
  header="$(printf '%s\n' "$result" | head -1)"
  if [ "${header%%|*}" = "0" ]; then
    ok "ProcessRunner production command succeeds"
  else
    fail "ProcessRunner production command rc=${header%%|*}"
  fi
  grep -Fxq "$tmp/work" "$tmp/out.txt" \
    && ok "ProcessRunner enforces --cwd" \
    || fail "ProcessRunner ignored --cwd"
  grep -Fxq "present" "$tmp/out.txt" \
    && ok "ProcessRunner enforces --env" \
    || fail "ProcessRunner ignored --env"
}

# ---------------------------------------------------------------------------
# 2b. ProcessRunner terminates an isolated runtime after output stalls
# ---------------------------------------------------------------------------
test_process_runner_idle_timeout() {
  local tmp result rc header elapsed start
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/work"
  start="$(date +%s)"
  result="$(MANUL_DIR="$tmp/runtime" bash -c '
    source "$1/manul-paths.sh"
    source "$1/process-runner.sh"
    ProcessRunner_TmpStdout="$2/out.jsonl"
    ProcessRunner_TmpStderr="$2/err.log"
    printf '%s\n' '{"type":"step_start"}' > "$2/out.jsonl"
    ProcessRunner.run --timeout 20 --idle-timeout 2 --cwd "$2/work" -- sleep 30
  ' _ "$SCRIPT_DIR" "$tmp" "$tmp")"
  rc=$?
  elapsed=$(( $(date +%s) - start ))
  header="$(printf '%s\n' "$result" | head -n 1)"
  [ "${header%%|*}" = "124" ] && ok "ProcessRunner idle watchdog returns timeout code" || fail "ProcessRunner idle timeout rc=${header%%|*} (full=$header rc=$rc)"
  [ "$(printf '%s\n' "$header" | cut -d'|' -f5)" = "idle_timeout" ] && ok "ProcessRunner marks idle timeout distinctly" || fail "ProcessRunner idle marker missing: $header"
  grep -Fq "no stdout/stderr progress for 2s" "$tmp/err.log" && ok "ProcessRunner records idle timeout diagnostics" || fail "ProcessRunner did not write idle timeout diagnostics"
  [ "$elapsed" -lt 10 ] && ok "ProcessRunner kills stalled process before total timeout" || fail "ProcessRunner idle timeout took ${elapsed}s"
}

# ---------------------------------------------------------------------------
# 3. OpenClaw success + JSON escaping
# ---------------------------------------------------------------------------
test_openclaw_success() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"

  cat >"$tmp/bin/openclaw" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >"$MOCK_ARGS_FILE"
printf '%s\n' 'TASK_DONE completed "quoted" path'
exit 0
MOCK
  chmod +x "$tmp/bin/openclaw"
  printf '%s\n' "Do the task" >"$tmp/prompt"
  : >"$tmp/stdout"
  : >"$tmp/stderr"

  local out
  out="$(PATH="$tmp/bin:$PATH" OPENCLAW_BIN="$tmp/bin/openclaw" OPENCODE_BIN=/does/not/exist \
    AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" MOCK_ARGS_FILE="$tmp/args" \
    bash "$SCRIPT_DIR/openclaw-adapter.sh" \
      --task-id oc-1 --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenClawAdapter completes TASK_DONE"
  printf '%s' "$out" | jq empty >/dev/null 2>&1 \
    && ok "OpenClawAdapter always emits valid JSON" \
    || fail "OpenClawAdapter emitted invalid JSON"
  printf '%s' "$out" | jq -e '.summary | contains("quoted")' >/dev/null 2>&1 \
    && ok "OpenClawAdapter JSON-escapes summary" \
    || fail "OpenClawAdapter summary JSON escaping failed"
  grep -q -- "--agent main" "$tmp/args" \
    && ok "OpenClawAdapter selects the main agent" \
    || fail "OpenClawAdapter did not select the main agent"
}

# ---------------------------------------------------------------------------
# 3a. Explicit canonical OpenClaw role is prompt-injected on the same backend
# ---------------------------------------------------------------------------
test_openclaw_explicit_role() {
  local tmp out
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/home/.agents/agents"
  cat >"$tmp/home/.agents/agents/coder.md" <<'ROLE'
---
name: coder
description: adapter test role
---
OPENCLAW_CANONICAL_CODER_INSTRUCTIONS
ROLE
  cat >"$tmp/bin/openclaw" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >"$MOCK_ARGS_FILE"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--message-file" ]; then
    cat "$2" >"$MOCK_MESSAGE_FILE"
    break
  fi
  shift
done
printf '%s\n' 'TASK_DONE openclaw canonical role completed'
MOCK
  chmod +x "$tmp/bin/openclaw"
  printf '%s\n' 'Original Manul task prompt' >"$tmp/prompt"
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCLAW_BIN="$tmp/bin/openclaw" \
    MOCK_ARGS_FILE="$tmp/args" MOCK_MESSAGE_FILE="$tmp/message" \
    AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/openclaw-adapter.sh" \
      --task-id oc-explicit-role --prompt "$tmp/prompt" --workspace "$tmp" \
      --agent coder --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenClaw executes an explicit canonical role"
  grep -q -- '--agent main' "$tmp/args" \
    && ok "OpenClaw canonical role uses the configured main entry point" \
    || fail "OpenClaw canonical role did not use main"
  ! grep -q -- '--agent coder' "$tmp/args" \
    && ok "Canonical Manul role is not confused with an OpenClaw config-agent ID" \
    || fail "Canonical role was incorrectly passed as an OpenClaw config-agent ID"
  grep -Fq 'OPENCLAW_CANONICAL_CODER_INSTRUCTIONS' "$tmp/message" \
    && ok "OpenClaw receives canonical role instructions in its task prompt" \
    || fail "OpenClaw did not receive canonical role instructions"
  grep -Fq 'Original Manul task prompt' "$tmp/message" \
    && ok "OpenClaw role prompt preserves the original task" \
    || fail "OpenClaw role prompt lost the original task"
  ! grep -Fq 'description: adapter test role' "$tmp/message" \
    && ok "OpenClaw role prompt strips YAML frontmatter" \
    || fail "OpenClaw role prompt retained YAML frontmatter"
  [ ! -e "$tmp/runtime/logs/tasks/task-oc-explicit-role.attempt-1.openclaw.role" ] \
    && [ ! -e "$tmp/runtime/logs/tasks/task-oc-explicit-role.attempt-1.openclaw.prompt" ] \
    && ok "OpenClaw removes temporary role prompt files after execution" \
    || fail "OpenClaw leaked temporary role prompt files"

  # The role name remains an allowed Manul role, but its optional definition
  # file is absent. OpenClaw must use its configured main agent and original
  # task prompt rather than failing the task.
  rm -f "$tmp/home/.agents/agents/coder.md"
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCLAW_BIN="$tmp/bin/openclaw" \
    MOCK_ARGS_FILE="$tmp/missing-args" MOCK_MESSAGE_FILE="$tmp/missing-message" \
    AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/openclaw-adapter.sh" \
      --task-id oc-missing-role --prompt "$tmp/prompt" --workspace "$tmp" \
      --agent coder --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/missing-stdout" --stderr-file "$tmp/missing-stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenClaw falls back when an optional canonical role file is missing"
  grep -q -- '--agent main' "$tmp/missing-args" \
    && ok "Missing OpenClaw role uses main" \
    || fail "Missing OpenClaw role did not use main"
  grep -Fq 'Original Manul task prompt' "$tmp/missing-message" \
    && ok "Missing OpenClaw role preserves the original task prompt" \
    || fail "Missing OpenClaw role lost the original prompt"
  ! grep -Fq 'OPENCLAW_CANONICAL_CODER_INSTRUCTIONS' "$tmp/missing-message" \
    && ok "Missing OpenClaw role does not synthesize role instructions" \
    || fail "Missing OpenClaw role unexpectedly injected instructions"
  grep -q 'canonical role coder is unavailable' "$tmp/missing-stderr" \
    && ok "Missing OpenClaw role is reported as a non-blocking warning" \
    || fail "Missing OpenClaw role warning was not emitted"
}

# ---------------------------------------------------------------------------
# 3b. AgentExecutor keeps explicit OpenClaw roles on agentRuntime
# ---------------------------------------------------------------------------
test_agent_executor_openclaw_role_dispatch() {
  local tmp out
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/home/.agents/agents" "$tmp/runtime"
  cat >"$tmp/runtime/config.json" <<'JSON'
{"agents":["coder"],"automation":{"agentRuntime":"openclaw","roleRuntime":"opencode"}}
JSON
  cat >"$tmp/home/.agents/agents/coder.md" <<'ROLE'
---
name: coder
description: dispatcher test role
---
EXECUTOR_OPENCLAW_ROLE_BODY
ROLE
  cat >"$tmp/bin/openclaw" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >"$MOCK_OPENCLAW_ARGS"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--message-file" ]; then cat "$2" >"$MOCK_OPENCLAW_MESSAGE"; break; fi
  shift
done
printf '%s\n' 'TASK_DONE executor-openclaw-role'
MOCK
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' 'unexpected opencode role dispatch' >>"$MOCK_OPENCODE_PROOF"
exit 99
MOCK
  chmod +x "$tmp/bin/openclaw" "$tmp/bin/opencode"
  printf '%s\n' 'Executor original task prompt' >"$tmp/prompt"
  jq -n --arg prompt "$tmp/prompt" --arg workdir "$tmp" --arg stdout "$tmp/stdout" --arg stderr "$tmp/stderr" \
    '{taskId:"executor-openclaw-role",prompt:$prompt,workspace:$workdir,workspaceRoot:$workdir,workdir:$workdir,agent:"coder",attempt:1,timeout:30,session_id:"",stdout_file:$stdout,stderr_file:$stderr}' >"$tmp/context.json"

  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" AGENT_RUNTIME="" MANUL_AGENT_RUNTIME="" \
    ROLE_RUNTIME=opencode MANUL_ROLE_RUNTIME=opencode OPENCLAW_BIN="$tmp/bin/openclaw" \
    OPENCODE_BIN="$tmp/bin/opencode" MOCK_OPENCLAW_ARGS="$tmp/openclaw.args" \
    MOCK_OPENCLAW_MESSAGE="$tmp/openclaw.message" MOCK_OPENCODE_PROOF="$tmp/opencode.proof" \
    MANUL_DIR="$tmp/runtime" bash -c 'source "$1/agent-executor.sh"; AgentExecutor.execute "$2"' _ "$SCRIPT_DIR" "$tmp/context.json")"

  assert_json_status "$out" "COMPLETED" "AgentExecutor runs an explicit canonical role with agentRuntime=openclaw"
  grep -q -- '--agent main' "$tmp/openclaw.args" \
    && ok "AgentExecutor sends OpenClaw roles to the main entry point" \
    || fail "AgentExecutor did not use the OpenClaw main entry point"
  grep -Fq 'EXECUTOR_OPENCLAW_ROLE_BODY' "$tmp/openclaw.message" \
    && ok "AgentExecutor passes the canonical role prompt to OpenClaw" \
    || fail "AgentExecutor did not pass the canonical role prompt"
  [ ! -s "$tmp/opencode.proof" ] \
    && ok "Legacy roleRuntime cannot reroute an explicit role to OpenCode" \
    || fail "Explicit role was incorrectly routed through roleRuntime"
}

# ---------------------------------------------------------------------------
# 3d. Missing Codex and Claude role files fall back to each CLI default
# ---------------------------------------------------------------------------
test_missing_role_files_use_backend_defaults() {
  local tmp out
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/home"
  printf '%s\n' 'Original task prompt for missing role' >"$tmp/prompt"

  cat >"$tmp/bin/codex" <<'MOCK_CODEX'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >"$MOCK_CODEX_ARGS"
cat >"$MOCK_CODEX_PROMPT"
printf '%s\n' '{"type":"thread.started","thread_id":"thread-missing-role"}'
printf '%s\n' '{"type":"item.completed","item":{"type":"agent_message","text":"TASK_DONE codex default"}}'
MOCK_CODEX
  cat >"$tmp/bin/claude" <<'MOCK_CLAUDE'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >"$MOCK_CLAUDE_ARGS"
cat >"$MOCK_CLAUDE_PROMPT"
printf '%s\n' '{"type":"result","result":"TASK_DONE claude default","session_id":"session-missing-role"}'
MOCK_CLAUDE
  chmod +x "$tmp/bin/codex" "$tmp/bin/claude"

  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" CODEX_BIN="$tmp/bin/codex" \
    MOCK_CODEX_ARGS="$tmp/codex.args" MOCK_CODEX_PROMPT="$tmp/codex.prompt" \
    AGENT_RUNTIME=codex MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/codex-adapter.sh" --task-id codex-missing-role \
      --prompt "$tmp/prompt" --workspace "$tmp" --agent coder --attempt 1 \
      --timeout 30 --session-id "" --stdout-file "$tmp/codex.stdout" \
      --stderr-file "$tmp/codex.stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "Codex falls back when an optional canonical role file is missing"
  grep -Fxq 'Original task prompt for missing role' "$tmp/codex.prompt" \
    && ok "Codex receives the original prompt without a missing role wrapper" \
    || fail "Codex did not fall back to the original task prompt"

  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" CLAUDE_BIN="$tmp/bin/claude" \
    MOCK_CLAUDE_ARGS="$tmp/claude.args" MOCK_CLAUDE_PROMPT="$tmp/claude.prompt" \
    AGENT_RUNTIME=claude-code MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/claude-code-adapter.sh" --task-id claude-missing-role \
      --prompt "$tmp/prompt" --workspace "$tmp" --agent coder --attempt 1 \
      --timeout 30 --session-id "" --stdout-file "$tmp/claude.stdout" \
      --stderr-file "$tmp/claude.stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "Claude Code falls back when an optional canonical role file is missing"
  grep -Fxq 'Original task prompt for missing role' "$tmp/claude.prompt" \
    && ok "Claude Code receives the original prompt without a missing role wrapper" \
    || fail "Claude Code did not fall back to the original task prompt"

  cat >"$tmp/bin/openclaw" <<'MOCK_OPENCLAW'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" > "$MOCK_OPENCLAW_ARGS"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--message-file" ]; then
    cat "$2" > "$MOCK_OPENCLAW_PROMPT"
    break
  fi
  shift
done
printf '%s\n' 'TASK_DONE openclaw default'
MOCK_OPENCLAW
  chmod +x "$tmp/bin/openclaw"
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCLAW_BIN="$tmp/bin/openclaw" \
    MOCK_OPENCLAW_ARGS="$tmp/openclaw.args" MOCK_OPENCLAW_PROMPT="$tmp/openclaw.prompt" \
    AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/openclaw-adapter.sh" --task-id openclaw-missing-role \
      --prompt "$tmp/prompt" --workspace "$tmp" --agent coder --attempt 1 \
      --timeout 30 --session-id "" --stdout-file "$tmp/openclaw.stdout" \
      --stderr-file "$tmp/openclaw.stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenClaw falls back when an optional canonical role file is missing"
  grep -q -- '--agent main' "$tmp/openclaw.args" \
    && ok "OpenClaw uses its configured main entry point when the role file is missing" \
    || fail "OpenClaw did not use main for a missing role"
  grep -Fxq 'Original task prompt for missing role' "$tmp/openclaw.prompt" \
    && ok "OpenClaw keeps the original prompt when the canonical role is missing" \
    || fail "OpenClaw did not fall back to the original task prompt"

  cat >"$tmp/bin/opencode" <<'MOCK_OPENCODE'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' "$*" > "$MOCK_OPENCODE_AGENT_CHECK"
  printf '%s\n' '[{"id":"orchestrator"}]'
  exit 0
fi
printf '%s\n' "$*" > "$MOCK_OPENCODE_ARGS"
cat > "$MOCK_OPENCODE_PROMPT"
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-opencode-missing-role","part":{"type":"text","text":"TASK_DONE opencode default"}}'
MOCK_OPENCODE
  chmod +x "$tmp/bin/opencode"
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_OPENCODE_AGENT_CHECK="$tmp/opencode-agent-check" \
    MOCK_OPENCODE_ARGS="$tmp/opencode.args" MOCK_OPENCODE_PROMPT="$tmp/opencode.prompt" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id opencode-missing-role \
      --prompt "$tmp/prompt" --workspace "$tmp" --agent coder --attempt 1 \
      --timeout 30 --session-id "" --stdout-file "$tmp/opencode.stdout" \
      --stderr-file "$tmp/opencode.stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode falls back when a native role is unavailable"
  grep -Fxq 'debug agents' "$tmp/opencode-agent-check" \
    && ok "OpenCode checks native agents through the V2 discovery command" \
    || fail "OpenCode did not use the V2 native-agent discovery command"
  ! grep -q -- '--agent coder' "$tmp/opencode.args" \
    && ok "OpenCode omits an unavailable native agent and preserves configured default_agent" \
    || fail "OpenCode passed a missing native agent to the runtime"
  grep -Fxq 'Original task prompt for missing role' "$tmp/opencode.prompt" \
    && ok "OpenCode keeps the original task prompt when the native agent is missing" \
    || fail "OpenCode lost the original prompt during native-agent fallback"
}

# ---------------------------------------------------------------------------
# 3c. AgentExecutor performs OpenCode preflight without starting the model
# ---------------------------------------------------------------------------
test_agent_executor_opencode_preflight_only() {
  local tmp out workspace workdir
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  workspace="$tmp/runtime/workspace/ws-preflight"
  workdir="$workspace/repos/test-owner/test-repo"
  mkdir -p "$tmp/bin" "$tmp/home" "$workdir"

  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_MODEL_LAUNCH_FILE"
exit 99
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Preflight task prompt' >"$tmp/prompt"
  jq -n --arg prompt "$tmp/prompt" --arg workspace "$workspace" --arg workdir "$workdir" --arg stdout "$tmp/stdout" --arg stderr "$tmp/stderr" \
    '{taskId:"preflight-only",prompt:$prompt,workspace:$workspace,workspaceRoot:$workspace,workdir:$workdir,attempt:1,timeout:30,session_id:"",stdout_file:$stdout,stderr_file:$stderr,preflight_only:true}' >"$tmp/context.json"

  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    MOCK_MODEL_LAUNCH_FILE="$tmp/model-launch" \
    bash -c 'source "$1/agent-executor.sh"; AgentExecutor.execute "$2"' _ "$SCRIPT_DIR" "$tmp/context.json" 2>/dev/null)"

  assert_json_status "$out" "READY" "AgentExecutor returns READY after successful OpenCode preflight"
  printf '%s' "$out" | jq -e '.diagnostics.stage == "runtime_preflight" and .diagnostics.agent_started == false' >/dev/null \
    && ok "OpenCode preflight result explicitly states that the agent did not start" \
    || fail "OpenCode preflight result omitted its non-started state"
  [ ! -s "$tmp/model-launch" ] \
    && ok "OpenCode model is not launched during preflight-only execution" \
    || fail "OpenCode model was launched during preflight-only execution"
  [ ! -e "$workspace/.opencode/plugins/manul_fiteo_create_task.ts" ] \
    && ok "OpenCode adapter does not create the removed Manul plugin" \
    || fail "OpenCode adapter unexpectedly created the removed Manul plugin"
}

# ---------------------------------------------------------------------------
# 3d. OpenCode stderr artifacts survive generic failure classification
# ---------------------------------------------------------------------------
test_opencode_raw_stderr_diagnostic() {
  local tmp out raw_stderr summary
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/home"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' 'ERROR' >&2
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id opencode-stderr --prompt "$tmp/prompt" \
      --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  raw_stderr="$(printf '%s' "$out" | jq -r '.diagnostics.raw_stderr // empty')"
  summary="$(printf '%s' "$out" | jq -r '.summary // empty')"
  [ -n "$raw_stderr" ] && [ -s "$raw_stderr" ] && grep -Fxq 'ERROR' "$raw_stderr" \
    && ok "OpenCode exposes a retained raw stderr artifact for diagnosis" \
    || fail "OpenCode raw stderr artifact is missing or empty"
  ! printf '%s' "$summary" | grep -Fq 'error=ERROR' \
    && ok "A bare ERROR token is not misreported as the actionable runtime error" \
    || fail "OpenCode still reports a bare ERROR token as the runtime diagnostic"
}

# ---------------------------------------------------------------------------
# 3e. OpenCode TASK_DONE followed by a non-zero process exit remains failed
#     and preserves the available diagnostic context in the summary.
# ---------------------------------------------------------------------------
test_opencode_task_done_nonzero_exit_diagnostic() {
  local tmp out rc summary
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/home"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"step_start","timestamp":1000,"sessionID":"ses_done_error","part":{"type":"step-start"}}'
printf '%s\n' '{"type":"text","timestamp":1100,"sessionID":"ses_done_error","part":{"type":"text","text":"TASK_DONE delivered PR"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses_done_error","part":{"type":"step-finish"}}'
printf '%s\n' 'ERROR: transport closed after completion' >&2
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id opencode-done-nonzero --prompt "$tmp/prompt" \
      --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  summary="$(printf '%s' "$out" | jq -r '.summary // empty')"
  assert_json_status "$out" "FAILED" "TASK_DONE followed by a non-zero OpenCode exit remains failed"
  [ "$rc" -eq 1 ] && ok "TASK_DONE/non-zero exit preserves the runtime failure exit code" || fail "TASK_DONE/non-zero exit returned rc=$rc"
  printf '%s' "$summary" | grep -Fq 'error_source=stderr' \
    && ok "TASK_DONE/non-zero summary retains stderr diagnostic source" \
    || fail "TASK_DONE/non-zero summary omitted stderr diagnostic source: $summary"
  printf '%s' "$summary" | grep -Fq 'last_event=step_finish' \
    && ok "TASK_DONE/non-zero summary retains the last OpenCode JSONL event" \
    || fail "TASK_DONE/non-zero summary omitted the last JSONL event: $summary"
  printf '%s' "$summary" | grep -Fq 'duration_s=' \
    && ok "TASK_DONE/non-zero summary retains runtime duration" \
    || fail "TASK_DONE/non-zero summary omitted runtime duration: $summary"
}

# ---------------------------------------------------------------------------
# 3b. OpenClaw clean exit without Manul completion marker
# ---------------------------------------------------------------------------
test_openclaw_no_marker() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/openclaw" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' 'The agent finished without emitting a Manul lifecycle marker.'
exit 0
MOCK
  chmod +x "$tmp/bin/openclaw"
  echo "Do the task" >"$tmp/prompt"

  local out rc
  out="$(PATH="$tmp/bin:$PATH" OPENCLAW_BIN="$tmp/bin/openclaw" AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" bash "$SCRIPT_DIR/openclaw-adapter.sh" --task-id oc-no-marker --prompt "$tmp/prompt" --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "OpenClaw clean exit without marker is rejected"
  [ "$rc" -eq 1 ] && ok "OpenClaw clean exit is converted to adapter failure rc=1" || fail "OpenClaw clean exit rc=$rc"
  ! grep -qE '^TASK_DONE([[:space:]]|$)' "$tmp/stdout" \
    && ok "OpenClaw adapter does not synthesize TASK_DONE" \
    || fail "OpenClaw adapter synthesized TASK_DONE unexpectedly"
}

# ---------------------------------------------------------------------------
# 4. OpenClaw failure
# ---------------------------------------------------------------------------
test_openclaw_failure() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/openclaw" <<'MOCK'
#!/usr/bin/env bash
echo "TASK_FAILED: broken"
exit 1
MOCK
  chmod +x "$tmp/bin/openclaw"
  echo "Do the task" >"$tmp/prompt"

  local out
  out="$(PATH="$tmp/bin:$PATH" OPENCLAW_BIN="$tmp/bin/openclaw" \
    AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/openclaw-adapter.sh" \
      --task-id oc-2 --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "FAILED" "OpenClawAdapter maps failure"
}

# ---------------------------------------------------------------------------
# 5. OpenClaw missing binary
# ---------------------------------------------------------------------------
test_openclaw_missing() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  echo "Do the task" >"$tmp/prompt"
  local out rc
  out="$(PATH="/usr/bin:/bin" OPENCLAW_BIN="" \
    AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/openclaw-adapter.sh" \
      --task-id oc-3 --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  [ "$rc" -eq 127 ] && ok "OpenClawAdapter missing binary rc=127" || fail "OpenClawAdapter missing binary rc=$rc"
}

# ---------------------------------------------------------------------------
# 6. OpenClaw timeout
# ---------------------------------------------------------------------------
test_openclaw_timeout() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/openclaw" <<'MOCK'
#!/usr/bin/env bash
sleep 5
exit 0
MOCK
  chmod +x "$tmp/bin/openclaw"
  echo "Do the task" >"$tmp/prompt"

  local out
  out="$(PATH="$tmp/bin:$PATH" OPENCLAW_BIN="$tmp/bin/openclaw" \
    AGENT_RUNTIME=openclaw MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/openclaw-adapter.sh" \
      --task-id oc-4 --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 1 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "TIMEOUT" "OpenClawAdapter maps timeout"
}

# ---------------------------------------------------------------------------
# 7. OpenCode success — real CLI shape + text normalization
# ---------------------------------------------------------------------------
test_opencode_gradle_prerequisite_preflight() {
  local tmp out rc required detected stage
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/gradle/wrapper"
  cat >"$tmp/gradle/wrapper/gradle-wrapper.properties" <<'PROPERTIES'
distributionUrl=https\://services.gradle.org/distributions/gradle-9.7-bin.zip
PROPERTIES
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf 'invoked\n' >> "$MOCK_OPENCODE_INVOKED"
exit 99
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'The task requires Gradle 8.10 for all builds and tests.' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_OPENCODE_INVOKED="$tmp/opencode-invoked" \
    MANUL_DIR="$tmp/runtime" MANUL_TASK_WORKDIR="$tmp" MANUL_TASK_EXECUTION_KIND=repository \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id opencode-gradle-gate --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?

  assert_json_status "$out" "FAILED" "OpenCode refuses a task with a mismatched required Gradle version"
  [ "$rc" -eq 78 ] && ok "Gradle prerequisite failure has a distinct adapter exit code" || fail "Gradle prerequisite exit code=$rc"
  required="$(printf '%s' "$out" | jq -r '.diagnostics.required_gradle_version // empty')"
  detected="$(printf '%s' "$out" | jq -r '.diagnostics.detected_gradle_version // empty')"
  stage="$(printf '%s' "$out" | jq -r '.diagnostics.stage // empty')"
  [ "$required" = "8.10" ] && [ "$detected" = "9.7" ] && [ "$stage" = "task_prerequisite" ] \
    && ok "Gradle preflight reports required and detected versions" \
    || fail "Gradle preflight diagnostics required=$required detected=$detected stage=$stage"
  printf '%s' "$out" | jq -e '.failure_code == "TASK_PREREQUISITE_FAILED" and .diagnostics.agent_started == false' >/dev/null \
    && ok "Gradle mismatch is a machine-readable pre-agent failure" \
    || fail "Gradle mismatch failure code or agent-started evidence missing"
  [ ! -e "$tmp/opencode-invoked" ] \
    && ok "OpenCode model is not launched after a failed task prerequisite" \
    || fail "OpenCode was launched despite a Gradle version mismatch"
}

test_opencode_success() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/src"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' "$*" > "$MOCK_DISCOVERY_ARGS_FILE"
  printf '%s\n' '[{"id":"build"}]'
  exit 0
fi
printf '%s' "${OPENCODE_CONFIG_CONTENT:-}" |
  jq -e '.model == null and .provider == null' >/dev/null || {
    echo "Manul runtime overlay must not override operator model/provider configuration" >&2
    exit 93
  }
printf '%s\n' "$*" > "$MOCK_ARGS_FILE"
printf '%s\n' "$PWD" > "$MOCK_CWD_FILE"
if [ -n "${MOCK_STDIN_FILE:-}" ]; then cat > "$MOCK_STDIN_FILE"; else cat >/dev/null; fi
printf 'PYTHONPATH=%s\n' "${PYTHONPATH-<unset>}" > "$MOCK_ENV_FILE"
printf 'PYTHONHOME=%s\n' "${PYTHONHOME-<unset>}" >> "$MOCK_ENV_FILE"
printf 'OPENCODE_API_KEY=%s\n' "${OPENCODE_API_KEY-<unset>}" >> "$MOCK_ENV_FILE"
printf '%s\n' '{"type":"step_start","timestamp":1000,"sessionID":"ses_success","part":{"type":"step-start"}}'
printf '%s\n' '{"type":"text","timestamp":1100,"sessionID":"ses_success","part":{"type":"text","text":"TASK_DONE opencode completed"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses_success","part":{"type":"step-finish"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"
  : >"$tmp/stdout"
  : >"$tmp/stderr"

  local out
  mkdir -p "$tmp/home"
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" OPENCLAW_BIN=/does/not/exist \
    OPENCODE_API_KEY="opencode-console-fixture-key" \
    MOCK_ARGS_FILE="$tmp/args" MOCK_DISCOVERY_ARGS_FILE="$tmp/discovery-args" MOCK_CWD_FILE="$tmp/cwd" MOCK_ENV_FILE="$tmp/env" MOCK_STDIN_FILE="$tmp/stdin" \
    PYTHONPATH="/old-workspace/src" PYTHONHOME="/old-workspace/python-home" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-1 --prompt "$tmp/prompt" --workspace "$tmp" \
      --agent build --attempt 1 --timeout 30 --session-id "" --auto \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCodeAdapter completes JSON-mode TASK_DONE"
  head -c "$(wc -c < "$tmp/prompt")" "$tmp/stdin" > "$tmp/stdin-original-prefix"
  cmp -s "$tmp/prompt" "$tmp/stdin-original-prefix" \
    && ok "OpenCodeAdapter sends the original prompt byte-for-byte at the start of stdin" \
    || fail "OpenCodeAdapter did not preserve the original prompt at the start of stdin"
  grep -Fq 'Runtime capability snapshot (generated by Manul)' "$tmp/stdin" \
    && ok "OpenCodeAdapter appends runtime capability context to stdin" \
    || fail "OpenCodeAdapter did not append runtime capability context"
  ! grep -Fq "Do the task" "$tmp/args" \
    && ok "OpenCodeAdapter keeps prompt contents out of argv" \
    || fail "OpenCodeAdapter still passes prompt contents as an argument"
  grep -q -- '--format json' "$tmp/args" && ok "OpenCodeAdapter requests JSON event format" || fail "OpenCodeAdapter did not request --format json"
  ! grep -q -- '--standalone' "$tmp/args" && ok "OpenCodeAdapter uses the shared OpenCode server for task runs" || fail "OpenCodeAdapter unexpectedly requests standalone execution"
  ! grep -q -- '--standalone' "$tmp/discovery-args" && ok "OpenCode agent discovery uses the shared background server" || fail "OpenCode agent discovery unexpectedly requests standalone execution"
  grep -qx 'OPENCODE_API_KEY=opencode-console-fixture-key' "$tmp/env" && ok "OpenCodeAdapter preserves operator OpenCode Console authentication" || fail "OpenCodeAdapter dropped OPENCODE_API_KEY"
  grep -Fxq "$tmp" "$tmp/cwd" && ok "OpenCodeAdapter launches OpenCode from the assigned workspace" || fail "OpenCodeAdapter did not set OpenCode working directory to the assigned workspace"
  ! grep -Eq '(^|[[:space:]])--dir([[:space:]]|$)' "$tmp/args" && ok "OpenCodeAdapter does not pass the unsupported --dir flag to OpenCode 2.x" || fail "OpenCodeAdapter still passes unsupported --dir to opencode run"
  grep -q -- '--agent build' "$tmp/args" && ok "OpenCodeAdapter passes agent selection" || fail "OpenCodeAdapter ignored --agent"
  ! grep -Eq '(^|[[:space:]])--model([[:space:]]|$)' "$tmp/args" \
    && ok "OpenCodeAdapter leaves model selection to the OpenCode config" \
    || fail "OpenCodeAdapter unexpectedly overrides the OpenCode model"
  grep -q -- '--auto' "$tmp/args" && ok "OpenCodeAdapter forwards native --auto" || fail "OpenCodeAdapter ignored --auto"
  grep -q '^TASK_DONE opencode completed$' "$tmp/stdout" \
    && ok "OpenCodeAdapter normalizes text events to task output" \
    || fail "OpenCodeAdapter lost TASK_DONE marker"
  printf '%s' "$out" | jq -r '.session_id' | grep -qx 'ses_success' \
    && ok "OpenCodeAdapter returns runtime session ID" \
    || fail "OpenCodeAdapter did not return session ID"
  printf '%s' "$out" | jq -r '.diagnostics.selected_agent' | grep -qx 'build' \
    && ok "OpenCodeAdapter records the selected role in its diagnostics" \
    || fail "OpenCodeAdapter selected role diagnostic missing"
  grep -Fq 'role=build' "$tmp/stderr" \
    && ok "OpenCodeAdapter startup log records the selected role" \
    || fail "OpenCodeAdapter startup log omitted the selected role"
  grep -Fxq "PYTHONPATH=$tmp/src:$tmp" "$tmp/env" \
    && ok "OpenCode process gets only the current task's Python import roots" \
    || fail "OpenCode PYTHONPATH was not task-scoped: $(cat "$tmp/env" 2>/dev/null || true)"
  grep -qx 'PYTHONHOME=<unset>' "$tmp/env" \
    && ok "OpenCode process does not inherit stale PYTHONHOME" \
    || fail "OpenCode inherited stale PYTHONHOME: $(cat "$tmp/env" 2>/dev/null || true)"
  [ ! -d "$tmp/.opencode/plugins" ] && [ ! -d "$tmp/.opencode" ] \
    && ok "Adapter removes only the empty task-local config directories it created" \
    || fail "Adapter leaked empty task-local config directories"
}

# ---------------------------------------------------------------------------
# ---------------------------------------------------------------------------
# 7b. A project-owned file with the old plugin name is preserved
# ---------------------------------------------------------------------------
test_opencode_manul_tool_collision() {
  local tmp out
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/home" "$tmp/.opencode/plugins"
  printf '%s\n' 'operator-owned tool' > "$tmp/.opencode/plugins/manul_fiteo_create_task.ts"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
[ -z "${OPENCODE_CONFIG_CONTENT:-}" ] || jq -e . <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
cat >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-tool-collision","part":{"type":"text","text":"TASK_DONE native MCP"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" > "$tmp/prompt"
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MANUL_DIR="$tmp/runtime" AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-tool-collision \
      --prompt "$tmp/prompt" --workspace "$tmp" --attempt 1 --timeout 10 \
      --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode does not require a removed Manul plugin"
  [ "$(cat "$tmp/.opencode/plugins/manul_fiteo_create_task.ts")" = "operator-owned tool" ] \
    && ok "OpenCode adapter preserves a same-named operator-owned project tool" \
    || fail "OpenCode adapter changed an operator-owned project tool"
}

# ---------------------------------------------------------------------------
# 7c. Task-scoped OpenCode config keeps sibling workspaces denied
# ---------------------------------------------------------------------------
test_opencode_task_scoped_config() {
  local tmp global_config active_workspace sibling_workspace custom_workspace_base custom_manul_dir primary_checkout before_hash output
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  custom_workspace_base="$tmp/custom task workspaces"
  custom_manul_dir="$tmp/custom Manul runtime"
  active_workspace="$custom_workspace_base/ws-active"
  sibling_workspace="$custom_workspace_base/ws-sibling"
  primary_checkout="$active_workspace/repos/test-owner/test-repo"
  mkdir -p "$tmp/bin" "$tmp/home/.config/opencode" "$primary_checkout" "$sibling_workspace"
  global_config="$tmp/home/.config/opencode/opencode.jsonc"
  cat >"$global_config" <<JSONC
{
  // Operator-owned JSONC: Manul must leave this file byte-identical.
  "model": "test/provider",
  "mcp": { "servers": { "operator-server": { "type": "remote", "url": "https://example.invalid/mcp", }, }, },
  "permissions": [
    { "action": "external_directory", "resource": "/operator/protected/*", "effect": "deny" },
  ],
  // Legacy permission object must be migrated into the temporary V2 overlay.
  "permission": { "bash": "ask" },
}
JSONC
  mkdir -p "$primary_checkout/.opencode"
  cat >"$primary_checkout/.opencode/opencode.jsonc" <<'PROJECT_JSONC'
{
  // Project-level rule must also survive the temporary Manul overlay.
  "permissions": [
    { "action": "edit", "resource": "generated/**", "effect": "deny", },
  ],
}
PROJECT_JSONC
  before_hash="$(sha256sum "$global_config" | awk '{print $1}')"
  project_before_hash="$(sha256sum "$primary_checkout/.opencode/opencode.jsonc" | awk '{print $1}')"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' '[{"id":"coder"}]'
  exit 0
fi
[ "${OPENCODE_CONFIG:-}" = "$HOME/.config/opencode/opencode.jsonc" ] || {
  echo "OPENCODE_CONFIG was replaced" >&2; exit 65;
}
base_real="$(cd "$MANUL_WORKSPACE" && pwd -P)"
task_real="$(cd "$MANUL_TASK_WORKSPACE_ROOT" && pwd -P)"
jq -e --arg base "$base_real" --arg task "$task_real" '
  def idx($a;$r;$e): ([.permissions|to_entries[]|select(.value.action==$a and .value.resource==$r and .value.effect==$e)|.key]|last // -1);
  (idx("external_directory";($base|rtrimstr("/") + "/*");"deny")) as $deny
  | (idx("external_directory";$task;"allow")) as $root
  | (idx("external_directory";($task|rtrimstr("/") + "/*");"allow")) as $children
  | ($deny>=0) and ($root>$deny) and ($children>$root)
  and any(.permissions[]; .action=="external_directory" and .resource=="/operator/protected/*" and .effect=="deny")
  and any(.permissions[]; .action=="shell" and .resource=="*" and .effect=="ask")
  and any(.permissions[]; .action=="edit" and .resource=="generated/**" and .effect=="deny")
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-scope","part":{"type":"text","text":"TASK_DONE scoped config"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do task" >"$tmp/prompt"; : >"$tmp/stdout"; : >"$tmp/stderr"
  output="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" OPENCODE_CONFIG="$global_config" \
    MANUL_DIR="$custom_manul_dir" MANUL_WORKSPACE="$custom_workspace_base" \
    MANUL_TASK_WORKSPACE_ROOT="$active_workspace" MANUL_TASK_WORKDIR="$primary_checkout" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id scope --prompt "$tmp/prompt" \
      --workspace "$active_workspace" --attempt 1 --timeout 10 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$output" "COMPLETED" "OpenCode runs with a task-scoped inline overlay"
  [ "$(sha256sum "$global_config" | awk '{print $1}')" = "$before_hash" ] \
    && ok "operator JSONC remains byte-identical" || fail "operator JSONC changed"
  [ "$(sha256sum "$primary_checkout/.opencode/opencode.jsonc" | awk '{print $1}')" = "$project_before_hash" ] \
    && ok "project OpenCode JSONC remains byte-identical" || fail "project OpenCode JSONC changed"
  if find "$tmp" -maxdepth 1 -type d -name 'manul-opencode-config.*' | grep -q .; then
    fail "temporary overlay directory leaked"
  else
    ok "temporary task overlay directory is cleaned"
  fi
}


# ---------------------------------------------------------------------------
# 7d. Monitor runs and follow-up tasks receive only the exact persistent
# monitor workspace, without exposing its parent or sibling directories.
# ---------------------------------------------------------------------------
test_opencode_monitor_workspace_access() {
  local tmp home task_base manul_dir monitor_root monitor_dir monitor_workspace task_workspace primary_checkout global_config output
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"
  task_base="$tmp/task workspaces"
  manul_dir="$tmp/manul runtime"
  monitor_root="$manul_dir/monitors"
  monitor_dir="$monitor_root/prompt-monitor"
  monitor_workspace="$monitor_dir/workspace"
  task_workspace="$task_base/ws-active"
  primary_checkout="$task_workspace/repos/test-owner/test-repo"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$primary_checkout" "$monitor_workspace" "$task_base"
  printf '%s\n' '{"id":"prompt-monitor","name":"Prompt monitor"}' > "$monitor_dir/monitor.json"
  global_config="$home/.config/opencode/opencode.jsonc"
  cat >"$global_config" <<'JSONC'
{
  "model": "test/provider",
  "permission": { "bash": "ask" }
}
JSONC
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' '[{"id":"coder"}]'
  exit 0
fi
[ "${OPENCODE_CONFIG:-}" = "$HOME/.config/opencode/opencode.jsonc" ] || exit 65
monitor_real="$(realpath -e -- "$EXPECTED_MONITOR_WORKSPACE")"
parent_real="$(dirname -- "$monitor_real")"
monitor_root_real="$(dirname -- "$parent_real")"
jq -e --arg monitor "$monitor_real" --arg parent "$parent_real" --arg root "$monitor_root_real" '
  any(.permissions[]; .action=="external_directory" and .resource==$monitor and .effect=="allow")
  and any(.permissions[]; .action=="external_directory" and .resource==($monitor + "/*") and .effect=="allow")
  and any(.permissions[]; .action=="external_directory" and .resource==$root and .effect=="deny")
  and any(.permissions[]; .action=="external_directory" and .resource==($root + "/*") and .effect=="deny")
  and (all(.permissions[]; .action!="external_directory" or .resource!=$parent or .effect!="allow"))
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-monitor-scope","part":{"type":"text","text":"TASK_DONE monitor scoped access"}}'
MOCK
  chmod +x "$tmp/bin/opencode"

  echo "Follow-up task uses monitor state" > "$tmp/prompt"
  : > "$tmp/stdout"
  : > "$tmp/stderr"
  output="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" OPENCODE_CONFIG="$global_config" \
    MANUL_DIR="$manul_dir" MANUL_WORKSPACE="$task_base" MANUL_MONITORS_DIR="$monitor_root" \
    MANUL_TASK_WORKSPACE_ROOT="$task_workspace" MANUL_TASK_WORKDIR="$primary_checkout" \
    MANUL_TASK_EXECUTION_KIND=repository MANUL_TASK_MONITOR_ID=prompt-monitor \
    MANUL_TASK_MONITOR_WORKSPACE="$monitor_workspace" EXPECTED_MONITOR_WORKSPACE="$monitor_workspace" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id monitor-follow-up --prompt "$tmp/prompt" \
      --workspace "$task_workspace" --attempt 1 --timeout 10 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$output" "COMPLETED" "Follow-up task receives scoped access to its monitor workspace"

  # A scheduled monitor itself uses that persistent workspace as its primary
  # execution root, with no repository checkout.
  output="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" OPENCODE_CONFIG="$global_config" \
    MANUL_DIR="$manul_dir" MANUL_WORKSPACE="$task_base" MANUL_MONITORS_DIR="$monitor_root" \
    MANUL_TASK_WORKSPACE_ROOT="$monitor_workspace" MANUL_TASK_MONITOR_ID=prompt-monitor \
    MANUL_TASK_MONITOR_WORKSPACE="$monitor_workspace" MANUL_TASK_EXECUTION_KIND=monitor \
    EXPECTED_MONITOR_WORKSPACE="$monitor_workspace" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id monitor-run --prompt "$tmp/prompt" \
      --workspace "$monitor_workspace" --attempt 1 --timeout 10 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$output" "COMPLETED" "Scheduled monitor executes inside the same scoped persistent workspace"
}

# ---------------------------------------------------------------------------
# 7e. An empty explicit JSONC template must not hide the configured JSON model
# ---------------------------------------------------------------------------
test_opencode_recovers_configured_model_from_empty_jsonc() {
  local tmp home workspace json_config jsonc_config before_json before_jsonc output
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"
  workspace="$home/.manul/workspace/operator-query/oq-config-recovery"
  json_config="$home/.config/opencode/opencode.json"
  jsonc_config="$home/.config/opencode/opencode.jsonc"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$workspace"
  mkdir -p "$home/.manul"
  cat >"$json_config" <<'JSON'
{
  "model": "operator-site/custom-model",
  "provider": {
    "operator-site": {
      "npm": "@ai-sdk/openai-compatible",
      "name": "Operator Site Provider",
      "options": {
        "baseURL": "https://operator-site.example/v1",
        "apiKey": "test-only-key"
      },
      "models": {
        "custom-model": { "name": "custom-model" }
      }
    }
  }
}
JSON
  cat >"$jsonc_config" <<'JSONC'
{
  "$schema": "https://opencode.ai/config.json"
}
JSONC
  cat >"$home/.manul/config.json" <<'CONFIG'
{
  "automation": {
    "agentRuntime": "opencode",
    "agentTimeoutSeconds": 30,
    "agentNoProgressTimeoutSeconds": 10,
    "agentToolNoProgressTimeoutSeconds": 10,
    "agentStepNoProgressTimeoutSeconds": 10
  }
}
CONFIG
  before_json="$(sha256sum "$json_config" | awk '{print $1}')"
  before_jsonc="$(sha256sum "$jsonc_config" | awk '{print $1}')"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-}" in
  debug)
    [ "${2:-}" = "agents" ] || { echo "unexpected OpenCode debug invocation" >&2; exit 91; }
    [ "${OPENCODE_CONFIG:-}" = "$HOME/.config/opencode/opencode.json" ] || {
      echo "empty JSONC config was not recovered before agent discovery" >&2
      exit 65
    }
    jq -e '.model == "operator-site/custom-model" and (.provider["operator-site"] | type == "object")' \
      "$OPENCODE_CONFIG" >/dev/null
    printf '%s\n' '[{"id":"manul-operator-query"}]'
    ;;
  run)
    [ "${OPENCODE_CONFIG:-}" = "$HOME/.config/opencode/opencode.json" ] || {
      echo "OpenCode run did not receive the configured JSON file" >&2
      exit 65
    }
    jq -e '.model == "operator-site/custom-model" and (.provider["operator-site"] | type == "object")' \
      "$OPENCODE_CONFIG" >/dev/null
    jq -e '
      .tools["*"] != false
      and .model == null
      and .provider == null
    ' <<<"${OPENCODE_CONFIG_CONTENT:-}" >/dev/null
    cat >/dev/null
    printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-config-recovery","part":{"type":"text","text":"TASK_DONE recovered operator model config"}}'
    ;;
  *)
    echo "unexpected OpenCode invocation: $*" >&2
    exit 91
    ;;
esac
MOCK
  chmod 700 "$tmp/bin/opencode"
  printf '%s\n' 'Answer from the supplied snapshot.' >"$tmp/prompt"
  : >"$tmp/stdout"
  : >"$tmp/stderr"
  output="$(
    HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
      OPENCODE_CONFIG="$jsonc_config" \
      MANUL_DIR="$home/.manul" MANUL_WORKSPACE="$home/.manul/workspace" \
      MANUL_TASK_WORKSPACE_ROOT="$workspace" MANUL_TASK_EXECUTION_KIND=operator_query \
      AGENT_RUNTIME=opencode \
      bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id config-recovery \
        --prompt "$tmp/prompt" --workspace "$workspace" --attempt 1 --timeout 20 \
        --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null
  )"
  assert_json_status "$output" "COMPLETED" "OpenCode recovers the configured model when explicit JSONC is only an empty template"
  grep -Fq 'recovered configured OpenCode JSON from an explicit JSONC file with no model' "$tmp/stderr" \
    && ok "OpenCode records the process-local config recovery" \
    || fail "OpenCode did not record the config recovery"
  [ "$(sha256sum "$json_config" | awk '{print $1}')" = "$before_json" ] \
    && ok "recovered operator JSON remains byte-identical" \
    || fail "recovered operator JSON was modified"
  [ "$(sha256sum "$jsonc_config" | awk '{print $1}')" = "$before_jsonc" ] \
    && ok "empty operator JSONC remains byte-identical" \
    || fail "operator JSONC was modified during config recovery"
}

# 7b. Large OpenCode prompts must not exceed the per-argument OS limit
# ---------------------------------------------------------------------------
test_opencode_large_prompt_uses_stdin() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"

  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$MOCK_ARGS_FILE"
cat > "$MOCK_STDIN_FILE"
printf '%s\n' '{"type":"text","timestamp":1100,"sessionID":"ses_large","part":{"type":"text","text":"TASK_DONE large prompt accepted"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  # 200 KB exceeds Linux's per-argument limit (MAX_ARG_STRLEN) but is a valid
  # stdin payload. This reproduces the former /usr/bin/timeout E2BIG failure.
  head -c 200000 /dev/zero | tr '\0' 'x' > "$tmp/prompt"

  local out
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_ARGS_FILE="$tmp/args" MOCK_STDIN_FILE="$tmp/stdin" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-large-prompt --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode accepts prompts larger than the OS per-argument limit"
  head -c "$(wc -c < "$tmp/prompt")" "$tmp/stdin" > "$tmp/stdin-original-prefix"
  cmp -s "$tmp/prompt" "$tmp/stdin-original-prefix" \
    && ok "large prompt reaches OpenCode byte-for-byte as the stdin prefix" \
    || fail "large prompt was truncated or changed before OpenCode received it"
  grep -Fq 'Runtime capability snapshot (generated by Manul)' "$tmp/stdin" \
    && ok "large prompt keeps the appended runtime capability context" \
    || fail "large prompt lost the appended runtime capability context"
  if grep -Fq "$(head -c 256 "$tmp/prompt")" "$tmp/args"; then
    fail "large prompt content remains in OpenCode argv"
  else
    ok "large prompt content is absent from OpenCode argv"
  fi
}

# ---------------------------------------------------------------------------
# 8. OpenCode normal exit without TASK_DONE retains the session for continuation
# ---------------------------------------------------------------------------
test_opencode_no_marker_continuation() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
count="$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)"
count=$((count + 1))
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
printf '%s\n' '{"type":"error","timestamp":1000,"sessionID":"ses_no_marker","error":{"message":"maximum steps reached"}}'
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"

  local out rc
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_COUNT_FILE="$tmp/count" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-no-marker --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "NEEDS_CONTINUATION" "OpenCode normal step-boundary exit without TASK_DONE requests continuation"
  [ "$rc" -eq 1 ] && ok "OpenCode no-marker continuation returns retryable rc=1" || fail "OpenCode no-marker continuation rc=$rc"
  printf '%s' "$out" | jq -r '.session_id' | grep -qx 'ses_no_marker' \
    && ok "OpenCode no-marker continuation retains session ID" \
    || fail "OpenCode no-marker continuation lost session ID"
  [ "$(cat "$tmp/count")" = "4" ] \
    && ok "OpenCode retries three times internally by default without returning between step-limit hits" \
    || fail "OpenCode invocation count was $(cat "$tmp/count" 2>/dev/null || echo missing), expected 4"
}

# ---------------------------------------------------------------------------
# 8b. OpenCode reaches TASK_DONE through an internal same-session continuation
# ---------------------------------------------------------------------------
test_opencode_step_limit_resumes_inside_attempt() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"opencodeMaxStepLimitContinuations":1}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
count="$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)"
count=$((count + 1))
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
printf '%s\n' "$*" >>"$MOCK_ARGS_FILE"
if [ "$count" -eq 1 ]; then
  printf '%s\n' '{"type":"error","timestamp":1000,"sessionID":"ses_internal","error":{"message":"maximum steps reached"}}'
  exit 1
fi
printf '%s\n' '{"type":"text","timestamp":1100,"sessionID":"ses_internal","part":{"type":"text","text":"TASK_DONE resumed after step limit"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses_internal","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"

  local out rc
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_COUNT_FILE="$tmp/count" MOCK_ARGS_FILE="$tmp/args" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-internal-resume --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?

  assert_json_status "$out" "COMPLETED" "OpenCode completes the task after an internal step-limit continuation"
  [ "$rc" -eq 0 ] && ok "Internal continuation returns success to the same Manul attempt" || fail "Internal continuation rc=$rc"
  [ "$(cat "$tmp/count")" = "2" ] && ok "Configured limit allows one internal continuation" || fail "Internal invocation count=$(cat "$tmp/count" 2>/dev/null || echo missing)"
  grep -Fq -- '--session ses_internal' "$tmp/args" && ok "Internal continuation resumes the original OpenCode session" || fail "Internal continuation did not pass the session ID"
  ! grep -q -- '--standalone' "$tmp/args" && ok "Initial and resumed turns both reuse the shared OpenCode service" || fail "A resumed OpenCode turn unexpectedly requested a standalone server"
  ! grep -Eq '(^|[[:space:]])--model([[:space:]]|$)' "$tmp/args" && ok "Initial and resumed turns leave model selection to OpenCode config" || fail "A resumed OpenCode turn unexpectedly overrides the configured model"
  printf '%s' "$out" | jq -r '.session_id' | grep -qx 'ses_internal' && ok "Final result retains the resumed OpenCode session identity" || fail "Final session identity missing"
  grep -Fq "TASK_DONE resumed after step limit" "$tmp/stdout" && ok "Final text/control marker is normalized from the resumed run" || fail "TASK_DONE marker missing from normalized output"
  [ -f "$tmp/runtime/logs/tasks/task-oc-internal-resume.attempt-1.opencode.jsonl" ] && ok "All inner invocations are retained in the same attempt log" || fail "Aggregated per-attempt runtime log missing"
}

# ---------------------------------------------------------------------------
# 8. OpenCode normal stop without TASK_DONE
# ---------------------------------------------------------------------------
test_opencode_step_limit_text_is_not_authoritative() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"opencodeMaxStepLimitContinuations":3}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
count="$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)"
count="$((count + 1))"
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
printf '%s\n' '{"type":"tool_use","timestamp":1000,"sessionID":"ses_false_limit","part":{"type":"tool-use","tool":"bash","state":{"status":"completed","input":{"note":"maximum steps reached"}}}}'
printf '%s\n' '{"type":"text","timestamp":1100,"sessionID":"ses_false_limit","part":{"type":"text","text":"Documentation mentions maximum steps reached"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses_false_limit","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" MOCK_COUNT_FILE="$tmp/count" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-false-step-limit --prompt "$tmp/prompt" --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc="$?"
  assert_json_status "$out" "FAILED" "Text/tool payload mentioning a step limit is not a runtime step-limit event"
  [ "$rc" -eq 1 ] && ok "False-positive step-limit text remains a failure" || fail "False-positive step-limit rc=$rc"
  [ "$(cat "$tmp/count")" = "1" ] && ok "False-positive step-limit text does not trigger a same-session continuation" || fail "False-positive step-limit text triggered another invocation"
  printf '%s' "$out" | jq -r '.failure_code // empty' | grep -qx 'COMPLETION_MARKER_MISSING' && ok "False-positive step-limit text is classified as a missing completion marker" || fail "False-positive step-limit failure code was not COMPLETION_MARKER_MISSING"
}


test_opencode_tool_payload_cannot_emit_completion_marker() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\\n' '{"automation":{"opencodeMaxMissingMarkerContinuations":0}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"tool_use","timestamp":1000,"sessionID":"ses-payload-marker","part":{"type":"tool-use","tool":"bash","state":{"status":"completed","input":{"note":"TASK_DONE must not be trusted"},"output":"TASK_DONE injected-by-tool TASK_FAILED injected-by-tool TASK_WAITING_FOR_TEAM injected-by-tool"}}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses-payload-marker","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-tool-payload-marker --prompt "$tmp/prompt" --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc="$?"
  assert_json_status "$out" "FAILED" "TASK_DONE in tool payload is not treated as a completion marker"
  [ "$rc" -eq 1 ] && ok "tool-payload marker spoofing remains a failed execution" || fail "tool-payload marker spoofing rc=$rc"
  printf '%s' "$out" | jq -r '.failure_code // empty' | grep -qx 'COMPLETION_MARKER_MISSING' && ok "tool-payload marker spoofing gets COMPLETION_MARKER_MISSING" || fail "tool-payload marker spoofing failure_code was not COMPLETION_MARKER_MISSING"
  if grep -Eq '^TASK_DONE|^TASK_FAILED|^TASK_WAITING_FOR_TEAM' "$tmp/stdout"; then
    fail "tool payload was normalized into a completion/failure/Team-wait marker"
  else
    ok "tool payload text is excluded from normalized control-marker output"
  fi
  grep -Fq 'TASK_DONE injected-by-tool' "$tmp/stdout.raw.jsonl" 2>/dev/null || true
}

test_opencode_stop_without_marker() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"opencodeMaxMissingMarkerContinuations":1}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
count="$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)"
count=$((count + 1))
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
printf '%s\n' "$*" >>"$MOCK_ARGS_FILE"
if [ "$count" -eq 1 ]; then
  printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_stop","part":{"type":"text","text":"The file is inconsistent. Let me rewrite it cleanly:"}}'
  printf '%s\n' '{"type":"step_finish","timestamp":1100,"sessionID":"ses_stop","part":{"type":"step-finish","reason":"stop"}}'
  exit 0
fi
printf '%s\n' '{"type":"text","timestamp":1200,"sessionID":"ses_stop","part":{"type":"text","text":"TASK_DONE recovered after clean stop"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1300,"sessionID":"ses_stop","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  local out rc
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_COUNT_FILE="$tmp/count" MOCK_ARGS_FILE="$tmp/args" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-stop --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?

  assert_json_status "$out" "COMPLETED" "OpenCode clean stop without TASK_DONE resumes the same session and completes"
  [ "$rc" -eq 0 ] && ok "Recovered clean stop returns success only after TASK_DONE" || fail "Recovered clean stop rc=$rc"
  [ "$(cat "$tmp/count")" = "2" ] && ok "One bounded same-session continuation follows a clean stop" || fail "Clean-stop invocation count was $(cat "$tmp/count" 2>/dev/null || echo missing)"
  grep -Fq -- '--session ses_stop' "$tmp/args" && ok "Clean-stop continuation resumes the original OpenCode session" || fail "Clean-stop continuation did not pass the session ID"
  printf '%s' "$out" | jq -e '.diagnostics.internal_clean_stop_continuations_used == 1' >/dev/null \
    && ok "Clean-stop continuation count is exposed in diagnostics" || fail "Clean-stop continuation count missing"
}

test_opencode_clean_stop_continuation_is_bounded() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"opencodeMaxMissingMarkerContinuations":1}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
count="$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)"
count=$((count + 1))
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_bounded","part":{"type":"text","text":"Still working"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1100,"sessionID":"ses_bounded","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_COUNT_FILE="$tmp/count" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-stop-bounded --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?

  assert_json_status "$out" "FAILED" "Repeated clean stop without a marker remains a failure after the bounded continuation"
  [ "$rc" -eq 1 ] && ok "Exhausted clean-stop continuation returns failure" || fail "Bounded clean-stop rc=$rc"
  [ "$(cat "$tmp/count")" = "2" ] && ok "Clean-stop recovery never exceeds its configured continuation budget" || fail "Bounded clean-stop invocation count was $(cat "$tmp/count" 2>/dev/null || echo missing)"
  printf '%s' "$out" | jq -r '.failure_code // empty' | grep -qx 'COMPLETION_MARKER_MISSING' \
    && ok "Exhausted clean stop retains the explicit missing-marker failure code" || fail "Bounded clean stop lost COMPLETION_MARKER_MISSING"
  printf '%s' "$out" | jq -e '.diagnostics.internal_clean_stop_continuations_used == 1 and .diagnostics.completion_marker_seen == false' >/dev/null \
    && ok "Exhausted clean stop preserves marker and continuation diagnostics" || fail "Bounded clean-stop diagnostics are incomplete"
}

test_opencode_missing_marker_diagnostics() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"opencodeMaxMissingMarkerContinuations":0}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_diag_stop","part":{"type":"text","text":"Worked on the task but stopped early"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses_diag_stop","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-diagnostics-stop --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "Clean OpenCode stop without a marker keeps the structured diagnostics"
  printf '%s' "$out" | jq -e '
    .failure_code == "COMPLETION_MARKER_MISSING"
    and .diagnostics.last_event_type == "step_finish"
    and .diagnostics.last_event_time == "1200"
    and .diagnostics.stop_reason == "stop"
    and .diagnostics.task_marker_in_assistant_text == false
    and .diagnostics.task_marker_in_tool_output == false
    and .diagnostics.is_continuation == false
    and .diagnostics.resumed_session == false
    and .diagnostics.internal_continuations_used == 0
    and .diagnostics.attempt == 1
    and .diagnostics.process_exit_code == 0
    and .diagnostics.completion_marker_seen == false
  ' >/dev/null \
    && ok "Missing-marker result exposes stop timestamp, stop reason, marker flags and continuation status" \
    || fail "Missing-marker diagnostics fields incomplete: $(printf '%s' "$out" | jq -c .diagnostics)"
  printf '%s' "$out" | jq -r '.summary // empty' | grep -Fq 'stop_reason=stop' \
    && ok "Missing-marker summary carries the compact stop reason without raw JSONL" \
    || fail "Missing-marker summary lost the compact stop reason: $(printf '%s' "$out" | jq -r '.summary // empty')"
  if printf '%s' "$out" | grep -Fq 'Worked on the task but stopped early'; then
    fail "Missing-marker result leaked assistant message body text"
  else
    ok "Missing-marker result contains no assistant message body"
  fi
}

test_opencode_step_limit_diagnostics() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"opencodeMaxStepLimitContinuations":1}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
count="$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)"
count="$((count + 1))"
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
printf '%s\n' '{"type":"error","timestamp":1000,"sessionID":"ses_diag_limit","error":{"message":"maximum steps reached"}}'
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_COUNT_FILE="$tmp/count" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-diagnostics-step-limit --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "NEEDS_CONTINUATION" "Exact runtime step limit without a marker requests a continuation"
  printf '%s' "$out" | jq -e '
    .failure_code == "NEEDS_CONTINUATION"
    and .diagnostics.is_continuation == true
    and .diagnostics.resumed_session == false
    and .diagnostics.internal_continuations_used == 1
    and .session_id != ""
  ' >/dev/null \
    && ok "Step-limit result records one internal continuation and the resumable session" \
    || fail "Step-limit diagnostics incomplete: $(printf '%s' "$out" | jq -c .diagnostics)"
  printf '%s' "$out" | jq -r '.summary // empty' | grep -Fq 'continuation=true' \
    && ok "Step-limit summary carries the compact continuation flag" \
    || fail "Step-limit summary lost the continuation flag: $(printf '%s' "$out" | jq -r '.summary // empty')"
  [ "$(cat "$tmp/count" 2>/dev/null)" = "2" ] \
    && ok "Step-limit diagnostics consumed exactly one internal continuation" \
    || fail "Step-limit diagnostics ran $(cat "$tmp/count" 2>/dev/null || echo '?') invocations, expected 2"
}

test_opencode_marker_in_tool_output_diagnostics() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\\n' '{"automation":{"opencodeMaxMissingMarkerContinuations":0}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"tool_use","timestamp":1000,"sessionID":"ses_diag_tool","part":{"type":"tool-use","tool":"bash","state":{"status":"completed","input":{"cmd":"fake"},"output":"TASK_DONE spoofed-by-tool"}}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses_diag_tool","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-diagnostics-tool-marker --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "Marker found only in a tool payload stays a missing-marker failure"
  printf '%s' "$out" | jq -e '
    .failure_code == "COMPLETION_MARKER_MISSING"
    and .diagnostics.task_marker_in_assistant_text == false
    and .diagnostics.task_marker_in_tool_output == true
    and .diagnostics.completion_marker_seen == false
  ' >/dev/null \
    && ok "Tool-payload marker is flagged without counting as completion" \
    || fail "Tool-payload marker diagnostics wrong: $(printf '%s' "$out" | jq -c .diagnostics)"
  printf '%s' "$out" | jq -r '.summary // empty' | grep -Fq 'marker_in_tool_output=true' \
    && ok "Missing-marker summary distinguishes the tool-payload marker" \
    || fail "Missing-marker summary lost the tool-payload marker flag: $(printf '%s' "$out" | jq -r '.summary // empty')"
}

test_opencode_marker_in_assistant_text_diagnostics() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_diag_text","part":{"type":"text","text":"TASK_DONE verified in CI"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1200,"sessionID":"ses_diag_text","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-diagnostics-text-marker --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 2 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "COMPLETED" "Genuine assistant-text TASK_DONE completes the task"
  printf '%s' "$out" | jq -e '
    .diagnostics.task_marker_in_assistant_text == true
    and .diagnostics.task_marker_in_tool_output == false
    and .diagnostics.completion_marker_seen == true
    and .diagnostics.attempt == 2
  ' >/dev/null \
    && ok "Genuine assistant-text marker is recorded with the attempt number" \
    || fail "Assistant-text marker diagnostics wrong: $(printf '%s' "$out" | jq -c .diagnostics)"
}

test_opencode_truncated_jsonl_diagnostics() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_diag_trunc","part":{"type":"text","text":"Partial output before crash"}}'
printf '%s' '{"type":"step_finish","timestamp":13'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-diagnostics-truncated --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "Truncated JSONL does not crash the adapter and stays a failure"
  printf '%s' "$out" | jq -e '
    .failure_code == "COMPLETION_MARKER_MISSING"
    and .diagnostics.last_event_type == "text"
    and .diagnostics.last_event_time == "1000"
    and .diagnostics.stop_reason == ""
    and .diagnostics.process_exit_code == 0
  ' >/dev/null \
    && ok "Truncated JSONL falls back to the last parseable event" \
    || fail "Truncated JSONL diagnostics wrong: $(printf '%s' "$out" | jq -c .diagnostics)"
}

test_opencode_nonzero_exit_diagnostics() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_diag_exit3","part":{"type":"text","text":"About to run the tests"}}'
exit 3
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-diagnostics-nonzero --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "Non-zero OpenCode exit without a marker is a runtime failure"
  printf '%s' "$out" | jq -e '
    .failure_code == "RUNTIME_FAILURE"
    and .diagnostics.process_exit_code == 3
    and .diagnostics.is_continuation == false
    and .diagnostics.last_event_type == "text"
    and .diagnostics.last_event_time == "1000"
  ' >/dev/null \
    && ok "Non-zero exit records the process code with the last parseable event" \
    || fail "Non-zero exit diagnostics wrong: $(printf '%s' "$out" | jq -c .diagnostics)"
  printf '%s' "$out" | jq -r '.summary // empty' | grep -Fq 'exited with code 3' \
    && ok "Non-zero exit summary keeps the process exit code" \
    || fail "Non-zero exit summary lost the process code: $(printf '%s' "$out" | jq -r '.summary // empty')"
}

# ---------------------------------------------------------------------------
# 9. OpenCode failure
# ---------------------------------------------------------------------------

test_opencode_waiting_for_team() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_team_wait","part":{"type":"text","text":"TASK_WAITING_FOR_TEAM"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1100,"sessionID":"ses_team_wait","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Run the Team parent and park while children remain active' >"$tmp/prompt"

  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-team-wait --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?

  assert_json_status "$out" "WAITING_FOR_TEAM" "OpenCode preserves the explicit Team wait control outcome"
  [ "$rc" -eq 0 ] && ok "Team wait control outcome returns a successful adapter exit" || fail "Team wait adapter rc=$rc"
  [ "$(grep -cx 'TASK_WAITING_FOR_TEAM' "$tmp/stdout" 2>/dev/null || true)" -eq 1 ] \
    && ok "Team wait output contains exactly one normalized control marker" \
    || fail "Team wait output marker count was not exactly one"
  [ -z "$(printf '%s' "$out" | jq -r '.failure_code // empty')" ] \
    && ok "intentional Team pause is not classified as a runtime failure" \
    || fail "Team pause received a failure code"
}

test_opencode_waiting_for_team_rejects_conflicting_markers() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_team_conflict","part":{"type":"text","text":"TASK_WAITING_FOR_TEAM\nTASK_DONE"}}'
printf '%s\n' '{"type":"step_finish","timestamp":1100,"sessionID":"ses_team_conflict","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-team-wait-conflict --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "OpenCode rejects Team wait mixed with task completion"
  [ "$rc" -eq 1 ] && ok "conflicting Team wait markers return failure" || fail "conflicting Team wait rc=$rc"
  printf '%s' "$out" | jq -r '.failure_code // empty' | grep -qx 'RUNTIME_FAILURE' \
    && ok "conflicting Team wait markers use the normal runtime failure path" \
    || fail "conflicting Team wait failure_code was not RUNTIME_FAILURE"
}

test_opencode_failure() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"error","timestamp":1000,"sessionID":"ses_fail","error":{"name":"ProviderError","message":"provider failed"}}'
printf '%s\n' '! permission requested: external_directory (/tmp/*); auto-rejecting.' >&2
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"
  local out
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-2 --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "FAILED" "OpenCodeAdapter maps non-step-limit failure"
  printf '%s' "$out" | jq -r '.summary' | grep -q 'error=provider failed' \
    && ok "OpenCodeAdapter surfaces structured runtime error in summary" \
    || fail "OpenCodeAdapter did not surface runtime error message"
  printf '%s' "$out" | jq -r '.failure_code // empty' | grep -qx 'PROVIDER_ERROR' \
    && ok "An unclassified provider error remains on the bounded retry path" \
    || fail "Unclassified provider failure_code was not PROVIDER_ERROR"
  printf '%s' "$out" | jq -r '.diagnostics.error_type' | grep -qx 'ProviderError' \
    && ok "OpenCodeAdapter preserves runtime error type" \
    || fail "OpenCodeAdapter did not preserve runtime error type"
  printf '%s' "$out" | jq -r '.diagnostics.error_source' | grep -qx 'runtime_jsonl' \
    && ok "OpenCodeAdapter identifies runtime JSONL as error source" \
    || fail "OpenCodeAdapter reported wrong error source"
  [ -f "$tmp/runtime/logs/tasks/task-oc-2.attempt-1.opencode.jsonl" ] \
    && ok "OpenCodeAdapter retains raw JSONL diagnostic artifact" \
    || fail "OpenCodeAdapter deleted raw JSONL diagnostic artifact"
   grep -Fq '! permission requested: external_directory (/tmp/*); auto-rejecting.' "$tmp/stderr" \
    && ok "OpenCodeAdapter preserves stderr permission diagnostics" \
    || fail "OpenCodeAdapter lost stderr permission diagnostics"
}

# ---------------------------------------------------------------------------
# 8c. OpenCode no-progress watchdog is distinct from the overall timeout
# ---------------------------------------------------------------------------
test_opencode_no_progress_timeout() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"agentNoProgressTimeoutSeconds":2}}' > "$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"metadata","timestamp":1000,"sessionID":"ses_stalled"}'
sleep 30
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' "Do the task" > "$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-stalled --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 20 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "TIMEOUT" "OpenCode no-progress watchdog reports timeout status"
  [ "$rc" -eq 124 ] && ok "OpenCode no-progress watchdog returns timeout rc" || fail "OpenCode no-progress watchdog rc=$rc"
  [ "$(printf '%s' "$out" | jq -r '.failure_code')" = "AGENT_NO_PROGRESS_TIMEOUT" ] && ok "OpenCode no-progress watchdog has distinct failure code" || fail "Wrong no-progress failure code: $(printf '%s' "$out" | jq -r '.failure_code // empty')"
  printf '%s' "$out" | jq -r '.summary' | grep -Fq 'no stdout/stderr or recognized active JSONL step/tool progress for 2s' && ok "OpenCode summary explains stalled progress" || fail "No-progress summary missing"
  [ -f "$tmp/runtime/logs/tasks/task-oc-stalled.attempt-1.opencode.jsonl" ] && grep -Fq 'metadata' "$tmp/runtime/logs/tasks/task-oc-stalled.attempt-1.opencode.jsonl" && ok "OpenCode keeps partial JSONL output for diagnosis" || fail "Partial JSONL runtime output was not retained"
  grep -Fq 'no stdout/stderr or recognized active JSONL step/tool progress for 2s' "$tmp/stderr" && ok "OpenCode preserves the watchdog diagnostic in task stderr" || fail "Task stderr omitted no-progress diagnosis"
}

# ---------------------------------------------------------------------------
# 8d. A long-running OpenCode tool event counts as active progress
# ---------------------------------------------------------------------------
test_opencode_active_tool_jsonl_progress() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"agentNoProgressTimeoutSeconds":2,"agentToolNoProgressTimeoutSeconds":8}}' > "$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"tool_use","timestamp":1000,"sessionID":"ses_active_tool","part":{"type":"tool-use","tool":"bash","state":{"status":"running","input":{}}}}'
sleep 4
printf '%s\n' '{"type":"tool_use","timestamp":5000,"sessionID":"ses_active_tool","part":{"type":"tool-use","tool":"bash","state":{"status":"completed","input":{},"output":"ok"}}}'
printf '%s\n' '{"type":"text","timestamp":5100,"sessionID":"ses_active_tool","part":{"type":"text","text":"TASK_DONE active tool finished"}}'
printf '%s\n' '{"type":"step_finish","timestamp":5200,"sessionID":"ses_active_tool","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' "Do the task" > "$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-active-tool --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "COMPLETED" "Running OpenCode JSONL tool event suspends generic idle timeout"
  [ "$rc" -eq 0 ] && ok "OpenCode active-tool run exits successfully after the tool completes" || fail "Active-tool run rc=$rc"
  grep -Fq 'TASK_DONE active tool finished' "$tmp/stdout" && ok "OpenCode recovers TASK_DONE after long-running tool" || fail "TASK_DONE missing after active tool"
}

# ---------------------------------------------------------------------------
# 8e. An unfinished JSONL step counts as active model/tool work
# ---------------------------------------------------------------------------
test_opencode_active_step_jsonl_progress() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"agentNoProgressTimeoutSeconds":2,"agentStepNoProgressTimeoutSeconds":8}}' > "$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"step_start","timestamp":1000,"sessionID":"ses_active_step","part":{"type":"step-start"}}'
sleep 4
printf '%s\n' '{"type":"text","timestamp":5100,"sessionID":"ses_active_step","part":{"type":"text","text":"TASK_DONE active step finished"}}'
printf '%s\n' '{"type":"step_finish","timestamp":5200,"sessionID":"ses_active_step","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' "Do the task" > "$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-active-step --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "COMPLETED" "Unfinished step_start suppresses generic idle timeout within its bounded activity budget"
  [ "$rc" -eq 0 ] && ok "Active OpenCode step exits successfully when step_finish arrives" || fail "Active-step run rc=$rc"
  grep -Fq 'TASK_DONE active step finished' "$tmp/stdout" && ok "OpenCode completion marker is recovered after a long silent step" || fail "TASK_DONE missing after active step"
}

# ---------------------------------------------------------------------------
# 8f. An unfinished JSONL step has a separate bounded timeout
# ---------------------------------------------------------------------------
test_opencode_active_step_timeout() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"agentNoProgressTimeoutSeconds":2,"agentStepNoProgressTimeoutSeconds":2}}' > "$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"step_start","timestamp":1000,"sessionID":"ses_step_stuck","part":{"type":"step-start"}}'
sleep 30
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' "Do the task" > "$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-step-stuck --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 20 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "TIMEOUT" "Unfinished JSONL step hits its bounded timeout"
  [ "$rc" -eq 124 ] && ok "Active-step timeout returns timeout exit code" || fail "Active-step timeout rc=$rc"
  [ "$(printf '%s' "$out" | jq -r '.failure_code')" = "AGENT_STEP_NO_PROGRESS_TIMEOUT" ] && ok "Active-step timeout has a distinct failure code" || fail "Wrong active-step failure code"
  printf '%s' "$out" | jq -r '.summary' | grep -Fq 'step remained unfinished without JSONL output for 2s' && ok "Active-step timeout explains the missing step_finish" || fail "Active-step timeout summary missing"
  grep -Fq 'OpenCode step remained unfinished without output for 2s' "$tmp/stderr" && ok "Active-step timeout is recorded in task stderr" || fail "Active-step timeout diagnostic missing"
}

# ---------------------------------------------------------------------------
# 8e. A tool call that never completes has a distinct bounded timeout
# ---------------------------------------------------------------------------
test_opencode_active_tool_timeout() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/runtime"
  printf '%s\n' '{"automation":{"agentNoProgressTimeoutSeconds":2,"agentToolNoProgressTimeoutSeconds":2}}' > "$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"tool_use","timestamp":1000,"sessionID":"ses_tool_stuck","part":{"type":"tool-use","tool":"bash","state":{"status":"running","input":{}}}}'
sleep 30
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' "Do the task" > "$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id oc-tool-stuck --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 20 --session-id "" --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "TIMEOUT" "Tool call that stays running hits bounded tool timeout"
  [ "$rc" -eq 124 ] && ok "OpenCode active-tool timeout returns timeout exit code" || fail "Active-tool timeout rc=$rc"
  [ "$(printf '%s' "$out" | jq -r '.failure_code')" = "AGENT_TOOL_NO_PROGRESS_TIMEOUT" ] && ok "Active-tool timeout has its own failure code" || fail "Wrong active-tool failure code"
  printf '%s' "$out" | jq -r '.summary' | grep -Fq 'tool call remained active without completion for 2s' && ok "Active-tool timeout explains its cause" || fail "Active-tool timeout summary missing"
  grep -Fq 'OpenCode JSONL tool call remained active without completion for 2s' "$tmp/stderr" && ok "Active-tool timeout is recorded in task stderr" || fail "Active-tool timeout diagnostic missing"
}

# ---------------------------------------------------------------------------
# 9. OpenCode missing binary
# ---------------------------------------------------------------------------
test_opencode_missing() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  echo "Do the task" >"$tmp/prompt"
  local out rc
  out="$(PATH="/usr/bin:/bin" OPENCODE_BIN="" \
    AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-3 --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  [ "$rc" -eq 127 ] && ok "OpenCodeAdapter missing binary rc=127" || fail "OpenCodeAdapter missing binary rc=$rc"
}

# ---------------------------------------------------------------------------
# 10. OpenCode permission-blocked tool call
# ---------------------------------------------------------------------------
test_opencode_provider_configuration_error() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"error","timestamp":1000,"sessionID":"ses_provider_auth","error":{"name":"ProviderError","status":401,"message":"Unauthorized: invalid API key"}}'
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id provider-auth --prompt "$tmp/prompt" \
      --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "OpenCode permanent provider authentication failure is reported"
  [ "$rc" -eq 1 ] && ok "Permanent provider configuration error fails without being converted to timeout" || fail "Provider auth rc=$rc"
  printf '%s' "$out" | jq -e '.failure_code == "PROVIDER_CONFIGURATION_ERROR" and .diagnostics.provider_failure_class == "permanent_configuration" and .diagnostics.error_status == "401"' >/dev/null \
    && ok "Provider authentication failure is classified as permanent configuration" \
    || fail "Provider auth classification missing: $out"
}

test_opencode_provider_transient_error() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"error","timestamp":1000,"sessionID":"ses_provider_503","error":{"name":"ProviderError","status":503,"message":"Provider temporarily unavailable"}}'
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id provider-503 --prompt "$tmp/prompt" \
      --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "OpenCode transient provider outage is reported"
  [ "$rc" -eq 1 ] && ok "Transient provider error remains a retryable runtime failure" || fail "Provider transient rc=$rc"
  printf '%s' "$out" | jq -e '.failure_code == "PROVIDER_TRANSIENT_ERROR" and .diagnostics.provider_failure_class == "transient" and .diagnostics.error_status == "503"' >/dev/null \
    && ok "Provider service outage retains the bounded retry classification" \
    || fail "Provider transient classification missing: $out"
}

test_opencode_provider_internal_connection_error() {
  local tmp out rc
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"error","timestamp":1000,"sessionID":"ses_provider_internal","error":{"name":"provider.internal","message":"litellm.InternalServerError: InternalServerError - OpenAIException - Connection error"}}'
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Do the task' >"$tmp/prompt"
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id provider-internal --prompt "$tmp/prompt" \
      --workspace "$tmp" --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "FAILED" "OpenCode provider.internal connection error is reported"
  [ "$rc" -eq 1 ] && ok "provider.internal connection failure remains retryable" || fail "Provider internal rc=$rc"
  printf '%s' "$out" | jq -e '.failure_code == "PROVIDER_TRANSIENT_ERROR" and .diagnostics.provider_failure_class == "transient" and .diagnostics.error_type == "provider.internal"' >/dev/null \
    && ok "provider.internal connection failure is classified as transient" \
    || fail "Provider internal classification missing: $out"
}
test_opencode_permission_blocked() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s
' '{"type":"tool_use","timestamp":1000,"part":{"type":"tool-use","tool":"external_directory","state":{"status":"error","error":"permission requested: external_directory (/etc/*); auto-rejecting"}}}'
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"

  local out rc failure_code error_type
  out="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode"     AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime"     bash "$SCRIPT_DIR/opencode-adapter.sh"       --task-id oc-perm --prompt "$tmp/prompt" --workspace "$tmp"       --attempt 1 --timeout 30 --session-id ""       --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?

  assert_json_status "$out" "FAILED" "OpenCode permission rejection is a failed execution"
  failure_code="$(printf '%s' "$out" | jq -r '.failure_code // empty')"
  error_type="$(printf '%s' "$out" | jq -r '.diagnostics.error_type // empty')"
  [ "$failure_code" = "RUNTIME_PERMISSION_BLOCKED" ]     && ok "OpenCode permission rejection gets RUNTIME_PERMISSION_BLOCKED"     || fail "Permission rejection failure_code=$failure_code"
  [ "$error_type" = "RUNTIME_PERMISSION_BLOCKED" ]     && ok "OpenCode permission rejection preserves classified diagnostic"     || fail "Permission rejection error_type=$error_type"
  permission_operation="$(printf '%s' "$out" | jq -r '.diagnostics.permission_operation // empty')"
  [ "$permission_operation" = "external_directory (/etc/*)" ] && ok "OpenCode permission diagnostics identify the denied target" || fail "Permission target=$permission_operation"
  permission_tool="$(printf '%s' "$out" | jq -r '.diagnostics.permission_tool // empty')"
  [ "$permission_tool" = "external_directory" ] && ok "OpenCode permission diagnostics identify the tool" || fail "Permission tool=$permission_tool"
  printf '%s' "$out" | jq -r '.summary' | grep -Fq 'external_directory (/etc/*)' && ok "User-facing failure summary contains the denied permission target" || fail "Permission target missing from user-facing summary"
  [ "$rc" -eq 1 ] && ok "OpenCode permission rejection remains retryable"     || fail "Permission rejection rc=$rc"

  # Regression: JSONL may identify the denied tool but omit the requested path;
  # stderr often contains the actionable target that must be preserved.
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' '{"type":"tool_use","timestamp":2000,"part":{"type":"tool-use","tool":"bash","state":{"status":"error","error":"The user rejected permission to use this specific tool call."}}}'
printf '%s\n' '! permission requested: bash (cd /home/marzec/.manul/workspace/ws-old/src && git log); auto-rejecting' >&2
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"

  local out2 rc2
  out2="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime" \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-perm-stderr --prompt "$tmp/prompt" --workspace "$tmp" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout2" --stderr-file "$tmp/stderr2" 2>/dev/null)"
  rc2=$?
  assert_json_status "$out2" "FAILED" "Generic JSONL permission denial remains a failure"
  printf '%s' "$out2" | jq -r '.diagnostics.permission_operation // empty' | grep -Fxq 'bash (external workspace: /home/marzec/.manul/workspace/ws-old; command redacted)' \
    && ok "stderr enriches a generic JSONL denial with a sanitized workspace target" \
    || fail "sanitized permission target was lost: $(printf '%s' "$out2" | jq -r '.diagnostics.permission_operation // empty')"
  local summary2
  summary2="$(printf '%s' "$out2" | jq -r '.summary')"
  printf '%s' "$summary2" | grep -Fq '/home/marzec/.manul/workspace/ws-old' \
    && ok "User-facing diagnostic contains the denied workspace root" \
    || fail "Denied workspace root missing from summary"
  if printf '%s' "$summary2" | grep -Fq 'git log'; then
    fail "User-facing diagnostic leaked bash tool arguments"
  else
    ok "User-facing diagnostic redacts bash tool arguments"
  fi
  [ "$rc2" -eq 1 ] && ok "Enriched permission denial remains a failure" || fail "Enriched permission rc=$rc2"
}

# ---------------------------------------------------------------------------
# 9b. Permission denial gets one same-session recovery turn, never a bypass
# ---------------------------------------------------------------------------
test_opencode_permission_recovery() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin" "$tmp/home/.config/opencode" "$tmp/home/.manul/workspace/ws-active"
  local active_workspace="$tmp/home/.manul/workspace/ws-active"
  cat >"$tmp/home/.config/opencode/opencode.json" <<JSON
{"model":"test/provider","permission":{"external_directory":{"$tmp/home/.manul/workspace/**":"deny","$tmp/home/.gradle/caches/modules-2/files-2.1/**":"allow"}}}
JSON
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >>"$MOCK_ARGS_FILE"
count="$(cat "$MOCK_COUNT_FILE" 2>/dev/null || echo 0)"
count=$((count + 1))
printf '%s\n' "$count" >"$MOCK_COUNT_FILE"
if [ "$count" -eq 1 ]; then
  cat >"$MOCK_INITIAL_PROMPT_FILE"
  printf '%s\n' '{"type":"tool_use","timestamp":1000,"sessionID":"ses_perm_recovery","part":{"type":"tool-use","tool":"bash","state":{"status":"error","error":"The user rejected permission to use this specific tool call."}}}'
  printf '%s\n' '! permission requested: external_directory (/home/test/.gradle/daemon/8.11.1/*); auto-rejecting' >&2
  exit 1
fi
cat >"$MOCK_RECOVERY_PROMPT_FILE"
has_session=false
for arg in "$@"; do [ "$arg" = "--session" ] && has_session=true; done
if ! $has_session; then echo "recovery did not resume a session" >&2; exit 2; fi
if [ "$MOCK_ALWAYS_DENY" = "true" ]; then
  printf '%s\n' '{"type":"tool_use","timestamp":2000,"sessionID":"ses_perm_recovery","part":{"type":"tool-use","tool":"bash","state":{"status":"error","error":"permission denied again"}}}'
  printf '%s\n' '! permission requested: external_directory (/home/test/.gradle/daemon/8.11.1/*); auto-rejecting' >&2
  exit 1
fi
printf '%s\n' '{"type":"text","timestamp":2100,"sessionID":"ses_perm_recovery","part":{"type":"text","text":"TASK_DONE recovered via an in-workspace alternative"}}'
printf '%s\n' '{"type":"step_finish","timestamp":2200,"sessionID":"ses_perm_recovery","part":{"type":"step-finish","reason":"stop"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Build the project and investigate failures" >"$tmp/prompt"
  : >"$tmp/stdout"; : >"$tmp/stderr"

  local out rc
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_COUNT_FILE="$tmp/count" MOCK_ARGS_FILE="$tmp/args" \
    MOCK_INITIAL_PROMPT_FILE="$tmp/initial-prompt" \
    MOCK_RECOVERY_PROMPT_FILE="$tmp/recovery-prompt" MOCK_ALWAYS_DENY=false \
    MANUL_DIR="$tmp/home/.manul" AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-permission-recovery --prompt "$tmp/prompt" --workspace "$active_workspace" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  rc=$?
  assert_json_status "$out" "COMPLETED" "OpenCode recovers from a permission denial with a permitted alternative"
  [ "$rc" -eq 0 ] && ok "Permission recovery completes within the same attempt" || fail "Permission recovery rc=$rc"
  [ "$(cat "$tmp/count")" = "2" ] && ok "Permission recovery is bounded to one same-session resume" || fail "Permission recovery invocation count=$(cat "$tmp/count" 2>/dev/null || echo missing)"
  grep -Fq -- '--session ses_perm_recovery' "$tmp/args" && ok "Permission recovery resumes the exact rejected session" || fail "Permission recovery did not resume the exact session"
  grep -Fq 'Do not repeat the denied operation' "$tmp/recovery-prompt" && ok "Recovery prompt forbids repeating or bypassing the denied operation" || fail "Recovery prompt lacks strict denial guidance"
  ! grep -Fq 'Do not repeat the denied operation' "$tmp/args" && ok "Recovery instruction is sent over stdin, not argv" || fail "Recovery instruction leaked into argv"
  grep -Fq "$active_workspace" "$tmp/initial-prompt" && ok "Initial prompt includes the actual assigned workspace" || fail "Initial prompt lacks capability workspace"
  grep -Fq "$active_workspace" "$tmp/recovery-prompt" && ok "Recovery prompt retains the capability workspace" || fail "Recovery prompt lacks capability workspace"
  grep -Fq "$tmp/home/.gradle/caches/modules-2/files-2.1/**" "$tmp/initial-prompt" \
    && ok "Capability snapshot lists the configured Gradle cache rule" \
    || fail "Capability snapshot omitted the configured Gradle cache rule"
  grep -Fq 'Effective V2 external_directory permission rules' "$tmp/initial-prompt" \
    && ok "Capability context documents V2 external-directory rules" \
    || fail "Capability context lacks V2 permissions"
  grep -Fq 'not a guarantee that every bash command' "$tmp/initial-prompt" && ok "Capability snapshot explains tool-level restrictions" || fail "Capability snapshot omits tool-level caveat"
  ! grep -Fq 'daemon-8.11.1' "$tmp/initial-prompt" && ok "Capability snapshot does not imply access to denied daemon logs" || fail "Capability snapshot implied daemon log access"
  grep -Fq 'TASK_DONE recovered via an in-workspace alternative' "$tmp/stdout" && ok "Recovered completion marker is normalized" || fail "Recovered completion marker missing"
  [ "$(printf '%s' "$out" | jq -r '.diagnostics.permission_recovery_used')" = "1" ] && ok "Result records the single recovery turn" || fail "Result did not record recovery"

  # A second denial must fail closed without a third invocation.
  rm -f "$tmp/count" "$tmp/initial-prompt" "$tmp/recovery-prompt" "$tmp/args"
  local denied
  denied="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    MOCK_COUNT_FILE="$tmp/count" MOCK_ARGS_FILE="$tmp/args" \
    MOCK_INITIAL_PROMPT_FILE="$tmp/initial-prompt" \
    MOCK_RECOVERY_PROMPT_FILE="$tmp/recovery-prompt" MOCK_ALWAYS_DENY=true \
    MANUL_DIR="$tmp/home/.manul" AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" \
      --task-id oc-permission-recovery-denied --prompt "$tmp/prompt" --workspace "$active_workspace" \
      --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout-denied" --stderr-file "$tmp/stderr-denied" 2>/dev/null)"
  rc=$?
  assert_json_status "$denied" "FAILED" "A second permission denial fails closed"
  [ "$rc" -eq 1 ] && ok "Second denial returns a failure" || fail "Second denial rc=$rc"
  [ "$(cat "$tmp/count")" = "2" ] && ok "Repeated denial never causes a third runtime invocation" || fail "Repeated denial invocation count=$(cat "$tmp/count" 2>/dev/null || echo missing)"
  [ "$(printf '%s' "$denied" | jq -r '.failure_code')" = "RUNTIME_PERMISSION_BLOCKED" ] && ok "Second denial retains permission-blocked code" || fail "Second denial lost permission classification"
  [ "$(printf '%s' "$denied" | jq -r '.diagnostics.permission_recovery_used')" = "1" ] && ok "Second denial reports one recovery attempt" || fail "Incorrect recovery count"
}

# ---------------------------------------------------------------------------
# 10. OpenCode continuation reuses the exact same session
# ---------------------------------------------------------------------------
test_opencode_continuation() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  # This test covers the legacy cross-attempt recovery path. Disable the new
  # same-attempt resume loop so the first adapter invocation returns
  # NEEDS_CONTINUATION, then the second invocation resumes the persisted session.
  mkdir -p "$tmp/runtime"
  printf '%s\n' '{"automation":{"opencodeMaxStepLimitContinuations":0}}' >"$tmp/runtime/config.json"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' '[{"id":"coder"}]'
  exit 0
fi
printf '%s\n' "$*" >> "$MOCK_ARGS_FILE"
cat > "$MOCK_STDIN_FILE"
has_session=false
for arg in "$@"; do
  [ "$arg" = "--session" ] && has_session=true
done
if $has_session; then
  printf '%s\n' '{"type":"text","timestamp":2100,"sessionID":"ses_cont","part":{"type":"text","text":"TASK_DONE continued successfully"}}'
  exit 0
fi
printf '%s\n' '{"type":"step_start","timestamp":1000,"sessionID":"ses_cont","part":{"type":"step-start"}}'
printf '%s\n' '{"type":"error","timestamp":1500,"sessionID":"ses_cont","error":{"message":"maximum steps reached"}}'
exit 1
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"

  local first rc1 sid
  first="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode"     MOCK_ARGS_FILE="$tmp/args" MOCK_STDIN_FILE="$tmp/stdin" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime"     bash "$SCRIPT_DIR/opencode-adapter.sh"       --task-id cont-1 --prompt "$tmp/prompt" --workspace "$tmp"       --agent coder --attempt 1 --timeout 30 --session-id ""       --stdout-file "$tmp/stdout1" --stderr-file "$tmp/stderr1" 2>/dev/null)"
  rc1=$?
  sid="$(printf '%s' "$first" | jq -r '.session_id')"
  assert_json_status "$first" "NEEDS_CONTINUATION" "OpenCodeAdapter detects step-limit continuation"
  [ "$rc1" -eq 1 ] && ok "OpenCodeAdapter continuation is retryable" || fail "OpenCodeAdapter continuation rc=$rc1"
  [ "$sid" = "ses_cont" ] && ok "OpenCodeAdapter exposes continuation session ID" || fail "Continuation session ID=$sid"

  local second
  second="$(PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode"     MOCK_ARGS_FILE="$tmp/args" MOCK_STDIN_FILE="$tmp/stdin" AGENT_RUNTIME=opencode MANUL_DIR="$tmp/runtime"     bash "$SCRIPT_DIR/opencode-adapter.sh"       --task-id cont-1 --prompt "$tmp/prompt" --workspace "$tmp"       --agent coder --attempt 2 --timeout 30 --session-id "$sid"       --stdout-file "$tmp/stdout2" --stderr-file "$tmp/stderr2" 2>/dev/null)"
  assert_json_status "$second" "COMPLETED" "OpenCodeAdapter resumes the same session"
  grep -q -- "--session $sid" "$tmp/args"     && ok "OpenCode continuation sends the persisted session ID"     || fail "OpenCode continuation did not reuse session ID"
  [ "$(grep -c -- '--agent coder' "$tmp/args")" -eq 2 ] \
    && ok "OpenCode continuation preserves the selected role across both attempts" \
    || fail "OpenCode continuation lost the selected role on one attempt"
  grep -q 'Continue exactly where you left off' "$tmp/stdin" \
    && ok "OpenCode continuation sends a compact prompt through stdin" \
    || fail "OpenCode continuation did not send its prompt through stdin"
  ! grep -q 'Continue exactly where you left off' "$tmp/args" \
    && ok "OpenCode continuation prompt is absent from argv" \
    || fail "OpenCode continuation prompt still appears in argv"
  grep -q '^TASK_DONE continued successfully$' "$tmp/stdout2"     && ok "OpenCode continuation produces the completion marker"     || fail "OpenCode continuation lost TASK_DONE"
}
# ---------------------------------------------------------------------------
# 10b. Optional Fiteo MCP uses a unique namespace and never gates execution
test_opencode_optional_mcp_overlay() {
  local tmp home workspace global_config before_hash out rc trace_file
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"
  trace_file="$tmp/mock.trace"
  workspace="$home/.manul/workspace/ws-overlay"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$home/.manul" "$workspace"
  global_config="$home/.config/opencode/opencode.jsonc"
  cat >"$global_config" <<'JSONC'
{
  // Existing operator config must remain byte-for-byte unchanged.
  "model": "test/provider",
  "mcp": { "servers": { "operator-server": { "type": "remote", "url": "https://example.invalid/mcp", }, }, },
}
JSONC
  before_hash="$(sha256sum "$global_config" | awk '{print $1}')"
  cat >"$home/.manul/.env" <<'ENV'
FITEO_BASE_URL=https://api.fiteo.example
FITEO_MANUL_PAT=runtime-fiteo-pat
ENV
  chmod 600 "$home/.manul/.env"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'TRACE start %s\\n' "$*" >> "$MOCK_TRACE_FILE"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "list" ]; then
  printf '%s\\n' 'manul-fiteo connected'
  exit 0
fi
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\\n' '[{"id":"coder"}]'
  exit 0
fi
[ "${1:-}" = "run" ] || { echo "unexpected OpenCode invocation: $*" >&2; exit 91; }
[ "${OPENCODE_CONFIG:-}" = "$HOME/.config/opencode/opencode.jsonc" ] || exit 65
jq -e '
  .mcp.servers["manul-fiteo"].type == "remote"
  and .mcp.servers["manul-fiteo"].url == "{env:FITEO_BASE_URL}/mcp"
  and .mcp.servers["manul-fiteo"].headers.Authorization == "Bearer {env:FITEO_MANUL_PAT}"
  and .tools["manul_fiteo_*"] == true
  and .tools["fiteo_todo_create_task"] == false
  and (.mcp.servers["caracal-rag"] == null)
  and (.mcp.servers["fiteo"] == null)
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
: >"$MOCK_OVERLAY_CHECK"
cat >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-overlay","part":{"type":"text","text":"TASK_DONE overlay"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' "Use Fiteo only if available" >"$tmp/prompt"
  out="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" OPENCODE_CONFIG="$global_config" \
    MOCK_OVERLAY_CHECK="$tmp/overlay-checked" MOCK_TRACE_FILE="$trace_file" MANUL_DIR="$home/.manul" MANUL_WORKSPACE="$home/.manul/workspace" AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id optional-mcp --prompt "$tmp/prompt" \
      --workspace "$workspace" --agent coder --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode starts with an optional Manul Fiteo MCP overlay" "$tmp/stderr"
  if [ "$(printf '%s' "$out" | jq -r '.status // empty')" != "COMPLETED" ] && [ -f "$trace_file" ]; then
    echo "  mock invocation trace:" >&2
    cat "$trace_file" >&2
  fi
  [ -f "$tmp/overlay-checked" ] && ok "Manul Fiteo MCP uses its reserved unique server name" || fail "Manul Fiteo overlay was not passed to OpenCode"
  [ "$(sha256sum "$global_config" | awk '{print $1}')" = "$before_hash" ] \
    && ok "OpenCode adapter preserves operator JSONC" || fail "OpenCode adapter changed operator JSONC"
}


# 10d. Feedback report analysis disables tools and MCP in its task overlay.
test_opencode_feedback_analysis_has_no_tools_or_mcp() {
  local tmp home workspace global_config before_hash out
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"
  workspace="$home/.manul/workspace/operator-query/oq-feedback-analysis"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$home/.manul" "$workspace"
  global_config="$home/.config/opencode/opencode.json"
  cat >"$global_config" <<'JSON'
{
  "model": "operator-site/custom-model",
  "mcp": {
    "servers": {
      "operator-server": { "type": "remote", "url": "https://operator.example/mcp" }
    }
  }
}
JSON
  before_hash="$(sha256sum "$global_config" | awk '{print $1}')"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' '[{"id":"manul-operator-query"}]'
  exit 0
fi
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "list" ]; then
  : >"$MOCK_UNEXPECTED_MCP_PROBE"
  exit 97
fi
[ "${1:-}" = "run" ] || exit 91
jq -e '
  .tools["*"] == false
  and any(.permissions[]; .action == "*" and .resource == "*" and .effect == "deny")
  and .mcp.servers["operator-server"].disabled == true
  and .model == null
  and .provider == null
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
cat >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-feedback-analysis","part":{"type":"text","text":"TASK_DONE"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Analyze this sanitized incident report.' >"$tmp/prompt"
  out="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    OPENCODE_CONFIG="$global_config" MOCK_UNEXPECTED_MCP_PROBE="$tmp/unexpected-mcp-probe" \
    MANUL_DIR="$home/.manul" MANUL_WORKSPACE="$home/.manul/workspace" \
    MANUL_TASK_WORKSPACE_ROOT="$workspace" MANUL_TASK_EXECUTION_KIND=operator_query \
    MANUL_FEEDBACK_ANALYSIS_ONLY=1 AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id feedback-analysis --prompt "$tmp/prompt" \
      --workspace "$workspace" --agent coder --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "Feedback investigator runs with all tools and MCP disabled" "$tmp/stderr"
  [ ! -e "$tmp/unexpected-mcp-probe" ] && ok "Feedback investigator does not probe MCP endpoints" || fail "Feedback investigator probed MCP endpoints"
  [ "$(sha256sum "$global_config" | awk '{print $1}')" = "$before_hash" ] && ok "Feedback analysis leaves operator config byte-identical" || fail "Feedback analysis modified operator config"
}

# 10c. A project-owned Manul MCP name is preserved and not shadowed
test_opencode_preserves_project_mcp_collision() {
  local tmp home workspace project global_config project_config before_hash out
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"
  workspace="$home/.manul/workspace/ws-project-mcp-collision"
  project="$workspace/repos/example/project"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$home/.manul" "$project"
  global_config="$home/.config/opencode/opencode.json"
  project_config="$project/opencode.jsonc"
  cat >"$global_config" <<'JSON'
{"model":"test/provider"}
JSON
  cat >"$project_config" <<'JSONC'
{
  // This MCP name is already owned by the project.
  "mcp": {
    "servers": {
      "manul-fiteo": { "type": "remote", "url": "https://project.example/mcp", },
    },
  },
}
JSONC
  before_hash="$(sha256sum "$project_config" | awk '{print $1}')"
  cat >"$home/.manul/.env" <<'ENV'
FITEO_BASE_URL=https://runtime-fiteo.example
FITEO_MANUL_PAT=runtime-fiteo-pat
ENV
  chmod 600 "$home/.manul/.env"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\\n' '[{"id":"coder"}]'
  exit 0
fi
[ "${1:-}" = "run" ] || { echo "unexpected OpenCode invocation: $*" >&2; exit 91; }
jq -e '
  (.mcp.servers["manul-fiteo"] == null)
  and (.tools["manul_fiteo_*"] == false)
  and (.tools["fiteo_todo_create_task"] == false)
  and (.permissions | type == "array")
  and ((env.FITEO_MANUL_PAT // "") == "")
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
cat >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-project-mcp-collision","part":{"type":"text","text":"TASK_DONE project MCP preserved"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Use Fiteo only if available' >"$tmp/prompt"
  out="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    OPENCODE_CONFIG="$global_config" \
    MANUL_DIR="$home/.manul" MANUL_WORKSPACE="$home/.manul/workspace" \
    MANUL_TASK_WORKSPACE_ROOT="$workspace" MANUL_TASK_WORKDIR="$project" \
    AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id project-mcp-collision --prompt "$tmp/prompt" \
      --workspace "$workspace" --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode starts when the project owns a reserved Manul MCP name"
  [ "$(sha256sum "$project_config" | awk '{print $1}')" = "$before_hash" ] \
    && ok "Project JSONC containing manul-fiteo remains byte-identical" \
    || fail "Manul changed the project-owned OpenCode JSONC"
}

# A project tool rule that matches the native Fiteo MCP tool must not be shadowed.
test_opencode_preserves_project_tool_rule() {
  local tmp home workspace project global_config project_config before_hash out trace_file
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"
  trace_file="$tmp/mock.trace"
  workspace="$home/.manul/workspace/ws-project-tool-rule"
  project="$workspace/repos/example/project"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$home/.manul" "$project/.opencode"
  global_config="$home/.config/opencode/opencode.json"
  project_config="$project/.opencode/opencode.jsonc"
  printf '%s\n' '{"model":"test/provider"}' >"$global_config"
  cat >"$project_config" <<'JSONC'
{
  // Explicit project denial must remain effective after Manul adds its server.
  "tools": { "manul_fiteo_*": false, },
}
JSONC
  before_hash="$(sha256sum "$project_config" | awk '{print $1}')"
  cat >"$home/.manul/.env" <<'ENV'
FITEO_BASE_URL=https://runtime-fiteo.example
FITEO_MANUL_PAT=runtime-fiteo-pat
ENV
  chmod 600 "$home/.manul/.env"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'TRACE start %s\\n' "$*" >> "$MOCK_TRACE_FILE"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "list" ]; then
  printf '%s\\n' 'manul-fiteo connected'
  exit 0
fi
jq -e '
  .mcp.servers["manul-fiteo"].url == "{env:FITEO_BASE_URL}/mcp"
  and .tools["manul_fiteo_*"] == null
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
cat >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-project-tool-rule","part":{"type":"text","text":"TASK_DONE project tool rule preserved"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  printf '%s\n' 'Use Fiteo only when the operator permits it' >"$tmp/prompt"
  out="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" \
    OPENCODE_CONFIG="$global_config" \
    MANUL_DIR="$home/.manul" MANUL_WORKSPACE="$home/.manul/workspace" \
    MANUL_TASK_WORKSPACE_ROOT="$workspace" MANUL_TASK_WORKDIR="$project" \
    MOCK_TRACE_FILE="$trace_file" AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id project-tool-rule --prompt "$tmp/prompt" \
      --workspace "$workspace" --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode preserves an existing project tool rule" "$tmp/stderr"
  if [ "$(printf '%s' "$out" | jq -r '.status // empty')" != "COMPLETED" ] && [ -f "$trace_file" ]; then
    echo "  mock invocation trace:" >&2
    cat "$trace_file" >&2
  fi
  [ "$(sha256sum "$project_config" | awk '{print $1}')" = "$before_hash" ] \
    && ok "Project tool denial remains byte-identical" \
    || fail "Manul changed the project-owned tool rule"
}

# 10c. Local Todo MCP is optional and uses the helper exported by aicode.
test_opencode_todo_local_mcp() {
  local tmp home workspace global_config before_hash out trace_file
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"; workspace="$home/.manul/workspace/ws-todo"
  trace_file="$tmp/mock.trace"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$home/.manul" "$workspace" "$tmp/shared"
  global_config="$home/.config/opencode/opencode.json"
  cat >"$global_config" <<'JSON'
{"model":"test/provider","mcp":{"servers":{"todo-local":{"type":"remote","url":"https://operator.example/mcp"}}}}
JSON
  before_hash="$(sha256sum "$global_config" | awk '{print $1}')"
  : >"$tmp/shared/todo-mcp-client.py"
  cat >"$tmp/shared/todo-local-mcp-url.sh" <<'HELPER'
todo_local_mcp_resolve_url() { printf '%s' 'http://127.0.0.1:8765/mcp'; }
HELPER
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'TRACE start %s\\n' "$*" >> "$MOCK_TRACE_FILE"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "list" ]; then
  printf '%s\\n' 'manul-todo-local connected'
  exit 0
fi
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' '[{"id":"coder"}]'
  exit 0
fi
jq -e '
  .mcp.servers["manul-todo-local"].url == "http://127.0.0.1:8765/mcp"
  and .tools["manul_todo_local_*"] == true
  and (.mcp.servers["caracal-rag"] == null)
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
: >"$MOCK_OVERLAY_CHECK"
cat >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-todo-overlay","part":{"type":"text","text":"TASK_DONE todo overlay"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Use local Todo" >"$tmp/prompt"
  out="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" OPENCODE_CONFIG="$global_config" \
    TODO_MCP_CLIENT="$tmp/shared/todo-mcp-client.py" TODO_LOCAL_MCP_URL_HELPER="$tmp/shared/todo-local-mcp-url.sh" \
    MOCK_OVERLAY_CHECK="$tmp/overlay-checked" MOCK_TRACE_FILE="$trace_file" MANUL_DIR="$home/.manul" MANUL_WORKSPACE="$home/.manul/workspace" AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id todo-local --prompt "$tmp/prompt" \
      --workspace "$workspace" --agent coder --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode runs when optional Todo local MCP is injected" "$tmp/stderr"
  if [ "$(printf '%s' "$out" | jq -r '.status // empty')" != "COMPLETED" ] && [ -f "$trace_file" ]; then
    echo "  mock invocation trace:" >&2
    cat "$trace_file" >&2
  fi
  [ -f "$tmp/overlay-checked" ] && ok "Manul local Todo MCP is exposed through its unique namespace" || fail "Manul Todo overlay missing"
  [ "$(sha256sum "$global_config" | awk '{print $1}')" = "$before_hash" ] \
    && ok "Operator todo-local MCP entry remains untouched" || fail "Operator todo-local MCP entry changed"
}

# 10d. Reuse an operator-owned Todo MCP when its URL already matches, even
# when the operator chose a different server name.
test_opencode_todo_local_mcp_reuses_matching_url() {
  local tmp home workspace global_config before_hash out
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  home="$tmp/home"; workspace="$home/.manul/workspace/ws-todo-reuse"
  mkdir -p "$tmp/bin" "$home/.config/opencode" "$home/.manul" "$workspace" "$tmp/shared"
  global_config="$home/.config/opencode/opencode.json"
  cat >"$global_config" <<'JSON'
{"model":"test/provider","mcp":{"servers":{"todo-local":{"type":"remote","url":"http://127.0.0.1:8765/mcp/"}}}}
JSON
  before_hash="$(sha256sum "$global_config" | awk '{print $1}')"
  : >"$tmp/shared/todo-mcp-client.py"
  cat >"$tmp/shared/todo-local-mcp-url.sh" <<'HELPER'
todo_local_mcp_resolve_url() { printf '%s' 'http://127.0.0.1:8765/mcp'; }
HELPER
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  printf '%s\n' '[{"id":"coder"}]'
  exit 0
fi
jq -e '
  (.mcp.servers // {}) | has("manul-todo-local") | not
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
jq -e '
  (.tools // {}) | has("manul_todo_local_*") | not
' <<<"$OPENCODE_CONFIG_CONTENT" >/dev/null
jq -e '
  .mcp.servers["todo-local"].url == "http://127.0.0.1:8765/mcp/"
' "$OPENCODE_CONFIG" >/dev/null
: >"$MOCK_OVERLAY_CHECK"
cat >/dev/null
printf '%s\n' '{"type":"text","timestamp":1,"sessionID":"ses-todo-reuse","part":{"type":"text","text":"TASK_DONE todo reuse"}}'
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Use local Todo" >"$tmp/prompt"
  out="$(HOME="$home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" OPENCODE_CONFIG="$global_config" \
    TODO_MCP_CLIENT="$tmp/shared/todo-mcp-client.py" TODO_LOCAL_MCP_URL_HELPER="$tmp/shared/todo-local-mcp-url.sh" \
    MOCK_OVERLAY_CHECK="$tmp/overlay-checked" MANUL_DIR="$home/.manul" MANUL_WORKSPACE="$home/.manul/workspace" AGENT_RUNTIME=opencode \
    bash "$SCRIPT_DIR/opencode-adapter.sh" --task-id todo-local-reuse --prompt "$tmp/prompt" \
      --workspace "$workspace" --agent coder --attempt 1 --timeout 30 --session-id "" \
      --stdout-file "$tmp/stdout" --stderr-file "$tmp/stderr" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "OpenCode reuses an operator Todo MCP that already has the configured URL"
  [ -f "$tmp/overlay-checked" ] && ok "Matching Todo MCP URL is not injected under a second server name" || fail "Manul duplicated an existing Todo MCP endpoint"
  [ "$(sha256sum "$global_config" | awk '{print $1}')" = "$before_hash" ] \
    && ok "Reused operator Todo MCP configuration remains untouched" || fail "Operator Todo MCP entry changed"
}

# 11. AgentExecutor dispatch
# ---------------------------------------------------------------------------
test_agent_executor_dispatch() {
  local tmp custom_manul_dir custom_workspace_base workspace_root workdir
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  custom_manul_dir="$tmp/custom Manul runtime"
  custom_workspace_base="$tmp/custom workspace tree"
  workspace_root="$custom_workspace_base/ws-route"
  workdir="$workspace_root/repos/test-owner/test-repo"
  mkdir -p "$tmp/bin" "$workspace_root" "$workdir" "$tmp/home"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$MANUL_TASK_WORKSPACE_ROOT" "$MANUL_TASK_WORKDIR" "$MANUL_DIR" "$MANUL_WORKSPACE" >"$MOCK_TASK_ENV"
printf '%s\n' '{"type":"text","timestamp":1000,"sessionID":"ses_route","part":{"type":"text","text":"TASK_DONE routed"}}'
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"
  jq -n --arg p "$tmp/prompt" --arg w "$workspace_root" --arg wr "$workspace_root" --arg wd "$workdir" \
    '{taskId:"route-1",prompt:$p,workspace:$w,workspaceRoot:$wr,workdir:$wd,attempt:1,timeout:30}' >"$tmp/context.json"

  local out
  out="$(HOME="$tmp/home" PATH="$tmp/bin:$PATH" OPENCODE_BIN="$tmp/bin/opencode" MOCK_TASK_ENV="$tmp/task-env" \
    AGENT_RUNTIME=opencode MANUL_DIR="$custom_manul_dir" MANUL_WORKSPACE="$custom_workspace_base" \
    bash -c 'source "$1/agent-executor.sh"; AgentExecutor.execute "$2"' _ "$SCRIPT_DIR" "$tmp/context.json" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "AgentExecutor dispatches to OpenCodeAdapter"
  if python3 - "$tmp/task-env" "$workspace_root" "$workdir" "$custom_manul_dir" "$custom_workspace_base" <<'PY_PATH_COMPARE'
import os
import sys

actual_path, *expected_paths = sys.argv[1:]
with open(actual_path, encoding="utf-8") as stream:
    actual_paths = stream.read().splitlines()

if len(actual_paths) != len(expected_paths):
    print(f"expected {len(expected_paths)} paths, received {len(actual_paths)}", file=sys.stderr)
    raise SystemExit(1)

for index, (actual, expected) in enumerate(zip(actual_paths, expected_paths), start=1):
    actual_real = os.path.realpath(actual)
    expected_real = os.path.realpath(expected)
    if actual_real != expected_real:
        print(
            f"path {index} mismatch: actual={actual!r} ({actual_real!r}), "
            f"expected={expected!r} ({expected_real!r})",
            file=sys.stderr,
        )
        raise SystemExit(1)
PY_PATH_COMPARE
  then
    ok "AgentExecutor forwards authoritative paths and runtime configuration across the process boundary"
  else
    fail "AgentExecutor path/config environment mismatch"
  fi
}

# ---------------------------------------------------------------------------
# 12. Default/config runtime selection
# ---------------------------------------------------------------------------
test_runtime_selection() {
  local tmp runtime
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/runtime"
  # The obsolete config field and environment variables must never select a
  # second runtime. Only automation.agentRuntime controls backend dispatch.
  printf '%s\n' '{"automation":{"agentRuntime":"opencode","roleRuntime":"codex"}}' >"$tmp/runtime/config.json"

  runtime="$(MANUL_DIR="$tmp/runtime" AGENT_RUNTIME="" MANUL_AGENT_RUNTIME="" ROLE_RUNTIME=claude-code MANUL_ROLE_RUNTIME=claude-code \
    bash -c 'source "$1/manul-paths.sh"; printf "%s" "$AGENT_RUNTIME"' _ "$SCRIPT_DIR")"
  [ "$runtime" = "opencode" ] \
    && ok "agentRuntime controls selection; obsolete roleRuntime and env overrides are ignored" \
    || fail "Obsolete role runtime affected backend selection (got $runtime)"

  runtime="$(MANUL_DIR="$tmp/other" AGENT_RUNTIME="" MANUL_AGENT_RUNTIME="" ROLE_RUNTIME=claude-code MANUL_ROLE_RUNTIME=claude-code \
    bash -c 'source "$1/manul-paths.sh"; printf "%s" "$AGENT_RUNTIME"' _ "$SCRIPT_DIR")"
  [ "$runtime" = "openclaw" ] \
    && ok "OpenClaw remains the sole default runtime when agentRuntime is absent" \
    || fail "Default agent runtime changed unexpectedly: $runtime"

  runtime="$(MANUL_DIR="$tmp/runtime" AGENT_RUNTIME=codex MANUL_AGENT_RUNTIME="" ROLE_RUNTIME=opencode \
    bash -c 'source "$1/manul-paths.sh"; printf "%s" "$AGENT_RUNTIME"' _ "$SCRIPT_DIR")"
  [ "$runtime" = "codex" ] \
    && ok "AGENT_RUNTIME environment override takes precedence over agentRuntime config" \
    || fail "AGENT_RUNTIME override did not take precedence (got $runtime)"
}

# ---------------------------------------------------------------------------
# 13. Unknown runtime fails closed
# ---------------------------------------------------------------------------
test_unknown_runtime() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  local rc err
  AGENT_RUNTIME=bogus MANUL_DIR="$tmp/runtime" \
    bash -c 'source "$1/agent-executor.sh"' _ "$SCRIPT_DIR" 2>"$tmp/err"
  rc=$?
  err="$(cat "$tmp/err" 2>/dev/null || true)"
  [ "$rc" -ne 0 ] && printf '%s' "$err" | grep -qi 'unknown agent runtime' \
    && ok "Unknown runtime is rejected before dispatch" \
    || fail "Unknown runtime guard rc=$rc err=$err"
}

# ---------------------------------------------------------------------------
# 14. Controller honors caller-supplied stdout path
# ---------------------------------------------------------------------------
test_controller_stdout_path() {
  local tmp
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN
  mkdir -p "$tmp/bin"
  cat >"$tmp/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
sleep 5
exit 0
MOCK
  chmod +x "$tmp/bin/opencode"
  echo "Do the task" >"$tmp/prompt"
  echo "TASK_DONE completed before controller timeout" >"$tmp/custom.stdout"
  jq -n --arg id "controller-1" --arg p "$tmp/prompt" --arg w "$tmp" \
    --arg out "$tmp/custom.stdout" --arg err "$tmp/custom.stderr" \
    '{taskId:$id,prompt:$p,workspace:$w,attempt:1,timeout:1,stdout_file:$out,stderr_file:$err}' >"$tmp/context.json"

  # Mock AgentExecutor at the shell-function boundary so the controller test
  # isolates the output-path logic.
  local out
  out="$(MANUL_DIR="$tmp/runtime" bash -c '
    source "$1/manul-paths.sh"
    source "$1/agent-execution-controller.sh"
    AgentExecutor.execute() {
      printf "%s\n" "{\"status\":\"TIMEOUT\",\"task_id\":\"controller-1\",\"exit_code\":124,\"summary\":\"timed out\",\"session_id\":\"ses_controller\",\"duration_s\":1}"
      return 124
    }
    AgentExecutionController.execute "$2"
  ' _ "$SCRIPT_DIR" "$tmp/context.json" 2>/dev/null)"
  assert_json_status "$out" "COMPLETED" "Controller checks the caller-supplied stdout file"
}

test_opencode_adapter_syntax() {
  local tmp rc err
  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' RETURN

  local script
  for script in opencode-adapter.sh process-runner.sh agent-task-runner.sh manul-daemon.sh poll.sh manul-task-cancel.sh; do
    bash -n "$SCRIPT_DIR/$script" 2>"$tmp/$script.syntax.err"
    rc=$?
    err="$(cat "$tmp/$script.syntax.err" 2>/dev/null || true)"
    if [ "$rc" -eq 0 ]; then
      ok "$script passes bash syntax validation"
    else
      fail "$script has shell syntax errors: $err"
    fi
  done
}

echo "=== Adapter Unit Tests ==="
echo "Canonical source: $SCRIPT_DIR"

test_inherited_runtime_environment_isolation
test_opencode_adapter_syntax
test_process_runner_mock
test_process_runner_cwd_env
test_process_runner_idle_timeout
test_openclaw_success
test_openclaw_explicit_role
test_agent_executor_openclaw_role_dispatch
test_missing_role_files_use_backend_defaults
test_agent_executor_opencode_preflight_only
test_opencode_raw_stderr_diagnostic
test_opencode_task_done_nonzero_exit_diagnostic
test_openclaw_no_marker
test_openclaw_failure
test_openclaw_missing
test_openclaw_timeout
test_opencode_gradle_prerequisite_preflight
test_opencode_success
test_opencode_manul_tool_collision
test_opencode_no_progress_timeout
test_opencode_active_tool_jsonl_progress
test_opencode_active_step_jsonl_progress
test_opencode_active_step_timeout
test_opencode_active_tool_timeout
test_opencode_task_scoped_config
test_opencode_monitor_workspace_access
test_opencode_recovers_configured_model_from_empty_jsonc
test_opencode_large_prompt_uses_stdin
test_opencode_no_marker_continuation
test_opencode_step_limit_resumes_inside_attempt
test_opencode_step_limit_text_is_not_authoritative
test_opencode_tool_payload_cannot_emit_completion_marker
test_opencode_stop_without_marker
test_opencode_clean_stop_continuation_is_bounded
test_opencode_missing_marker_diagnostics
test_opencode_step_limit_diagnostics
test_opencode_marker_in_tool_output_diagnostics
test_opencode_marker_in_assistant_text_diagnostics
test_opencode_truncated_jsonl_diagnostics
test_opencode_nonzero_exit_diagnostics
test_opencode_waiting_for_team
test_opencode_waiting_for_team_rejects_conflicting_markers
test_opencode_failure
test_opencode_provider_configuration_error
test_opencode_provider_transient_error
test_opencode_provider_internal_connection_error
test_opencode_permission_blocked
test_opencode_permission_recovery
test_opencode_missing
test_opencode_continuation
test_opencode_optional_mcp_overlay
test_opencode_feedback_analysis_has_no_tools_or_mcp
test_opencode_preserves_project_mcp_collision
test_opencode_preserves_project_tool_rule
test_opencode_todo_local_mcp
test_opencode_todo_local_mcp_reuses_matching_url
test_agent_executor_dispatch
test_runtime_selection
test_unknown_runtime
test_controller_stdout_path

if bash "$SCRIPT_DIR/test_task_cancellation.sh"; then
  ok "issue-scoped task cancellation regression suite"
else
  fail "issue-scoped task cancellation regression suite"
fi

echo
echo "=== Results: $PASS passed, $FAIL failed ==="
[ "$FAIL" -eq 0 ] || exit 1
exit 0
