# Manul Architecture

## Purpose

Manul is a GitHub task orchestrator. GitHub comments create tasks; Manul persists task state, prepares isolated repository workspaces, invokes an agent runtime, verifies the result, and delivers the result through GitHub. Compatible `/manul` comments from the same Issue/PR discovered in one poll cycle share one queue entry; the original source messages remain separate in conversation history, and the agent chooses how to organize the requests into an execution plan.

This document describes the current runtime architecture. The runtime-isolation refactor has landed, so the "approved target architecture" is no longer a plan — it is the implementation.

## Current runtime layout

```
GitHub
  |
  +--> poll.sh / GitHub control scripts
            |
            v
        SQLite manul.db
            |
            v
       manul-daemon.sh
            |
            +--> workspace-manager.sh
            |
            +--> AgentExecutionController
                    |
                    v
               AgentExecutor
                 /        \
                v          v
        OpenClawAdapter  OpenCodeAdapter  CodexAdapter  ClaudeCodeAdapter
                ^          ^
                |          |
       one configured runtime for all tasks
       (automation.agentRuntime)
```

The daemon is runtime-neutral: it reaches the runtime only through AgentExecutionController → AgentExecutor → exactly one backend adapter. The single automation.agentRuntime setting (default openclaw) selects that backend for every task, whether or not a canonical role is explicit. Role selection changes how the chosen adapter applies the role: OpenCode uses its native --agent <role> option only when the native agent exists; otherwise it preserves default_agent or the built-in build agent. OpenClaw, Codex, and Claude Code prepend canonical role instructions when the role file is available, and otherwise use backend defaults. OpenClaw uses its configured main entry point; it does not treat canonical role names as OpenClaw config-agent IDs.

### Current source/runtime split

Canonical source:

`~/.manul-repo/skills/manul-github-bot/`

Default runtime:

`~/.manul/`

Named runtimes:

`~/.<instance>/` (for example `~/.serval/` and `~/.lion/`)

The installer deploys runtime scripts as symlinks from the one canonical skill
directory. Each runtime owns its own config, environment file, SQLite state,
logs, locks, tasks, repository locks, workspaces and watchdog entry. Named
runtimes are registered by a `.manul-instance` ownership marker. The shared
source is never copied or cloned per instance.

The runtime path is selected through `MANUL_RUNTIME_DIR`/`MANUL_DIR`, while
`MANUL_INSTANCE_NAME` determines the default instance namespace. The normal
`manul` entrypoint selects `~/.manul`; generated `<instance>` shell
entrypoints select their corresponding runtime. The config key
`automation.agentRuntime` still selects the one agent backend within each
instance. There is no OPENCLAW_MANUL_DIR alias and no fallback to
~/.openclaw/manul.

### Current runtime ownership

Each instance independently treats these as its runtime data under `MANUL_DIR`:

- `config.json`
- `manul.db`
- `state/monitors.db`
- `monitors/<id>/monitor.json` and monitor-owned workspace/log/run data
- logs
- lock files
- task/prompt/output artifacts
- repository locks
- workspace pool/worktrees
- runtime script links

OpenClaw configuration/state remains outside that ownership boundary.


## Task source plane

Manul separates the root task source from development artifacts such as pull requests and review threads.

Provider connections and enablement live in `.taskSources[]`; disabled entries are ignored and enabled entries are polled independently. Each registered instance projects its own trigger (for example `/serval`) into GitHub Issues and Todo providers, so pollers sharing the same repositories do not consume one another's commands. The top-level `.repositories` array is the sole configured repository inventory used by GitHub Issues discovery and Todo repository routing. Provider entries cannot override it:

```text
Task sources
  +--> GitHub Issues
  +--> Jira Tasks
  +--> TodoLocalMCPAdapter (Todo Desktop)
  +--> TodoRemoteMCPAdapter (Fiteo backend)
          |
          v
   provider-specific filter
          |
          v
   normalized root task
          |
          v
      SQLite queue
```

A pull request is never a root task source. A GitHub Issue or Jira task may have one or more PRs attached as implementation context. This distinction is persisted as `taskSourceType` + `taskSourceId` on queued tasks.

Todo sources have two explicit execution variants. A clear informational
question with no repository target is queued as `execution.kind=answer` and
`action=ANSWER`. It uses the validated, disposable
`MANUL_WORKSPACE/operator-query/oq-*` workspace. Normal one-shot operator
queries inherit the operator-configured OpenCode tools, agents and MCP servers.
A separate `manul-query.sh --analysis-only` mode is reserved for automated
feedback-report investigation: its task-local overlay disables every tool and
MCP server, skips runtime context collection, and analyzes only the supplied
sanitized report. This special mode is not used for ordinary operator queries.
Manul injects the current Europe/Warsaw date/time for Todo answer tasks,
persists the non-empty answer as a verified Todo child, and marks the whole
tree done only after that read-back succeeds.

Implementation and repository-investigation tasks use
`execution.kind=repository` and a normal leased repository workspace. Their
repository target set may contain one or more allowlisted repositories. For
Todo tasks, intake first decides whether the request needs a repository at all.
Clear informational/conversational questions are routed directly to the
read-only answer execution before repository-name or catalog-alias matching, so
mentioning the agent name "Manul" cannot accidentally select a project alias.
Explicit GitHub URLs, `owner/repo` references, configured `repo <name>`
targets, Team actions, and implementation/investigation/verification/delivery
requests remain repository-scoped and must pass the global allowlist. The
intake path then keeps deterministic URL/full-name/slug/alias matching as a
fast path. If a nickname is not present in the catalog, or the task contains
multiple plausible repository references, Manul invokes a one-shot
`repository_resolver` intake through the normal AgentExecutionController ->
AgentExecutor -> OpenCodeAdapter boundary before starting any coding agent.
It uses the configured default OpenCode agent/model (no dedicated resolver
role or agent-discovery preflight). The prompt limits it to inferring exact
allowlisted repository names from supplied evidence; Manul validates the
structured output before routing. The resolver receives the complete task tree
(or Jira issue summary and description), the filtered global allowlist, project
catalog, and installed skill contents from the canonical
`~/.agents/skills` tree. It has a disposable `operator-query/oq-*` workspace,
an OpenCode overlay that preserves the operator's configured tools, agents, MCP servers and model/provider config,
and the normal process/timeout controls. Manul validates every returned
`owner/repo` against the unchanged global allowlist and every returned skill
against the installed skill inventory.

A single target follows the normal checkout/branch/PR path. Two or more write
targets automatically use the Team workflow: the parent task owns the first
ordered target in its primary checkout and delivers its own PR; one independent
top-level child task is created for every remaining target, each with its own
workspace, branch and PR. The parent coordinates dependencies and verifies all
child deliveries. Repositories mentioned only as dependencies or read-only
context are not expanded into child work.
If resolution remains ambiguous, the resolver is unavailable, or any selected
target is outside the allowlist, Manul creates and verifies an OPEN routing
child rather than guessing or downgrading the task to an answer. There is no
Todo `report_only` mode. During execution, missing required input is captured
in an OPEN child task, and terminal failures are published as OPEN children
with their stage and redacted reason. Generated feedback children carry
digest-bound markers; only an unchanged verified marker is excluded from the
source fingerprint so edits by the user produce a new source version. A
repository-backed root is marked done only after normal repository delivery
has been verified.

The shared Todo MCP transport and local endpoint resolver are owned by
globalskills/aicode and passed to Manul through exported environment paths.
Manul does not carry duplicate client/resolver implementations; if the shared
helper is absent, optional Todo source polling is skipped without preventing
GitHub Issues or other source providers from running. Caracal remains an
operator-owned OpenCode MCP: when its static config entry is enabled, the
OpenCode adapter refreshes the provider environment per task and checks
connectivity before model startup. If the provider cannot be prepared or
OpenCode reports Caracal as disconnected, the adapter disables only Caracal
in the temporary task overlay, clears its credentials from the agent process
and continues without that optional MCP. It never persists secrets or mutates
the operator config. Manul does not install Node/npm packages or the retired Fiteo
task-creation plugin. OpenCode task settings are delivered via a temporary
OPENCODE_CONFIG_CONTENT overlay while operator JSON/JSONC files remain
untouched. Every non-analysis invocation exposes individual installed
`~/.agents/skills/<skill-id>/**` directories to OpenCode as read-only
references: only installed skill IDs are allowed through the native `skill`
action, supporting files can be read within that skill directory, and
edits/shell access targeting skill files are denied. No other `~/.agents/**`
or OpenCode configuration path is exposed; explicit operator-denials within a
skill subtree are preserved. Feedback analysis continues to disable all tools
and MCP servers. Model and provider selection remain entirely operator-owned
and site-specific: Manul neither chooses a model/provider nor adds `model` or
`provider` fields to its overlay or a model flag to the OpenCode CLI. The
operator may use LiteLLM, OpenCode Go, Ollama, or another configured backend;
Manul's temporary layer must preserve whichever model/provider the effective
OpenCode configuration selects.

The top-level `.repositories` array is authoritative both with and without explicit `.taskSources`. The installer removes legacy top-level `repositoryAllowlist` and nested `.taskSources[].repositories` duplicates without merging them into the global list.
## Task execution plane

```
queued
  |
  v
running
  |
  +--> completed
  |
  +--> killed (terminal; never retried or recovered)
  |
  +--> failed
  |
  +--> blocked_user
  |
  +--> stale / requeued
```

The daemon claims queued tasks, assigns worker ownership, starts a heartbeat, executes the agent, verifies the execution result, and performs terminal state transitions.

The operator can force-kill a queued or active task with `manul --task-kill TASK_ID`.
The kill path atomically revokes the SQLite claim and lease, serializes against
preflight/executor startup with a task-scoped lock, and terminates the owning
worker and detached runner process trees. For OpenCode it also discovers the
current attempt's session ID from task-scoped JSONL (or the persisted
continuation pointer), calls the shared service's session.interrupt API, and
verifies that the exact session is absent from /api/session/active. If the
service cannot confirm inactivity, Manul records TASK_KILL_UNCONFIRMED and
prints an explicit warning rather than claiming the server-owned turn stopped.
Its workspace remains BUSY and is not returned to the pool until an operator
verifies that the orphaned session has stopped. Pending result-delivery outbox
records are cancelled. A database trigger makes `killed` terminal: retry, watchdog and worker
finalization paths cannot move it back to a runnable state. The append-only
event ledger records `TASK_KILLED`; killed rows are retained with other terminal
tasks. Child tasks are independent and are not implicitly killed.

SQLite is the authoritative task state. Files such as logs, PID markers and transient execution output are operational artifacts, not alternative sources of truth.

### Task lifecycle event history

`processed_comments` stores the current task snapshot and remains the authoritative source
for scheduling and lease ownership. The companion `task_events` table is an append-only
lifecycle ledger. SQLite triggers capture task insertion, status transitions, attempt-counter
changes and deletion/purge events regardless of whether the writer is the daemon, poller,
recovery, retry or an operator command.

The ledger stores task identity, repository/conversation linkage, transition, event time,
attempt count and source metadata. It deliberately does not store worker claim tokens or
credentials. Event rows cannot be updated in place; retention cleanup may delete expired
history. Terminal task rows retain the existing `retention.historyDays` policy (14 days by
default), while task events use the independent `retention.eventDays` policy (90 days by
default). Events for active tasks are retained until those tasks are no longer active.

When the ledger is installed on an existing database, each current task receives one
`TASK_HISTORY_BASELINE` snapshot. This is the state observed at migration time, not a
reconstruction of transitions that occurred before the ledger existed. The post-update
`manul-status --feedback` report combines this history with the current task snapshot and
runtime logs, and reports the baseline limitation explicitly.

### Runtime session continuity

The runtime adapter owns the mechanics of invoking and resuming its session.
Manul persists only the session ID pointer in `processed_comments.session_id`
so a queued retry can resume the exact runtime conversation. That pointer is
retained only when the active claim returns `NEEDS_CONTINUATION` with a
non-empty session ID; every other outcome clears it. Updates are scoped to the
current running task and claim token, so an expired worker cannot alter a
newer attempt's session state. Clearing the pointer does not release or delete
the task's workspace/context mapping.

This automatic runtime continuation is distinct from `/manul continue <answer>`,
which resumes a task blocked on user input (`blocked_user`).

## Reliability plane

```
manul-daemon
  |
  +--> per-task heartbeat
  +--> lease expiry
  +--> startup stale-task recovery
  |
  +--> watchdog (periodic liveness/recovery)
```

The daemon performs a stale-task recovery pass when its loop starts. The watchdog is the periodic liveness mechanism: it can restart an enabled daemon, remove a stale daemon lock, reclaim stale workspaces, and recover tasks using heartbeat/lease ownership checks.

The watchdog must not blindly reset task state.

## Prompt monitor plane

A generic monitor is a recurring prompt execution, not a predefined source
and output pipeline. The regular poller invokes `manul-monitor.sh tick`
after repository polling. The scheduler reserves due monitors in
`~/.manul/state/monitors.db` and starts a detached process for each one.
A per-monitor OS lock prevents overlapping runs of the same monitor.

```text
poll.sh
  |
  v
manul-monitor tick
  |
  +--> monitors.db (definition, interval, lifecycle and run history)
  |
  +--> detached run process
          |
          +--> build prompt + persistent monitor workspace
          |
          +--> agent-task-runner.sh
                  |
                  +--> AgentExecutionController
                          |
                          +--> AgentExecutor
                                  |
                                  +--> configured agent runtime
          |
          +--> run artifacts / status
```

Each monitor definition lives at `~/.manul/monitors/<id>/monitor.json`.
Its durable `workspace/` is reused as the working directory on every run
and may contain arbitrary monitor-owned files, SQLite databases, indexes,
checkpoints and context. The workspace is not cleaned up by task workspace
garbage collection. Monitor registry state remains Manul-owned and must be
managed through the CLI.

A monitor may explicitly pass its state to a follow-up Todo task by copying
the signed `MANUL_MONITOR_CONTEXT` marker from its prompt into the same
Todo description that contains the Manul trigger. Todo intake validates the
local capability and persists only the monitor ID in the normalized task
execution context. The daemon then adds the persistent workspace path and
read/write contract to the task prompt. AgentExecutor and the OpenCode adapter
revalidate the canonical monitor path; OpenCode receives permission for that
exact workspace and its descendants, not the monitor parent or sibling
directories.

The monitor's prompt owns domain logic and external-action idempotency. The
scheduler owns timing, non-overlap, run history and execution isolation.


## Optional local GUI control plane

The browser UI is an opt-in operator surface, installed independently into one
runtime instance. The shared source owns manul-gui.sh; an explicit
manul --install gui (or serval --install gui) adds the instance-local runtime
symlink, enable marker, port selection and private token. The standard
installer does not deploy or enable the GUI.

When the instance starts, start-manul-automation.sh starts the GUI only when
the instance's marker is present. The same lifecycle stops it after the daemon
has stopped. The listener is a Bash loop using OpenBSD Netcat for HTTP
transport, bound exclusively to 127.0.0.1; there is no separate runtime,
database or third-party web framework.

    Browser
      |
      | loopback HTTP + same-origin token
      v
    manul-gui.sh (Bash + nc)
      |-- GET task snapshot ------> manul-status.sh --list --json
      |-- GET monitor details ----> manul-monitor.sh show <id>
      |-- POST kill task ---------> validate live status -> manul-task-kill.sh
      `-- POST restart -----------> detached start-manul-automation.sh restart

The server has no arbitrary shell/SQL/file operation. The task database and
monitor registry remain authoritative; GUI reads use the existing CLIs, while
mutations go through the existing kill and lifecycle paths. POST operations
require a loopback Origin and a private mode-600 instance token. The UI is
self-contained and makes no CDN or internet requests. Netcat is the only
optional dependency and is checked only by the explicit GUI installer.


## GitHub control plane

The GitHub control scripts provide:

- command parsing for `/manul`;
- issue/PR/review event handling;
- conversation linking;
- result feedback;
- source revalidation.

The machine-readable protocol is documented in `GITHUB_CONTROL_PROTOCOL.md`.

## External orchestration plane

`manul-orchestrator.sh` is a separate local control layer. It persists its own conversation/review orchestration state in `orchestrator.db` under `ORCHESTRATOR_DIR`.

It submits and observes tasks through the Manul task system; it is not the core daemon and does not replace `manul.db`.

```
External caller
    |
    v
manul-orchestrator.sh
    |
    +--> manul-conversation / submit / wait / result
    |
    v
Manul task system
    |
    v
GitHub
```

## Runtime layout

The runtime-isolation refactor makes Manul independent of the OpenClaw runtime layout:

```
~/.manul/
├── config.json
├── .env
├── state/
│   ├── manul.db
│   ├── locks/
│   └── tasks/
├── logs/
└── workspace/
```

OpenClaw, OpenCode, Claude Code, Codex and other runtimes retain their native
configuration/state locations. The operator's existing ~/.zshrc is the
single source of truth for exported environment such as PATH,
OPENCLAW_STATE_DIR, OPENCODE_CONFIG, provider credentials and tool paths.

Interactive Manul commands inherit the initialized Zsh process through
manul-shell.zsh. Unattended/direct entrypoints use
manul-zsh-bootstrap.sh to run zsh -ic, load the same ~/.zshrc, and then exec
the existing Bash script. The cron watchdog bootstraps itself before
restarting the daemon, so existing crontab entries do not need to be rewritten.
The daemon and watchdog must not synthesize or prepend a separate PATH.

~/.manul/.env stores Manul-specific integration fallbacks and may retain the
non-secret OPENCODE_CONFIG path for unattended runs. An OPENCODE_CONFIG value
exported by ~/.zshrc takes precedence over that fallback. Provider credentials
and model/provider selection remain in the effective OpenCode config and the
operator shell. OpenCode task runs reuse the shared OpenCode service so the
same selected model/provider and service environment are used by Manul and the
interactive operator.

The OpenCode permission configuration keeps /tmp/** for scratch work,
adds /tmp/manul-diagnostics/** for local diagnostic artifacts, grants
read/search but denies edit for ~/.manul/logs/** during explicitly authorized
operator-side diagnosis, and keeps Gradle access limited to the dependency
module cache. Ordinary Manul task prompts still prohibit inspection of Manul
runtime state/logs. Manul does not own or persist opencode.json in its
runtime state.

The local operator-query CLI follows a separate one-shot path:
`manul --prompt` creates a mode-0700 disposable scratch directory, builds a
redacted read-only SQLite/log snapshot, then invokes
`AgentExecutionController` -> `AgentExecutor` -> the configured adapter.
It never queues a task or touches repository/workspace leases. The prompt
contains all operator evidence, and supported adapters disable tools for this
execution. Codex currently fails closed because its adapter lacks a verified
zero-tool invocation mode.

The hermetic `test_agent_execution_smoke.sh` suite exercises the production
execution boundary through `manul-daemon.sh`, `agent-task-runner.sh`,
`AgentExecutionController`, `AgentExecutor`, the runtime adapters, and
`ProcessRunner` using fake OpenClaw and OpenCode executables. It is independent
of GitHub and real runtime/gateway state, so CI can check process boundaries,
entry-point executability, automatic-runtime selection, explicit `--agent`
propagation, stdout/exit-code handling, and accidental direct adapter invocation.

The execution boundary becomes:

```
Manul daemon
     |
     v
AgentExecutor
     |
     +--> OpenClawAdapter
     |
     +--> OpenCodeAdapter
     |
     +--> other adapters
```

Manul should own **task lifecycle and scheduling**.

The runtime should own **agent execution and its own loop/session semantics**.
Manul still owns the claim-scoped SQLite pointer that tells a retry which runtime
session to continue; it does not interpret or manipulate the runtime's session
internals.

OpenClaw, OpenCode, Codex CLI, and Claude Code adapters are implemented behind the same AgentExecutor boundary. Every task uses the configured AGENT_RUNTIME. OpenCode maps a canonical role to its native --agent option; OpenClaw, Codex, and Claude Code prepend the canonical role definition to the prompt because those CLIs do not share OpenCode's role contract. OpenClaw always uses its configured main entry point for canonical Manul roles; a role name is never misinterpreted as an OpenClaw config-agent ID.

## Ownership rule

A useful test for any new piece of state is:

> Who conceptually owns this state?

If it is required to schedule, recover, observe or coordinate Manul tasks, it belongs to Manul.

If it is required only to run one specific agent runtime, it belongs to that runtime or its adapter.

## Migration policy

The runtime architecture is intentionally a clean break.

There is no requirement to migrate old `~/.openclaw/manul` state into `~/.manul`. Obsolete paths and compatibility fallbacks are removed rather than preserved — `manul-paths.sh` has no `OPENCLAW_MANUL_DIR` alias and no fallback to `~/.openclaw/manul`.

The runtime-isolation code has landed. `~/.manul` is the single canonical runtime directory and the `AgentExecutor` abstraction is the only path from the daemon to an agent runtime.
