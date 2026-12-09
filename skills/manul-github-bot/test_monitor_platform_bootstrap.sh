#!/usr/bin/env bash
# Regression test for detached monitor execution on macOS and named instances.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf -- "$TMP"' EXIT

HOME_DIR="$TMP/home"
RUNTIME_DIR="$HOME_DIR/.serval"
PREFIX="$TMP/homebrew"
BIN="$TMP/bin"
mkdir -p "$HOME_DIR" "$RUNTIME_DIR" "$BIN" \
  "$PREFIX/opt/bash/bin" "$PREFIX/opt/coreutils/libexec/gnubin" \
  "$PREFIX/opt/util-linux/bin" "$PREFIX/bin"

# Fake a macOS shell whose native BSD realpath rejects GNU's -e/-- flags.
cat > "$BIN/uname" <<'UNAME'
#!/usr/bin/env bash
printf 'Darwin\n'
UNAME
cat > "$BIN/brew" <<'BREW'
#!/usr/bin/env bash
[ "${1:-}" = "--prefix" ] || exit 2
printf '%s\n' "$TEST_HOMEBREW_PREFIX"
BREW
cat > "$BIN/realpath" <<'BSD_REALPATH'
#!/usr/bin/env bash
: > "$TEST_BSD_REALPATH_USED"
case " $* " in
  *" -e "*|*" -- "*)
    echo "BSD realpath does not support GNU flags" >&2
    exit 64
    ;;
esac
exec "$TEST_GNU_REALPATH" "$@"
BSD_REALPATH
cat > "$BIN/python3" <<'PYTHON_WRAPPER'
#!/usr/bin/env bash
# The monitor CLI must bootstrap GNU realpath before invoking Python.
"$TEST_GNU_REALPATH" -e -- "$TEST_MANUL_SCRIPT_DIR" >/dev/null || exit 91
exec "$TEST_PYTHON" "$@"
PYTHON_WRAPPER
chmod +x "$BIN/"*

BASH_BIN="$(command -v bash)"
REALPATH_BIN="$(command -v realpath)"
STAT_BIN="$(command -v stat)"
SHA256SUM_BIN="$(command -v sha256sum)"
FLOCK_BIN="$(command -v flock)"
SETSID_BIN="$(command -v setsid)"
TIMEOUT_BIN="$(command -v timeout)"
PYTHON_BIN="$(command -v python3)"

ln -s "$BASH_BIN" "$PREFIX/opt/bash/bin/bash"
ln -s "$REALPATH_BIN" "$PREFIX/opt/coreutils/libexec/gnubin/realpath"
ln -s "$STAT_BIN" "$PREFIX/opt/coreutils/libexec/gnubin/stat"
ln -s "$SHA256SUM_BIN" "$PREFIX/opt/coreutils/libexec/gnubin/sha256sum"
ln -s "$FLOCK_BIN" "$PREFIX/opt/util-linux/bin/flock"
ln -s "$SETSID_BIN" "$PREFIX/opt/util-linux/bin/setsid"
ln -s "$TIMEOUT_BIN" "$PREFIX/opt/util-linux/bin/timeout"

export TEST_HOMEBREW_PREFIX="$PREFIX"
export TEST_BSD_REALPATH_USED="$TMP/bsd-realpath-used"
export TEST_GNU_REALPATH="$REALPATH_BIN"
export TEST_PYTHON="$PYTHON_BIN"
export TEST_MANUL_SCRIPT_DIR="$SCRIPT_DIR"

cat > "$RUNTIME_DIR/config.json" <<'CONFIG'
{"agents":["researcher"]}
CONFIG
cat > "$TMP/monitor.json" <<'MONITOR'
{
  "id": "platform-probe",
  "name": "Platform bootstrap probe",
  "schedule": {"intervalSeconds": 300},
  "prompt": "Check a harmless test source and preserve observations in the persistent workspace.",
  "timeoutSeconds": 600
}
MONITOR

# Exercise the documented shell entrypoint with MANUL_RUNTIME_DIR only. The
# Python registry must select the named runtime, not silently fall back to
# ~/.manul, and the wrapper must prepare GNU utilities before starting Python.
create_output="$(
  env -u MANUL_DIR -u MANUL_MONITORS_DIR -u MANUL_CONFIG \
      -u MANUL_STATE_DIR -u MANUL_LOCKS_DIR -u MANUL_MONITORS_DB \
      -u MANUL_MONITOR_LOG \
      HOME="$HOME_DIR" MANUL_RUNTIME_DIR="$RUNTIME_DIR" \
      PATH="$BIN:$PATH" \
      bash "$SCRIPT_DIR/manul-monitor.sh" create --config "$TMP/monitor.json" --json
)"
WORKSPACE="$RUNTIME_DIR/monitors/platform-probe/workspace"
[ -d "$WORKSPACE" ] || {
  echo "FAIL: monitor did not use MANUL_RUNTIME_DIR: $create_output" >&2
  exit 1
}
[ ! -e "$TEST_BSD_REALPATH_USED" ] || {
  echo "FAIL: monitor CLI used BSD realpath instead of preparing GNU coreutils" >&2
  exit 1
}

PROMPT="$TMP/prompt.md"
STDOUT_FILE="$TMP/agent.stdout"
STDERR_FILE="$TMP/agent.stderr"
CONTEXT="$TMP/execution-context.json"
PID_FILE="$TMP/runner.pid"
printf 'Run a no-op preflight.\n' > "$PROMPT"
python3 - "$CONTEXT" "$PROMPT" "$WORKSPACE" "$STDOUT_FILE" "$STDERR_FILE" <<'PY'
import json
import sys
context_path, prompt, workspace, stdout_file, stderr_file = sys.argv[1:]
context = {
    "taskId": "monitor-platform-probe",
    "prompt": prompt,
    "workspace": workspace,
    "workspaceRoot": workspace,
    "workdir": "",
    "executionKind": "monitor",
    "monitorId": "platform-probe",
    "attempt": 1,
    "timeout": 60,
    "session_id": "",
    "stdout_file": stdout_file,
    "stderr_file": stderr_file,
    "preflight_only": True,
}
with open(context_path, "w", encoding="utf-8") as stream:
    json.dump(context, stream)
PY

# This must succeed with a fake BSD realpath at the front of the incoming PATH.
# agent-task-runner must bootstrap the GNU toolchain itself and resolve the
# named runtime from MANUL_RUNTIME_DIR before AgentExecutor validates ownership.
runner_output="$(
  env -u MANUL_DIR -u MANUL_MONITORS_DIR -u MANUL_CONFIG \
      -u MANUL_STATE_DIR -u MANUL_LOCKS_DIR -u MANUL_MONITORS_DB \
      -u MANUL_MONITOR_LOG \
      HOME="$HOME_DIR" MANUL_RUNTIME_DIR="$RUNTIME_DIR" AGENT_RUNTIME=codex \
      PATH="$BIN:$PATH" \
      bash "$SCRIPT_DIR/agent-task-runner.sh" "$CONTEXT" "$PID_FILE"
)"
printf '%s\n' "$runner_output" | jq -e '.status == "READY" and .task_id == "monitor-platform-probe"' >/dev/null || {
  echo "FAIL: monitor executor did not pass canonical workspace validation:" >&2
  printf '%s\n' "$runner_output" >&2
  exit 1
}
[ ! -e "$TEST_BSD_REALPATH_USED" ] || {
  echo "FAIL: detached runner used BSD realpath instead of preparing GNU coreutils" >&2
  exit 1
}

# Poller is also a public OpenClaw-cron entrypoint, not guaranteed to be
# started by Manul's already-prepared watchdog environment.
grep -Fq 'manul_platform_prepare || exit 1' "$SCRIPT_DIR/poll.sh" || {
  echo "FAIL: poll.sh does not prepare the platform toolchain" >&2
  exit 1
}

echo "PASS: monitor CLI and detached runner bootstrap GNU paths and honor MANUL_RUNTIME_DIR"
