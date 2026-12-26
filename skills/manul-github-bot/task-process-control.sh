#!/usr/bin/env bash
# task-process-control.sh — shared, task-scoped process identity and cleanup.
#
# Both the daemon and periodic watchdog use this file so stale recovery and
# manual/task shutdown operate on the same executor process tree.

task_process_is_running() {
  local pid="$1"
  [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
  local process_state
  process_state="$(ps -o stat= -p "$pid" 2>/dev/null | awk 'NR == 1 { print $1 }')"
  [ -n "$process_state" ] && [[ "$process_state" != Z* ]]
}

# Print every live descendant of a PID from one process-table snapshot. This
# includes tools such as GNU timeout that put their own children into a
# different process group, which a group-only signal cannot terminate.
task_descendant_pids() {
  local root_pid="$1"
  ps -axo pid=,ppid= | awk -v root="$root_pid" '
    {
      pids[NR] = $1
      parents[$1] = $2
      total = NR
    }
    END {
      depth[root] = 0
      do {
        changed = 0
        for (i = 1; i <= total; i++) {
          pid = pids[i]
          parent = parents[pid]
          if (pid != root && (parent in depth) && !(pid in depth)) {
            depth[pid] = depth[parent] + 1
            if (depth[pid] > max_depth) max_depth = depth[pid]
            changed = 1
          }
        }
      } while (changed)

      # Emit from root toward leaves. Callers signal in reverse order so the
      # deepest descendants are stopped before their parents.
      for (level = 1; level <= max_depth; level++) {
        for (i = 1; i <= total; i++) {
          if (depth[pids[i]] == level) print pids[i]
        }
      }
    }'
}

# Find a task runner by its explicit context/PID-file arguments when a prior
# stop removed the PID marker before the isolated process had actually exited.
find_task_executor_pid() {
  local comment_id="$1"
  local expected_context="$(manul_task_file_path "$MANUL_STATE_DIR/tasks" "$comment_id" "ctx.json")"
  local expected_pid_file="$(manul_task_file_path "$MANUL_DIR" "$comment_id" "executor.pid")"
  local pid cmdline

  while read -r pid cmdline; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    [[ "$cmdline" == *agent-task-runner.sh*"$expected_context"*"$expected_pid_file"* ]] || continue
    printf '%s\n' "$pid"
    return 0
  done < <(ps -ww -axo pid=,command= 2>/dev/null)
  return 1
}

find_task_preflight_pid() {
  local comment_id="$1"
  local expected_context="$(manul_task_file_path "$MANUL_STATE_DIR/tasks" "$comment_id" "preflight-ctx.json")"
  local expected_pid_file="$(manul_task_file_path "$MANUL_DIR" "$comment_id" "preflight.pid")"
  local pid cmdline

  while read -r pid cmdline; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    [[ "$cmdline" == *agent-task-runner.sh*"$expected_context"*"$expected_pid_file"* ]] || continue
    printf '%s\n' "$pid"
    return 0
  done < <(ps -ww -axo pid=,command= 2>/dev/null)
  return 1
}
# Verify the heartbeat PID is the direct child started for this task's
# long-lived daemon worker. A stale/reused PID must never be mistaken for a
# healthy heartbeat.
task_heartbeat_is_alive() {
  local comment_id="$1"
  local worker_pid="$2"
  local pid_file heartbeat_pid heartbeat_state heartbeat_ppid heartbeat_args

  [[ "$worker_pid" =~ ^[1-9][0-9]*$ ]] || return 1
  pid_file="$(manul_task_file_path "$MANUL_DIR" "$comment_id" "heartbeat.pid")"
  [ -f "$pid_file" ] || return 1

  heartbeat_pid="$(cat "$pid_file" 2>/dev/null || true)"
  [[ "$heartbeat_pid" =~ ^[1-9][0-9]*$ ]] || return 1
  [ "$heartbeat_pid" != "$worker_pid" ] || return 1
  kill -0 "$heartbeat_pid" 2>/dev/null || return 1

  heartbeat_state="$(ps -o stat= -p "$heartbeat_pid" 2>/dev/null | awk 'NR == 1 { print $1 }')"
  [ -n "$heartbeat_state" ] && [[ "$heartbeat_state" != Z* ]] || return 1

  heartbeat_ppid="$(ps -o ppid= -p "$heartbeat_pid" 2>/dev/null | tr -d '[:space:]')"
  [ "$heartbeat_ppid" = "$worker_pid" ] || return 1

  heartbeat_args="$(ps -ww -o command= -p "$heartbeat_pid" 2>/dev/null || true)"
  [[ "$heartbeat_args" == *manul-daemon.sh* && "$heartbeat_args" == *loop* ]]
}

# Stop only the heartbeat process proven to belong to this exact claim.
# If the worker already exited, the heartbeat is orphaned and will observe the
# cleared/changed DB claim on its next iteration; do not risk killing a reused
# PID or another task's generic Manul loop process.
terminate_task_heartbeat_for_claim() {
  local comment_id="$1"
  local worker_pid="$2"
  local pid_file heartbeat_pid heartbeat_ppid heartbeat_args
  local descendants=() process_pid wait_attempt alive forced=0

  pid_file="$(manul_task_file_path "$MANUL_DIR" "$comment_id" "heartbeat.pid")"
  [ -f "$pid_file" ] || return 0
  heartbeat_pid="$(cat "$pid_file" 2>/dev/null || true)"
  if ! [[ "$heartbeat_pid" =~ ^[1-9][0-9]*$ ]] || ! task_process_is_running "$heartbeat_pid"; then
    rm -f "$pid_file" 2>/dev/null || true
    return 0
  fi

  heartbeat_ppid="$(ps -o ppid= -p "$heartbeat_pid" 2>/dev/null | tr -d '[:space:]')"
  heartbeat_args="$(ps -ww -o command= -p "$heartbeat_pid" 2>/dev/null || true)"
  if [ "$heartbeat_ppid" != "$worker_pid" ] ||
     [[ "$heartbeat_args" != *manul-daemon.sh* ]] ||
     [[ "$heartbeat_args" != *loop* ]]; then
    log "WARN: refusing to terminate heartbeat PID $heartbeat_pid for task $comment_id (expected parent=$worker_pid actual_parent=${heartbeat_ppid:-missing}); claim transition will make it exit normally"
    return 1
  fi

  mapfile -t descendants < <(task_descendant_pids "$heartbeat_pid")
  log "terminating heartbeat process tree for $comment_id (pid=$heartbeat_pid descendants=${#descendants[@]})"
  for ((wait_attempt=${#descendants[@]} - 1; wait_attempt >= 0; wait_attempt--)); do
    kill -TERM "${descendants[$wait_attempt]}" 2>/dev/null || true
  done
  kill -TERM "$heartbeat_pid" 2>/dev/null || true

  alive=1
  for ((wait_attempt=0; wait_attempt<20; wait_attempt++)); do
    alive=0
    for process_pid in "${descendants[@]}" "$heartbeat_pid"; do
      if task_process_is_running "$process_pid"; then
        alive=1
        break
      fi
    done
    [ "$alive" -eq 0 ] && break
    sleep 0.1
  done

  if [ "$alive" -eq 1 ]; then
    forced=1
    log "WARN: heartbeat tree for $comment_id did not stop after TERM; sending KILL"
    for ((wait_attempt=${#descendants[@]} - 1; wait_attempt >= 0; wait_attempt--)); do
      process_pid="${descendants[$wait_attempt]}"
      task_process_is_running "$process_pid" && kill -KILL "$process_pid" 2>/dev/null || true
    done
    kill -KILL "$heartbeat_pid" 2>/dev/null || true
  fi

  rm -f "$pid_file" 2>/dev/null || true
  if declare -F lc_log >/dev/null 2>&1; then
    lc_log "HEARTBEAT_REAPED" "task=$comment_id pid=$heartbeat_pid descendants=${#descendants[@]} forced=$forced"
  fi
}
terminate_task_executor() {
  local comment_id="$1"
  local pid_file="$(manul_task_file_path "$MANUL_DIR" "$comment_id" "executor.pid")"
  local executor_pid="" executor_args="" executor_pgid=""
  local descendants=() process_pid wait_attempt alive forced=0

  if [ -f "$pid_file" ]; then
    executor_pid="$(cat "$pid_file" 2>/dev/null || true)"
  fi

  # Older stop paths removed PID files even though setsid-created executors
  # survived. Recover the root PID from its task-specific command line.
  if ! [[ "$executor_pid" =~ ^[0-9]+$ ]] || ! kill -0 "$executor_pid" 2>/dev/null; then
    executor_pid="$(find_task_executor_pid "$comment_id" 2>/dev/null || true)"
  fi

  if [[ "$executor_pid" =~ ^[0-9]+$ ]] && [ "$executor_pid" -gt 0 ] && kill -0 "$executor_pid" 2>/dev/null; then
    executor_args="$(ps -o args= -p "$executor_pid" 2>/dev/null || true)"
    # A PID file can outlive its process and the OS can reuse the numeric PID.
    # Never signal a process unless it still identifies the expected task runner.
    if [[ "$executor_args" != *agent-task-runner.sh* || "$executor_args" != *"$pid_file"* ]]; then
      local discovered_pid
      discovered_pid="$(find_task_executor_pid "$comment_id" 2>/dev/null || true)"
      if [[ "$discovered_pid" =~ ^[0-9]+$ ]] && [ "$discovered_pid" -gt 0 ] && kill -0 "$discovered_pid" 2>/dev/null; then
        executor_pid="$discovered_pid"
        executor_args="$(ps -o args= -p "$executor_pid" 2>/dev/null || true)"
      fi
    fi

    if [[ "$executor_args" == *agent-task-runner.sh* && "$executor_args" == *"$pid_file"* ]]; then
      executor_pgid="$(ps -o pgid= -p "$executor_pid" 2>/dev/null | tr -d '[:space:]')"
      mapfile -t descendants < <(task_descendant_pids "$executor_pid")
      log "terminating task executor tree for $comment_id (pid=$executor_pid descendants=${#descendants[@]})"

      # Signal descendants before their parents so a child that created a new
      # session (e.g. timeout -> opencode) cannot survive when its parent exits.
      for ((wait_attempt=${#descendants[@]} - 1; wait_attempt >= 0; wait_attempt--)); do
        kill -TERM "${descendants[$wait_attempt]}" 2>/dev/null || true
      done
      if [[ "$executor_pgid" =~ ^[0-9]+$ ]] && [ "$executor_pgid" -eq "$executor_pid" ]; then
        kill -TERM -- "-$executor_pgid" 2>/dev/null || true
      fi
      kill -TERM "$executor_pid" 2>/dev/null || true

      alive=1
      for ((wait_attempt=0; wait_attempt<30; wait_attempt++)); do
        alive=0
        for process_pid in "${descendants[@]}" "$executor_pid"; do
          if task_process_is_running "$process_pid"; then
            alive=1
            break
          fi
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.1
      done

      if [ "$alive" -eq 1 ]; then
        forced=1
        log "WARN: task executor tree for $comment_id did not stop after TERM; sending KILL"
        for ((wait_attempt=${#descendants[@]} - 1; wait_attempt >= 0; wait_attempt--)); do
          process_pid="${descendants[$wait_attempt]}"
          task_process_is_running "$process_pid" && kill -KILL "$process_pid" 2>/dev/null || true
        done
        if [[ "$executor_pgid" =~ ^[0-9]+$ ]] && [ "$executor_pgid" -eq "$executor_pid" ]; then
          kill -KILL -- "-$executor_pgid" 2>/dev/null || true
        fi
        kill -KILL "$executor_pid" 2>/dev/null || true
      fi
      if declare -F lc_log >/dev/null 2>&1; then
        lc_log "EXECUTOR_KILLED" "task=$comment_id pid=$executor_pid descendants=${#descendants[@]} forced=$forced"
      fi
    else
      log "WARN: refusing to terminate PID $executor_pid for task $comment_id because it no longer matches the task runner"
    fi
  fi

  rm -f "$pid_file" 2>/dev/null || true
}

terminate_task_preflight() {
  local comment_id="$1"
  local pid_file="$(manul_task_file_path "$MANUL_DIR" "$comment_id" "preflight.pid")"
  local preflight_pid="" preflight_args="" preflight_pgid=""
  local descendants=() process_pid wait_attempt alive forced=0

  if [ -f "$pid_file" ]; then
    preflight_pid="$(cat "$pid_file" 2>/dev/null || true)"
  fi

  # Older stop paths removed PID files even though setsid-created preflights
  # survived. Recover the root PID from its task-specific command line.
  if ! [[ "$preflight_pid" =~ ^[0-9]+$ ]] || ! kill -0 "$preflight_pid" 2>/dev/null; then
    preflight_pid="$(find_task_preflight_pid "$comment_id" 2>/dev/null || true)"
  fi

  if [[ "$preflight_pid" =~ ^[0-9]+$ ]] && [ "$preflight_pid" -gt 0 ] && kill -0 "$preflight_pid" 2>/dev/null; then
    preflight_args="$(ps -o args= -p "$preflight_pid" 2>/dev/null || true)"
    # A PID file can outlive its process and the OS can reuse the numeric PID.
    # Never signal a process unless it still identifies the expected task runner.
    if [[ "$preflight_args" != *agent-task-runner.sh* || "$preflight_args" != *"$pid_file"* ]]; then
      local discovered_pid
      discovered_pid="$(find_task_preflight_pid "$comment_id" 2>/dev/null || true)"
      if [[ "$discovered_pid" =~ ^[0-9]+$ ]] && [ "$discovered_pid" -gt 0 ] && kill -0 "$discovered_pid" 2>/dev/null; then
        preflight_pid="$discovered_pid"
        preflight_args="$(ps -o args= -p "$preflight_pid" 2>/dev/null || true)"
      fi
    fi

    if [[ "$preflight_args" == *agent-task-runner.sh* && "$preflight_args" == *"$pid_file"* ]]; then
      preflight_pgid="$(ps -o pgid= -p "$preflight_pid" 2>/dev/null | tr -d '[:space:]')"
      mapfile -t descendants < <(task_descendant_pids "$preflight_pid")
      log "terminating task preflight runner tree for $comment_id (pid=$preflight_pid descendants=${#descendants[@]})"

      # Signal descendants before their parents so a child that created a new
      # session (e.g. timeout -> opencode) cannot survive when its parent exits.
      for ((wait_attempt=${#descendants[@]} - 1; wait_attempt >= 0; wait_attempt--)); do
        kill -TERM "${descendants[$wait_attempt]}" 2>/dev/null || true
      done
      if [[ "$preflight_pgid" =~ ^[0-9]+$ ]] && [ "$preflight_pgid" -eq "$preflight_pid" ]; then
        kill -TERM -- "-$preflight_pgid" 2>/dev/null || true
      fi
      kill -TERM "$preflight_pid" 2>/dev/null || true

      alive=1
      for ((wait_attempt=0; wait_attempt<30; wait_attempt++)); do
        alive=0
        for process_pid in "${descendants[@]}" "$preflight_pid"; do
          if task_process_is_running "$process_pid"; then
            alive=1
            break
          fi
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.1
      done

      if [ "$alive" -eq 1 ]; then
        forced=1
        log "WARN: task preflight runner tree for $comment_id did not stop after TERM; sending KILL"
        for ((wait_attempt=${#descendants[@]} - 1; wait_attempt >= 0; wait_attempt--)); do
          process_pid="${descendants[$wait_attempt]}"
          task_process_is_running "$process_pid" && kill -KILL "$process_pid" 2>/dev/null || true
        done
        if [[ "$preflight_pgid" =~ ^[0-9]+$ ]] && [ "$preflight_pgid" -eq "$preflight_pid" ]; then
          kill -KILL -- "-$preflight_pgid" 2>/dev/null || true
        fi
        kill -KILL "$preflight_pid" 2>/dev/null || true
      fi
      if declare -F lc_log >/dev/null 2>&1; then
        lc_log "PREFLIGHT_KILLED" "task=$comment_id pid=$preflight_pid descendants=${#descendants[@]} forced=$forced"
      fi
    else
      log "WARN: refusing to terminate PID $preflight_pid for task $comment_id because it no longer matches the task runner"
    fi
  fi

  rm -f "$pid_file" 2>/dev/null || true
}


# Serialize task runner startup with force-kill. The lock is short-lived and
# never spans the runtime execution itself.
task_control_lock_path() {
  local task_id="$1"
  local file_key
  file_key="$(manul_task_file_key "$task_id")"
  printf "%s/task-control-%s.flock" "$MANUL_LOCKS_DIR" "$file_key"
}

task_control_lock_acquire() {
  local task_id="$1"
  local lock_path
  mkdir -p "$MANUL_LOCKS_DIR" || return 1
  lock_path="$(task_control_lock_path "$task_id")"
  exec 218> "$lock_path" || return 1
  if ! flock 218; then
    exec 218>&-
    return 1
  fi
  TASK_CONTROL_LOCK_HELD=true
}

# Non-blocking variant for background reconciliation. A task kill owns this
# lock until its worker/executor cleanup is complete, so callers must skip
# rather than wait behind an operator command in a dispatch/GC cycle.
task_control_lock_try_acquire() {
  local task_id="$1"
  local lock_path
  # Do not replace FD 218 when this shell already owns a task-control lock.
  [ "${TASK_CONTROL_LOCK_HELD:-false}" != "true" ] || return 1
  mkdir -p "$MANUL_LOCKS_DIR" || return 1
  lock_path="$(task_control_lock_path "$task_id")"
  exec 218> "$lock_path" || return 1
  if ! flock -n 218; then
    exec 218>&-
    return 1
  fi
  TASK_CONTROL_LOCK_HELD=true
}

task_control_lock_release() {
  [ "${TASK_CONTROL_LOCK_HELD:-false}" = "true" ] || return 0
  flock -u 218 2>/dev/null || true
  exec 218>&- 2>/dev/null || true
  TASK_CONTROL_LOCK_HELD=false
}

task_claim_is_current() {
  local db="$1" task_id="$2" claim_token="$3" worker_pid="$4"
  [[ -s "$db" && -n "$task_id" && -n "$claim_token" && "$worker_pid" =~ ^[1-9][0-9]*$ ]] || return 1
  local safe_task_id safe_claim_token
  safe_task_id="$(printf '%s' "$task_id" | sed "s/'/''/g")"
  safe_claim_token="$(printf '%s' "$claim_token" | sed "s/'/''/g")"
  [ "$(sqlite3 -readonly "$db" "SELECT 1 FROM processed_comments WHERE commentId='$safe_task_id' AND status='running' AND claimToken='$safe_claim_token' AND workerPid=$worker_pid LIMIT 1;" 2>/dev/null)" = "1" ]
}

# Start a runner only while the exact DB claim remains active. The parent PID
# is written before releasing the task lock; the runner replaces it with its
# own PID immediately after process startup.
task_launch_runner() {
  local db="$1" task_id="$2" claim_token="$3" worker_pid="$4"
  local runner_script="$5" context_file="$6" pid_file="$7"
  local result_file="$8" stderr_file="$9"
  task_control_lock_acquire "$task_id" || return 1
  if ! task_claim_is_current "$db" "$task_id" "$claim_token" "$worker_pid"; then
    task_control_lock_release
    return 2
  fi
  rm -f "$pid_file"
  setsid --wait "$runner_script" "$context_file" "$pid_file" 210>&- 218>&- >"$result_file" 2>>"$stderr_file" &
  TASK_RUNNER_LAUNCH_PID=$!
  if ! printf "%s\n" "$TASK_RUNNER_LAUNCH_PID" > "$pid_file"; then
    kill -TERM -- "-$TASK_RUNNER_LAUNCH_PID" 2>/dev/null || kill -TERM "$TASK_RUNNER_LAUNCH_PID" 2>/dev/null || true
    task_control_lock_release
    return 1
  fi
  task_control_lock_release
  return 0
}

task_worker_marker_path() {
  printf "%s/worker-%s.task" "$MANUL_STATE_DIR" "$1"
}

task_worker_owns_task() {
  local worker_pid="$1" task_id="$2"
  local marker
  [[ "$worker_pid" =~ ^[1-9][0-9]*$ && -n "$task_id" ]] || return 1
  marker="$(task_worker_marker_path "$worker_pid")"
  [ -f "$marker" ] && [ "$(cat "$marker" 2>/dev/null || true)" = "$task_id" ]
}

task_worker_marker_clear_if_released() {
  local db="$1" worker_pid="$2"
  local marker task_id safe_task_id state
  marker="$(task_worker_marker_path "$worker_pid")"
  [ -f "$marker" ] || return 0
  task_id="$(cat "$marker" 2>/dev/null || true)"
  [ -n "$task_id" ] || { rm -f "$marker"; return 0; }
  safe_task_id="$(printf '%s' "$task_id" | sed "s/'/''/g")"
  state="$(sqlite3 -readonly "$db" "SELECT status || '|' || COALESCE(workerPid,0) FROM processed_comments WHERE commentId='$safe_task_id' LIMIT 1;" 2>/dev/null || true)"
  [ "$state" = "running|$worker_pid" ] || rm -f "$marker"
}

# Stop a consumer only while a task marker or the task's exact heartbeat still
# proves ownership. A PID reused by another consumer/task is never signalled.
terminate_task_worker_for_task() {
  local worker_pid="$1" task_id="$2"
  local worker_args worker_pgid
  local descendants=() process_pid attempt alive=0 marker marker_task_id
  [[ "$worker_pid" =~ ^[1-9][0-9]*$ ]] || return 0
  marker="$(task_worker_marker_path "$worker_pid")"
  if [ -f "$marker" ]; then
    marker_task_id="$(cat "$marker" 2>/dev/null || true)"
    if [ "$marker_task_id" != "$task_id" ]; then
      log "worker stop skipped for task $task_id: worker $worker_pid is marked as executing another task (${marker_task_id:-unknown})"
      return 0
    fi
  elif ! task_heartbeat_is_alive "$task_id" "$worker_pid"; then
    log "worker stop skipped for task $task_id: worker $worker_pid is no longer proven to own this task"
    return 0
  fi
  if ! task_process_is_running "$worker_pid"; then
    rm -f "$(task_worker_marker_path "$worker_pid")"
    return 0
  fi
  worker_args="$(ps -ww -o command= -p "$worker_pid" 2>/dev/null || true)"
  if [[ "$worker_args" != *manul-daemon.sh* || "$worker_args" != *loop* || "$worker_args" != *--worker=* ]]; then
    log "WARN: refusing to terminate PID $worker_pid for task $task_id because it is not a Manul consumer worker"
    return 1
  fi
  worker_pgid="$(ps -o pgid= -p "$worker_pid" 2>/dev/null | tr -d "[:space:]")"
  mapfile -t descendants < <(task_descendant_pids "$worker_pid")
  log "terminating consumer worker for $task_id (pid=$worker_pid descendants=${#descendants[@]})"
  for ((attempt=${#descendants[@]} - 1; attempt >= 0; attempt--)); do
    kill -TERM "${descendants[$attempt]}" 2>/dev/null || true
  done
  if [[ "$worker_pgid" =~ ^[0-9]+$ ]] && [ "$worker_pgid" = "$worker_pid" ]; then
    kill -TERM -- "-$worker_pgid" 2>/dev/null || true
  fi
  kill -TERM "$worker_pid" 2>/dev/null || true
  for ((attempt=0; attempt<30; attempt++)); do
    alive=0
    for process_pid in "${descendants[@]}" "$worker_pid"; do
      task_process_is_running "$process_pid" && { alive=1; break; }
    done
    [ "$alive" -eq 0 ] && break
    sleep 0.1
  done
  if [ "$alive" -eq 1 ]; then
    log "WARN: worker for task $task_id did not stop after TERM; sending KILL"
    for ((attempt=${#descendants[@]} - 1; attempt >= 0; attempt--)); do
      process_pid="${descendants[$attempt]}"
      task_process_is_running "$process_pid" && kill -KILL "$process_pid" 2>/dev/null || true
    done
    if [[ "$worker_pgid" =~ ^[0-9]+$ ]] && [ "$worker_pgid" = "$worker_pid" ]; then
      kill -KILL -- "-$worker_pgid" 2>/dev/null || true
    fi
    kill -KILL "$worker_pid" 2>/dev/null || true
  fi
  rm -f "$(task_worker_marker_path "$worker_pid")"
  if task_process_is_running "$worker_pid"; then
    log "ERROR: worker $worker_pid for task $task_id remains alive after TERM/KILL"
    return 1
  fi
  if declare -F lc_log >/dev/null 2>&1; then
    lc_log "WORKER_KILLED" "task=$task_id pid=$worker_pid descendants=${#descendants[@]}"
  fi
  return 0
}
