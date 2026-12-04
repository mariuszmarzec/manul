#!/usr/bin/env bash
# Regression tests for independent Manul runtime instances.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_DIR="$(mktemp -d /tmp/manul-instances-XXXXXX)"
trap 'rm -rf "$TEST_DIR"' EXIT

HOME_TEST="$TEST_DIR/home"
CANONICAL="$TEST_DIR/canonical"
BIN="$TEST_DIR/bin"
mkdir -p "$HOME_TEST/.manul-repo" "$HOME_TEST/.manul/state" "$CANONICAL" "$BIN"
printf 'existing-default-db\n' > "$HOME_TEST/.manul/state/manul.db"
printf 'shared-source\n' > "$HOME_TEST/.manul-repo/README"

# The manager only requires the installer contract. Stub it to create a complete
# isolated runtime while exercising the manager's actual config/marker logic.
cat > "$CANONICAL/install-manul.sh" <<'INSTALLER'
#!/usr/bin/env bash
set -euo pipefail
runtime="$MANUL_RUNTIME_DIR"
mkdir -p "$runtime/state" "$runtime/logs" "$runtime/runtime" "$runtime/workspace"
printf '{"trigger":"/manul","taskSources":[{"type":"todo_remote_mcp","tokenEnv":"FITEO_MANUL_PAT","userIdEnv":"MANUL_USER_ID","manulUserIdEnv":"MANUL_USER_ID","shareUserIdEnv":"FITEO_MANUL_SHARE_USER_ID"}]}\n' > "$runtime/config.json"
printf 'database\n' > "$runtime/state/manul.db"
cat > "$runtime/start-manul-automation.sh" <<'STOP'
#!/usr/bin/env bash
exit 0
STOP
chmod +x "$runtime/start-manul-automation.sh"
INSTALLER
chmod +x "$CANONICAL/install-manul.sh"
cp "$SCRIPT_DIR/manul-instance-manager.sh" "$CANONICAL/manul-instance-manager.sh"
chmod +x "$CANONICAL/manul-instance-manager.sh"

# Isolated crontab fake; no host cron entries are read or changed.
cat > "$BIN/crontab" <<'CRONTAB'
#!/usr/bin/env bash
set -euo pipefail
file="$HOME_TEST_CRONTAB"
case "${1:-}" in
  -l) [ -f "$file" ] && cat "$file" || true ;;
  -) cat > "$file" ;;
  *) exit 2 ;;
esac
CRONTAB
chmod +x "$BIN/crontab"
export HOME_TEST_CRONTAB="$TEST_DIR/crontab"

ok() { echo "PASS: $1"; }
fail() { echo "FAIL: $1" >&2; exit 1; }

HOME="$HOME_TEST" PATH="$BIN:$PATH" MANUL_CANONICAL_DIR="$CANONICAL" \
  bash "$CANONICAL/manul-instance-manager.sh" new serval

SERVAL="$HOME_TEST/.serval"
[ -f "$SERVAL/.manul-instance" ] || fail "new instance marker was not created"
[ "$(cat "$SERVAL/.manul-instance")" = "serval" ] || fail "instance marker has the wrong name"
[ -s "$SERVAL/state/manul.db" ] || fail "new instance database was not created"
[ -d "$SERVAL/logs" ] && [ -d "$SERVAL/workspace" ] || fail "instance runtime directories are incomplete"

[ "$(jq -r '.trigger' "$SERVAL/config.json")" = "/serval" ] || fail "new instance did not receive /serval trigger"
[ "$(jq -r '.taskSources[0].trigger' "$SERVAL/config.json")" = "/serval" ] || fail "new provider did not receive /serval trigger"
[ "$(jq -r '.taskSources[0].tokenEnv' "$SERVAL/config.json")" = "FITEO_SERVAL_PAT" ] || fail "new instance did not receive its own Fiteo PAT variable"
[ "$(jq -r '.taskSources[0].userIdEnv' "$SERVAL/config.json")" = "SERVAL_USER_ID" ] || fail "new instance did not receive its own Fiteo user ID variable"
[ "$(jq -r '.taskSources[0].manulUserIdEnv' "$SERVAL/config.json")" = "SERVAL_USER_ID" ] || fail "new instance did not receive its canonical Fiteo user ID variable"
[ "$(jq -r '.taskSources[0].shareUserIdEnv' "$SERVAL/config.json")" = "FITEO_SERVAL_SHARE_USER_ID" ] || fail "new instance did not receive its own share recipient variable"
ok "new instance gets its own runtime, trigger and Fiteo namespace"

[ "$(cat "$HOME_TEST/.manul/state/manul.db")" = "existing-default-db" ] || fail "creating Serval changed the default Manul database"
[ "$(cat "$HOME_TEST/.manul-repo/README")" = "shared-source" ] || fail "creating Serval changed the shared source checkout"
ok "creating an instance leaves .manul and .manul-repo untouched"

if HOME="$HOME_TEST" PATH="$BIN:$PATH" MANUL_CANONICAL_DIR="$CANONICAL" \
  bash "$CANONICAL/manul-instance-manager.sh" remove manul --yes >/dev/null 2>&1; then
  fail "manager allowed removal of the protected default Manul instance"
fi
[ -f "$HOME_TEST/.manul/state/manul.db" ] || fail "protected Manul runtime was removed"
ok "default Manul cannot be removed through the instance manager"

HOME="$HOME_TEST" PATH="$BIN:$PATH" MANUL_CANONICAL_DIR="$CANONICAL" \
  bash "$CANONICAL/manul-instance-manager.sh" remove serval --yes
[ ! -e "$SERVAL" ] || fail "remove did not delete the named runtime"
[ -f "$HOME_TEST/.manul/state/manul.db" ] || fail "remove changed the default Manul runtime"
[ -f "$HOME_TEST/.manul-repo/README" ] || fail "remove changed the shared source checkout"
ok "removing Serval deletes only its owned runtime and preserves shared source"

echo "=== Manul multi-instance tests passed ==="
