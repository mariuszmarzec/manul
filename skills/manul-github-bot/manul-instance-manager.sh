#!/usr/bin/env bash
# manul-instance-manager.sh — create/remove independent Manul runtime instances.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
CANONICAL_DIR="${MANUL_CANONICAL_DIR:-$SCRIPT_DIR}"
CANONICAL_DIR="$(cd "$CANONICAL_DIR" && pwd -P)"
INSTALLER="$CANONICAL_DIR/install-manul.sh"
NAME="${2:-}"
ACTION="${1:-}"

fail() { echo "ERROR: $*" >&2; exit 1; }
valid_name() { [[ "$1" =~ ^[a-z][a-z0-9_]{0,30}$ ]] && [ "$1" != "manul" ]; }
instance_upper() { printf '%s' "$1" | tr '[:lower:]' '[:upper:]'; }

write_instance_config() {
  local runtime_dir="$1" name="$2" upper config_tmp
  upper="$(instance_upper "$name")"
  config_tmp="$(mktemp "$runtime_dir/.config.json.XXXXXX")" || return 1
  if ! jq \
    --arg trigger "/$name" \
    --arg tokenEnv "FITEO_${upper}_PAT" \
    --arg userIdEnv "${upper}_USER_ID" \
    --arg shareUserIdEnv "FITEO_${upper}_SHARE_USER_ID" '
      .trigger = $trigger
      | if (.taskSources | type) == "array" then
          .taskSources |= map(
            .trigger = $trigger
            | if .type == "todo_remote_mcp" then
                .tokenEnv = $tokenEnv
                | .userIdEnv = $userIdEnv
                | .manulUserIdEnv = $userIdEnv
                | .shareUserIdEnv = $shareUserIdEnv
              else . end
          )
        else . end
    ' "$runtime_dir/config.json" > "$config_tmp"; then
    rm -f -- "$config_tmp"
    return 1
  fi
  chmod 600 "$config_tmp"
  mv -f -- "$config_tmp" "$runtime_dir/config.json"
}

remove_watchdog_cron() {
  local runtime_dir="$1" current
  current="$(crontab -l 2>/dev/null || true)"
  if printf '%s\n' "$current" | grep -Fq "$runtime_dir/watchdog.sh"; then
    printf '%s\n' "$current" | grep -Fv "$runtime_dir/watchdog.sh" | crontab -
  fi
}

create_instance() {
  local name="$1" upper runtime_dir
  valid_name "$name" || fail "invalid instance name '$name' (use lowercase letters, digits and underscores; 'manul' is reserved)"
  upper="$(instance_upper "$name")"
  runtime_dir="$HOME/.$name"
  [ -f "$INSTALLER" ] || fail "canonical installer is missing: $INSTALLER"
  [ ! -e "$runtime_dir" ] || fail "instance path already exists: $runtime_dir"

  echo "=== Creating Manul instance '$name' ==="
  echo "Shared source: $CANONICAL_DIR"
  echo "Runtime:       $runtime_dir"
  echo "Trigger:       /$name"
  echo "Fiteo identity: FITEO_${upper}_* and ${upper}_USER_ID"
  echo
  if ! MANUL_INSTANCE_NAME="$name" MANUL_RUNTIME_DIR="$runtime_dir" MANUL_DIR="$runtime_dir" \
       MANUL_CANONICAL_DIR="$CANONICAL_DIR" bash "$INSTALLER" --init-state; then
    fail "installation of '$name' failed; inspect the installer output and partial runtime at $runtime_dir"
  fi
  if ! write_instance_config "$runtime_dir" "$name"; then
    remove_watchdog_cron "$runtime_dir"
    rm -rf -- "$runtime_dir"
    fail "could not configure '$name'; incomplete runtime was removed"
  fi
  printf '%s\n' "$name" > "$runtime_dir/.manul-instance"
  chmod 600 "$runtime_dir/.manul-instance"
  echo
  echo "Instance '$name' is installed. Reload ~/.zshrc or open a new shell to use: $name status"
}

remove_instance() {
  local name="$1" runtime_dir marker confirmation
  valid_name "$name" || fail "invalid or protected instance name '$name'"
  runtime_dir="$HOME/.$name"
  marker="$runtime_dir/.manul-instance"
  [ -d "$runtime_dir" ] || fail "instance does not exist: $runtime_dir"
  [ -f "$marker" ] || fail "refusing to remove an unregistered directory: $runtime_dir"
  [ "$(cat "$marker")" = "$name" ] || fail "instance marker does not match '$name'; refusing removal"

  if [ "${2:-}" != "--yes" ]; then
    [ -t 0 ] || fail "removal is destructive; rerun with --yes to confirm"
    printf "Remove instance '%s' and all runtime data at %s? [y/N] " "$name" "$runtime_dir"
    read -r confirmation
    case "$confirmation" in y|Y|yes|YES) ;; *) echo "Removal cancelled."; return 0 ;; esac
  fi

  echo "Stopping '$name' and removing its watchdog..."
  if [ -x "$runtime_dir/start-manul-automation.sh" ]; then
    MANUL_INSTANCE_NAME="$name" MANUL_RUNTIME_DIR="$runtime_dir" MANUL_DIR="$runtime_dir" \
      MANUL_CANONICAL_DIR="$CANONICAL_DIR" MANUL_ZSH_ENV_READY=1 \
      "$runtime_dir/start-manul-automation.sh" stop || echo "WARNING: stop reported an error; cleaning up the owned watchdog entry anyway" >&2
  fi
  remove_watchdog_cron "$runtime_dir"
  case "$runtime_dir" in "$HOME/".*) ;; *) fail "refusing unsafe removal path: $runtime_dir" ;; esac
  rm -rf -- "$runtime_dir"
  echo "Removed instance '$name'. The shared source $HOME/.manul-repo was not changed."
}

case "$ACTION" in
  new) [ "$#" -eq 2 ] || fail "Usage: manul --new=<name>"; create_instance "$NAME" ;;
  remove) [ "$#" -ge 2 ] && [ "$#" -le 3 ] || fail "Usage: manul --remove=<name> [--yes]"; remove_instance "$NAME" "${3:-}" ;;
  *) fail "Usage: manul-instance-manager.sh {new|remove} <name> [--yes]" ;;
esac
