#!/usr/bin/env bash
# Provider preflight for queued agent work. This checks only configured local
# gateways; an absent FreeLLMAPI/LiteLLM configuration keeps existing runtimes
# unaffected.
set -uo pipefail

MANUL_DIR="${MANUL_DIR:-${MANUL_RUNTIME_DIR:-$HOME/.manul}}"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)"
source "$SCRIPT_DIR/manul-paths.sh"

STATE_DIR="${MANUL_STATE_DIR:-$MANUL_DIR/state}"
CACHE_FILE="$STATE_DIR/provider-health.cache"
LOCK_FILE="$STATE_DIR/provider-health.lock"
CACHE_SECONDS="${MANUL_PROVIDER_HEALTH_CACHE_SECONDS:-10}"
[[ "$CACHE_SECONDS" =~ ^[0-9]+$ ]] || CACHE_SECONDS=10

mkdir -p "$STATE_DIR" || exit 1
exec 8>"$LOCK_FILE"
if ! flock -w 2 8; then
  echo "provider preflight: another check is still running; queue remains paused" >&2
  exit 1
fi

now="$(date +%s)"
if [ -f "$CACHE_FILE" ]; then
  IFS='|' read -r checked_at cached_status cached_reason < "$CACHE_FILE" || true
  if [[ "${checked_at:-}" =~ ^[0-9]+$ ]] &&
     [ "$CACHE_SECONDS" -gt 0 ] &&
     [ "$((now - checked_at))" -lt "$CACHE_SECONDS" ]; then
    if [ "${cached_status:-}" = "healthy" ]; then
      exit 0
    fi
    echo "provider preflight: ${cached_reason:-upstream unavailable} (cached)" >&2
    exit 1
  fi
fi

probe() {
  local name="$1" url="$2" api_key="${3:-}" code="000"
  local -a args=(--silent --show-error --connect-timeout 2 --max-time 5 --output /dev/null --write-out '%{http_code}')
  if [ -n "$api_key" ]; then
    # Feed credentials via curl's stdin config, not argv/process listings.
    local escaped_key
    escaped_key="$(printf '%s' "$api_key" | sed 's/\\/\\\\/g; s/"/\\"/g')"
    code="$(printf 'header = "Authorization: Bearer %s"\n' "$escaped_key" | curl "${args[@]}" --config - "$url" 2>/dev/null)" || code="${code:-000}"
  else
    code="$(curl "${args[@]}" "$url" 2>/dev/null)" || code="${code:-000}"
  fi
  if [[ "$code" =~ ^2[0-9][0-9]$ ]]; then
    return 0
  fi
  if [[ "$code" =~ ^(401|403|404)$ ]]; then
    LAST_PROBE_REASON="$name configuration/authentication rejected (HTTP $code)"
  elif [[ "$code" =~ ^[0-9]{3}$ ]] && [ "$code" != "000" ]; then
    LAST_PROBE_REASON="$name unavailable (HTTP $code)"
  else
    LAST_PROBE_REASON="$name connection failed or timed out"
  fi
  return 1
}

LAST_PROBE_REASON=""
FREELLMAPI_BASE="${FREELLMAPI_BASE_URL:-}"
LITELLM_BASE="${LITELLM_API_BASE:-}"
if [ -z "$FREELLMAPI_BASE" ] && [ -z "$LITELLM_BASE" ]; then
  rm -f "$CACHE_FILE"
  echo "provider preflight: skipped (no FREELLMAPI_BASE_URL or LITELLM_API_BASE configured)"
  exit 0
fi

if [ -n "$FREELLMAPI_BASE" ]; then
  # FreeLLMAPI exposes an OpenAI-compatible /v1/models endpoint. Honour a
  # configured /v1 suffix rather than hard-coding a host or port.
  FREELLMAPI_BASE="${FREELLMAPI_BASE%/}"
  case "$FREELLMAPI_BASE" in
    */v1) models_url="$FREELLMAPI_BASE/models" ;;
    *) models_url="$FREELLMAPI_BASE/v1/models" ;;
  esac
  if ! probe "FreeLLMAPI model catalog" "$models_url" "${FREELLMAPI_API_KEY:-}"; then
    reason="$LAST_PROBE_REASON"
    printf '%s|unhealthy|%s\n' "$now" "$reason" > "$CACHE_FILE.tmp.$$"
    mv -f "$CACHE_FILE.tmp.$$" "$CACHE_FILE"
    echo "provider preflight: $reason; leaving queued tasks untouched" >&2
    exit 1
  fi
fi

if [ -n "$LITELLM_BASE" ]; then
  # LiteLLM's liveness endpoint checks that the configured proxy process is up;
  # it deliberately does not spend tokens probing model deployments.
  LITELLM_BASE="${LITELLM_BASE%/}"
  LITELLM_BASE="${LITELLM_BASE%/v1}"
  proxy_health_url="$LITELLM_BASE/health/liveliness"
  if ! probe "LiteLLM proxy" "$proxy_health_url" ""; then
    reason="$LAST_PROBE_REASON"
    printf '%s|unhealthy|%s\n' "$now" "$reason" > "$CACHE_FILE.tmp.$$"
    mv -f "$CACHE_FILE.tmp.$$" "$CACHE_FILE"
    echo "provider preflight: $reason; leaving queued tasks untouched" >&2
    exit 1
  fi
fi

printf '%s|healthy|ok\n' "$now" > "$CACHE_FILE.tmp.$$"
mv -f "$CACHE_FILE.tmp.$$" "$CACHE_FILE"
echo "provider preflight: healthy"
