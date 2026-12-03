# Agent Instructions for Manul

This file is the local guardrail for agents modifying `skills/manul-github-bot/`.

## Read before changing code

For any non-trivial change, read these files first:

1. `AGENTS.md`
2. `ARCHITECTURE.md`
3. `CONTRACTS.md`
4. `SKILL.md`
5. The specific scripts and tests involved in the change.

Treat `CONTRACTS.md` as the list of behavioural invariants. Treat `ARCHITECTURE.md` as the ownership and dependency model.

## Current architecture (implemented)

The runtime isolation refactor has landed. The current implementation:

- Uses `~/.manul/` as the single canonical runtime directory
  (`MANUL_DIR`, resolved in `manul-paths.sh`).
- Routes all agent execution through `AgentExecutor`. The single `AGENT_RUNTIME` setting (default `openclaw`) selects the backend for every task; canonical roles are passed to the selected adapter as role input. Supported values are `openclaw`, `opencode`, `codex`, and `claude-code`.
- Adapters are independent backends behind a single `ProcessRunner.run()`
  process boundary; they must not spawn subprocesses directly and must not
  depend on each other. OpenCode receives canonical roles through its native
  `--agent` flag; Codex and Claude Code receive the matching canonical role
  instructions from the canonical agent directory `~/.agents/agents/`,
  prepended to the task prompt.
  Never silently route role names to OpenClaw's config-agent selector.
- The internal `repository_resolver` execution kind is a pre-queue intake
  capability, not a user-selectable coding role. It runs through
  AgentExecutionController -> AgentExecutor -> OpenCodeAdapter using the
  configured default OpenCode agent/model (no dedicated resolver agent or
  agent-discovery preflight), in a disposable `operator-query/oq-*` workspace
  with no checkout. Its prompt limits the model to inferring allowlisted
  repository names; Manul validates the structured result before routing.
- Has no fallback to `~/.openclaw/manul` and no `OPENCLAW_MANUL_DIR` alias.

Do not reintroduce `~/.openclaw/manul` ownership, compatibility shims, or
dual runtime directories. A clean replacement is preferred over:

- dual runtime directories;
- fallback from `~/.manul` to `~/.openclaw/manul`;
- database migrations solely to preserve obsolete runtime state;
- compatibility aliases that couple Manul back to OpenClaw.

Existing behavioural contracts must still be preserved unless a change is intentional, documented, and tested.

## Core invariants

Do not accidentally break:

- SQLite as the authoritative Manul task state.
- `monitors.db` as the authoritative generic-monitor registry; manage it only through `manul-monitor`, never through direct SQL.
- Atomic task claiming and worker ownership.
- Heartbeat/lease recovery semantics.
- Attempt counting semantics.
- `blocked_user` as a resumable user-input state, not a failure.
- Deterministic task/attempt result markers.
- Exactly one user-facing result comment per agent attempt.
- Correct routing of top-level comments vs PR review-thread replies.
- Issue-task branch creation and PR requirements.
- Refresh and read back the same PR's complete description after every push, including checkpoint and review-fix pushes.
- Reuse of an existing PR head branch for PR review/conversation tasks.
- Source revalidation for stale/closed GitHub objects.
- Workspace/repository lock ownership.
- No direct task changes on a base/default branch.
- Existing GitHub control protocol and local CLI semantics.

## Responsibility boundaries

Manul owns:

- GitHub polling/control events;
- task queue and state;
- retries, leases and watchdog recovery;
- workspaces and repository locks;
- lifecycle/result verification;
- GitHub comments and PR delivery checks.

An agent runtime owns:

- the LLM/tool execution loop;
- runtime-specific session internals and context;
- runtime-specific continuation mechanics.

Manul owns the persisted runtime session ID pointer in SQLite because it is
needed for task retry/recovery. Preserve it only for a claim-scoped
`NEEDS_CONTINUATION` result with a non-empty session ID; clear it on all other
outcomes without deleting the workspace/context mapping.

Do not move runtime-specific behaviour into the Manul core when an adapter can contain it.

## Coding and verification rules

Prefer small, surgical changes.

Before declaring success:

- run the relevant tests;
- run the broader Manul test suite when architecture or shared helpers change;
- inspect `git diff` and `git status`;
- never claim a test passed without actually running it.

Do not modify `manul.db` as part of repository changes.

Never put secrets, local credentials, or machine-specific state into the repository.

A task-scoped OpenCode permission exception must use a temporary invocation-local config for the exact canonical active workspace only; do not weaken the global sibling-workspace deny or persist per-task permissions globally. Add regression coverage for global config immutability and sibling isolation.

OpenCode model/provider selection is owned by the operator's effective OpenCode
configuration and is site-specific. The adapter must preserve it exactly: never
add or override top-level `model` or `provider` in `OPENCODE_CONFIG_CONTENT`,
never pass a model-selection CLI flag, and never assume a particular backend
(LiteLLM, OpenCode Go, Ollama or otherwise). Manul may add only its task-scoped
permissions, MCP entries and purpose-specific synthetic agent definitions;
those definitions must not contain a model override. Add regression coverage
with an arbitrary operator-selected model/provider, not a hard-coded backend.

When changing a behavioural contract, update `CONTRACTS.md` in the same change and add/adjust tests that prove the new contract.

## Documentation truthfulness

Current-state documentation must describe the code that is actually on the current branch.

Planned architecture must be explicitly marked as planned/unimplemented.

Do not keep a statement in documentation merely because it was true in an older version of Manul.


## Generic monitor changes

Generic monitors are a separate runtime capability from the proactive PR
comment watcher. Use `manul-monitor` for monitor lifecycle operations. Do not
modify `~/.manul/state/monitors.db` directly and do not add agent-owned schema
changes to that database.

Monitor definitions belong under `~/.manul/monitors/<id>/monitor.json`.
Monitor-specific persistent files or databases belong under that monitor's
`workspace/`; they must not be added to the global registry. Update
`MONITORS.md`, `SKILL.md`, `README.md`, and `CONTRACTS.md` whenever the
monitor CLI, source, output or lifecycle contract changes.

