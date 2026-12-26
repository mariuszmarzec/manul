#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd -P)"
PRUNE_SCRIPT="$SCRIPT_DIR/manul-total-prune.sh"
TEST_ROOT="$(mktemp -d "/tmp/manul-total-prune-test.XXXXXX")"
PASS=0
FAIL=0
cleanup() { rm -rf -- "$TEST_ROOT"; }
trap cleanup EXIT

ok() { PASS=$((PASS + 1)); printf '  PASS: %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  FAIL: %s\n' "$1"; }
assert_eq() {
  if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected=$2 got=$3)"; fi
}
assert_exists() { [[ -e "$2" ]] && ok "$1" || bad "$1"; }
assert_missing() { [[ ! -e "$2" ]] && ok "$1" || bad "$1"; }

make_fixture() {
  local name="$1" quarantine="$2" home runtime canonical bin
  home="$TEST_ROOT/$name"
  runtime="$home/.manul"
  canonical="$home/.manul-repo/skills/manul-github-bot"
  bin="$home/bin"
  mkdir -p "$runtime/state" "$runtime/logs" "$runtime/workspace/demo" "$canonical" "$bin"
  printf '{"fixture":true}\n' > "$runtime/config.json"
  printf 'TOKEN=fixture\n' > "$runtime/.env"
  printf 'export MANUL_CANONICAL_DIR="%s"; source "%s/manul-shell.zsh"\n' "$canonical" "$canonical" > "$home/.zshrc"
  printf 'runtime-state\n' > "$runtime/logs/lifecycle.log"
  printf 'workspace-data\n' > "$runtime/workspace/demo/data.txt"
  printf 'hidden-state\n' > "$runtime/.hidden-state"
  : > "$runtime/.enabled"
  mkdir -p "$home/.manul-archive-test"
  printf 'archive\n' > "$home/.manul-archive-test/data.txt"

  cat > "$canonical/start-manul-automation.sh" <<'STOP'
#!/usr/bin/env bash
set -euo pipefail
[[ "$1" == stop ]]
rm -f -- "$MANUL_DIR/.enabled"
STOP
  cat > "$canonical/manul-daemon.sh" <<'DAEMON'
#!/usr/bin/env bash
[[ "$1" == status ]]
printf 'stopped\n'
DAEMON
  cat > "$canonical/manul-platform.sh" <<'PLATFORM'
#!/usr/bin/env bash
manul_platform_prepare() { return 0; }
manul_platform_reexec_if_needed() { return 0; }
PLATFORM
  cat > "$runtime/manul-daemon.sh" <<'DAEMON_RUNTIME'
#!/usr/bin/env bash
[[ "$1" == status ]]
printf 'stopped\n'
DAEMON_RUNTIME
  cat > "$bin/crontab" <<'CRON'
#!/usr/bin/env bash
[[ "$1" == -l ]] && exit 0
exit 0
CRON
  chmod +x "$canonical/start-manul-automation.sh" "$canonical/manul-daemon.sh" \
    "$runtime/manul-daemon.sh" "$bin/crontab"

  sqlite3 "$runtime/state/manul.db" <<'SQL'
CREATE TABLE workspaces (
  workspaceId TEXT PRIMARY KEY,
  status TEXT NOT NULL,
  sessionStopUnconfirmed INTEGER NOT NULL DEFAULT 0,
  sessionStopUnconfirmedSessionId TEXT
);
SQL
  if [[ "$quarantine" == true ]]; then
    sqlite3 "$runtime/state/manul.db" \
      "INSERT INTO workspaces VALUES ('ws-1','BUSY',1,'ses_quarantined');"
  fi
  printf '%s\n' "$home"
}

run_prune() {
  local home="$1"
  shift
  set +e
  printf 'PRUNE MANUL\n' | env HOME="$home" PATH="$home/bin:$PATH" "$@" \
    bash "$home/manul-total-prune.sh" > "$home/prune.out" 2>&1
  local rc=$?
  set -e
  printf '%s\n' "$rc"
}

setup_script_copy() {
  cp "$PRUNE_SCRIPT" "$1/manul-total-prune.sh"
}

printf '%s\n' 'Test 1: prune removes active runtime, preserves config/archive, and disables CLI'
HOME_OK="$(make_fixture success false)"
setup_script_copy "$HOME_OK"
RC="$(run_prune "$HOME_OK")"
assert_eq 'prune succeeds' '0' "$RC"
assert_exists 'config preserved' "$HOME_OK/.manul/config.json"
assert_exists 'env preserved' "$HOME_OK/.manul/.env"
assert_missing 'logs removed' "$HOME_OK/.manul/logs"
assert_missing 'workspaces removed' "$HOME_OK/.manul/workspace"
assert_missing 'hidden state removed' "$HOME_OK/.manul/.hidden-state"
assert_exists 'recovery archive preserved' "$HOME_OK/.manul-archive-test/data.txt"
assert_missing 'enabled marker removed' "$HOME_OK/.manul/.enabled"
assert_exists 'persistent disabled marker created' "$HOME_OK/.manul.disabled"
assert_exists 'operator zshrc preserved' "$HOME_OK/.zshrc"
ZSHRC_EXPECTED="export MANUL_CANONICAL_DIR=\"$HOME_OK/.manul-repo/skills/manul-github-bot\"; source \"$HOME_OK/.manul-repo/skills/manul-github-bot/manul-shell.zsh\""
assert_eq 'operator zshrc content unchanged' "$ZSHRC_EXPECTED" "$(cat "$HOME_OK/.zshrc")"

printf '\n%s\n' 'Test 2: active quarantined session blocks deletion'
HOME_ACTIVE="$(make_fixture active true)"
setup_script_copy "$HOME_ACTIVE"
cat > "$HOME_ACTIVE/bin/opencode" <<'OPENCODE'
#!/usr/bin/env bash
printf '{"data":{"ses_quarantined":{"id":"ses_quarantined"}}}\n'
OPENCODE
chmod +x "$HOME_ACTIVE/bin/opencode"
RC="$(run_prune "$HOME_ACTIVE" OPENCODE_BIN="$HOME_ACTIVE/bin/opencode")"
assert_eq 'active session aborts' '1' "$RC"
assert_exists 'workspace retained' "$HOME_ACTIVE/.manul/workspace/demo/data.txt"
assert_exists 'archive retained' "$HOME_ACTIVE/.manul-archive-test/data.txt"
assert_missing 'disabled marker not created when session check refuses prune' "$HOME_ACTIVE/.manul.disabled"

printf '\n%s\n' 'Test 3: valid data-map with no quarantined session allows prune'
HOME_INACTIVE="$(make_fixture inactive true)"
setup_script_copy "$HOME_INACTIVE"
cat > "$HOME_INACTIVE/bin/opencode" <<'OPENCODE'
#!/usr/bin/env bash
if [[ "${FAKE_API_DELAY_SECONDS:-0}" != "0" ]]; then
  sleep "$FAKE_API_DELAY_SECONDS"
fi
printf '{"data":{"ses_other":{"id":"ses_other"}}}\n'
OPENCODE
chmod +x "$HOME_INACTIVE/bin/opencode"
export FAKE_API_DELAY_SECONDS=6
RC="$(run_prune "$HOME_INACTIVE" OPENCODE_BIN="$HOME_INACTIVE/bin/opencode")"
unset FAKE_API_DELAY_SECONDS
assert_eq 'inactive session allows prune after delayed OpenCode API response' '0' "$RC"
assert_missing 'workspace removed after inactive verification' "$HOME_INACTIVE/.manul/workspace"
assert_exists 'config still preserved' "$HOME_INACTIVE/.manul/config.json"
assert_exists 'disabled marker created after successful prune' "$HOME_INACTIVE/.manul.disabled"
assert_exists 'recovery archive retained after successful prune' "$HOME_INACTIVE/.manul-archive-test/data.txt"

printf '\n%s\n' 'Test 4: unknown OpenCode response blocks deletion'
HOME_UNKNOWN="$(make_fixture unknown true)"
setup_script_copy "$HOME_UNKNOWN"
cat > "$HOME_UNKNOWN/bin/opencode" <<'OPENCODE'
#!/usr/bin/env bash
printf 'not-json\n'
OPENCODE
chmod +x "$HOME_UNKNOWN/bin/opencode"
RC="$(run_prune "$HOME_UNKNOWN" OPENCODE_BIN="$HOME_UNKNOWN/bin/opencode")"
assert_eq 'unknown response aborts' '1' "$RC"
assert_exists 'workspace retained after unknown response' "$HOME_UNKNOWN/.manul/workspace/demo/data.txt"
assert_missing 'disabled marker not created after unknown response' "$HOME_UNKNOWN/.manul.disabled"


printf '\n%s\n' 'Test 5: Manul CLI fails closed after prune instead of attempting repair'
if command -v zsh >/dev/null 2>&1; then
  set +e
  GUARD_OUTPUT="$(HOME="$HOME_OK" MANUL_CANONICAL_DIR="$SCRIPT_DIR" zsh -c \
    'source "$MANUL_CANONICAL_DIR/manul-shell.zsh"; manul-status --list --wide' 2>&1)"
  GUARD_RC=$?
  set -e
  [[ "$GUARD_RC" -ne 0 ]] && ok 'disabled CLI returns non-zero' || bad 'disabled CLI unexpectedly succeeded'
  [[ "$GUARD_OUTPUT" == *"intentionally disabled by total prune"* ]] && ok 'disabled CLI explains how state is protected' || bad 'disabled CLI did not explain disabled state'
  assert_missing 'disabled CLI does not recreate runtime entrypoints' "$HOME_OK/.manul/manul-status.sh"
  assert_exists 'disabled CLI leaves configuration untouched' "$HOME_OK/.manul/config.json"

  # A default-runtime disabled marker must not disable an independent named
  # instance sharing the same canonical source checkout.
  NAMED_RUNTIME="$HOME_OK/.serval"
  mkdir -p "$NAMED_RUNTIME"
  for entry in manul-daemon.sh manul-status.sh manul-query.sh manul-comments-remove.sh manul-monitor.sh; do
    : > "$NAMED_RUNTIME/$entry"
  done
  set +e
  NAMED_GUARD_OUTPUT="$(HOME="$HOME_OK" MANUL_CANONICAL_DIR="$SCRIPT_DIR" MANUL_INSTANCE_NAME=serval MANUL_RUNTIME_DIR="$NAMED_RUNTIME" zsh -c \
    'source "$MANUL_CANONICAL_DIR/manul-shell.zsh"; manul-ensure-runtime' 2>&1)"
  NAMED_GUARD_RC=$?
  set -e
  assert_eq 'named instance is not blocked by default prune marker' '0' "$NAMED_GUARD_RC"
else
  printf '%s\n' '  SKIP: zsh is not installed'
fi

printf '\nSummary: %s passed, %s failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
