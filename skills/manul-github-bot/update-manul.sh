#!/usr/bin/env bash
# update-manul.sh — update the canonical checkout and deploy its runtime scripts.
#
# This command upgrades an existing installation only. It never initializes,
# replaces, or resets the Manul database, and it deliberately does not restart
# the daemon or interfere with active task workers/leases.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)"
CANONICAL_DIR="${MANUL_CANONICAL_DIR:-$SCRIPT_DIR}"
EXPLICIT_RUNTIME_DIR="${MANUL_RUNTIME_DIR:-}"
RUNTIME_DIR="${MANUL_RUNTIME_DIR:-$HOME/.manul}"
BRANCH=""
EXPECTED_ORIGIN="${MANUL_UPDATE_EXPECTED_ORIGIN:-https://github.com/mariuszmarzec/manul.git}"

fail() {
    echo "ERROR: $*" >&2
    exit 1
}

if [ "$#" -gt 0 ]; then
    echo "Usage: manul --update" >&2
    exit 2
fi

command -v git >/dev/null 2>&1 || fail "git is required to update Manul"
command -v realpath >/dev/null 2>&1 || fail "realpath is required to update Manul"

[ -d "$CANONICAL_DIR" ] || fail "Canonical Manul directory does not exist: $CANONICAL_DIR"
CANONICAL_DIR="$(cd "$CANONICAL_DIR" && pwd -P)"
REPO_ROOT="$(git -C "$CANONICAL_DIR" rev-parse --show-toplevel 2>/dev/null)" ||     fail "Canonical Manul directory is not inside a Git checkout"
REPO_ROOT="$(cd "$REPO_ROOT" && pwd -P)"

EXPECTED_CANONICAL_DIR="$REPO_ROOT/skills/manul-github-bot"
[ "$CANONICAL_DIR" = "$EXPECTED_CANONICAL_DIR" ] ||     fail "MANUL_CANONICAL_DIR must point to <checkout>/skills/manul-github-bot"


# Discover and validate every installed runtime before moving the shared source.
declare -a RUNTIME_DIRS=()
declare -a INSTANCE_NAMES=()
add_runtime() {
    local runtime_dir="$1" instance_name="$2" existing
    [ -d "$runtime_dir" ] || return 0
    for existing in "${RUNTIME_DIRS[@]}"; do
        [ "$existing" = "$runtime_dir" ] && return 0
    done
    [ -d "$runtime_dir/state" ] || fail "runtime state directory is missing: $runtime_dir/state"
    [ -s "$runtime_dir/state/manul.db" ] || fail "database is missing or empty at $runtime_dir/state/manul.db; updater never initializes task state"
    RUNTIME_DIRS+=("$runtime_dir")
    INSTANCE_NAMES+=("$instance_name")
}

# The original ~/.manul runtime predates ownership markers, so always
# include it even when the update was invoked from a named instance.
add_runtime "$HOME/.manul" "manul"
if [ -n "$EXPLICIT_RUNTIME_DIR" ]; then
    add_runtime "$EXPLICIT_RUNTIME_DIR" "${MANUL_INSTANCE_NAME:-manul}"
fi
for marker in "$HOME"/.*"/.manul-instance"; do
    [ -f "$marker" ] || continue
    runtime_dir="${marker%/.manul-instance}"
    instance_name="${runtime_dir##*/}"
    instance_name="${instance_name#.}"
    [[ "$instance_name" =~ ^[a-z][a-z0-9_]{0,30}$ ]] || continue
    [ "$(cat "$marker" 2>/dev/null || true)" = "$instance_name" ] || continue
    add_runtime "$runtime_dir" "$instance_name"
done
[ "${#RUNTIME_DIRS[@]}" -gt 0 ] || fail "no installed Manul instances were found"

normalize_origin() {
    local value="$1"
    case "$value" in
        git@github.com:*)
            value="https://github.com/${value#git@github.com:}"
            ;;
        ssh://git@github.com/*)
            value="https://github.com/${value#ssh://git@github.com/}"
            ;;
    esac
    value="${value%.git}"
    printf '%s' "$value"
}

ORIGIN_URL="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null)" ||     fail "Git remote 'origin' is not configured"
if [ "$(normalize_origin "$ORIGIN_URL")" != "$(normalize_origin "$EXPECTED_ORIGIN")" ]; then
    fail "unexpected origin URL for Manul checkout: $ORIGIN_URL"
fi

# Follow the repository's advertised default branch instead of assuming a
# particular name (the Manul repository currently uses "master").
DEFAULT_BRANCH_REF="$(git -C "$REPO_ROOT" ls-remote --symref origin HEAD 2>/dev/null | awk '$1 == "ref:" && $3 == "HEAD" { print $2; exit }')" || \
    fail "could not resolve the default branch advertised by origin"
case "$DEFAULT_BRANCH_REF" in
    refs/heads/*) BRANCH="${DEFAULT_BRANCH_REF#refs/heads/}" ;;
    *) fail "origin does not advertise a valid default branch (ref: ${DEFAULT_BRANCH_REF:-missing})" ;;
esac
git -C "$REPO_ROOT" check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || \
    fail "origin advertises an invalid default branch: $BRANCH"

CURRENT_BRANCH="$(git -C "$REPO_ROOT" branch --show-current)"
[ "$CURRENT_BRANCH" = "$BRANCH" ] || \
    fail "Manul updates are applied from the origin default branch '$BRANCH' only (current branch: ${CURRENT_BRANCH:-detached HEAD})"

LOCAL_CHANGES="$(git -C "$REPO_ROOT" status --porcelain --untracked-files=all)"
if [ -n "$LOCAL_CHANGES" ]; then
    echo "ERROR: Manul checkout has local changes; refusing to overwrite them:" >&2
    git -C "$REPO_ROOT" status --short >&2
    exit 1
fi

echo "=== Updating Manul ==="
echo "Checkout: $REPO_ROOT"
echo "Runtime:  $RUNTIME_DIR"
echo "Branch:   $BRANCH"
echo

LOCAL_HEAD="$(git -C "$REPO_ROOT" rev-parse HEAD)"
REMOTE_REF="refs/remotes/origin/$BRANCH"
git -C "$REPO_ROOT" fetch --prune origin "+refs/heads/$BRANCH:$REMOTE_REF" ||     fail "could not fetch origin/$BRANCH"
REMOTE_HEAD="$(git -C "$REPO_ROOT" rev-parse --verify "$REMOTE_REF" 2>/dev/null)" ||     fail "origin/$BRANCH was not found after fetch"

if ! git -C "$REPO_ROOT" merge-base --is-ancestor "$LOCAL_HEAD" "$REMOTE_HEAD"; then
    fail "local $BRANCH is ahead of or has diverged from origin/$BRANCH; reconcile it manually before updating"
fi

if ! git -C "$REPO_ROOT" merge --ff-only "$REMOTE_REF"; then
    fail "could not fast-forward Manul to origin/$BRANCH"
fi

UPDATED_HEAD="$(git -C "$REPO_ROOT" rev-parse HEAD)"
if [ "$LOCAL_HEAD" = "$UPDATED_HEAD" ]; then
    echo "Manul source is already up to date ($UPDATED_HEAD)"
else
    echo "Updated Manul source:"
    git -C "$REPO_ROOT" log --oneline --reverse "$LOCAL_HEAD..$UPDATED_HEAD"
fi

INSTALLER="$CANONICAL_DIR/install-manul.sh"
[ -f "$INSTALLER" ] || fail "updated installer is missing: $INSTALLER"
echo
echo "=== Deploying all registered runtimes ==="
DEPLOY_FAILURES=0
for index in "${!RUNTIME_DIRS[@]}"; do
    runtime_dir="${RUNTIME_DIRS[$index]}"
    instance_name="${INSTANCE_NAMES[$index]}"
    echo
    echo "--- Instance: $instance_name ($runtime_dir) ---"
    if MANUL_INSTANCE_NAME="$instance_name" MANUL_DIR="$runtime_dir" MANUL_RUNTIME_DIR="$runtime_dir" \
       MANUL_PREVIOUS_SOURCE_SHA="$LOCAL_HEAD" MANUL_CANONICAL_DIR="$CANONICAL_DIR" \
       bash "$INSTALLER"; then
        echo "OK: $instance_name deployed"
    else
        echo "ERROR: deployment failed for instance '$instance_name' ($runtime_dir)" >&2
        DEPLOY_FAILURES=$((DEPLOY_FAILURES + 1))
    fi
done


echo
echo "=== Manul update complete ==="
echo "Updated instances: ${#RUNTIME_DIRS[@]}"
echo "Runtime data and task state were not reset."
echo "Daemons, pollers, logs, databases, locks, workers and watchdogs remain instance-local."
echo "No daemon was stopped or restarted; active workers and leases were not modified."
if [ "$DEPLOY_FAILURES" -gt 0 ]; then
    echo "ERROR: $DEPLOY_FAILURES instance deployment(s) failed. Re-run 'manul --update' after fixing the reported issue." >&2
    exit 1
fi
