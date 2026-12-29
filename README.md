# Manul

Manul is a local GitHub task orchestrator. It polls configured task sources,
maintains a durable SQLite task queue, provisions isolated repository workspaces,
runs configured agent runtimes, verifies delivery, and reports results to the
originating task conversation.

This repository owns the Manul runtime, installers, adapters, operational
contracts, and runtime test suite. Global agent definitions and host-specific
launcher integrations remain in their respective host repositories.

## Runtime ownership

- Canonical source: `~/.manul-repo/skills/manul-github-bot/`
- Runtime data: `~/.manul/`
- Task database: `~/.manul/state/manul.db`
- Monitor registry: `~/.manul/state/monitors.db`
- Monitor definitions/workspaces: `~/.manul/monitors/<id>/`
- Operator shell environment: exported values from `~/.zshrc`
- Manul-specific integration fallbacks: `~/.manul/.env` (mode 600)
- Workspaces and shared repository caches: `~/.manul/workspace/`
- Recovery snapshots: `~/.manul/state/recovery/workspaces/`

The workspace garbage collector runs from the daemon and watchdog. It reuses
shared repository caches, removes unbound workspaces after one hour, expires
inactive issue/review contexts after 30 days, and expires PR contexts seven
days after GitHub confirms closure. Expired workspaces are first moved to
recovery; recovery snapshots are retained for 30 days. Unused shared repository
caches are eligible after 30 days without use and are removed only while holding
the repository's normal cache lock. GitHub/API uncertainty, active task
references, and active locks always retain the affected data.

The source checkout and runtime state are deliberately separate. Reinstalling
or updating the source must not delete the database, task artifacts, logs,
locks, or workspaces.

## Install

Requirements: Bash 4+, Zsh, Git, GitHub CLI (`gh`), `jq`, `sqlite3`, Python 3,
and the GNU process/filesystem utilities documented in
[macOS prerequisites](skills/manul-github-bot/SKILL.md) when using macOS.

```bash
git clone https://github.com/mariuszmarzec/manul.git ~/.manul-repo
export MANUL_CANONICAL_DIR="$HOME/.manul-repo/skills/manul-github-bot"
# Mapped project skills are read from ~/.agents/skills.
MANUL_DB="$HOME/.manul/state/manul.db"
if [ -f "$MANUL_DB" ]; then
  bash "$MANUL_CANONICAL_DIR/install-manul.sh"
else
  # Explicitly initialize only a brand-new runtime with no existing database.
  bash "$MANUL_CANONICAL_DIR/install-manul.sh" --init-state
fi
```

The installer prepares `~/.manul`, restores `config.json` from the example
when needed, deploys runtime symlinks, preserves an existing database and
Manul-specific integration fallbacks, and adds the interactive Zsh entrypoints.
The operator's existing `~/.zshrc` remains the single source of truth for
exported PATH, provider configuration and tool locations. Unattended/direct
Manul entrypoints use the shared Zsh bootstrap to load that same file before
starting the Bash runtime. It does not start automation automatically.

To start or inspect Manul:

```bash
manul start
manul status
manul stop
manul --update
```

### Optional browser control panel

The local browser GUI is **not installed or enabled by the normal Manul
installer**. Install it separately for the selected runtime:

```bash
manul --install gui
# for a named instance:
serval --install gui

# remove the optional GUI without changing task/monitor data:
manul --uninstall gui
```

Once installed, the GUI starts and stops with that Manul instance and is
available at http://127.0.0.1:8765 for the default instance. Named instances
select a deterministic separate port; set MANUL_GUI_PORT when installing to
override it. The panel shows the task queue and active/paused prompt monitors,
can force-kill an eligible task, and can restart Manul through its normal
lifecycle command.

The Bash server uses OpenBSD Netcat (nc) as its HTTP transport on Linux.
macOS uses its bundled Perl IO::Socket::INET transport because Apple's nc
does not provide OpenBSD's -N half-close option. These are required only when
installing the GUI. The UI has no CDN, Node, npm, Python web framework,
database of its own, or general-purpose shell endpoint.
It binds only to loopback and protects write actions with same-origin checks
and a private per-instance token.

For an existing installation, `manul --update` fetches `origin/master` using
fast-forward-only semantics, then deploys the shared source to every registered
runtime. It refuses a dirty/diverged checkout and never initializes a missing
database. Runtime state is preserved and running daemons are not restarted.

### Total prune of the default runtime (advanced)

To permanently disable Manul and erase the default runtime state while keeping
its operator configuration, run:

```bash
bash "$HOME/.manul-repo/skills/manul-github-bot/manul-total-prune.sh"
```

The script stops automation first, verifies the daemon/watchdog state, and
refuses to delete quarantined workspaces unless OpenCode confirms their
sessions are inactive. It preserves `~/.manul/config.json` and `~/.manul/.env`, creates
`~/.manul.disabled` so CLI calls fail closed rather than trying to self-repair,
and leaves `~/.manul-archive-*` recovery snapshots intact. This is
irreversible for the active runtime. It affects only the default `~/.manul`
runtime: named instances, the shared source checkout, `~/.zshrc`, and global
OpenCode configuration are left untouched. A successful explicit installer
run removes the disabled marker only after runtime verification. See
[`MANUL_TOTAL_PRUNE.md`](skills/manul-github-bot/MANUL_TOTAL_PRUNE.md)
for the full scope and safety checks.

### Named instances

Create additional full runtime installations from the same source checkout:

```bash
manul --new=serval
serval status
serval start
serval --update
serval-status --list --wide
serval-status --log --tail=200
manul --new=lion
lion status
manul --remove=serval
```

An instance named `serval` lives in `~/.serval` and has its own config,
`.env`, SQLite database, logs, locks, workspaces, poller/daemon and watchdog.
It uses the shared `~/.manul-repo` source checkout; it is not an alias or a
second source clone. Every poller uses its instance trigger (`/manul`,
`/serval`, `/lion`, etc.). Updating from any instance updates the shared
checkout once and redeploys every registered runtime. Removing a named
instance deletes only that runtime; the default `.manul` and shared
`.manul-repo` are protected. Every named instance also gets a matching
`<name>-status` command (for example, `serval-status`) with the full
`manul-status` option set, including `--list --wide`, `--log --tail=200`,
`--events` and `--feedback`. The command runs against that instance's
database and log directory and restores the caller's runtime context afterward.

Fiteo credentials are namespaced by the lowercase instance name converted to
uppercase. For Serval, use `FITEO_SERVAL_USERNAME`,
`FITEO_SERVAL_PASSWORD`, `FITEO_SERVAL_PAT`,
`FITEO_SERVAL_SHARE_USER_ID`, and `SERVAL_USER_ID`. Manul retains the
existing `FITEO_MANUL_*` and `MANUL_USER_ID` names. Each runtime persists
only its own Fiteo namespace in its mode-600 `.env`; the common
`FITEO_BASE_URL` remains shared.

For a non-default checkout location, keep `MANUL_CANONICAL_DIR` exported in
the interactive environment. Project skill context and the curated repository
catalog are read only from `~/.agents/skills`; Manul does not accept an
alternate skills root or search other checkouts. If that directory or a mapped
skill is unavailable, Manul continues without the missing external skill
context.

## Configuration

The installer initializes `~/.manul/config.json` from
[config.json.example](skills/manul-github-bot/config.json.example) when no
runtime configuration exists. Edit the runtime copy, not a repository-local
operator configuration. Export the operator's tool/provider configuration and
credentials from `~/.zshrc`; each instance's `.env` is reserved for that
instance's Fiteo integration fallbacks. Never commit credentials or a real
operator-specific `config.json`.

## Diagnostics

### Current health: `manul doctor`

Run the Doctor when investigating whether the installed Manul runtime is
currently healthy:

```bash
manul doctor
manul doctor --json
```

The check reports the state of required host commands, runtime entrypoint
symlinks, configuration, daemon/poller/worker PID ownership and liveness,
SQLite integrity and schema (including the task lifecycle event store),
workspace-pool state, and active-task heartbeat/lease health. The JSON form
returns the same checks in a machine-readable structure.

Doctor is deliberately read-only. It does not invoke runtime self-repair,
create or normalize files, start/restart/stop/signal processes, or change
tasks, leases, configuration, or SQLite data. The configured agent runtime
value is validated, but Doctor does not launch the agent or prove that its
external CLI/provider is usable.

Exit codes: `0` means all checks are clean, `1` means the report contains
warnings, and `2` means at least one failure was detected.

## Prompt monitors

Manul monitors are scheduled executions of arbitrary user-authored prompts,
not fixed event-source/output pipelines. Each run uses the standard Manul
AgentExecutor and the configured agent runtime, tools, MCP servers and skills.
A monitor retains its own persistent workspace at
`~/.manul/monitors/<id>/workspace/`; the same directory is reused on every
run for files, SQLite databases, checkpoints and other context.

Create and manage monitors through `manul-monitor`:

```bash
manul-monitor create --config monitor.json
manul-monitor list
manul-monitor show <id>
manul-monitor run <id>
manul-monitor pause <id>
manul-monitor resume <id>
manul-monitor update <id> --config monitor.json
manul-monitor delete <id>
```

Definitions contain a required `prompt`, a recurrence interval in
`schedule.intervalSeconds`, and optional `agent` and `timeoutSeconds`.
The monitor prompt is responsible for its own domain logic and for using its
persistent workspace to avoid repeating external side effects. A prompt may
use configured web/browser, GitHub, Todo, MCP, shell and skill capabilities.

When a monitor creates a Todo task/subtask that should later invoke Manul and
needs this monitor's persistent state, it copies the exact
`MANUL_MONITOR_CONTEXT` marker from its prompt into the description next to
the `/manul` trigger. Todo intake validates the marker and passes a scoped
monitor-workspace capability to the next task. The daemon explicitly tells
that task which files/SQLite data it may read or update; OpenCode access is
limited to the exact monitor workspace, not its parent or sibling monitors.

See [MONITORS.md](skills/manul-github-bot/MONITORS.md) for the full schema,
workspace and follow-up task contract. The global registry is
`~/.manul/state/monitors.db`. Soft deletion retains monitor workspaces and
history.



### GitHub PR automation

Manul has three independent PR automation policies. Each has its own
`enabled` flag and `prScope`; enabling one does not enable the others:

- `proactivity.fixAndAnswerComments` handles new PR discussion comments,
  inline review comments/replies, and submitted review feedback.
- `ciFix` detects failing CI checks and queues bounded build-fix tasks.
- `conflictResolveAndMerge` detects merge-conflicted, open, non-draft PRs,
  queues a task for the existing PR branch, and asks the agent to resolve the
  conflict and merge that same PR after verification.

The conflict resolver is opt-in and defaults to disabled:

```json
{
  "conflictResolveAndMerge": {
    "enabled": true,
    "prScope": "OnlyManulPr"
  }
}
```

Supported `prScope` values are:

- `OnlyManulPr` (default): only PRs with an exact, verified Manul deliverable
  record are eligible.
- `AllUserAuthoredPr`: PRs authored by a GitHub login in
  `proactivity.prAuthorAllowed`. When that list is missing or empty, Manul
  falls back to `allowedUsers`.

The scope is configured independently for each policy. For example,
`ciFix.prScope` does not inherit `proactivity.fixAndAnswerComments.prScope`,
and neither setting changes `conflictResolveAndMerge.prScope`.

All three proactive PR tools use the same timing defaults, configured
independently under their own policy:

- `waitBeforeFirstMinutes` (default `30`) delays the first action until the
  later of the triggering event (comment/review or failed CI) and the PR's
  latest activity. Conflict resolution uses the PR's latest activity.
- `cooldownMinutes` (default `60`) is the minimum interval before another
  proactive task for that policy and PR can be queued.
- Polling does not renew either timer. The cooldown timestamp is updated only
  when a task is actually queued.

Before pushing a proactive PR fix, Manul pins the source branch head and target
base SHA and installs a guarded Git pre-push check. If the PR head or base moves
while the agent is working, the push is rejected; Manul does not pull/rebase
over the newer work or force-push. Every affected proactive task (review/comment,
CI-fix, or conflict resolution) is requeued after its own `cooldownMinutes` in a
fresh workspace. The next attempt fetches the newest PR head and target/base
before starting.

Conflict tasks are tied to the PR head and target/base commit SHAs observed by
the poller. Before making changes, the agent must re-check that the same PR is
still open and that its head has not unexpectedly changed. It must resolve the
conflict on that PR's existing source branch, push the resolution, and verify
the resulting head, required CI checks, and review decision before attempting
a normal GitHub merge. Manul never authorizes an admin/bypass merge or bypasses
branch protection. If checks, approvals, or repository rules block the merge,
the PR is left open and the blocker is reported.

Enabling `conflictResolveAndMerge` grants the configured agent permission to
push to eligible PR branches and request their merge, so review the selected
scope and repository protections before turning it on. The complete set of
runtime options is documented in
[config.json.example](skills/manul-github-bot/config.json.example) and the
[Manul skill reference](skills/manul-github-bot/SKILL.md).

## Development and tests

The runtime scripts and tests live together under
`skills/manul-github-bot/` because the scripts source one another relative to
their canonical directory.

The repository's hermetic shell regression suite and the shared Todo MCP
transport tests are run by GitHub Actions. Treat CI as the canonical test
environment for repository changes. Do not run unit, integration, or diagnostic
tests on a machine with an active Manul installation; that machine is reserved
for the later end-to-end run against
`https://github.com/mariuszmarzec/test-manul-e2e`.

`test_manul_pr_workflow.sh` is an operator-side workflow test that uses a
configured runtime database and must not run in disposable CI or on the Manul
host. No test is required on the installed Manul machine during updates.

## Extraction provenance

The initial standalone source was extracted from
`mariuszmarzec/globalskills` at commit
`f4d69f9f300b90b7fbdf68bad144cff792d061e4`. The operator-specific
`config.json` was intentionally not copied; use the example and keep runtime
configuration outside version control.


## Full Specification-Driven Development (Full SDD)

Manul supports an opt-in, resumable Full SDD workflow shared with Globalskills.
A repository enables Full SDD by merging a root
`/.specification/config.yaml` with `mode: specification-driven`. No config
means the normal Manul routing workflow. Bootstrap must be explicit:

Soft SDD is a separate documentation-only policy: the repository's
`AGENTS.md` requires agents to load Globalskills
[`documentation-standard`](https://github.com/mariuszmarzec/globalskills/tree/master/skills/documentation-standard)
and keep canonical docs synchronized with implementation. Soft SDD does not
create this configuration file, change Manul routing, or add specification
approval gates.

```text
/manul sdd bootstrap
/manul sdd <request>
```

Ordinary implementation and review-fix tasks in an SDD repository are
automatically routed through the existing Orchestrator to the SDD agent.
Manul blocks direct coding roles from bypassing the specification gate and
fails closed if the SDD agent, Orchestrator role, or skill is missing.

Baseline and Specification PRs contain requirements/configuration only and
require human approval before implementation. The Implementation PR is
separate and pinned to the approved specification commit and requirement IDs.
Manul persists workflow checkpoints in SQLite and restores the latest
checkpoint into the next task in the same conversation, independently of the
LLM runtime session.

See the [Globalskills SDD workflow and architecture](https://github.com/mariuszmarzec/globalskills#full-specification-driven-development-full-sdd).


## Task lifecycle history

The SQLite `task_events` ledger keeps task creation, status transitions,
attempt-counter changes and task purges independently of the current
`processed_comments` row. Inspect the event timeline directly:

```bash
manul-status --events --task issue:12345
manul-status --events --repo owner/repo --event-type TASK_FAILED --json
manul-status --events --task issue:12345 --event-since 2026-12-01 --event-until 2026-12-02
manul-status --events --limit 250
```

The default query returns the latest 100 matching events in chronological
order. Use `--repo`, `--event-type`, `--event-since`, `--event-until` and
`--limit` to narrow the timeline. Date-only values mean 00:00 UTC; timestamps
may include an explicit timezone offset. The query is read-only and continues
to work after a terminal task row is removed by retention cleanup.

## Post-update feedback: `manul-status --feedback`

Use the feedback report to investigate what happened after a Manul deployment.
Unlike `manul doctor`, which checks current runtime health, feedback is a
retrospective report for a deployment and time window.

```bash
# Report for the latest recorded deployment
manul-status --feedback

# Save to an explicit path (otherwise a timestamped file is created in the current directory)
manul-status --feedback --out=./report.md

# Skip the optional model-assisted investigation
manul-status --feedback --no-llm

# Select a deployment by its system_updates ID
manul-status --feedback --update-id=12

# Override the report window
manul-status --feedback --since=2026-12-01T09:00:00Z --until=2026-12-02T18:00:00Z
```

The report combines the current `processed_comments` task snapshot, retained
SQLite `task_events` lifecycle history, and classified evidence from runtime
logs. It summarizes task outcomes, retries, pre-execution failures, heartbeat
and lease problems, and relevant log samples. Log excerpts are redacted for
common credential/token patterns. The report notes when log scanning is
incomplete because of file, byte, truncation, or read limits.

By default, the report selects the latest recorded installer deployment and
starts the analysis window at that deployment; the end is the current time.
Use `--update-id` to select an older deployment. For an older deployment,
the default end is the next recorded deployment, so separate deployment
windows are not accidentally combined. `--since` overrides the start and
`--until` overrides the end. Date-only values (for example
`2026-12-01`) mean 00:00 UTC; date-time values accept ISO-8601 timestamps
with an explicit timezone offset.

The supported options are:

- `--update-id=ID`: inspect a specific row from `system_updates` instead of
  the latest deployment.
- `--since=DATE_OR_TIMESTAMP`: set the inclusive start of the report window.
- `--until=DATE_OR_TIMESTAMP`: set the inclusive end of the report window.
- `--out=PATH`: write the Markdown report to this path. Without it, a unique
  `manul-feedback-YYYYMMDD-HHMMSS.md` file is created in the current directory.
- `--no-llm`: skip optional model analysis; deterministic database and log
  evidence is still collected and saved.

By default, Manul also runs an evidence-based investigation through a
dedicated analysis-only OpenCode invocation. Its task-scoped overlay disables
all tools and MCP servers; this does not change the normal operator toolset.
If model analysis is unavailable, the deterministic report is still saved.
Use `--no-llm` to omit this step.

Feedback reads the task database in SQLite read-only mode and does not restart
workers, alter task status, clear leases, or modify configuration. It does
write the requested Markdown report. The task snapshot represents current
database rows, not a reconstruction of every task's status at the historical
end of the selected window; use the retained lifecycle timeline for recorded
status transitions. Existing tasks receive a baseline event when the event
store is installed, so transitions from before that migration cannot be
reconstructed. Terminal task rows are retained for 14 days by default, while
lifecycle events are retained independently for 90 days by default; active-task
events are preserved while those tasks remain active.
