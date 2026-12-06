#!/usr/bin/env bash
# Regression tests for the `manul --update` CLI and safe updater.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_DIR="$(mktemp -d /tmp/manul-update-test-XXXXXX)"
trap 'rm -rf "$TEST_DIR"' EXIT

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "PASS: $1"; }
bad() { FAIL=$((FAIL + 1)); echo "FAIL: $1" >&2; }
assert_eq() {
    if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi
}
assert_contains() {
    case "$2" in *"$3"*) ok "$1" ;; *) bad "$1 (missing '$3')";; esac
}

echo "=== CLI repairs CRLF script launchers ==="
CRLF_CANONICAL="$TEST_DIR/crlf-canonical"
CRLF_RUNTIME="$TEST_DIR/crlf-runtime"
mkdir -p "$CRLF_CANONICAL" "$CRLF_RUNTIME" "$TEST_DIR/crlf-home"
cp "$SCRIPT_DIR/manul-shell.zsh" "$CRLF_CANONICAL/manul-shell.zsh"
cp "$SCRIPT_DIR/normalize-script-line-endings.py" "$CRLF_CANONICAL/normalize-script-line-endings.py"
printf '#!/usr/bin/env bash\r\nprintf "daemon-launch-ok\\n"\r\n' > "$CRLF_CANONICAL/manul-daemon.sh"
chmod +x "$CRLF_CANONICAL/manul-daemon.sh"
for entry in manul-daemon.sh manul-status.sh manul-query.sh manul-comments-remove.sh; do
    [ -e "$CRLF_RUNTIME/$entry" ] || : > "$CRLF_RUNTIME/$entry"
done
CRLF_OUTPUT="$(
    HOME="$TEST_DIR/crlf-home" MANUL_CANONICAL_DIR="$CRLF_CANONICAL" MANUL_RUNTIME_DIR="$CRLF_RUNTIME" \
    zsh -c '
        source "$MANUL_CANONICAL_DIR/manul-shell.zsh"
        manul-ensure-runtime
        "$MANUL_CANONICAL_DIR/manul-daemon.sh"
    ' 2>&1
)"
assert_contains "status self-heal normalizes a CRLF shebang before launch" "$CRLF_OUTPUT" "daemon-launch-ok"
if LC_ALL=C grep -q $'\r$' "$CRLF_CANONICAL/manul-daemon.sh"; then
    bad "canonical daemon script no longer contains CRLF"
else
    ok "canonical daemon script no longer contains CRLF"
fi

echo
echo "=== startup/stop normalizes CRLF before launching daemon ==="
START_CANONICAL="$TEST_DIR/start-canonical"
START_RUNTIME="$TEST_DIR/start-runtime"
START_BIN="$TEST_DIR/start-bin"
START_LOG="$TEST_DIR/daemon-stop.log"
mkdir -p "$START_CANONICAL" "$START_RUNTIME" "$START_BIN"
cp "$SCRIPT_DIR/start-manul-automation.sh" "$START_CANONICAL/start-manul-automation.sh"
cp "$SCRIPT_DIR/normalize-script-line-endings.py" "$START_CANONICAL/normalize-script-line-endings.py"
cat > "$START_CANONICAL/manul-platform.sh" <<'PLATFORM'
manul_platform_prepare() { return 0; }
manul_platform_reexec_if_needed() { return 0; }
PLATFORM
printf '#!/usr/bin/env bash\r\nprintf "daemon-stop-ok\\n" >> "$START_TEST_LOG"\r\n' > "$START_CANONICAL/manul-daemon.sh"
chmod +x "$START_CANONICAL/manul-daemon.sh"
ln -s "$START_CANONICAL/manul-daemon.sh" "$START_RUNTIME/manul-daemon.sh"
cat > "$START_BIN/crontab" <<'CRONTAB'
#!/usr/bin/env bash
# Isolated crontab mock: report no entries and accept updates.
if [ "${1:-}" = "-l" ]; then exit 1; fi
cat >/dev/null
CRONTAB
chmod +x "$START_BIN/crontab"
START_OUTPUT="$(
    MANUL_ZSH_ENV_READY=1 START_TEST_LOG="$START_LOG" MANUL_DIR="$START_RUNTIME" \
    PATH="$START_BIN:$PATH" bash "$START_CANONICAL/start-manul-automation.sh" stop 2>&1
)"
if [ -f "$START_LOG" ] && grep -q "daemon-stop-ok" "$START_LOG"; then
    ok "automation stop repairs CRLF shebang before executing daemon"
else
    bad "automation stop did not execute the repaired daemon (output: $START_OUTPUT)"
fi
if LC_ALL=C grep -q "$(printf '\r')" "$START_CANONICAL/manul-daemon.sh"; then
    bad "automation stop leaves no CRLF in daemon script"
else
    ok "automation stop normalizes daemon script to LF"
fi

echo
echo "=== manul CLI update dispatch ==="
CLI_CANONICAL="$TEST_DIR/cli-canonical"
mkdir -p "$CLI_CANONICAL"
cp "$SCRIPT_DIR/manul-shell.zsh" "$CLI_CANONICAL/manul-shell.zsh"
cp "$SCRIPT_DIR/normalize-script-line-endings.py" "$CLI_CANONICAL/normalize-script-line-endings.py"
cat > "$CLI_CANONICAL/update-manul.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$MANUL_UPDATE_TEST_CAPTURE"
STUB
chmod +x "$CLI_CANONICAL/update-manul.sh"
export MANUL_UPDATE_TEST_CAPTURE="$TEST_DIR/update-dispatch.log"
: > "$MANUL_UPDATE_TEST_CAPTURE"
HOME="$TEST_DIR/empty-cli-home" MANUL_CANONICAL_DIR="$CLI_CANONICAL" MANUL_RUNTIME_DIR="$TEST_DIR/no-runtime" zsh -c '
    source "$MANUL_CANONICAL_DIR/manul-shell.zsh"
    manul --update --dry-run
    manul update
'
assert_eq "manul --update dispatches to the canonical updater" "--dry-run" "$(sed -n '1p' "$MANUL_UPDATE_TEST_CAPTURE")"
assert_eq "manul update shorthand dispatches to the canonical updater" "" "$(sed -n '2p' "$MANUL_UPDATE_TEST_CAPTURE")"

echo
echo "=== named instance shell command registration ==="
CLI_HOME="$TEST_DIR/named-cli-home"
CLI_RUNTIME="$CLI_HOME/.serval"
CLI_INSTANCE_TEST_CAPTURE="$TEST_DIR/named-instance-dispatch.log"
mkdir -p "$CLI_HOME/.manul" "$CLI_RUNTIME/state"
printf 'serval\n' > "$CLI_RUNTIME/.manul-instance"
for entry in manul-daemon.sh manul-status.sh manul-query.sh manul-comments-remove.sh manul-monitor.sh; do
    : > "$CLI_RUNTIME/$entry"
done
cat > "$CLI_CANONICAL/start-manul-automation.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s|%s|%s|%s\n' "$MANUL_INSTANCE_NAME" "$MANUL_RUNTIME_DIR" "$MANUL_DIR" "$1" > "$MANUL_INSTANCE_TEST_CAPTURE"
STUB
chmod +x "$CLI_CANONICAL/start-manul-automation.sh"
cat > "$CLI_CANONICAL/manul-status.sh" <<'STATUS'
#!/usr/bin/env bash
printf '%s|%s|%s|%s\n' "$MANUL_INSTANCE_NAME" "$MANUL_RUNTIME_DIR" "$MANUL_DIR" "$*" >> "$MANUL_STATUS_TEST_CAPTURE"
STATUS
chmod +x "$CLI_CANONICAL/manul-status.sh"
cat > "$CLI_CANONICAL/manul-instance-manager.sh" <<'MANAGER'
#!/usr/bin/env bash
set -euo pipefail
action="$1"
name="$2"
runtime="$HOME/.$name"
case "$action" in
  new)
    mkdir -p "$runtime"
    printf '%s\n' "$name" > "$runtime/.manul-instance"
    for entry in manul-daemon.sh manul-status.sh manul-query.sh manul-comments-remove.sh manul-monitor.sh; do
      : > "$runtime/$entry"
    done
    ;;
  *) exit 2 ;;
esac
MANAGER
chmod +x "$CLI_CANONICAL/manul-instance-manager.sh"
export MANUL_INSTANCE_TEST_CAPTURE="$CLI_INSTANCE_TEST_CAPTURE"
export MANUL_STATUS_TEST_CAPTURE="$TEST_DIR/named-status-dispatch.log"
HOME="$CLI_HOME" MANUL_CANONICAL_DIR="$CLI_CANONICAL" MANUL_RUNTIME_DIR="$CLI_HOME/.manul" zsh -c '
    source "$MANUL_CANONICAL_DIR/manul-shell.zsh"
    serval status
    [[ "$MANUL_INSTANCE_NAME" == "manul" ]]
    [[ "$MANUL_RUNTIME_DIR" == "$HOME/.manul" ]]
    [[ "$MANUL_DIR" == "$HOME/.manul" ]]

    serval-status --list --wide
    [[ "$MANUL_INSTANCE_NAME" == "manul" ]]
    [[ "$MANUL_RUNTIME_DIR" == "$HOME/.manul" ]]
    [[ "$MANUL_DIR" == "$HOME/.manul" ]]

    manul --new=lynx
    (( $+functions[lynx-status] )) || { print -u2 "lynx-status was not registered immediately"; exit 1; }
    lynx-status --log --tail=23
    [[ "$MANUL_INSTANCE_NAME" == "manul" ]]
    [[ "$MANUL_RUNTIME_DIR" == "$HOME/.manul" ]]
    [[ "$MANUL_DIR" == "$HOME/.manul" ]]
'
assert_eq "named instance lifecycle command uses its isolated runtime and restores the caller context" "serval|$CLI_RUNTIME|$CLI_RUNTIME|status" "$(cat "$CLI_INSTANCE_TEST_CAPTURE")"
assert_eq "named status command forwards list options to the Serval runtime and restores context" "serval|$CLI_RUNTIME|$CLI_RUNTIME|--list --wide" "$(sed -n '1p' "$MANUL_STATUS_TEST_CAPTURE")"
assert_eq "new instance registers its status command immediately in the current shell" "lynx|$CLI_HOME/.lynx|$CLI_HOME/.lynx|--log --tail=23" "$(sed -n '2p' "$MANUL_STATUS_TEST_CAPTURE")"

echo
echo "=== fast-forward update and deployment ==="
ORIGIN="$TEST_DIR/origin.git"
SEED="$TEST_DIR/seed"
CHECKOUT="$TEST_DIR/checkout"
RUNTIME="$TEST_DIR/runtime"
UPDATE_HOME="$TEST_DIR/home"
INSTALL_LOG="$TEST_DIR/installer.log"
mkdir -p "$UPDATE_HOME"

# Git 2.25 predates --initial-branch; set the unborn branch explicitly.
git init -q --bare "$ORIGIN"
git --git-dir="$ORIGIN" symbolic-ref HEAD refs/heads/master
git init -q "$SEED"
git -C "$SEED" symbolic-ref HEAD refs/heads/master
git -C "$SEED" config user.name "Manul Update Test"
git -C "$SEED" config user.email "manul-update-test@example.invalid"
mkdir -p "$SEED/skills/manul-github-bot"
cp "$SCRIPT_DIR/update-manul.sh" "$SEED/skills/manul-github-bot/update-manul.sh"
cat > "$SEED/skills/manul-github-bot/install-manul.sh" <<'INSTALLER'
#!/usr/bin/env bash
set -euo pipefail
printf 'canonical=%s\nruntime=%s\nprevious_sha=%s\nargs=%s\n' "$MANUL_CANONICAL_DIR" "$MANUL_RUNTIME_DIR" "$(printenv MANUL_PREVIOUS_SOURCE_SHA 2>/dev/null || true)" "$*" >> "$MANUL_UPDATE_TEST_INSTALL_LOG"
INSTALLER
chmod +x "$SEED/skills/manul-github-bot/install-manul.sh"
printf 'version-1\n' > "$SEED/version.txt"
git -C "$SEED" add .
git -C "$SEED" commit -qm "test: initial Manul checkout"
git -C "$SEED" remote add origin "$ORIGIN"
git -C "$SEED" push -qu origin master
git --git-dir="$ORIGIN" symbolic-ref HEAD refs/heads/master
git clone -q --branch master "$ORIGIN" "$CHECKOUT"

printf 'version-2\n' > "$SEED/version.txt"
git -C "$SEED" commit -qam "test: newer Manul revision"
git -C "$SEED" push -qu origin master

mkdir -p "$RUNTIME/state"
printf 'sqlite-test-placeholder\n' > "$RUNTIME/state/manul.db"
touch "$RUNTIME/.enabled"
if ! HOME="$UPDATE_HOME" \
    MANUL_CANONICAL_DIR="$CHECKOUT/skills/manul-github-bot" \
    MANUL_RUNTIME_DIR="$RUNTIME" \
    MANUL_UPDATE_EXPECTED_ORIGIN="$ORIGIN" \
    MANUL_UPDATE_TEST_INSTALL_LOG="$INSTALL_LOG" \
    bash "$CHECKOUT/skills/manul-github-bot/update-manul.sh" > "$TEST_DIR/update.log" 2>&1; then
    echo "FAIL: updater fast-forward/deployment command failed:" >&2
    cat "$TEST_DIR/update.log" >&2
    exit 1
fi

assert_eq "updater fast-forwards the canonical checkout" "$(git -C "$SEED" rev-parse HEAD)" "$(git -C "$CHECKOUT" rev-parse HEAD)"
assert_eq "updater fetches the latest source content" "version-2" "$(cat "$CHECKOUT/version.txt")"
assert_contains "updater invokes the existing installer" "$(cat "$INSTALL_LOG")" "canonical=$CHECKOUT/skills/manul-github-bot"
assert_contains "updater passes the existing runtime directory" "$(cat "$INSTALL_LOG")" "runtime=$RUNTIME"
assert_contains "updater passes the pre-update source SHA to the installer" "$(cat "$INSTALL_LOG")" "previous_sha=$(git -C "$CHECKOUT" rev-parse HEAD^)"
assert_eq "updater does not pass destructive initialization flags" "" "$(sed -n 's/^args=//p' "$INSTALL_LOG")"
[ -f "$RUNTIME/.enabled" ] && ok "updater leaves automation enabled without restarting it" || bad "updater leaves automation enabled without restarting it"
assert_contains "updater reports that it did not restart any daemon" "$(cat "$TEST_DIR/update.log")" "No daemon was stopped or restarted"

echo
echo "=== fail-closed update guards ==="
BEFORE_DIRTY_HEAD="$(git -C "$CHECKOUT" rev-parse HEAD)"
printf 'local edit\n' > "$CHECKOUT/untracked-local-file"
dirty_rc=0
dirty_output="$(HOME="$UPDATE_HOME" MANUL_CANONICAL_DIR="$CHECKOUT/skills/manul-github-bot" MANUL_RUNTIME_DIR="$RUNTIME" MANUL_UPDATE_EXPECTED_ORIGIN="$ORIGIN" MANUL_UPDATE_TEST_INSTALL_LOG="$INSTALL_LOG" bash "$CHECKOUT/skills/manul-github-bot/update-manul.sh" 2>&1)" || dirty_rc=$?
assert_eq "updater refuses dirty checkouts" "1" "$dirty_rc"
assert_contains "dirty checkout failure explains the reason" "$dirty_output" "local changes"
assert_eq "dirty checkout is not advanced" "$BEFORE_DIRTY_HEAD" "$(git -C "$CHECKOUT" rev-parse HEAD)"
rm -f "$CHECKOUT/untracked-local-file"

git -C "$CHECKOUT" checkout -qb feature/test-update
branch_rc=0
branch_output="$(HOME="$UPDATE_HOME" MANUL_CANONICAL_DIR="$CHECKOUT/skills/manul-github-bot" MANUL_RUNTIME_DIR="$RUNTIME" MANUL_UPDATE_EXPECTED_ORIGIN="$ORIGIN" MANUL_UPDATE_TEST_INSTALL_LOG="$INSTALL_LOG" bash "$CHECKOUT/skills/manul-github-bot/update-manul.sh" 2>&1)" || branch_rc=$?
assert_eq "updater refuses to update from a non-default branch" "1" "$branch_rc"
assert_contains "non-default branch failure explains the required branch" "$branch_output" "default branch 'master' only"

echo
echo "Results: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
