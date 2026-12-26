# Manul Local Task Interface

Local machine-readable CLI interface for submitting, observing, and controlling Manul tasks.

## Runtime location

The Manul runtime is read from:

```
${MANUL_DIR:-$HOME/.manul}
```

Therefore the default DB is:

```
~/.manul/state/manul.db
```

This filesystem location is **not** a behavioural contract. The runtime-isolation refactor intentionally moved Manul-owned state to `~/.manul` without requiring migration of old `~/.openclaw/manul` state.

## Submit a task

### `manul-submit.sh`

```bash
manul-submit.sh --repo OWNER/REPO --issue NUMBER --prompt "Task"
```

Options:

```
--repo REPO
--issue ISSUE
--comment URL
--prompt TEXT
--conversation ID
--parent TASK_ID
--agent AGENT
--json
```

The default agent argument is `main` in the current implementation.

JSON success output contains:

```json
{
  "commentId": "cli-...",
  "conversationId": "conv-...",
  "status": "queued",
  "repo": "owner/repo",
  "issue": 1
}
```

### Idempotency

Submissions use a base identity derived from:

```
repo + issue + comment URL + prompt
```

Duplicate submission claims are serialized in SQLite. A queued duplicate reuses the existing logical task rather than creating another execution.

## Status

### `manul-status.sh`

Human-readable text output converts UTC timestamps to the machine's local timezone.
The wide list labels the agent-start column `AGENT-STARTED (LOCAL)`; JSON output
continues to expose the original UTC timestamp unchanged.

```bash
manul-status.sh --status STATUS
manul-status.sh --task TASK_ID
manul-status.sh --list                 # compact, terminal-friendly list (default)
manul-status.sh --list --wide          # full diagnostic table
manul-status.sh --history
manul-status.sh --log --tail 200
```

Supported task-status filters include:

```
queued
running
blocked_user
completed
failed
stale
```

`--list` includes active tasks and recent terminal history. `--history` uses the longer configured retention window.

Example JSON shape:

```json
{
  "taskId": "cli-...",
  "conversationId": "conv-...",
  "status": "running",
  "repo": "owner/repo",
  "issue": 1,
  "attempts": 1
}
```

## Force-kill one task

### `manul --task-kill`

Immediately stop one queued or active task and permanently prevent it from
being retried or recovered:

```bash
manul --task-kill TASK_ID
manul --task-kill TASK_ID --reason "Operator stopped this run"
```

This command is immediate and does not ask for a second confirmation. It
atomically changes the task to terminal status `killed`, clears its claim,
heartbeat and lease, stops the owning consumer worker when it still owns this
task, and terminates the task's preflight/executor process trees (escalating
from TERM to KILL). Runner startup is serialized with the kill operation, so a
worker cannot start a new runner after the claim has been revoked. A database
guard prevents later status transitions from resurrecting a killed task.
Pending Todo result and terminal-comment outbox payloads are discarded;
already-delivered or already-in-flight external updates cannot be retracted. Workspace leases are
released after task-scoped process termination and verified OpenCode session inactivity. If the
session cannot be verified inactive, its workspace remains quarantined and periodic workspace
reconciliation releases it automatically once the server no longer reports that session. Child
tasks are not implicitly killed.

The lifecycle ledger records `TASK_KILLED`. The task remains visible in
`manul-status --history` and `manul-result` until normal terminal retention
or explicit removal. `task-recovery --retry` and stale recovery do not accept
killed tasks.

## Remove one task

### `manul --task-remove`

Preview a single task removal (the default is read-only):

```bash
manul --task-remove TASK_ID
```

To execute it:

```bash
manul --task-remove TASK_ID --execute
```

Execution requires typing the exact confirmation `DELETE TASK TASK_ID`. Before
changing the database, the command creates a SQLite backup and verifies its
integrity. It removes the task row and its Todo result-outbox payloads while
retaining the append-only `task_events` history (including the `TASK_PURGED`
event). Tasks with children are rejected. Only `completed`, `failed`, `stale`, and
`killed` tasks are removable; active states, especially `delivery_pending`, are
rejected so a pending Todo result is not silently discarded. This command does
not delete conversation mappings, workspace files, or external GitHub/Todo
records.

## Result

### `manul-result.sh`

```bash
manul-result.sh TASK_ID
manul-result.sh --json TASK_ID
```

This command returns results for terminal states:

```
completed
failed
killed
```

Detailed repository results such as changed files, commits, and PRs are also reflected in the GitHub result comment and structured result data when available.

## Wait

### `manul-wait.sh`

```bash
manul-wait.sh TASK_ID
manul-wait.sh --timeout 600 --json TASK_ID
manul-wait.sh --follow TASK_ID
```

Options include:

```
--timeout SECONDS
--interval SECONDS
--json
--follow
```

`blocked_user` is surfaced as a resumable waiting state. Answer on GitHub with:

```
/manul continue <answer>
```

## Conversation

### `manul-conversation.sh`

Provides local commands for:

- create;
- submit;
- status;
- result;
- review;
- fix;
- close;
- DB schema initialization.

Its state is persisted in the Manul SQLite database.

## Operator query

A synchronous, read-only operator question through the configured agent runtime.
It does not create a queue task, reserve a repository, post a GitHub comment,
or modify task state.

```bash
manul --prompt "What is the current status of the calculator E2E task?"
manul --prompt "Summarize the tasks you worked on during the last 24 hours"
manul --prompt "Diagnose the most recent task failure"
printf '%s' "What is currently running?" | manul --json
```

The CLI assembles a bounded, redacted SQLite/log snapshot before invoking
`AgentExecutionController`. The agent receives the snapshot in its prompt;
it is not given direct access to the database, logs, other workspaces, or
operator credentials. OpenCode operator queries inherit the full configured toolset, agents and MCP servers, just like repository-backed runs. Manul applies no mode-specific tool denylist.
discovery toolset (skill, read, glob, grep, list) so installed skills remain
accessible without shell or mutation capabilities. Other runtimes keep their
separately audited read-only policies. Codex currently fails closed because
its adapter does not yet expose a verified restricted profile.

Options: `--prompt TEXT` (or stdin), `--timeout SECONDS`,
and `--json`. The default timeout is 300 seconds.

## External orchestrator

### `manul-orchestrator.sh`

This is a higher-level state-machine wrapper around the local Manul task interface. Its own orchestration state is kept in `orchestrator.db` and is documented separately in `ORCHESTRATOR.md`.

## Reset and rebuild the queue

The default mode is preview-only. Inspect replayable unfinished tasks:

```bash
manul-queue-reset.sh --dry-run
manul-queue-reset.sh --execute
```

The normal mode asks for `RESET QUEUE`, creates a verified SQLite backup, removes replayable queued/failed/stale task records and matching trigger-message dedupe rows, then invokes `poll.sh` once. Running/completed/blocked/manual tasks, conversation mappings, workspace state, and the install baseline survive.

To preview a full reset:

```bash
manul-queue-reset.sh --all-tasks --dry-run
```

To leave Manul with an empty task/conversation database:

```bash
manul-queue-reset.sh --all-tasks --execute
```

The full reset requires the exact confirmation `DELETE ALL TASKS`. It stops Manul automation and the watchdog, terminates recorded detached executors after validating their process identity, waits for polling and task-dispatch locks, creates a verified backup, and clears all rows from `processed_comments`, `conversation_messages`, `conversation_links`, and `conversations`. Stale running/worker metadata no longer blocks the reset after automation has stopped and locks are acquired. **It does not poll afterward** and keeps automation stopped, leaving the task tables empty.

A one-time rediscovery is explicitly opt-in:

```bash
manul-queue-reset.sh --all-tasks --execute --poll-after
```

This invokes `poll.sh` once after the wipe but does not restart the daemon. The source baseline, configuration, workspace state, logs, and unrelated runtime state are preserved. Polling obeys the existing baseline and configured source filters. The verified backup retains the deleted task history. Use `start-manul-automation.sh start` when you are ready to start automation again.

## Manual task recovery

### `task-recovery.sh`

Typical manual commands:

```bash
task-recovery.sh --list-stuck
task-recovery.sh --reset TASK_ID
task-recovery.sh --mark-failed TASK_ID
task-recovery.sh --reset-all
task-recovery.sh --reset-all=running
task-recovery.sh --reset-all=failed
task-recovery.sh --retry TASK_ID
```

Manual recovery is for operator intervention. Normal stale recovery is handled by the daemon/watchdog mechanisms.

## Architecture

```
External caller
     |
     v
local CLI
     |
     v
SQLite manul.db
     |
     v
manul-daemon.sh
     |
     v
agent runtime
     |
     v
GitHub result / PR
```

## Testing

CLI-focused:

```bash
bash skills/manul-github-bot/test_manul_cli.sh
bash skills/manul-github-bot/test_task_kill.sh
```

Shared state/concurrency changes should additionally run the relevant concurrency and workflow tests.

## Optional browser control panel

The local GUI is an optional per-instance operator interface. It is not created
by the normal installer and has no effect until explicitly enabled:

    manul --install gui
    serval --install gui
    manul --uninstall gui

When enabled, it starts after the daemon has successfully started and stops
with the instance. The default instance listens at
http://127.0.0.1:8765; named instances use a deterministic separate port.
Set MANUL_GUI_PORT when installing to override the selected port.

The single Bash service uses OpenBSD Netcat (nc) for one HTTP request per
connection. It binds to 127.0.0.1 only and has no external assets. Netcat is
the only optional GUI dependency; the regular runtime installer does not check
for or install it.

The UI exposes a read-only task/monitor snapshot and these fixed operations:

| Route | Behavior |
|---|---|
| GET / | Serve the bundled control panel |
| GET /api/status | Read manul-status.sh --list --json, monitor list and daemon status |
| GET /api/monitors/{id} | Read one monitor through manul-monitor.sh show |
| POST /api/tasks/kill | Verify the task is currently killable, then delegate to manul-task-kill.sh |
| POST /api/restart | Detach a request to the normal start-manul-automation.sh restart lifecycle |

There is deliberately no generic command, shell, SQL or filesystem endpoint.
All POST requests require the exact loopback Origin and a private, mode-600
per-instance token delivered to the same-origin page. The task-kill route
accepts only queued/running/waiting/blocked/delivery-pending task states; the
existing Manul kill script remains authoritative for ownership, process-tree
termination and session quarantine. Restart is asynchronous because the
normal stop lifecycle also stops the GUI process. The panel warns that
restarting can interrupt active tasks.

The GUI reads monitor definitions and run history through manul-monitor;
it never opens or changes monitors.db directly. Uninstalling the GUI removes
only its optional symlink, enable marker and private token/port settings. Task
databases, monitor registry/workspaces, configuration and logs are preserved.

## Important boundary

Do not treat the current `~/.manul/state/manul.db` path as an external API contract.

The runtime-isolation refactor has moved the same logical Manul interface to a dedicated `~/.manul` runtime root. There is no fallback to the old OpenClaw-owned path.
