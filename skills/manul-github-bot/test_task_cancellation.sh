#!/usr/bin/env bash
# End-to-end regression coverage for durable issue-scoped cancellation.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]:-$0}")" && pwd)"
TEST_DIR="$(mktemp -d)"
trap 'jobs -pr | xargs -r kill 2>/dev/null || true; rm -rf -- "$TEST_DIR"' EXIT

export MANUL_DIR="$TEST_DIR/manul"
export DB="$MANUL_DIR/state/manul.db"
mkdir -p "$MANUL_DIR/state" "$MANUL_DIR/logs" "$MANUL_DIR/state/tasks"

fail() { echo "FAIL: $*" >&2; exit 1; }
pass() { echo "PASS: $*"; }

sqlite3 "$DB" <<'SQL'
CREATE TABLE processed_comments (
  commentId TEXT PRIMARY KEY,
  repository TEXT NOT NULL,
  issueNumber INTEGER NOT NULL,
  status TEXT NOT NULL,
  processedAt TEXT,
  heartbeatAt TEXT,
  leaseExpiresAt TEXT,
  workerPid INTEGER,
  claimToken TEXT,
  agentStartedAt TEXT,
  nextAttemptAt TEXT
);
INSERT INTO processed_comments(commentId, repository, issueNumber, status, claimToken)
VALUES
 ('task-running', 'owner/repo', 190, 'running', 'claim-running'),
 ('task-queued', 'owner/repo', 190, 'queued', NULL),
 ('other-issue', 'owner/repo', 191, 'running', 'claim-other'),
 ('other-repo', 'other/repo', 190, 'running', 'claim-other-repo'),
 ('cancelled-launch', 'owner/repo', 192, 'cancelled', NULL);
SQL

# The runtime group is unique and unrelated work in a sibling group must stay up.
setsid bash -c 'exec sleep 60' >/dev/null 2>&1 &
runtime_pid=$!
setsid bash -c 'exec sleep 60' >/dev/null 2>&1 &
sibling_pid=$!
for _ in {1..50}; do
  ps -p "$runtime_pid" >/dev/null 2>&1 && ps -p "$sibling_pid" >/dev/null 2>&1 && break
  sleep 0.02
done
runtime_pgid="$(ps -o pgid= -p "$runtime_pid" | tr -d '[:space:]')"
runtime_started="$(ps -o lstart= -p "$runtime_pid" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
sibling_pgid="$(ps -o pgid= -p "$sibling_pid" | tr -d '[:space:]')"
[ "$runtime_pgid" = "$runtime_pid" ] || fail "runtime process was not isolated by setsid"
[ "$sibling_pgid" = "$sibling_pid" ] || fail "sibling process was not isolated by setsid"

runtime_file="$(MANUL_DIR="$MANUL_DIR" bash -c 'source "$1/manul-paths.sh"; manul_task_file_path "$MANUL_TASKS_DIR" task-running runtime.pid' _ "$SCRIPT_DIR")"
printf '%s|%s|%s\n' "$runtime_pid" "$runtime_pgid" "$runtime_started" > "$runtime_file"
chmod 600 "$runtime_file"

output="$(bash "$SCRIPT_DIR/manul-task-cancel.sh" \
  --db "$DB" --runtime-dir "$MANUL_DIR" --repo owner/repo --issue 190 \
  --comment-id 90001 --actor operator)"
echo "$output"
[ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE repository='owner/repo' AND issueNumber=190 AND status='cancelled';")" = "2" ] || fail "all active tasks on owner/repo#190 were not cancelled"
[ "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='other-issue';")" = "running" ] || fail "cancellation crossed into a different issue"
[ "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='other-repo';")" = "running" ] || fail "cancellation crossed into a different repository"
[ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_cancellations WHERE lower(repository)='owner/repo' AND issueNumber=190;")" = "1" ] || fail "durable cancellation tombstone was not persisted"
[ "$(sqlite3 "$DB" "SELECT status FROM manul_control_commands WHERE commentId='90001';")" = "accepted" ] || fail "control command was not recorded"

wait "$runtime_pid" 2>/dev/null || true
if ps -o stat= -p "$runtime_pid" 2>/dev/null | grep -qv '^[[:space:]]*Z'; then
  fail "cancelled runtime process is still running"
fi
kill -0 "$sibling_pid" 2>/dev/null || fail "cancellation killed an unrelated sibling process group"
pass "issue-scoped cancellation stops the matching runtime and preserves sibling work"

# The tombstone is enforced at the database boundary, including non-GitHub task
# producers and a poller racing with the cancellation command.
sqlite3 "$DB" <<'SQL'
INSERT INTO processed_comments(commentId, repository, issueNumber, status)
VALUES ('late-enqueue', 'owner/repo', 190, 'queued');
SQL
[ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE commentId='late-enqueue';")" = "0" ] || fail "cancelled issue accepted a late enqueue"
pass "cancellation tombstone prevents later task insertion"

# Replaying the same command is idempotent.
bash "$SCRIPT_DIR/manul-task-cancel.sh" \
  --db "$DB" --runtime-dir "$MANUL_DIR" --repo owner/repo --issue 190 \
  --comment-id 90001 --actor operator >/dev/null
[ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM task_cancellations WHERE lower(repository)='owner/repo' AND issueNumber=190;")" = "1" ] || fail "duplicate cancellation created a second tombstone"
[ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM manul_control_commands WHERE commentId='90001';")" = "1" ] || fail "duplicate control comment was not deduplicated"
pass "duplicate cancellation commands are idempotent"

# ProcessRunner is a second fence: even if cancellation lands between adapter
# invocations, a subsequent OpenCode/model subprocess is never launched.
marker="$TEST_DIR/should-not-exist"
set +e
runner_output="$(MANUL_TASK_ID=cancelled-launch MANUL_TASK_DB="$DB" MANUL_DIR="$MANUL_DIR" \
  bash -c '
    source "$1/manul-paths.sh"
    source "$1/process-runner.sh"
    ProcessRunner_TmpStdout="$3/runner.stdout"
    ProcessRunner_TmpStderr="$3/runner.stderr"
    ProcessRunner.run --idle-timeout 2 --cwd "$3" --pid-file "$3/runtime.pid" -- sh -c "touch $2"
  ' _ "$SCRIPT_DIR" "$marker" "$TEST_DIR" 2>&1)"
runner_rc=$?
set -e
[ "$runner_rc" -eq 130 ] || fail "ProcessRunner did not return cancellation exit code 130 (rc=$runner_rc output=$runner_output)"
[ ! -e "$marker" ] || fail "ProcessRunner launched a subprocess after cancellation"
pass "ProcessRunner refuses new subprocess launches after cancellation"

# Reproduce cancellation landing between ProcessRunner's first status check
# and publication of its task-scoped PID record. Either the cancel helper sees
# the newly published record, or ProcessRunner's post-registration check sees
# the tombstone and stops the group itself.
sqlite3 "$DB" "INSERT INTO processed_comments(commentId, repository, issueNumber, status) VALUES ('cancel-race', 'owner/repo', 193, 'running');"
race_pid_file="$(MANUL_DIR="$MANUL_DIR" bash -c 'source "$1/manul-paths.sh"; manul_task_file_path "$MANUL_TASKS_DIR" cancel-race runtime.pid' _ "$SCRIPT_DIR")"
(
  MANUL_TASK_ID=cancel-race MANUL_TASK_DB="$DB" MANUL_DIR="$MANUL_DIR" \
  bash -c '
    set -euo pipefail
    source "$1/manul-paths.sh"
    source "$1/process-runner.sh"
    ProcessRunner_TmpStdout="$3/cancel-race.stdout"
    ProcessRunner_TmpStderr="$3/cancel-race.stderr"
    ProcessRunner.run --idle-timeout 30 --pid-file "$2" --cwd "$3" -- sh -c "exec sleep 60"
  ' _ "$SCRIPT_DIR" "$race_pid_file" "$TEST_DIR"
) >"$TEST_DIR/cancel-race.result" 2>&1 &
race_runner_pid=$!
for _ in {1..100}; do
  [ -s "$race_pid_file" ] && break
  kill -0 "$race_runner_pid" 2>/dev/null || break
  sleep 0.02
done
[ -s "$race_pid_file" ] || fail "runtime PID record did not appear during cancellation race"
race_record="$(cat "$race_pid_file")"
race_leader="\${race_record%%|*}"
race_group="$(printf '%s' "$race_record" | cut -d'|' -f2)"
bash "$SCRIPT_DIR/manul-task-cancel.sh" \
  --db "$DB" --runtime-dir "$MANUL_DIR" --repo owner/repo --issue 193 \
  --comment-id 90002 --actor operator >/dev/null
set +e
wait "$race_runner_pid"
race_runner_rc=$?
set -e
[ "$(sqlite3 "$DB" "SELECT status FROM processed_comments WHERE commentId='cancel-race';")" = "cancelled" ] || fail "race cancellation tombstone was lost"
if ps -eo pgid=,stat= | awk -v target="$race_group" '$1 == target && $2 !~ /^[ZX]/ { found=1 } END { exit(found ? 0 : 1) }'; then
  fail "runtime group survived cancellation race (leader=$race_leader rc=$race_runner_rc)"
fi
[ ! -e "$race_pid_file" ] || fail "runtime PID record remained after race cancellation"
pass "cancel racing with ProcessRunner startup cannot leave a runtime group alive"

# Poller order is a safety invariant: cancellation handling must precede the
# closed/merged issue filters in the ordinary issue-comment loop.
poll_source="$(cat "$SCRIPT_DIR/poll.sh")"
control_pos="$(awk -v target='handle_task_cancel_control "$control_prompt"' 'index($0, target) { print NR; exit }' <<<"$poll_source")"
closed_pos="$(awk -v target='[ -n "${CLOSED_ISSUES[$issue]:-}" ]' 'index($0, target) { print NR; exit }' <<<"$poll_source")"
[ -n "$control_pos" ] && [ -n "$closed_pos" ] && [ "$control_pos" -lt "$closed_pos" ] || fail "poller processes cancel after closed issue filters"
pass "poller handles /manul cancel before closed/merged issue filters"

kill "$sibling_pid" 2>/dev/null || true
wait "$sibling_pid" 2>/dev/null || true
echo "=== Task cancellation tests passed ==="
