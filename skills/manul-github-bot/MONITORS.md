# Prompt-first Manul monitors

A monitor is a recurring Manul agent execution. Its primary definition is a
user-authored prompt; Manul does not prescribe event sources, filters, handlers
or outputs. The prompt may describe arbitrary work across websites, APIs,
GitHub, Todo, MCP tools, local files, installed skills and other capabilities
available to the configured agent runtime.

Monitors are separate from the proactive PR comment watcher, CI-fix automation
and conflict-resolution automation. Those existing PR policies keep their
current event contracts.

## Definition

Create a JSON definition such as:

A complete ready-to-edit example is available at
[`examples/monitors/prompt-first-monitor.json`](examples/monitors/prompt-first-monitor.json).

```json
{
  "id": "site-and-pr-watch",
  "name": "Site and repository watcher",
  "schedule": { "intervalSeconds": 1800 },
  "prompt": "Check the configured news source for today's new announcements. If an actionable item is found, create an appropriately described Todo task. Otherwise inspect the configured repositories for new pull requests and create Todo tasks with a /manul investigate subtask for a read-only review. Before acting, consult the persistent state in this monitor's workspace and do not duplicate work already recorded there.",
  "timeoutSeconds": 3600
}
```

Register and inspect it:

```bash
manul-monitor create --config monitor.json --json
manul-monitor list
manul-monitor show site-and-pr-watch
manul-monitor run site-and-pr-watch
```

The scheduler runs the prompt through the standard Manul AgentExecutor and the
configured runtime. OpenCode therefore uses the normal configured agents,
tools, MCP servers, browser/network capabilities, permissions and installed
skills. An optional `agent` selects a configured Manul role; without it, the
runtime's normal automatic entry point is used.

## Supported definition fields

| Field | Meaning |
|---|---|
| `id` | Stable lowercase identifier: letters, digits and hyphens, 1–63 characters |
| `name` | Human-readable monitor name |
| `enabled` | Optional boolean; defaults to true |
| `schedule.intervalSeconds` | Recurrence interval from 60 to 86400 seconds; defaults to 300 |
| `prompt` | Required complete instruction executed on every run |
| `agent` | Optional configured Manul role from `.agents[]` |
| `timeoutSeconds` | Optional execution timeout from 60 to 43200 seconds; defaults to 3600 |

Unknown fields are rejected. The old `source`, `filters` and `outputs`
event-monitor schema is intentionally unsupported; it is not silently
interpreted as a prompt monitor.

## Persistent workspace and run lifecycle

Every monitor owns a durable directory:

```text
~/.manul/
  state/monitors.db
  monitors/<monitor-id>/
    monitor.json
    context-token
    monitor.lock
    workspace/
      README.md
      ... monitor-owned files and databases ...
    logs/
      runner.log
    runs/
      run-000001/
        prompt.md
        execution-context.json
        agent.stdout
        agent.stderr
        execution-result.json
      run-000001.json
```

The same `workspace/` is the agent's working directory on every scheduled
run. It is intentionally not cleaned between runs. The agent may create and
maintain files, SQLite databases, checkpoints, indexes, caches and any
monitor-specific state it needs. Each run's prompt explicitly describes this
persistence and instructs the agent to inspect existing state before making
changes.

The monitor's registry, schedule, run history and lock are Manul-owned
control state. The workspace is agent-owned data. Never modify
`monitors.db` directly and never place monitor-specific records in Manul's
global task database.

The scheduler starts due monitors as detached processes after normal polling.
A monitor-specific OS lock prevents overlapping runs of the same monitor.
Different monitors can run independently. A completed run records the agent
status, summary, duration, prompt, stdout/stderr and result artifacts. A
failure is visible in `manul-monitor show` and the run directory.

Because prompts can perform arbitrary external side effects, the monitor
author's prompt must define sensible deduplication and recovery behaviour. Use
the persistent workspace to record processed item IDs, URLs, timestamps or
other idempotency keys before repeating external actions. Manul cannot infer
whether two arbitrary web/API actions are duplicates.

## Sharing monitor state with a follow-up Manul task

A monitor can create a Todo task or subtask that later invokes Manul and needs
to inspect or update the monitor's persistent files/database.

The monitor prompt contains a unique capability marker for that monitor:

```text
<!-- MANUL_MONITOR_CONTEXT:v1:<monitor-id>:<capability-token> -->
```

When a follow-up task needs the monitor state, the agent must copy the exact
marker into the description of the same Todo task/subtask that contains the
configured Manul trigger (for example `/manul investigate ...`). The marker
is metadata and is removed from the agent-visible task text.

During Todo intake Manul validates the marker against the local token stored
outside the agent-accessible workspace. The normalized task context then
contains the monitor ID. Before execution, Manul resolves the ID to the
canonical path under its own monitor root. OpenCode receives access to that
exact workspace and its descendants, in addition to the task's ordinary
workspace. It does not receive access to the monitor parent, sibling monitor
directories or global Manul state.

The daemon also adds explicit workspace instructions to the follow-up prompt:
the agent may read, create, update and delete files and SQLite databases inside
the referenced workspace, and must preserve state that future monitor runs
need. The repository checkout and monitor workspace remain separate.

A task tree containing invalid, ambiguous or multiple monitor markers is
rejected rather than receiving broader access. A marker without a matching
Manul trigger does not itself enqueue work.

## CLI

```bash
manul-monitor create --config monitor.json
manul-monitor create --config - < monitor.json
manul-monitor list [--all] [--json]
manul-monitor show <id> [--json]
manul-monitor update <id> --config monitor.json
manul-monitor pause <id>
manul-monitor resume <id>
manul-monitor run <id>
manul-monitor delete <id>
```

- `create` validates the prompt definition, creates the persistent workspace
  and registers the monitor. It is due immediately.
- `update` replaces its name, prompt, role, timeout or schedule while
  preserving the monitor ID, capability token, workspace and run history.
- `pause` stops scheduling without deleting state.
- `resume` schedules the monitor for the next poll cycle.
- `run` requests an immediate run and uses the same non-overlap lock.
- `delete` is a soft delete: scheduling stops, but the definition, token,
  workspace and history are retained.
- `show` includes the definition, workspace, last status and recent runs.

Use `manul-monitor show <id>` first when diagnosing a run. Inspect the
reported run directory and `logs/runner.log`; do not edit the registry or
mark runs successful manually.
