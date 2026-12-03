#!/usr/bin/env bash
# manul-env.sh — Load and bootstrap Manul operator environment.
#
# Runtime environment is initialized from the operator's existing ~/.zshrc
# before the daemon/watchdog starts. This file is reserved for Manul-specific
# integration credentials and legacy fallbacks; exported values already
# supplied by Zsh always take precedence. PATH is never loaded from this file.
#
# Runtime-owned integration environment file:
#   ~/.<instance>/.env
#
# Bootstrap creates/validates this private fallback file and removes retired
# credentials. It persists only the current instance's allowlisted Fiteo
# values; the operator's own FITEO_PAT and host/provider credentials are never
# copied into this file.

manul_env_instance_name() {
  local runtime_dir="${1:-${MANUL_DIR:-$HOME/.manul}}"
  local name="${MANUL_INSTANCE_NAME:-}"
  if [[ ! "$name" =~ ^[a-z][a-z0-9_]*$ ]]; then
    name=""
    case "$runtime_dir" in
      "$HOME"/.*) name="${runtime_dir#"$HOME"/.}" ;;
    esac
    [[ "$name" != */* ]] || name=""
  fi
  [[ "$name" =~ ^[a-z][a-z0-9_]*$ ]] || name="manul"
  printf '%s' "$name"
}

manul_env_instance_upper() {
  printf '%s' "$(manul_env_instance_name "${1:-}")" | tr '[:lower:]' '[:upper:]'
}

manul_env_instance_variables() {
  local upper
  upper="$(manul_env_instance_upper "${1:-}")"
  printf '%s\n' \
    "FITEO_${upper}_USERNAME" \
    "FITEO_${upper}_PASSWORD" \
    "FITEO_${upper}_PAT" \
    "FITEO_${upper}_SHARE_USER_ID" \
    "${upper}_USER_ID"
}

# Do not let a process inherit another registered instance's Fiteo identity.
# This is especially important when several instances are launched from one
# interactive shell whose ~/.zshrc exports credentials for more than one.
manul_env_isolate_instance() {
  local runtime_dir="${1:-${MANUL_DIR:-$HOME/.manul}}"
  local current_upper upper var_name
  current_upper="$(manul_env_instance_upper "$runtime_dir")"
  for var_name in $(compgen -e); do
    if [[ "$var_name" =~ ^FITEO_([A-Z][A-Z0-9_]*)_(USERNAME|PASSWORD|PAT|SHARE_USER_ID)$ ]]; then
      upper="${BASH_REMATCH[1]}"
      if [[ "$upper" != "$current_upper" ]]; then unset "$var_name"; fi
    elif [[ "$var_name" =~ ^([A-Z][A-Z0-9_]*)_USER_ID$ ]]; then
      upper="${BASH_REMATCH[1]}"
      if [[ "$upper" != "$current_upper" ]]; then unset "$var_name"; fi
    fi
  done
}

manul_env_file() {
  local runtime_dir="${1:-${MANUL_DIR:-$HOME/.manul}}"
  printf '%s/.env' "$runtime_dir"
}

manul_env_load() {
  local runtime_dir="${1:-${MANUL_DIR:-$HOME/.manul}}"
  local env_file instance_upper
  manul_env_isolate_instance "$runtime_dir"
  instance_upper="$(manul_env_instance_upper "$runtime_dir")"
  env_file="$(manul_env_file "$runtime_dir")"

  [ -f "$env_file" ] || return 0

  if ! bash -n "$env_file" >/dev/null 2>&1; then
    echo "ERROR: invalid shell syntax in Manul environment file: $env_file" >&2
    return 1
  fi

  set -a
  # Treat ~/.zshrc as the source of truth for exported operator settings.
  # The Manul file supplies only values absent from the inherited environment;
  # it can never replace PATH, even if an older version wrote one here.
  # shellcheck disable=SC1090
  . <(awk -v instance_upper="$instance_upper" '
    BEGIN {
      for (name in ENVIRON) inherited[name] = 1
      # These are host/provider-owned settings. They must come from the
      # operator shell, never from a legacy Manul fallback file.
      split("OPENCLAW_STATE_DIR OPENCLAW_CONFIG_PATH OPENCLAW_HOME OPENCLAW_GATEWAY_PORT OPENCLAW_BIN OPENCODE_BIN OPENCODE_API_KEY OPENCODE_CONSOLE_TOKEN CODEX_HOME CODEX_BIN CODEX_MODEL CLAUDE_CONFIG_DIR CLAUDE_BIN CLAUDE_MODEL OPENAI_API_KEY OPENAI_API_BASE OPENAI_BASE_URL ANTHROPIC_API_KEY OPENROUTER_API_KEY GOOGLE_API_KEY MISTRAL_API_KEY LITELLM_API_KEY LITELLM_MASTER_KEY LITELLM_API_BASE FREELLMAPI_API_KEY FREELLMAPI_BASE_URL OLLAMA_API_KEY OLLAMA_HOST", names, " ")
      for (i in names) shell_owned[names[i]] = 1
    }
    {
      candidate = $0
      sub(/^[[:space:]]*/, "", candidate)
      sub(/^export[[:space:]]+/, "", candidate)
      name = ""
      if (match(candidate, /^[A-Za-z_][A-Za-z0-9_]*=/)) {
        name = substr(candidate, 1, index(candidate, "=") - 1)
      }
      if (name ~ /^FITEO_[A-Z][A-Z0-9_]*_(USERNAME|PASSWORD|PAT|SHARE_USER_ID)$/ &&
          name !~ ("^FITEO_" instance_upper "_(USERNAME|PASSWORD|PAT|SHARE_USER_ID)$")) next
      if (name ~ /^[A-Z][A-Z0-9_]*_USER_ID$/ && name != instance_upper "_USER_ID") next
      if (name == "PATH" || (name != "" && name in shell_owned) ||
          (name != "" && name in inherited)) next
      if ($0 ~ /^[[:space:]]*(export[[:space:]]+)?TODO_LOCAL_MCP_TOKEN=/) next
      if ($0 ~ /^[[:space:]]*(export[[:space:]]+)?CARACAL_MCP_URL=/) next
      if ($0 ~ /^[[:space:]]*(export[[:space:]]+)?CARACAL_ACCESS_TOKEN=/) next
      print
    }
  ' "$env_file")
  set +a
}

manul_env_export_fiteo_mcp_aliases() {
  local runtime_dir="${1:-${MANUL_DIR:-$HOME/.manul}}"
  local upper env_file username_var password_var pat_var share_var user_id_var values
  local base_url username password pat share_user_id user_id
  local -a file_values=()

  manul_env_isolate_instance "$runtime_dir"
  upper="$(manul_env_instance_upper "$runtime_dir")"
  username_var="FITEO_${upper}_USERNAME"
  password_var="FITEO_${upper}_PASSWORD"
  pat_var="FITEO_${upper}_PAT"
  share_var="FITEO_${upper}_SHARE_USER_ID"
  user_id_var="${upper}_USER_ID"
  env_file="$(manul_env_file "$runtime_dir")"

  if [ -f "$env_file" ]; then
    values="$(env -i HOME="${HOME:-/}" PATH="${PATH:-/usr/bin:/bin}" bash -c '
      set -e
      . "$1" >/dev/null 2>&1
      shift
      printf "%s\n" "${FITEO_BASE_URL:-}"
      for name in "$@"; do printf "%s\n" "${!name:-}"; done
    ' _ "$env_file" "$username_var" "$password_var" "$pat_var" "$share_var" "$user_id_var" 2>/dev/null)" || values=""
    mapfile -t file_values <<<"$values"
  fi

  base_url="${file_values[0]:-}"
  [ -n "$base_url" ] || base_url="${FITEO_BASE_URL:-}"
  username="${file_values[1]:-}"
  [ -n "$username" ] || username="${!username_var:-}"
  password="${file_values[2]:-}"
  [ -n "$password" ] || password="${!password_var:-}"
  pat="${file_values[3]:-}"
  [ -n "$pat" ] || pat="${!pat_var:-}"
  share_user_id="${file_values[4]:-}"
  [ -n "$share_user_id" ] || share_user_id="${!share_var:-}"
  user_id="${file_values[5]:-}"
  [ -n "$user_id" ] || user_id="${!user_id_var:-}"

  if [ -n "$base_url" ]; then FITEO_BASE_URL="$base_url"; export FITEO_BASE_URL
  else unset FITEO_BASE_URL 2>/dev/null || true
  fi
  if [ -n "$username" ]; then FITEO_MANUL_USERNAME="$username"; export FITEO_MANUL_USERNAME
  else unset FITEO_MANUL_USERNAME 2>/dev/null || true
  fi
  if [ -n "$password" ]; then FITEO_MANUL_PASSWORD="$password"; export FITEO_MANUL_PASSWORD
  else unset FITEO_MANUL_PASSWORD 2>/dev/null || true
  fi
  if [ -n "$pat" ]; then FITEO_MANUL_PAT="$pat"; export FITEO_MANUL_PAT
  else unset FITEO_MANUL_PAT 2>/dev/null || true
  fi
  if [[ "$share_user_id" =~ ^[1-9][0-9]*$ ]]; then
    FITEO_MANUL_SHARE_USER_ID="$share_user_id"
    export FITEO_MANUL_SHARE_USER_ID
  else
    unset FITEO_MANUL_SHARE_USER_ID 2>/dev/null || true
  fi
  if [[ "$user_id" =~ ^[1-9][0-9]*$ ]]; then
    MANUL_USER_ID="$user_id"
    export MANUL_USER_ID
  else
    unset MANUL_USER_ID 2>/dev/null || true
  fi
}

manul_env_persist_integration_values() {
  local runtime_dir="${1:?runtime directory required}"
  local env_file="${2:?environment file required}"
  local values_file refreshed_file refresh_names=""
  local var_name var_value
  local -a instance_vars=()
  mapfile -t instance_vars < <(manul_env_instance_variables "$runtime_dir")

  values_file="$(mktemp "$runtime_dir/.env-values.XXXXXX")" || return 1
  for var_name in FITEO_BASE_URL "${instance_vars[@]}"; do
    var_value="${!var_name:-}"
    [ -n "$var_value" ] || continue

    # Persist only values valid for the remote Fiteo integration. Never write
    # multiline values into a shell environment file.
    case "$var_name" in
      FITEO_BASE_URL)
        [[ "$var_value" =~ ^https?://[^[:space:][:cntrl:]]+$ ]] || continue
        ;;
      *_USER_ID|*_SHARE_USER_ID)
        [[ "$var_value" =~ ^[1-9][0-9]*$ ]] || continue
        ;;
    esac
    if [[ "$var_value" == *$'\n'* || "$var_value" == *$'\r'* ]]; then
      continue
    fi

    printf '%s=%q\n' "$var_name" "$var_value" >> "$values_file" || {
      rm -f -- "$values_file"
      return 1
    }
    refresh_names="${refresh_names:+$refresh_names }$var_name"
  done

  if [ ! -s "$values_file" ]; then
    rm -f -- "$values_file"
    return 0
  fi

  refreshed_file="$(mktemp "$runtime_dir/.env.XXXXXX")" || {
    rm -f -- "$values_file"
    return 1
  }
  if ! awk -v refresh_names="$refresh_names" '
    BEGIN {
      count = split(refresh_names, names, " ")
    }
    {
      candidate = $0
      sub(/^[[:space:]]*/, "", candidate)
      sub(/^export[[:space:]]+/, "", candidate)
      for (i = 1; i <= count; i++) {
        prefix = names[i] "="
        if (index(candidate, prefix) == 1) next
      }
      print
    }
  ' "$env_file" > "$refreshed_file"; then
    rm -f -- "$values_file" "$refreshed_file"
    return 1
  fi
  if ! cat "$values_file" >> "$refreshed_file"; then
    rm -f -- "$values_file" "$refreshed_file"
    return 1
  fi
  rm -f -- "$values_file"
  chmod 600 "$refreshed_file" || { rm -f -- "$refreshed_file"; return 1; }
  mv -- "$refreshed_file" "$env_file" || { rm -f -- "$refreshed_file"; return 1; }
}

manul_env_bootstrap() {
  local runtime_dir="${1:?runtime directory required}"
  local env_file
  manul_env_isolate_instance "$runtime_dir"
  env_file="$(manul_env_file "$runtime_dir")"

  mkdir -p "$runtime_dir" || return 1

  if [ -e "$env_file" ] && [ ! -f "$env_file" ]; then
    echo "ERROR: Manul environment path exists but is not a regular file: $env_file" >&2
    return 1
  fi

  if [ ! -f "$env_file" ]; then
    if ! cat > "$env_file" <<'EOF'
# Manul integration environment.
#
# Operator PATH, provider configuration, API keys and tool settings come
# directly from the operator's ~/.zshrc. This file stores only Manul-owned
# integration fallbacks such as the dedicated Fiteo URL, PAT and share IDs.
EOF
    then
      return 1
    fi
  fi

  # Remove retired operator/local credentials and obsolete host/provider
  # config/API-key entries. Preserve this instance's integration fallbacks.
  local refreshed_file
  if grep -qE '^[[:space:]]*(export[[:space:]]+)?(FITEO_PAT|TODO_LOCAL_MCP_TOKEN|CARACAL_MCP_URL|CARACAL_ACCESS_TOKEN|OPENCLAW_STATE_DIR|OPENCLAW_CONFIG_PATH|OPENCLAW_HOME|OPENCLAW_GATEWAY_PORT|OPENCLAW_BIN|OPENCODE_BIN|OPENCODE_API_KEY|OPENCODE_CONSOLE_TOKEN|CODEX_HOME|CODEX_BIN|CODEX_MODEL|CLAUDE_CONFIG_DIR|CLAUDE_BIN|CLAUDE_MODEL|OPENAI_API_KEY|OPENAI_API_BASE|OPENAI_BASE_URL|ANTHROPIC_API_KEY|OPENROUTER_API_KEY|GOOGLE_API_KEY|MISTRAL_API_KEY|LITELLM_API_KEY|LITELLM_MASTER_KEY|LITELLM_API_BASE|FREELLMAPI_API_KEY|FREELLMAPI_BASE_URL|OLLAMA_API_KEY|OLLAMA_HOST)=' "$env_file"; then
    refreshed_file="$(mktemp "$runtime_dir/.env.XXXXXX")" || return 1
    if ! awk '
      $0 !~ /^[[:space:]]*(export[[:space:]]+)?FITEO_PAT=/ &&
      $0 !~ /^[[:space:]]*(export[[:space:]]+)?TODO_LOCAL_MCP_TOKEN=/ &&
      $0 !~ /^[[:space:]]*(export[[:space:]]+)?CARACAL_MCP_URL=/ &&
      $0 !~ /^[[:space:]]*(export[[:space:]]+)?CARACAL_ACCESS_TOKEN=/ &&
      $0 !~ /^[[:space:]]*(export[[:space:]]+)?(OPENCLAW_STATE_DIR|OPENCLAW_CONFIG_PATH|OPENCLAW_HOME|OPENCLAW_GATEWAY_PORT|OPENCLAW_BIN|OPENCODE_BIN|OPENCODE_API_KEY|OPENCODE_CONSOLE_TOKEN|CODEX_HOME|CODEX_BIN|CODEX_MODEL|CLAUDE_CONFIG_DIR|CLAUDE_BIN|CLAUDE_MODEL|OPENAI_API_KEY|OPENAI_API_BASE|OPENAI_BASE_URL|ANTHROPIC_API_KEY|OPENROUTER_API_KEY|GOOGLE_API_KEY|MISTRAL_API_KEY|LITELLM_API_KEY|LITELLM_MASTER_KEY|LITELLM_API_BASE|FREELLMAPI_API_KEY|FREELLMAPI_BASE_URL|OLLAMA_API_KEY|OLLAMA_HOST)=/
    ' "$env_file" > "$refreshed_file"; then
      rm -f -- "$refreshed_file"
      return 1
    fi
    chmod 600 "$refreshed_file" || { rm -f -- "$refreshed_file"; return 1; }
    mv -- "$refreshed_file" "$env_file" || { rm -f -- "$refreshed_file"; return 1; }
  fi

  # A runtime .env may have been copied from another instance. Remove
  # foreign Fiteo namespaces on disk, not just when loading them into a process.
  local instance_upper
  instance_upper="$(manul_env_instance_upper "$runtime_dir")"
  refreshed_file="$(mktemp "$runtime_dir/.env.XXXXXX")" || return 1
  if ! awk -v instance_upper="$instance_upper" '
    {
      candidate = $0
      sub(/^[[:space:]]*/, "", candidate)
      sub(/^export[[:space:]]+/, "", candidate)
      name = ""
      if (match(candidate, /^[A-Za-z_][A-Za-z0-9_]*=/)) {
        name = substr(candidate, 1, index(candidate, "=") - 1)
      }
      if (name ~ /^FITEO_[A-Z][A-Z0-9_]*_(USERNAME|PASSWORD|PAT|SHARE_USER_ID)$/ &&
          name !~ ("^FITEO_" instance_upper "_(USERNAME|PASSWORD|PAT|SHARE_USER_ID)$")) next
      if (name ~ /^[A-Z][A-Z0-9_]*_USER_ID$/ && name != instance_upper "_USER_ID") next
      print
    }
  ' "$env_file" > "$refreshed_file"; then
    rm -f -- "$refreshed_file"
    return 1
  fi
  chmod 600 "$refreshed_file" || { rm -f -- "$refreshed_file"; return 1; }
  mv -- "$refreshed_file" "$env_file" || { rm -f -- "$refreshed_file"; return 1; }

  # Persist only the allowlisted Fiteo values for this runtime. A pre-existing
  # current-instance PAT remains when absent from the shell; FITEO_PAT is never copied.
  manul_env_persist_integration_values "$runtime_dir" "$env_file" || {
    echo "ERROR: could not persist Manul-owned integration values." >&2
    return 1
  }

  chmod 600 "$env_file" || return 1
  if ! bash -n "$env_file" >/dev/null 2>&1; then
    echo "ERROR: invalid shell syntax in Manul environment file: $env_file" >&2
    return 1
  fi
  printf '%s' "$env_file"
}

if [ "${1:-}" = "--bootstrap" ]; then
  [ "${2:-}" != "" ] || {
    echo "Usage: $0 --bootstrap <runtime-dir>" >&2
    exit 2
  }
  manul_env_bootstrap "$2"
elif [ "${1:-}" = "--load" ]; then
  [ "${2:-}" != "" ] || {
    echo "Usage: $0 --load <runtime-dir>" >&2
    exit 2
  }
  manul_env_load "$2"
fi
