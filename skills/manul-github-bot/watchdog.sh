#!/usr/bin/env bash
# watchdog.sh — ONLY automatic recovery mechanism
#
# Run from cron every 5 minutes:
#   */5 * * * * $MANUL_DIR/watchdog.sh
#
# Responsibilities:
#   1. Start the daemon if it is not running.
#   2. Detect a stale lock file (age >= LOCK_TTL) and remove it (WITHOUT resetting tasks).
#   3. Recover tasks based on stale heartbeat/lease ONLY, respecting worker ownership.

SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"

# Cron starts with a minimal environment. Re-enter through the operator's
# interactive Zsh configuration before the watchdog starts the daemon. Existing
# crontab entries can still invoke watchdog.sh directly; this guard upgrades
# them without requiring a manual crontab edit.
if [ "${MANUL_ZSH_ENV_READY:-}" != "1" ]; then
    BOOTSTRAP="$SCRIPT_DIR/manul-zsh-bootstrap.sh"
    if [ ! -f "$BOOTSTRAP" ]; then
        echo "ERROR: Manul Zsh bootstrap is missing: $BOOTSTRAP" >&2
        exit 127
    fi
    exec bash "$BOOTSTRAP" "$SCRIPT_DIR/watchdog.sh" "$@"
fi

MANUL_INSTANCE_NAME="${MANUL_INSTANCE_NAME:-manul}"
MANUL_DIR="${MANUL_DIR:-${MANUL_RUNTIME_DIR:-$HOME/.$MANUL_INSTANCE_NAME}}"
MANUL_RUNTIME_DIR="${MANUL_RUNTIME_DIR:-$MANUL_DIR}"
export MANUL_INSTANCE_NAME MANUL_DIR MANUL_RUNTIME_DIR
# Platform preparation may add package-manager paths when required. The Zsh
# bootstrap supplies the operator's PATH unchanged for normal WSL/Linux use.
source "$SCRIPT_DIR/manul-platform.sh"
manul_platform_prepare || exit 1
manul_platform_reexec_if_needed "$SCRIPT_DIR/watchdog.sh" "$@"
# Load Manul-specific integration fallbacks after the Zsh bootstrap. Exported
# operator values from ~/.zshrc remain authoritative.
source "$SCRIPT_DIR/manul-env.sh"
if ! manul_env_load "$MANUL_DIR"; then
    echo "ERROR: failed to load $MANUL_DIR/.env" >&2
    exit 1
fi
source "$SCRIPT_DIR/manul-paths.sh"
source "$SCRIPT_DIR/task-process-control.sh"
CONFIG="$MANUL_CONFIG"
LOCK="$MANUL_LOCKS_DIR/watchdog.lock"
PID_FILE="$MANUL_LOCKS_DIR/daemon.pid"
LOG="$MANUL_LOG_DIR/watchdog.log"
# DB on native ext4 (NOT on 9p /mnt/f)
DB="$MANUL_DB"
LOCK_TTL="${MANUL_LOCK_TTL_SECONDS:-1800}"  # 30 minutes
MAX_ATTEMPTS="${MANUL_MAX_ATTEMPTS:-3}"
MAX_PRE_EXECUTION_FAILURES="${MANUL_MAX_PRE_EXECUTION_FAILURES:-8}"

# Load config overrides
if [ -f "$CONFIG" ]; then
    CFG_MAX_ATTEMPTS="$(jq -r '.automation.maxAttemptsBeforeFail // empty' "$CONFIG" 2>/dev/null)"
    [ -n "$CFG_MAX_ATTEMPTS" ] && MAX_ATTEMPTS="$CFG_MAX_ATTEMPTS"
    CFG_MAX_PRE_EXECUTION_FAILURES="$(jq -r '.automation.maxPreExecutionFailures // empty' "$CONFIG" 2>/dev/null)"
    [ -n "$CFG_MAX_PRE_EXECUTION_FAILURES" ] && MAX_PRE_EXECUTION_FAILURES="$CFG_MAX_PRE_EXECUTION_FAILURES"
    CFG_LOCK_TTL="$(jq -r '.automation.lockTtl // empty' "$CONFIG" 2>/dev/null)"
    [ -n "$CFG_LOCK_TTL" ] && LOCK_TTL="$CFG_LOCK_TTL"
    CFG_HEARTBEAT_TIMEOUT="$(jq -r '.automation.heartbeatTimeout // empty' "$CONFIG" 2>/dev/null)"
    CFG_LEASE_TIMEOUT="$(jq -r '.automation.leaseTimeout // empty' "$CONFIG" 2>/dev/null)"
fi

HEARTBEAT_TIMEOUT="${CFG_HEARTBEAT_TIMEOUT:-900}"
if ! [[ "$MAX_ATTEMPTS" =~ ^[1-9][0-9]*$ ]]; then MAX_ATTEMPTS=3; fi
if ! [[ "$MAX_PRE_EXECUTION_FAILURES" =~ ^[1-9][0-9]*$ ]]; then MAX_PRE_EXECUTION_FAILURES=8; fi
CFG_RETRY_DELAY="$(jq -r '.retryConfig.delaySeconds // 60' "$CONFIG" 2>/dev/null || echo "60")"
RETRY_DELAY_SECONDS="${MANUL_RETRY_DELAY_SECONDS:-${CFG_RETRY_DELAY:-60}}"

log() { echo "[$(date -Is)] $*" >> "$LOG"; }

post_terminal_failure_feedback() {
    if [ "${MANUL_MODE:-bot}" = "human" ]; then
        log "terminal failure status comment suppressed in human mode for $1"
        return 0
    fi
    local comment_id="$1" repo="$2" issue_num="$3" error="$4"
    local args=(post-failed --repo "$repo" --issue "$issue_num" --comment-id "$comment_id" --task-id "$comment_id" --error "$error")
    if [[ "$comment_id" =~ ^review:[0-9]+$ ]]; then args+=(--pr-number "$issue_num"); fi
    local try
    for try in 1 2 3; do
        if MANUL_DIR="$MANUL_DIR" bash "$SCRIPT_DIR/manul-result-feedback.sh" "${args[@]}" >>"$LOG" 2>&1; then
            log "terminal failure comment posted for $comment_id (try=$try)"
            return 0
        fi
        log "WARN: terminal failure comment failed for $comment_id (try=$try/3)"
        [ "$try" -lt 3 ] && sleep "$try"
    done
    log "ERROR: terminal failure comment could not be posted for $comment_id"
    return 1
}


# Recover one expired claim using the same execution-vs-infrastructure budget
# boundary as manul-daemon.sh. Every field used to choose the budget is part of
# the compare-and-swap predicate, so agentStartedAt cannot race from NULL to a
# real timestamp between the scan and the transition.
watchdog_recover_stale_task() {
    local comment_id="$1" repo="$2" issue_num="$3" attempts="$4"
    local heartbeat_at="$5" lease_at="$6" worker_pid="$7" claim_token="$8"
    local agent_started_at="$9" pre_execution_failures="${10:-0}"
    local safe_comment_id safe_claim_token safe_heartbeat_at safe_lease_at safe_agent_started_at
    local claim_clause heartbeat_clause lease_clause worker_clause agent_started_clause
    local attempts_clause pre_execution_clause snapshot_clause
    local recovery_delay target_status transition_sql transition_output changed
    local next_pre_execution_failures

    [[ "$attempts" =~ ^[0-9]+$ ]] || attempts=0
    [[ "$pre_execution_failures" =~ ^[0-9]+$ ]] || pre_execution_failures=0

    safe_comment_id="$(printf '%s' "$comment_id" | sed "s/'/''/g")"
    if [ -n "$claim_token" ]; then
        safe_claim_token="$(printf '%s' "$claim_token" | sed "s/'/''/g")"
        claim_clause="AND claimToken='$safe_claim_token'"
    else
        claim_clause="AND claimToken IS NULL"
    fi
    if [ -n "$heartbeat_at" ]; then
        safe_heartbeat_at="$(printf '%s' "$heartbeat_at" | sed "s/'/''/g")"
        heartbeat_clause="AND heartbeatAt='$safe_heartbeat_at'"
    else
        heartbeat_clause="AND heartbeatAt IS NULL"
    fi
    if [ -n "$lease_at" ]; then
        safe_lease_at="$(printf '%s' "$lease_at" | sed "s/'/''/g")"
        lease_clause="AND leaseExpiresAt='$safe_lease_at'"
    else
        lease_clause="AND leaseExpiresAt IS NULL"
    fi
    if [[ "$worker_pid" =~ ^[0-9]+$ ]]; then
        worker_clause="AND workerPid=$worker_pid"
    else
        worker_clause="AND workerPid IS NULL"
    fi
    if [ -n "$agent_started_at" ]; then
        safe_agent_started_at="$(printf '%s' "$agent_started_at" | sed "s/'/''/g")"
        agent_started_clause="AND agentStartedAt='$safe_agent_started_at'"
    else
        agent_started_clause="AND agentStartedAt IS NULL"
    fi
    attempts_clause="AND attempts=$attempts"
    pre_execution_clause="AND COALESCE(preExecutionFailures,0)=$pre_execution_failures"
    snapshot_clause="$claim_clause $heartbeat_clause $lease_clause $worker_clause $agent_started_clause $attempts_clause $pre_execution_clause"

    recovery_delay="$RETRY_DELAY_SECONDS"
    if ! [[ "$recovery_delay" =~ ^[0-9]+$ ]] || [ "$recovery_delay" -lt 15 ]; then
        recovery_delay=15
    fi

    if [ -z "$agent_started_at" ]; then
        # The isolated agent runtime never started. Refund the claim-time
        # attempt increment and consume only the bounded infrastructure budget.
        next_pre_execution_failures=$((pre_execution_failures + 1))
        if [ "$next_pre_execution_failures" -ge "$MAX_PRE_EXECUTION_FAILURES" ]; then
            target_status="failed"
        else
            target_status="queued"
        fi
        transition_sql="
            UPDATE processed_comments
            SET status='$target_status',
                attempts=CASE WHEN attempts>0 THEN attempts-1 ELSE 0 END,
                preExecutionFailures=$next_pre_execution_failures,
                agentStartedAt=NULL,
                processedAt=CASE WHEN '$target_status'='failed' THEN datetime('now') ELSE NULL END,
                heartbeatAt=NULL, workerPid=NULL, leaseExpiresAt=NULL, claimToken=NULL,
                nextAttemptAt=CASE WHEN '$target_status'='queued' THEN datetime('now','+${recovery_delay} seconds') ELSE NULL END
            WHERE commentId='$safe_comment_id' AND status='running' $snapshot_clause;
            SELECT changes();"
    else
        # Once the agent marker exists, this is a genuine execution attempt.
        if [ "$attempts" -ge "$MAX_ATTEMPTS" ]; then
            target_status="failed"
            transition_sql="
                UPDATE processed_comments
                SET status='failed', processedAt=datetime('now'),
                    heartbeatAt=NULL, workerPid=NULL, leaseExpiresAt=NULL,
                    claimToken=NULL, agentStartedAt=NULL, nextAttemptAt=NULL
                WHERE commentId='$safe_comment_id' AND status='running' $snapshot_clause;
                SELECT changes();"
        else
            target_status="queued"
            transition_sql="
                UPDATE processed_comments
                SET status='queued', processedAt=NULL,
                    heartbeatAt=NULL, workerPid=NULL, leaseExpiresAt=NULL,
                    claimToken=NULL, agentStartedAt=NULL,
                    nextAttemptAt=datetime('now', '+${recovery_delay} seconds')
                WHERE commentId='$safe_comment_id' AND status='running' $snapshot_clause;
                SELECT changes();"
        fi
    fi

    if transition_output="$(sqlite3 -bail "$DB" "PRAGMA busy_timeout=5000; $transition_sql" 2>>"$LOG")"; then
        changed="$(printf '%s\n' "$transition_output" | tail -n 1)"
    else
        changed="0"
        log "ERROR: stale recovery SQLite transition failed for $comment_id"
    fi

    if [ "$changed" != "1" ]; then
        log "RECOVERY_SKIPPED: claim snapshot changed while recovering $comment_id; executor was not signalled"
        return 1
    fi

    # The DB transition wins first. For queued retries, nextAttemptAt leaves a
    # safety window before a new worker can reuse task-scoped process artifacts.
    terminate_task_heartbeat_for_claim "$comment_id" "$worker_pid" || true
    terminate_task_executor "$comment_id"

    if [ "$target_status" = "failed" ]; then
        if [ -z "$agent_started_at" ]; then
            log "RECOVERY: marked $comment_id failed after $next_pre_execution_failures/$MAX_PRE_EXECUTION_FAILURES pre-execution failures; no agent attempt was started"
            post_terminal_failure_feedback "$comment_id" "$repo" "$issue_num" "Task exhausted $next_pre_execution_failures/$MAX_PRE_EXECUTION_FAILURES pre-execution infrastructure failures before the agent started. Agent execution attempts are tracked separately." || true
        else
            log "RECOVERY: marked $comment_id failed after $attempts/$MAX_ATTEMPTS agent attempts"
            post_terminal_failure_feedback "$comment_id" "$repo" "$issue_num" "Task exhausted $attempts/$MAX_ATTEMPTS agent execution attempts; stale heartbeat/lease recovery stopped the worker (heartbeat=${heartbeat_at:-missing}, lease=${lease_at:-missing})." || true
        fi
    elif [ -z "$agent_started_at" ]; then
        log "RECOVERY: requeued $comment_id after pre-execution worker loss (infrastructure failures=$next_pre_execution_failures/$MAX_PRE_EXECUTION_FAILURES; agent attempts preserved)"
    else
        log "RECOVERY: requeued $comment_id after stale heartbeat/lease (agent attempts preserved=$attempts, retry delay=${recovery_delay}s)"
    fi
    return 0
}


# --- .enabled gate --------------------------------------------------------
# The .enabled marker is the lifecycle contract between intentional start/stop
# and the watchdog. It is created by install-manul.sh (fresh install), the `manul`
# alias, and start-manul-automation.sh start; it is removed by
# start-manul-automation.sh stop and manul-daemon.sh stop.
#
# The watchdog ONLY performs recovery when .enabled is present. This is what
# prevents an endless restart loop: if the daemon dies, the watchdog restarts
# it — but it never re-enables automation. A human (or the `manul` alias) must
# intentionally re-enable it. Without this gate, a crash during boot would leave
# the watchdog spinning forever, and a machine that was intentionally stopped
# would silently come back to life.
if [ ! -f "$MANUL_DIR/.enabled" ]; then
    log "Manul not intentionally enabled (no .enabled marker) — skipping recovery"
    exit 0
fi

# Cron can overlap when one recovery run takes longer than five minutes. Keep
# only one watchdog active so two scans cannot concurrently claim the same
# stale row or race over the task-scoped executor PID file.
WATCHDOG_RUN_LOCK="$MANUL_LOCKS_DIR/watchdog-run.flock"
exec 209>"$WATCHDOG_RUN_LOCK"
if ! flock -n 209; then
    log "watchdog already running; skipping overlapping invocation"
    exit 0
fi

# --- 1) daemon liveness ----------------------------------------------------
# Reconcile leases and run the conservative filesystem/cache GC before
# daemon startup. The GC's flock prevents overlap with the daemon's dispatcher.
if [ -f "$DB" ] && [ -x "$MANUL_DIR/workspace-gc.sh" ]; then
    if ! "$MANUL_DIR/workspace-gc.sh" >>"$LOG" 2>&1; then
        log "workspace GC failed"
    fi
elif [ -f "$DB" ] && [ -f "$MANUL_DIR/workspace-manager.sh" ]; then
    # Compatibility fallback for an installation being upgraded before the
    # workspace-gc symlink has been deployed.
    if bash -n "$MANUL_DIR/workspace-manager.sh" 2>/dev/null && source "$MANUL_DIR/workspace-manager.sh"; then
        workspace_cleanup_stale 3600 || log "workspace stale cleanup failed"
    else
        log "ERROR: invalid workspace manager: $MANUL_DIR/workspace-manager.sh"
    fi
fi

if ! [ -f "$PID_FILE" ] || ! kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; then
    log "daemon not running (no pid / pid not alive) → starting through canonical startup wrapper"
    rm -f "$PID_FILE"  # Clear stale PID file before starting

    START_WRAPPER="$MANUL_DIR/start-manul-automation.sh"
    if [ ! -x "$START_WRAPPER" ]; then
        log "ERROR: canonical startup wrapper missing: $START_WRAPPER"
        exit 1
    fi

    # The startup wrapper synchronizes the standalone Manul checkout and
    # refreshes runtime symlinks before launching the daemon. Watchdog uses
    # the same canonical source so recovery cannot resurrect stale scripts.
    if ! "$START_WRAPPER" start 209>&- >>"$LOG" 2>&1; then
        log "ERROR: daemon startup via canonical wrapper failed"
        exit 1
    fi
fi

# --- 2) stale lock recovery ------------------------------------------------
if [ -f "$LOCK" ]; then
    age=$(( $(date +%s) - $(stat -c %Y "$LOCK" 2>/dev/null || echo 0) ))
    if [ "$age" -ge "$LOCK_TTL" ]; then
        log "stale lock detected (age=${age}s, ttl=${LOCK_TTL}s) → removing"
        rm -f "$LOCK"
        # NO DB reset on stale lock - only heartbeat-based recovery
    fi
fi

# --- 3) heartbeat-based task recovery -------------------------------------
if [ -f "$DB" ]; then
    # Migrate legacy databases before recovery.
    if ! sqlite3 "$DB" "PRAGMA table_info(processed_comments);" 2>>"$LOG" | grep -q '|claimToken|'; then
        sqlite3 "$DB" "ALTER TABLE processed_comments ADD COLUMN claimToken TEXT;" 2>>"$LOG"
        log "migration: added claimToken column"
    fi
    if ! sqlite3 "$DB" "PRAGMA table_info(processed_comments);" 2>>"$LOG" | grep -q '|preExecutionFailures|'; then
        if sqlite3 "$DB" "ALTER TABLE processed_comments ADD COLUMN preExecutionFailures INTEGER NOT NULL DEFAULT 0;" 2>>"$LOG"; then
            log "migration: added preExecutionFailures column"
        else
            log "ERROR: could not add preExecutionFailures column; skipping task recovery"
            exit 1
        fi
    fi
    # Find tasks with stale heartbeat or expired lease. A live worker loop
    # is not sufficient: its heartbeat subprocess may have died silently.
    STUCK_TASKS="$(sqlite3 "$DB" "
        SELECT commentId, repository, issueNumber, attempts, heartbeatAt, leaseExpiresAt, workerPid, claimToken,
               COALESCE(agentStartedAt,''),
               COALESCE(preExecutionFailures,0),
               CASE
                 WHEN heartbeatAt IS NULL
                   OR datetime(heartbeatAt) < datetime('now', '-${HEARTBEAT_TIMEOUT} seconds')
                   OR leaseExpiresAt IS NULL
                   OR datetime(leaseExpiresAt) < datetime('now')
                 THEN 1 ELSE 0
               END AS lease_stale
        FROM processed_comments
        WHERE status='running';
    " 2>>"$LOG" || true)"
    if [ -n "$STUCK_TASKS" ]; then
        while IFS='|' read -r comment_id repo issue_num attempts heartbeat_at lease_at worker_pid claim_token agent_started_at pre_execution_failures lease_stale; do
            [ -n "$comment_id" ] || continue

            worker_alive=0
            if task_process_is_running "$worker_pid"; then
                worker_alive=1
            fi
            heartbeat_alive=0
            if task_heartbeat_is_alive "$comment_id" "$worker_pid"; then
                heartbeat_alive=1
            fi

            # A claim may briefly exist before agentStartedAt and its heartbeat
            # child are recorded. Do not recover that healthy pre-execution window.
            if [ "$lease_stale" = "0" ] && [ "$worker_alive" -eq 1 ] && { [ -z "$agent_started_at" ] || [ "$heartbeat_alive" -eq 1 ]; }; then
                continue
            fi

            log "RECOVERY: candidate $comment_id ($repo#$issue_num) (worker=$worker_pid alive=$worker_alive heartbeat_alive=$heartbeat_alive heartbeat=${heartbeat_at:-missing} lease=${lease_at:-missing} stale=$lease_stale attempts=$attempts)"

            watchdog_recover_stale_task \
                "$comment_id" "$repo" "$issue_num" "$attempts" \
                "$heartbeat_at" "$lease_at" "$worker_pid" "$claim_token" \
                "$agent_started_at" "$pre_execution_failures" || true
        done <<< "$STUCK_TASKS"
    fi
fi

log "watchdog completed — daemon $(cat "$PID_FILE" 2>/dev/null) alive"