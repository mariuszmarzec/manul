#!/usr/bin/env bash
# Regression tests for per-instance public identity and comment signatures.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
TEST_HOME="$(mktemp -d /tmp/manul-instance-identity-XXXXXX)"
trap 'rm -rf "$TEST_HOME"' EXIT

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [[ "$actual" == "$expected" ]]; then
    printf 'PASS: %s\n' "$label"
  else
    printf 'FAIL: %s (expected <%s>, got <%s>)\n' "$label" "$expected" "$actual" >&2
    exit 1
  fi
}

resolve_identity() {
  local home="$1" runtime_dir="$2" instance_name="$3"
  env -u MANUL_RUNTIME_DIR \
    HOME="$home" \
    MANUL_DIR="$runtime_dir" \
    MANUL_INSTANCE_NAME="$instance_name" \
    bash -c '
      source "$1"
      printf "%s|%s|%s" \
        "$MANUL_INSTANCE_NAME" \
        "$(manul_instance_display_name)" \
        "$(manul_instance_signature)"
    ' _ "$SCRIPT_DIR/manul-paths.sh"
}

default_identity="$(resolve_identity "$TEST_HOME" "$TEST_HOME/.manul" "")"
assert_eq "default Manul installation keeps its public identity" \
  "manul|Manul|— manul 🐈" "$default_identity"

serval_identity="$(resolve_identity "$TEST_HOME" "$TEST_HOME/.serval" "")"
assert_eq "named Serval runtime is detected from its runtime directory" \
  "serval|Serval|— serval 🐈" "$serval_identity"

persiancat_identity="$(resolve_identity "$TEST_HOME" "$TEST_HOME/.persiancat" "persiancat")"
assert_eq "PersianCat instance uses its own public identity and signature" \
  "persiancat|Persiancat|— persiancat 🐈" "$persiancat_identity"

printf 'Results: 3 passed, 0 failed\n'
