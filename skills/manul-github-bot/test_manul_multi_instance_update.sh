#!/usr/bin/env bash
# Verify one shared checkout update redeploys every installed runtime.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_DIR="$(mktemp -d /tmp/manul-multi-update-XXXXXX)"
trap 'rm -rf "$TEST_DIR"' EXIT

REMOTE="$TEST_DIR/manul.git"
CHECKOUT="$TEST_DIR/checkout"
PUBLISH="$TEST_DIR/publisher"
TEST_HOME="$TEST_DIR/home"
CANONICAL="$CHECKOUT/skills/manul-github-bot"
INSTALL_LOG="$TEST_DIR/installs.log"

git init --bare "$REMOTE" >/dev/null
git --git-dir="$REMOTE" symbolic-ref HEAD refs/heads/master
git init -b master "$CHECKOUT" >/dev/null
git -C "$CHECKOUT" config user.name "Manul test"
git -C "$CHECKOUT" config user.email "manul-test@example.invalid"
mkdir -p "$CANONICAL"
cp "$SCRIPT_DIR/update-manul.sh" "$CANONICAL/update-manul.sh"
cat > "$CANONICAL/install-manul.sh" <<'INSTALLER'
#!/usr/bin/env bash
set -euo pipefail
printf '%s|%s\n' "$MANUL_INSTANCE_NAME" "$MANUL_RUNTIME_DIR" >> "$INSTALL_LOG"
INSTALLER
chmod +x "$CANONICAL/install-manul.sh"
printf 'initial\n' > "$CHECKOUT/source-version.txt"
git -C "$CHECKOUT" add .
git -C "$CHECKOUT" commit -m "initial" >/dev/null
git -C "$CHECKOUT" remote add origin "$REMOTE"
git -C "$CHECKOUT" push -u origin master >/dev/null

# Publish a commit so the updater has to fast-forward the shared source once.
git clone "$REMOTE" "$PUBLISH" >/dev/null 2>&1
git -C "$PUBLISH" config user.name "Manul publisher"
git -C "$PUBLISH" config user.email "publisher@example.invalid"
printf 'updated\n' > "$PUBLISH/source-version.txt"
git -C "$PUBLISH" add source-version.txt
git -C "$PUBLISH" commit -m "publish update" >/dev/null
git -C "$PUBLISH" push origin master >/dev/null

# Three runtimes have independent state. Serval invokes the updater; Manul has
# no marker to cover the original-install compatibility path.
mkdir -p "$TEST_HOME/.manul/state" "$TEST_HOME/.serval/state" "$TEST_HOME/.lion/state"
printf 'manul-db\n' > "$TEST_HOME/.manul/state/manul.db"
printf 'serval-db\n' > "$TEST_HOME/.serval/state/manul.db"
printf 'lion-db\n' > "$TEST_HOME/.lion/state/manul.db"
printf 'serval\n' > "$TEST_HOME/.serval/.manul-instance"
printf 'lion\n' > "$TEST_HOME/.lion/.manul-instance"

HOME="$TEST_HOME" \
MANUL_CANONICAL_DIR="$CANONICAL" \
MANUL_RUNTIME_DIR="$TEST_HOME/.serval" \
MANUL_DIR="$TEST_HOME/.serval" \
MANUL_INSTANCE_NAME=serval \
MANUL_UPDATE_EXPECTED_ORIGIN="$REMOTE" \
INSTALL_LOG="$INSTALL_LOG" \
bash "$CANONICAL/update-manul.sh"

[ "$(git -C "$CHECKOUT" rev-parse HEAD)" = "$(git -C "$PUBLISH" rev-parse HEAD)" ] || {
  echo "FAIL: shared source checkout did not fast-forward" >&2
  exit 1
}
[ "$(cat "$CHECKOUT/source-version.txt")" = "updated" ] || {
  echo "FAIL: shared source file was not updated" >&2
  exit 1
}

for expected in \
  "manul|$TEST_HOME/.manul" \
  "serval|$TEST_HOME/.serval" \
  "lion|$TEST_HOME/.lion"; do
  grep -Fxq "$expected" "$INSTALL_LOG" || {
    echo "FAIL: updater did not deploy $expected" >&2
    exit 1
  }
done
[ "$(wc -l < "$INSTALL_LOG" | tr -d ' ')" = "3" ] || {
  echo "FAIL: updater deployed a runtime more than once" >&2
  exit 1
}
[ "$(cat "$TEST_HOME/.manul/state/manul.db")" = "manul-db" ] || {
  echo "FAIL: Manul database was modified" >&2
  exit 1
}
[ "$(cat "$TEST_HOME/.serval/state/manul.db")" = "serval-db" ] || {
  echo "FAIL: Serval database was modified" >&2
  exit 1
}
[ "$(cat "$TEST_HOME/.lion/state/manul.db")" = "lion-db" ] || {
  echo "FAIL: Lion database was modified" >&2
  exit 1
}

echo "PASS: one source update redeployed Manul, Serval and Lion exactly once"
echo "=== Manul multi-instance update tests passed ==="
