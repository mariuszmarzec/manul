#!/usr/bin/env bash
# Regression tests for per-instance Fiteo credentials and environment isolation.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_DIR="$(mktemp -d /tmp/manul-instance-env-XXXXXX)"
trap 'rm -rf "$TEST_DIR"' EXIT
TEST_HOME="$TEST_DIR/home"
mkdir -p "$TEST_HOME/.manul" "$TEST_HOME/.serval"
printf 'manul\n' > "$TEST_HOME/.manul/.manul-instance"
printf 'serval\n' > "$TEST_HOME/.serval/.manul-instance"

# When starting Serval in a shell that also exports Manul credentials, only
# Serval's namespace may be persisted to its private .env file.
ENV_FILE="$(
  HOME="$TEST_HOME" \
  MANUL_INSTANCE_NAME=serval \
  FITEO_BASE_URL=https://fiteo.example.test \
  FITEO_MANUL_USERNAME=private-manul \
  FITEO_MANUL_PASSWORD=private-manul-password \
  FITEO_MANUL_PAT=private-manul-token \
  FITEO_MANUL_SHARE_USER_ID=11 \
  MANUL_USER_ID=12 \
  FITEO_SERVAL_USERNAME=company-serval \
  FITEO_SERVAL_PASSWORD=company-serval-password \
  FITEO_SERVAL_PAT=company-serval-token \
  FITEO_SERVAL_SHARE_USER_ID=21 \
  SERVAL_USER_ID=22 \
  LION_USER_ID=33 \
  bash -c '
    set -e
    source "$1/manul-env.sh"
    [ "$FITEO_MANUL_PAT" = private-manul-token ]
    [ "$MANUL_USER_ID" = 12 ]
    env_file="$(manul_env_file "$HOME/.serval")"
    manul_env_bootstrap "$HOME/.serval" >/dev/null
    [ -z "${FITEO_MANUL_USERNAME:-}" ]
    [ -z "${FITEO_MANUL_PASSWORD:-}" ]
    [ -z "${FITEO_MANUL_PAT:-}" ]
    [ -z "${FITEO_MANUL_SHARE_USER_ID:-}" ]
    [ -z "${MANUL_USER_ID:-}" ]
    [ -z "${LION_USER_ID:-}" ]
    manul_env_export_fiteo_mcp_aliases "$HOME/.serval"
    [ "$FITEO_MANUL_USERNAME" = company-serval ]
    [ "$FITEO_MANUL_PASSWORD" = company-serval-password ]
    [ "$FITEO_MANUL_PAT" = company-serval-token ]
    [ "$FITEO_MANUL_SHARE_USER_ID" = 21 ]
    [ "$MANUL_USER_ID" = 22 ]
    [ "$SERVAL_USER_ID" = 22 ]
    printf "%s" "$env_file"
  ' _ "$SCRIPT_DIR"
)"
[ -f "$ENV_FILE" ] || { echo "FAIL: Serval environment file was not created" >&2; exit 1; }
[ "$(stat -c '%a' "$ENV_FILE")" = "600" ] || { echo "FAIL: Serval .env mode is not 600" >&2; exit 1; }
for entry in \
  'FITEO_SERVAL_USERNAME=company-serval' \
  'FITEO_SERVAL_PASSWORD=company-serval-password' \
  'FITEO_SERVAL_PAT=company-serval-token' \
  'FITEO_SERVAL_SHARE_USER_ID=21' \
  'SERVAL_USER_ID=22' \
  'FITEO_BASE_URL=https://fiteo.example.test'; do
  grep -qx "$entry" "$ENV_FILE" || { echo "FAIL: missing Serval value $entry" >&2; exit 1; }
done
if grep -Eq '^(FITEO_MANUL_|MANUL_USER_ID=)' "$ENV_FILE"; then
  echo "FAIL: Manul credentials leaked into Serval .env" >&2
  exit 1
fi
echo "PASS: Serval bootstrap persists only its own Fiteo identity"

# Even a copied/hand-edited .env must not reintroduce another instance's
# credentials when a named instance loads its runtime environment.
cat >> "$ENV_FILE" <<'FOREIGN'
FITEO_MANUL_PAT=foreign-manul-token
MANUL_USER_ID=999
FOREIGN
# Bootstrap must scrub credentials from a copied .env file, not just hide
# them when the file is loaded into a process.
if HOME="$TEST_HOME" MANUL_INSTANCE_NAME=serval \
  env -u FITEO_BASE_URL -u FITEO_SERVAL_PAT -u FITEO_SERVAL_USERNAME \
      -u FITEO_SERVAL_PASSWORD -u FITEO_SERVAL_SHARE_USER_ID -u SERVAL_USER_ID \
      -u FITEO_MANUL_PAT -u MANUL_USER_ID \
  bash -c 'source "$1/manul-env.sh"; manul_env_bootstrap "$HOME/.serval" >/dev/null' _ "$SCRIPT_DIR"; then
  ! grep -Eq '^(FITEO_MANUL_|MANUL_USER_ID=)' "$ENV_FILE" || {
    echo "FAIL: Serval bootstrap left foreign Manul credentials on disk" >&2
    exit 1
  }
  echo "PASS: Serval bootstrap removes foreign Fiteo credentials from its .env"
else
  echo "FAIL: Serval bootstrap did not clean its runtime .env" >&2
  exit 1
fi
if HOME="$TEST_HOME" MANUL_INSTANCE_NAME=serval \
  env -u FITEO_BASE_URL -u FITEO_SERVAL_PAT -u FITEO_SERVAL_USERNAME \
      -u FITEO_SERVAL_PASSWORD -u FITEO_SERVAL_SHARE_USER_ID -u SERVAL_USER_ID \
      -u FITEO_MANUL_PAT -u MANUL_USER_ID \
  bash -c '
    set -e
    source "$1/manul-env.sh"
    manul_env_load "$HOME/.serval"
    [ "$FITEO_SERVAL_PAT" = company-serval-token ]
    [ "$SERVAL_USER_ID" = 22 ]
    [ -z "${FITEO_MANUL_PAT:-}" ]
    [ -z "${MANUL_USER_ID:-}" ]
  ' _ "$SCRIPT_DIR"; then
  echo "PASS: Serval environment loading rejects foreign Manul credentials"
else
  echo "FAIL: Serval loaded a foreign Manul credential" >&2
  exit 1
fi

echo "=== Manul instance environment tests passed ==="
