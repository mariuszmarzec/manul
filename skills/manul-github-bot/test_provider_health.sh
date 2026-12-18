#!/usr/bin/env bash
# Hermetic checks for the FreeLLMAPI/LiteLLM pre-dispatch health gate.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'rm -rf -- "$TEST_DIR"' EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

mkdir -p "$TEST_DIR/bin"
cat > "$TEST_DIR/bin/curl" <<'MOCK'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$FAKE_CURL_LOG"
if [[ " $* " == *" --config - "* ]]; then
  config="$(cat)"
  [[ "$config" == *"Authorization: Bearer $FAKE_EXPECT_AUTH"* ]] || exit 92
fi
printf '%s' "${FAKE_CURL_STATUS:-200}"
MOCK
chmod +x "$TEST_DIR/bin/curl"

# Both services healthy: FreeLLMAPI's OpenAI-compatible models route and
# LiteLLM's no-token liveness endpoint are checked using configured URLs.
mkdir -p "$TEST_DIR/healthy"
healthy_output="$(FAKE_CURL_STATUS=200 FAKE_EXPECT_AUTH=unit-test-key \
  FAKE_CURL_LOG="$TEST_DIR/healthy/curl.log" PATH="$TEST_DIR/bin:$PATH" \
  MANUL_DIR="$TEST_DIR/healthy/runtime" FREELLMAPI_BASE_URL="http://127.0.0.1:3001/v1" \
  FREELLMAPI_API_KEY="unit-test-key" LITELLM_API_BASE="http://127.0.0.1:4000/v1" \
  bash "$SCRIPT_DIR/manul-provider-health.sh" 2>&1)"
printf '%s\n' "$healthy_output"
grep -Fq 'http://127.0.0.1:3001/v1/models' "$TEST_DIR/healthy/curl.log" || fail "FreeLLMAPI models endpoint was not checked"
grep -Fq 'http://127.0.0.1:4000/health/liveliness' "$TEST_DIR/healthy/curl.log" || fail "LiteLLM liveness endpoint was not checked"
! grep -Fq 'unit-test-key' "$TEST_DIR/healthy/curl.log" || fail "FreeLLMAPI key leaked into curl argv"
pass "configured FreeLLMAPI and LiteLLM health checks use their expected routes"

# A stopped FreeLLMAPI must pause dispatch without consuming an attempt.
mkdir -p "$TEST_DIR/unavailable"
set +e
unavailable_output="$(FAKE_CURL_STATUS=503 FAKE_EXPECT_AUTH=unused \
  FAKE_CURL_LOG="$TEST_DIR/unavailable/curl.log" PATH="$TEST_DIR/bin:$PATH" \
  MANUL_DIR="$TEST_DIR/unavailable/runtime" FREELLMAPI_BASE_URL="http://127.0.0.1:3001/v1" \
  bash "$SCRIPT_DIR/manul-provider-health.sh" 2>&1)"
unavailable_rc=$?
set -e
[ "$unavailable_rc" -ne 0 ] || fail "unavailable FreeLLMAPI was treated as healthy"
printf '%s' "$unavailable_output" | grep -Fq 'HTTP 503' || fail "unavailable upstream reason was not surfaced"
pass "unavailable upstream fails preflight and pauses queued work"

# Bad credentials/configuration are distinct from an unavailable server.
mkdir -p "$TEST_DIR/auth"
set +e
auth_output="$(FAKE_CURL_STATUS=401 FAKE_EXPECT_AUTH=unused \
  FAKE_CURL_LOG="$TEST_DIR/auth/curl.log" PATH="$TEST_DIR/bin:$PATH" \
  MANUL_DIR="$TEST_DIR/auth/runtime" FREELLMAPI_BASE_URL="http://127.0.0.1:3001/v1" \
  bash "$SCRIPT_DIR/manul-provider-health.sh" 2>&1)"
auth_rc=$?
set -e
[ "$auth_rc" -ne 0 ] || fail "invalid provider credentials were treated as healthy"
printf '%s' "$auth_output" | grep -Fq 'configuration/authentication rejected' || fail "auth failure was not classified as configuration"
pass "provider authentication/configuration failures are reported distinctly"

# Existing installations without either configured gateway keep their current
# runtime behaviour; no implicit localhost/port is ever probed.
mkdir -p "$TEST_DIR/disabled"
disabled_output="$(FAKE_CURL_STATUS=503 FAKE_CURL_LOG="$TEST_DIR/disabled/curl.log" \
  PATH="$TEST_DIR/bin:$PATH" MANUL_DIR="$TEST_DIR/disabled/runtime" \
  env -u FREELLMAPI_BASE_URL -u LITELLM_API_BASE bash "$SCRIPT_DIR/manul-provider-health.sh" 2>&1)"
printf '%s' "$disabled_output" | grep -Fq 'skipped' || fail "unconfigured provider preflight did not skip"
[ ! -s "$TEST_DIR/disabled/curl.log" ] || fail "preflight probed an unconfigured endpoint"
pass "unconfigured provider environments are not hard-coded to localhost"

# Guard the placement invariant: health checks run after the read-only queue
# count but before the task-dispatch lock/claim path.
daemon_source="$(cat "$SCRIPT_DIR/manul-daemon.sh")"
dispatch_body="${daemon_source#*dispatch_once() \{}"
health_line="$(awk 'index($0, "provider_health_output=") && !found { first=NR; found=1 } END { print first }' <<<"$dispatch_body")"
lock_line="$(awk 'index($0, "acquire_task_lock") && !found { first=NR; found=1 } END { print first }' <<<"$dispatch_body")"
[ -n "$health_line" ] && [ -n "$lock_line" ] && [ "$health_line" -lt "$lock_line" ] || fail "provider gate runs after the queue claim/lock path"
pass "provider preflight precedes task claiming and attempt increments"

echo "=== Provider health tests passed ==="
