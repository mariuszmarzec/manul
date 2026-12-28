#!/usr/bin/env bash
# Hermetic end-to-end coverage for the optional Bash/Netcat GUI transport.
set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/manul-gui-test.XXXXXX")"
PORT="${MANUL_GUI_TEST_PORT:-18791}"
export MANUL_INSTANCE_NAME=manul
export MANUL_DIR="$TEST_ROOT/manul"
export MANUL_RUNTIME_DIR="$MANUL_DIR"
export MANUL_STATE_DIR="$MANUL_DIR/state"
export MANUL_LOCKS_DIR="$MANUL_STATE_DIR/locks"
export MANUL_LOG_DIR="$MANUL_DIR/logs"
export MANUL_GUI_PORT="$PORT"
CANONICAL_GUI="$SCRIPT_DIR/manul-gui.sh"
GUI_LOCK_FILE="$MANUL_LOCKS_DIR/gui.lock"
RUNTIME_GUI="$MANUL_DIR/manul-gui.sh"
PASS=0

cleanup() {
    if [[ -x "$RUNTIME_GUI" ]]; then
        "$RUNTIME_GUI" stop >/dev/null 2>&1 || true
    fi
    rm -rf "$TEST_ROOT"
}
trap cleanup EXIT

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { PASS=$((PASS + 1)); echo "PASS: $*"; }
wait_for_gui() {
    local attempt
    for ((attempt=0; attempt<40; attempt++)); do
        if curl --silent --fail --max-time 1 "http://127.0.0.1:$PORT/api/status" >/dev/null 2>&1; then return 0; fi
        sleep 0.1
    done
    return 1
}
wait_for_gui_lifecycle() {
    local attempt fd
    for ((attempt=0; attempt<40; attempt++)); do
        exec {fd}>"$GUI_LOCK_FILE"
        if flock -n "$fd"; then flock -u "$fd"; exec {fd}>&-; return 0; fi
        exec {fd}>&-
        sleep 0.1
    done
    return 1
}

for tool in bash nc jq flock ps curl; do
    command -v "$tool" >/dev/null 2>&1 || fail "test prerequisite missing: $tool"
done
mkdir -p "$MANUL_STATE_DIR/locks" "$MANUL_LOG_DIR"

cat >"$MANUL_DIR/manul-status.sh" <<'MOCK'
#!/usr/bin/env bash
cat <<'JSON'
[
  {"taskId":"issue:123","repo":"owner/repo","issue":123,"status":"running","attempts":2,"createdAt":"2026-12-26T08:00:00Z","source":"GitHub"},
  {"taskId":"issue:done","repo":"owner/repo","issue":124,"status":"completed","attempts":1,"createdAt":"2026-12-26T07:00:00Z","source":"GitHub"}
]
JSON
MOCK
cat >"$MANUL_DIR/manul-monitor.sh" <<'MOCK'
#!/usr/bin/env bash
if [[ "$1" == list ]]; then
  echo '[{"id":"daily-watch","name":"Daily watch","status":"active","enabled":true,"intervalSeconds":1800,"lastRunAt":null,"lastStatus":null,"nextRunAt":"2026-12-26T09:00:00Z"}]'
else
  echo '{"id":"daily-watch","name":"Daily watch","status":"active","enabled":true,"config":{"prompt":"Check the configured sources."},"runs":[]}'
fi
MOCK
cat >"$MANUL_DIR/manul-daemon.sh" <<'MOCK'
#!/usr/bin/env bash
echo 'running (pid 1234)'
MOCK
cat >"$MANUL_DIR/manul-task-kill.sh" <<'MOCK'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$MANUL_DIR/kills.log"
MOCK
cat >"$MANUL_DIR/start-manul-automation.sh" <<'MOCK'
#!/usr/bin/env bash
[[ "${1:-}" == restart ]] || exit 2
bash "$MANUL_DIR/manul-gui.sh" stop >/dev/null
printf 'restart\n' >>"$MANUL_DIR/restarts.log"
touch "$MANUL_DIR/.enabled"
bash "$MANUL_DIR/manul-gui.sh" start >/dev/null
MOCK
chmod +x "$MANUL_DIR"/*.sh
printf x >"$MANUL_STATE_DIR/monitors.db"

[[ ! -e "$RUNTIME_GUI" && ! -e "$MANUL_DIR/.gui-enabled" ]] || fail "GUI unexpectedly installed by default"
"$CANONICAL_GUI" status | grep -q '^not running$' || fail "GUI status should be stopped before install"
pass "GUI is absent by default"

"$CANONICAL_GUI" install >/dev/null
[[ -L "$RUNTIME_GUI" && -f "$MANUL_DIR/.gui-enabled" && -s "$MANUL_STATE_DIR/gui-token" ]] || fail "GUI install did not create its optional entrypoint/config"
[[ ! -f "$MANUL_DIR/.enabled" ]] || fail "fixture unexpectedly starts Manul"
pass "explicit GUI install creates only the optional instance-local runtime files"

# A stale PID file must never be reported as a running GUI.
printf '99999999\\n' >"$MANUL_LOCKS_DIR/gui.pid"
"$RUNTIME_GUI" status | grep -q '^not running"$RUNTIME_GUI" start >/dev/null
wait_for_gui || fail "GUI did not listen on its loopback port"
PAGE="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/")"
[[ "$PAGE" == *"MANUL CONTROL"* && "$PAGE" == *"Manul"* && "$PAGE" != *"__INSTANCE__"* && "$PAGE" != *"__GUI_TOKEN__"* ]] || fail "GUI page or token substitution missing"
pass "Bash server binds locally and serves the bundled, self-contained UI"

SNAPSHOT="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/api/status")"
printf '%s' "$SNAPSHOT" | jq -e '.daemon.running == true and .tasks[0].taskId == "issue:123" and .monitors[0].id == "daily-watch"' >/dev/null || fail "status snapshot did not combine task, daemon and monitor state"
DETAIL="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/api/monitors/daily-watch")"
printf '%s' "$DETAIL" | jq -e '.config.prompt == "Check the configured sources."' >/dev/null || fail "monitor detail endpoint returned wrong data"
pass "status and monitor endpoints reuse Manul's existing JSON CLIs"

TOKEN="$(cat "$MANUL_STATE_DIR/gui-token")"
ORIGIN="http://127.0.0.1:$PORT"
CODE="$(curl --silent --output "$TEST_ROOT/forbidden.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H 'Origin: https://attacker.example' -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123"}')"
[[ "$CODE" == 403 && ! -e "$MANUL_DIR/kills.log" ]] || fail "cross-origin command was not rejected"
CODE="$(curl --silent --output "$TEST_ROOT/forbidden-token.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123"}')"
[[ "$CODE" == 403 && ! -e "$MANUL_DIR/kills.log" ]] || fail "missing token command was not rejected"
pass "mutating endpoints enforce same-origin and the private GUI token"

CODE="$(curl --silent --output "$TEST_ROOT/not-killable.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:done"}')"
[[ "$CODE" == 409 && ! -e "$MANUL_DIR/kills.log" ]] || fail "completed task was offered to the kill command"
RESULT="$(curl --silent --show-error --fail -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123","reason":"GUI test"}')"
printf '%s' "$RESULT" | jq -e '.ok and .taskId == "issue:123"' >/dev/null || fail "task kill endpoint did not return success"
grep -Fq 'issue:123 --reason GUI test' "$MANUL_DIR/kills.log" || fail "kill endpoint did not pass the validated task ID to Manul"
pass "task kill validates the live state and delegates to manul-task-kill.sh"

OLD_GUI_PID="$(cat "$MANUL_LOCKS_DIR/gui.pid")"
RESULT="$(curl --silent --show-error --fail -X POST "$ORIGIN/api/restart" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{}')"
printf '%s' "$RESULT" | jq -e '.ok and .status == "restart_requested"' >/dev/null || fail "restart request response was invalid"
NEW_GUI_PID=""
for _ in {1..60}; do
    candidate="$(cat "$MANUL_LOCKS_DIR/gui.pid" 2>/dev/null || true)"
    if [[ -n "$candidate" && "$candidate" != "$OLD_GUI_PID" ]]; then NEW_GUI_PID="$candidate"; break; fi
    sleep 0.1
done
grep -q '^restart$' "$MANUL_DIR/restarts.log" || fail "restart was not dispatched"
[[ -n "$NEW_GUI_PID" ]] || fail "restart did not replace the GUI process"
wait_for_gui || fail "GUI was not started again by the restart lifecycle"
wait_for_gui_lifecycle || fail "GUI restart lifecycle did not finish"
pass "restart is detached so its own stop/start lifecycle can safely restart the GUI"

"$RUNTIME_GUI" stop >/dev/null
for _ in {1..30}; do [[ ! -s "$MANUL_DIR/state/locks/gui.pid" ]] && break; sleep 0.1; done
[[ ! -s "$MANUL_DIR/state/locks/gui.pid" ]] || fail "GUI PID file survived stop"
pass "GUI lifecycle stops its own listener cleanly"

# Simulate an uncatchable parent-process crash. The listener child must not be
# mistaken for a healthy GUI and must be reaped before a replacement starts.
"$RUNTIME_GUI" start >/dev/null
wait_for_gui || fail "GUI failed to start before crash simulation"
CRASHED_GUI_PID="$(cat "$MANUL_LOCKS_DIR/gui.pid")"
kill -KILL "$CRASHED_GUI_PID"
for _ in {1..30}; do
    kill -0 "$CRASHED_GUI_PID" 2>/dev/null || break
    sleep 0.1
done
"$RUNTIME_GUI" status | grep -q '^not running[[ ! -e "$RUNTIME_GUI" && ! -e "$MANUL_DIR/.gui-enabled" && ! -e "$MANUL_STATE_DIR/gui-token" ]] || fail "uninstall left GUI enabled"
[[ -f "$MANUL_DIR/manul-status.sh" && -f "$MANUL_STATE_DIR/monitors.db" ]] || fail "GUI uninstall removed Manul runtime data"
pass "GUI uninstall preserves Manul tasks, monitors and other runtime data"

echo "Manul GUI tests passed: $PASS"
 || fail "stale GUI PID was reported as running"
[[ ! -e "$MANUL_LOCKS_DIR/gui.pid" ]] || fail "status did not remove the stale GUI PID file"
pass "status detects and removes a stale GUI PID"

touch "$MANUL_DIR/.enabled"
"$RUNTIME_GUI" start >/dev/null
wait_for_gui || fail "GUI did not listen on its loopback port"
PAGE="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/")"
[[ "$PAGE" == *"MANUL CONTROL"* && "$PAGE" == *"Manul"* && "$PAGE" != *"__INSTANCE__"* && "$PAGE" != *"__GUI_TOKEN__"* ]] || fail "GUI page or token substitution missing"
pass "Bash server binds locally and serves the bundled, self-contained UI"

SNAPSHOT="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/api/status")"
printf '%s' "$SNAPSHOT" | jq -e '.daemon.running == true and .tasks[0].taskId == "issue:123" and .monitors[0].id == "daily-watch"' >/dev/null || fail "status snapshot did not combine task, daemon and monitor state"
DETAIL="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/api/monitors/daily-watch")"
printf '%s' "$DETAIL" | jq -e '.config.prompt == "Check the configured sources."' >/dev/null || fail "monitor detail endpoint returned wrong data"
pass "status and monitor endpoints reuse Manul's existing JSON CLIs"

TOKEN="$(cat "$MANUL_STATE_DIR/gui-token")"
ORIGIN="http://127.0.0.1:$PORT"
CODE="$(curl --silent --output "$TEST_ROOT/forbidden.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H 'Origin: https://attacker.example' -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123"}')"
[[ "$CODE" == 403 && ! -e "$MANUL_DIR/kills.log" ]] || fail "cross-origin command was not rejected"
CODE="$(curl --silent --output "$TEST_ROOT/forbidden-token.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123"}')"
[[ "$CODE" == 403 && ! -e "$MANUL_DIR/kills.log" ]] || fail "missing token command was not rejected"
pass "mutating endpoints enforce same-origin and the private GUI token"

CODE="$(curl --silent --output "$TEST_ROOT/not-killable.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:done"}')"
[[ "$CODE" == 409 && ! -e "$MANUL_DIR/kills.log" ]] || fail "completed task was offered to the kill command"
RESULT="$(curl --silent --show-error --fail -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123","reason":"GUI test"}')"
printf '%s' "$RESULT" | jq -e '.ok and .taskId == "issue:123"' >/dev/null || fail "task kill endpoint did not return success"
grep -Fq 'issue:123 --reason GUI test' "$MANUL_DIR/kills.log" || fail "kill endpoint did not pass the validated task ID to Manul"
pass "task kill validates the live state and delegates to manul-task-kill.sh"

OLD_GUI_PID="$(cat "$MANUL_LOCKS_DIR/gui.pid")"
RESULT="$(curl --silent --show-error --fail -X POST "$ORIGIN/api/restart" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{}')"
printf '%s' "$RESULT" | jq -e '.ok and .status == "restart_requested"' >/dev/null || fail "restart request response was invalid"
NEW_GUI_PID=""
for _ in {1..60}; do
    candidate="$(cat "$MANUL_LOCKS_DIR/gui.pid" 2>/dev/null || true)"
    if [[ -n "$candidate" && "$candidate" != "$OLD_GUI_PID" ]]; then NEW_GUI_PID="$candidate"; break; fi
    sleep 0.1
done
grep -q '^restart$' "$MANUL_DIR/restarts.log" || fail "restart was not dispatched"
[[ -n "$NEW_GUI_PID" ]] || fail "restart did not replace the GUI process"
wait_for_gui || fail "GUI was not started again by the restart lifecycle"
wait_for_gui_lifecycle || fail "GUI restart lifecycle did not finish"
pass "restart is detached so its own stop/start lifecycle can safely restart the GUI"

"$RUNTIME_GUI" stop >/dev/null
for _ in {1..30}; do [[ ! -s "$MANUL_DIR/state/locks/gui.pid" ]] && break; sleep 0.1; done
[[ ! -s "$MANUL_DIR/state/locks/gui.pid" ]] || fail "GUI PID file survived stop"
pass "GUI lifecycle stops its own listener cleanly"

"$RUNTIME_GUI" start >/dev/null
wait_for_gui || fail "GUI failed to restart after stop"
wait_for_gui_lifecycle || fail "GUI start lifecycle did not finish"
"$RUNTIME_GUI" uninstall >/dev/null
[[ ! -e "$RUNTIME_GUI" && ! -e "$MANUL_DIR/.gui-enabled" && ! -e "$MANUL_STATE_DIR/gui-token" ]] || fail "uninstall left GUI enabled"
[[ -f "$MANUL_DIR/manul-status.sh" && -f "$MANUL_STATE_DIR/monitors.db" ]] || fail "GUI uninstall removed Manul runtime data"
pass "GUI uninstall preserves Manul tasks, monitors and other runtime data"

echo "Manul GUI tests passed: $PASS"
 || fail "crashed GUI was reported as running"
[[ ! -e "$MANUL_LOCKS_DIR/gui.pid" ]] || fail "status retained the crashed GUI PID"
for _ in {1..30}; do
    if ! (exec 9<>"/dev/tcp/127.0.0.1/$PORT") >/dev/null 2>&1; then break; fi
    sleep 0.1
done
"$RUNTIME_GUI" start >/dev/null
wait_for_gui || fail "GUI did not recover after an uncatchable parent crash"
pass "status cleans an orphaned netcat listener and start recovers after a GUI process crash"

"$RUNTIME_GUI" uninstall >/dev/null
[[ ! -e "$RUNTIME_GUI" && ! -e "$MANUL_DIR/.gui-enabled" && ! -e "$MANUL_STATE_DIR/gui-token" ]] || fail "uninstall left GUI enabled"
[[ -f "$MANUL_DIR/manul-status.sh" && -f "$MANUL_STATE_DIR/monitors.db" ]] || fail "GUI uninstall removed Manul runtime data"
pass "GUI uninstall preserves Manul tasks, monitors and other runtime data"

echo "Manul GUI tests passed: $PASS"
 || fail "stale GUI PID was reported as running"
[[ ! -e "$MANUL_LOCKS_DIR/gui.pid" ]] || fail "status did not remove the stale GUI PID file"
pass "status detects and removes a stale GUI PID"

touch "$MANUL_DIR/.enabled"
"$RUNTIME_GUI" start >/dev/null
wait_for_gui || fail "GUI did not listen on its loopback port"
PAGE="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/")"
[[ "$PAGE" == *"MANUL CONTROL"* && "$PAGE" == *"Manul"* && "$PAGE" != *"__INSTANCE__"* && "$PAGE" != *"__GUI_TOKEN__"* ]] || fail "GUI page or token substitution missing"
pass "Bash server binds locally and serves the bundled, self-contained UI"

SNAPSHOT="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/api/status")"
printf '%s' "$SNAPSHOT" | jq -e '.daemon.running == true and .tasks[0].taskId == "issue:123" and .monitors[0].id == "daily-watch"' >/dev/null || fail "status snapshot did not combine task, daemon and monitor state"
DETAIL="$(curl --silent --show-error --fail "http://127.0.0.1:$PORT/api/monitors/daily-watch")"
printf '%s' "$DETAIL" | jq -e '.config.prompt == "Check the configured sources."' >/dev/null || fail "monitor detail endpoint returned wrong data"
pass "status and monitor endpoints reuse Manul's existing JSON CLIs"

TOKEN="$(cat "$MANUL_STATE_DIR/gui-token")"
ORIGIN="http://127.0.0.1:$PORT"
CODE="$(curl --silent --output "$TEST_ROOT/forbidden.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H 'Origin: https://attacker.example' -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123"}')"
[[ "$CODE" == 403 && ! -e "$MANUL_DIR/kills.log" ]] || fail "cross-origin command was not rejected"
CODE="$(curl --silent --output "$TEST_ROOT/forbidden-token.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123"}')"
[[ "$CODE" == 403 && ! -e "$MANUL_DIR/kills.log" ]] || fail "missing token command was not rejected"
pass "mutating endpoints enforce same-origin and the private GUI token"

CODE="$(curl --silent --output "$TEST_ROOT/not-killable.json" --write-out '%{http_code}' -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:done"}')"
[[ "$CODE" == 409 && ! -e "$MANUL_DIR/kills.log" ]] || fail "completed task was offered to the kill command"
RESULT="$(curl --silent --show-error --fail -X POST "$ORIGIN/api/tasks/kill" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{"taskId":"issue:123","reason":"GUI test"}')"
printf '%s' "$RESULT" | jq -e '.ok and .taskId == "issue:123"' >/dev/null || fail "task kill endpoint did not return success"
grep -Fq 'issue:123 --reason GUI test' "$MANUL_DIR/kills.log" || fail "kill endpoint did not pass the validated task ID to Manul"
pass "task kill validates the live state and delegates to manul-task-kill.sh"

OLD_GUI_PID="$(cat "$MANUL_LOCKS_DIR/gui.pid")"
RESULT="$(curl --silent --show-error --fail -X POST "$ORIGIN/api/restart" -H "Origin: $ORIGIN" -H "X-Manul-GUI-Token: $TOKEN" -H 'Content-Type: application/json' --data '{}')"
printf '%s' "$RESULT" | jq -e '.ok and .status == "restart_requested"' >/dev/null || fail "restart request response was invalid"
NEW_GUI_PID=""
for _ in {1..60}; do
    candidate="$(cat "$MANUL_LOCKS_DIR/gui.pid" 2>/dev/null || true)"
    if [[ -n "$candidate" && "$candidate" != "$OLD_GUI_PID" ]]; then NEW_GUI_PID="$candidate"; break; fi
    sleep 0.1
done
grep -q '^restart$' "$MANUL_DIR/restarts.log" || fail "restart was not dispatched"
[[ -n "$NEW_GUI_PID" ]] || fail "restart did not replace the GUI process"
wait_for_gui || fail "GUI was not started again by the restart lifecycle"
wait_for_gui_lifecycle || fail "GUI restart lifecycle did not finish"
pass "restart is detached so its own stop/start lifecycle can safely restart the GUI"

"$RUNTIME_GUI" stop >/dev/null
for _ in {1..30}; do [[ ! -s "$MANUL_DIR/state/locks/gui.pid" ]] && break; sleep 0.1; done
[[ ! -s "$MANUL_DIR/state/locks/gui.pid" ]] || fail "GUI PID file survived stop"
pass "GUI lifecycle stops its own listener cleanly"

"$RUNTIME_GUI" start >/dev/null
wait_for_gui || fail "GUI failed to restart after stop"
wait_for_gui_lifecycle || fail "GUI start lifecycle did not finish"
"$RUNTIME_GUI" uninstall >/dev/null
[[ ! -e "$RUNTIME_GUI" && ! -e "$MANUL_DIR/.gui-enabled" && ! -e "$MANUL_STATE_DIR/gui-token" ]] || fail "uninstall left GUI enabled"
[[ -f "$MANUL_DIR/manul-status.sh" && -f "$MANUL_STATE_DIR/monitors.db" ]] || fail "GUI uninstall removed Manul runtime data"
pass "GUI uninstall preserves Manul tasks, monitors and other runtime data"

echo "Manul GUI tests passed: $PASS"
