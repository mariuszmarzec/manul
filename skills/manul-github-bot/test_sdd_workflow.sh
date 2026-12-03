#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf "$TEST_DIR"' EXIT
REPO_ROOT="$TEST_DIR/repo"; ROLE_DIR="$TEST_DIR/agents"; SKILLS_DIR="$TEST_DIR/skills"
MANUL_CONFIG="$TEST_DIR/manul-config.json"
mkdir -p "$REPO_ROOT" "$ROLE_DIR" "$SKILLS_DIR/specification-driven-development"
printf '# SDD agent\n' > "$ROLE_DIR/sdd.md"
printf '# Orchestrator\n' > "$ROLE_DIR/orchestrator.md"
printf '# SDD skill\n' > "$SKILLS_DIR/specification-driven-development/SKILL.md"
printf '{"agents":["orchestrator","sdd","coder"]}\n' > "$MANUL_CONFIG"
POLICY="$SCRIPT_DIR/sdd-policy.py"; STATE="$SCRIPT_DIR/workflow-state.py"
PASS=0; FAIL=0; AGENT=""; PROMPT=""; ACTION="IMPLEMENT"; RUNTIME="openclaw"

mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/opencode" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf 'mode=<%s> args=<%s>\\n' "${MOCK_OPENCODE_MODE-unset}" "$*" >> "$MOCK_TRACE_FILE"
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agents" ]; then
  case "${MOCK_OPENCODE_MODE:-v2-found}" in
    v2-found) printf '%s\n' '[{"id":"orchestrator"},{"id":"sdd"}]'; exit 0 ;;
    v2-noisy)
      printf '\033[32mOpenCode background service ready\033[0m\n'
      printf '%s\n' '[INFO] loading project agents'
      printf '%s\n' '[{"id":"orchestrator"},{"id":"sdd"}]'
      exit 0 ;;

    v2-missing-sdd) printf '%s\n' '[{"id":"orchestrator"}]'; exit 0 ;;
    v2-malformed) printf '%s\n' 'not-json'; exit 0 ;;
    v2-error) printf '%s\n' 'OpenCode server unavailable' >&2; exit 7 ;;
    v2-flaky) if [ -f "$MOCK_CALL_FILE" ] && [ "$(cat "$MOCK_CALL_FILE" 2>/dev/null || echo 0)" = "1" ]; then printf '%s\n' '[{"id":"orchestrator"},{"id":"sdd"}]'; exit 0; fi; printf '1' > "$MOCK_CALL_FILE"; printf '%s\n' 'not-json'; exit 0 ;;
    v2-timeout) count="$(cat "$MOCK_CALL_FILE" 2>/dev/null || echo 0)"; count="$((count + 1))"; printf '%s' "$count" > "$MOCK_CALL_FILE"; printf 'partial λ timeout diagnostic\\n'; exec python3 -c 'import time; time.sleep(5)' ;;
    v1-found|v1-missing-sdd) printf '%s\n' 'ERROR: Unknown subcommand "agents" for "opencode debug"' >&2; exit 1 ;;
    *) exit 64 ;;
  esac
fi
if [ "${1:-}" = "debug" ] && [ "${2:-}" = "agent" ]; then
  case "${MOCK_OPENCODE_MODE:-v2-found}:${3:-}" in
    v1-found:sdd|v1-found:orchestrator|v1-missing-sdd:orchestrator) exit 0 ;;
    *) exit 1 ;;
  esac
fi
exit 64
MOCK
chmod +x "$TEST_DIR/bin/opencode"
export OPENCODE_BIN="$TEST_DIR/bin/opencode"
export MOCK_OPENCODE_MODE="v2-found"
export MOCK_TRACE_FILE="$TEST_DIR/opencode.trace"
: > "$MOCK_TRACE_FILE"

check_json() {
  SDD_DISCOVERY_ATTEMPTS=3 SDD_DISCOVERY_BASE_TIMEOUT=1 SDD_DISCOVERY_MAX_TIMEOUT=3 SDD_DISCOVERY_BACKOFF=0.01 \
  python3 "$POLICY" inspect --repo-root "$REPO_ROOT" --agent "$AGENT" --prompt "$PROMPT" \
    --action "$ACTION" --runtime "$RUNTIME" --manul-config "$MANUL_CONFIG" \
    --role-dir "$ROLE_DIR" --skills-dir "$SKILLS_DIR"
}
run_case() {
  local name="$1"; shift
  if "$@"; then echo "PASS: $name"; PASS=$((PASS+1)); else echo "FAIL: $name"; FAIL=$((FAIL+1)); fi
}
expect_standard() {
  local out; out="$(check_json)"
  [ "$(jq -r '.ok' <<<"$out")" = "true" ] && [ "$(jq -r '.mode' <<<"$out")" = "standard" ]
}
expect_blocked() { local out; out="$(check_json)"; [ "$(jq -r '.ok' <<<"$out")" = "false" ]; }
expect_bootstrap() {
  local out; out="$(check_json)"
  if ! { [ "$(jq -r '.ok' <<<"$out")" = "true" ] && [ "$(jq -r '.mode' <<<"$out")" = "bootstrap" ] && [ "$(jq -r '.route_agent' <<<"$out")" = "sdd" ]; }; then
    echo "DEBUG bootstrap output: $out" >&2
    cat "$MOCK_TRACE_FILE" >&2
    return 1
  fi
}
expect_sdd_route() {
  local out; out="$(check_json)"
  if ! { [ "$(jq -r '.ok' <<<"$out")" = "true" ] && [ "$(jq -r '.mode' <<<"$out")" = "specification-driven" ] && [ "$(jq -r '.route_agent' <<<"$out")" = "orchestrator" ]; }; then
    echo "DEBUG SDD orchestrator route output: $out (mock mode=$MOCK_OPENCODE_MODE)" >&2
    cat "$MOCK_TRACE_FILE" >&2
    return 1
  fi
}
expect_sdd_agent_route() {
  local out; out="$(check_json)"
  if ! { [ "$(jq -r '.ok' <<<"$out")" = "true" ] && [ "$(jq -r '.mode' <<<"$out")" = "specification-driven" ] && [ "$(jq -r '.route_agent' <<<"$out")" = "sdd" ]; }; then
    echo "DEBUG SDD agent route output: $out (mock mode=$MOCK_OPENCODE_MODE)" >&2
    cat "$MOCK_TRACE_FILE" >&2
    return 1
  fi
}
expect_timeout_schedule_is_capped() {
  python3 - "$POLICY" <<'PY'
import importlib.util
import os
import sys

spec = importlib.util.spec_from_file_location("sdd_policy", sys.argv[1])
assert spec and spec.loader
policy = importlib.util.module_from_spec(spec)
spec.loader.exec_module(policy)

cases = (
    (1, 15, 60, 15),
    (2, 15, 60, 30),
    (3, 15, 60, 60),
    (9, 15, 60, 60),
    (1, 40, 60, 40),
    (2, 40, 60, 60),
    (3, 40, 60, 60),
    (1, 60, 40, 40),
    (2, 15, 10, 10),
    (0, 15, 60, 15),
)
for attempt, base, maximum, expected in cases:
    actual = policy._timeout_for_attempt(attempt, base, maximum)
    assert actual == expected, (attempt, base, maximum, actual, expected)

os.environ["SDD_DISCOVERY_BACKOFF"] = "nan"
assert policy._retry_params()[3] == 0.5
os.environ["SDD_DISCOVERY_BACKOFF"] = "inf"
assert policy._retry_params()[3] == 0.5
PY
}
run_case "retry timeout schedule is bounded and rejects non-finite backoff" expect_timeout_schedule_is_capped

expect_agent_list_parser_is_tolerant_but_strict() {
  python3 - "$SCRIPT_DIR/opencode_agent_list.py" <<'PY'
import importlib.util
import sys

spec = importlib.util.spec_from_file_location("opencode_agent_list", sys.argv[1])
assert spec and spec.loader
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)

agents = [{"id": "orchestrator"}, {"id": "sdd"}]
cases = (
    ("plain JSON", '[{"id":"orchestrator"},{"id":"sdd"}]'),
    ("startup banner", 'OpenCode background service ready\n[{"id":"orchestrator"},{"id":"sdd"}]'),
    ("ANSI banner", '\x1b[32mOpenCode ready\x1b[0m\n[{"id":"orchestrator"},{"id":"sdd"}]'),
    ("UTF-8 BOM", '\ufeff[{"id":"orchestrator"},{"id":"sdd"}]'),
    ("data envelope", '{"data":[{"id":"orchestrator"},{"id":"sdd"}]}'),
)
for label, output in cases:
    status, value = module.parse_agent_list(output)
    assert status == "ok" and value == agents, (label, status, value)
for output in ("OpenCode failed", '{"agents":[{"name":"sdd"}]}', '[{"id":""}]'):
    status, _ = module.parse_agent_list(output)
    assert status == "error", output
status, value = module.parse_agent_list("[]")
assert status == "ok" and value == []
PY
}
run_case "OpenCode agent-list parser tolerates noisy output but validates agent IDs" expect_agent_list_parser_is_tolerant_but_strict

run_case "repo without config stays on standard workflow" expect_standard
AGENT=sdd; PROMPT="Add a feature"
run_case "SDD agent without config fails instead of bootstrapping" expect_blocked
PROMPT="bootstrap"
RUNTIME="opencode"
run_case "OpenCode V2 debug agents JSON discovers SDD and orchestrator" expect_bootstrap
ROLE_DIR="$TEST_DIR/no-canonical-agent-files"
run_case "OpenCode SDD discovery does not depend on the canonical agent file location" expect_bootstrap
ROLE_DIR="$TEST_DIR/agents"

expect_noisy_agent_listing() {
  MOCK_OPENCODE_MODE="v2-noisy"
  local out
  out="$(check_json 2>/dev/null || true)"
  jq -e '.ok == true and .mode == "bootstrap" and .route_agent == "sdd"' <<<"$out" >/dev/null
}
run_case "OpenCode startup text and ANSI output do not break SDD agent discovery" expect_noisy_agent_listing

expect_missing_agent() {
  MOCK_OPENCODE_MODE="v2-missing-sdd"
  local out
  out="$(check_json 2>/dev/null || true)"
  jq -e '.ok == false and (.error | contains("not listed by OpenCode"))' <<<"$out" >/dev/null
}
run_case "missing SDD ID in a valid V2 agent list is reported as missing" expect_missing_agent

expect_invalid_agent_listing() {
  MOCK_OPENCODE_MODE="v2-malformed"
  local out
  out="$(check_json 2>/dev/null || true)"
  jq -e '.ok == false and (.error | contains("could not verify") and contains("invalid JSON"))' <<<"$out" >/dev/null
}
run_case "malformed V2 agent-list JSON is a discovery error, not a missing agent" expect_invalid_agent_listing

expect_agent_listing_error() {
  MOCK_OPENCODE_MODE="v2-error"
  local out
  out="$(check_json 2>/dev/null || true)"
  jq -e '.ok == false and (.error | contains("could not verify") and contains("exit code 7"))' <<<"$out" >/dev/null
}
run_case "V2 agent-list runtime failure is not mislabeled as a missing agent" expect_agent_listing_error

expect_retry_recovers() {
  MOCK_CALL_FILE="$TEST_DIR/calls.flaky" MOCK_OPENCODE_MODE="v2-flaky"
  : > "$MOCK_CALL_FILE"
  export MOCK_CALL_FILE MOCK_OPENCODE_MODE
  local out
  out="$(check_json 2>/dev/null || true)"
  jq -e '.ok == true and .mode == "bootstrap"' <<<"$out" >/dev/null
}
run_case "flaky malformed JSON recovers on retry" expect_retry_recovers

expect_retry_exhausted_fails_closed() {
  MOCK_CALL_FILE="$TEST_DIR/calls.timeout" MOCK_OPENCODE_MODE="v2-timeout"
  : > "$MOCK_CALL_FILE"
  export MOCK_CALL_FILE MOCK_OPENCODE_MODE
  local out
  out="$(check_json 2>/dev/null || true)"
  jq -e '.ok == false and (.error | contains("could not verify") and contains("timed out") and contains("category: timeout"))' <<<"$out" >/dev/null
  [ "$(cat "$MOCK_CALL_FILE")" = "3" ]
}
run_case "real subprocess timeouts retry and fail closed after exhaustion" expect_retry_exhausted_fails_closed

expect_v1_fallback() {
  MOCK_OPENCODE_MODE="v1-found"
  local out
  out="$(check_json 2>/dev/null || true)"
  jq -e '.ok == true and .mode == "bootstrap" and .route_agent == "sdd"' <<<"$out" >/dev/null
}
run_case "OpenCode V1 uses the legacy singular agent probe only when plural command is unsupported" expect_v1_fallback
MOCK_OPENCODE_MODE="v2-found"

mkdir -p "$REPO_ROOT/.specification"
cat > "$REPO_ROOT/.specification/config.yaml" <<'EOF'
version: 1
mode: specification-driven
specification:
  root: .specification
policy:
  functional_changes_require_approved_specification: true
EOF
AGENT=""; PROMPT=""
run_case "ordinary task in SDD repo routes through orchestrator" expect_sdd_route
AGENT=sdd; PROMPT="Change requirement behavior"
run_case "explicit SDD role stays on the SDD agent" expect_sdd_agent_route
ACTION=REVIEW_FIX; AGENT=""; PROMPT="Fix review feedback"
run_case "review-fix in SDD repo stays behind SDD routing" expect_sdd_route
ACTION=TEAM; AGENT="orchestrator"; PROMPT="Plan and deliver a feature"
run_case "Team workflow in SDD repo stays with the SDD lifecycle owner" expect_sdd_agent_route
ACTION=IMPLEMENT; AGENT=coder; PROMPT="Implement a feature"
run_case "direct Coder bypass is blocked" expect_blocked
AGENT=sdd; PROMPT="bootstrap"
run_case "bootstrap cannot overwrite initialized baseline" expect_blocked
RUNTIME="openclaw"
rm -f "$ROLE_DIR/sdd.md"; AGENT=""; PROMPT=""
run_case "non-OpenCode SDD fails closed when its canonical role definition is missing" expect_blocked
printf '# SDD agent\n' > "$ROLE_DIR/sdd.md"
RUNTIME="opencode"
printf '{"agents":["sdd","coder"]}\n' > "$MANUL_CONFIG"
run_case "missing orchestrator allow-list entry fails closed" expect_blocked
printf '{"agents":["orchestrator","sdd","coder"]}\n' > "$MANUL_CONFIG"
rm -f "$SKILLS_DIR/specification-driven-development/SKILL.md"
run_case "missing SDD skill fails closed" expect_blocked
printf '# SDD skill\n' > "$SKILLS_DIR/specification-driven-development/SKILL.md"
printf 'version: 2\nmode: specification-driven\n' > "$REPO_ROOT/.specification/config.yaml"
run_case "unsupported config version fails closed" expect_blocked

printf 'version: 1\nmode: specification-driven\n' > "$REPO_ROOT/.specification/config.yaml"
DB="$TEST_DIR/manul.db"; OUTPUT="$TEST_DIR/agent-output.txt"
cat > "$OUTPUT" <<'EOF'
MANUL_WORKFLOW_STATE_BEGIN
{"workflowId":"sdd:test/repo:issue-42","workflowType":"sdd","repository":"test/repo","phase":"specification_pr_ready","status":"waiting_human","data":{"specificationPr":12,"token":"do-not-store"}}
MANUL_WORKFLOW_STATE_END
TASK_DONE
EOF
python3 "$STATE" --db "$DB" record-output --output "$OUTPUT" --repo "test/repo" --task-id "task-1" --conversation-id "conv-1" >/dev/null
status="$(python3 "$STATE" --db "$DB" status --workflow-id "sdd:test/repo:issue-42")"
[ "$(jq -r '.workflow.phase' <<<"$status")" = "specification_pr_ready" ] || { echo "FAIL: workflow phase missing"; FAIL=$((FAIL+1)); }
[ "$(jq -r '.workflow.state.data.token' <<<"$status")" = "[REDACTED]" ] || { echo "FAIL: secret-like field not redacted"; FAIL=$((FAIL+1)); }
events="$(jq -r '.workflow.events | length' <<<"$status")"
if [ "$events" = "1" ]; then echo "PASS: workflow checkpoint persisted"; PASS=$((PASS+1)); else echo "FAIL: event count $events"; FAIL=$((FAIL+1)); fi
context="$(python3 "$STATE" --db "$DB" context --repo "test/repo" --conversation-id "conv-1" --workflow-type sdd)"
[ "$(jq -r '.found' <<<"$context")" = "true" ] && [ "$(jq -r '.workflow.phase' <<<"$context")" = "specification_pr_ready" ] || { echo "FAIL: workflow context could not be restored"; FAIL=$((FAIL+1)); }
if [ "$(jq -r '.found' <<<"$context")" = "true" ]; then echo "PASS: durable workflow context can be resumed by conversation"; PASS=$((PASS+1)); fi
python3 "$STATE" --db "$DB" record-output --output "$OUTPUT" --repo "test/repo" --task-id "task-1" --conversation-id "conv-1" >/dev/null
status="$(python3 "$STATE" --db "$DB" status --workflow-id "sdd:test/repo:issue-42")"
events="$(jq -r '.workflow.events | length' <<<"$status")"
if [ "$events" = "1" ]; then echo "PASS: duplicate checkpoint is idempotent"; PASS=$((PASS+1)); else echo "FAIL: duplicate checkpoint changed event count"; FAIL=$((FAIL+1)); fi
echo "SDD workflow tests: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
