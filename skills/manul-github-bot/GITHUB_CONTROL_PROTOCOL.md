# Manul GitHub Control Protocol

Machine-readable protocol for external orchestrators and agents to communicate with Manul through GitHub Issues and Pull Requests.

## Overview

The protocol provides:

- command submission through `/manul` comments;
- review-driven fix tasks;
- user-input continuation;
- structured lifecycle/result events;
- Issue ↔ PR ↔ task conversation linking.

## Command grammar

Issue/PR comments beginning with `/manul` are parsed as:

| Command | Action | Description |
|---|---|---|
| `/manul run <task>` | `IMPLEMENT` | Submit an implementation task |
| `/manul run --agent <agent> <task>` | `IMPLEMENT` | Submit with a specific configured role agent |
| `/manul --auto run <task>` | `IMPLEMENT` | Run directly via OpenCode's native `opencode run --auto` mode |
| `/manul priority=5 run <task>` | `IMPLEMENT` | Queue with highest priority (1–5; default 3) |
| `/manul review-fix <prompt>` | `REVIEW_FIX` | Create a task for PR review feedback |
| `/manul continue <answer>` | `CONTINUE` | Resume a task blocked on user input |
| `/manul verify <prompt>` | `VERIFY` | Create a verification task |
| `/manul investigate <prompt>` | `VERIFY` | Case-insensitive investigation/report-only alias; do not modify repository files |
| `/manul status` | `STATUS` | Query conversation status |
| `/manul close` | `CLOSE` | Close a conversation |

## Agent selection and runtime compatibility

Role names are taken from the configured `.agents[]` allow-list; the agent
definitions remain canonical under `~/.agents/agents` and are not copied into
Manul or runtime-specific directories.

Both `/manul run --agent <role> <task>` and the shorthand
`/manul <role> <task>` select a role explicitly. Without an explicit role,
the `agent` field is empty and Manul uses the configured automatic entry point.
The daemon must preserve the stored role in the execution context; an empty
value means automatic selection, not an implicit `main`.

The single backend runtime is configured through automation.agentRuntime (default openclaw) and is used for both ordinary tasks and tasks with an explicit canonical role. OpenCode passes a role through its native opencode run --agent <role> option when `opencode debug agents` returns a validated JSON entry whose non-empty `id` matches the role. The shared `opencode_agent_list.py` parser tolerates harmless startup/log text, ANSI control sequences, and supported JSON response envelopes, while malformed output and runtime/probe errors remain retryable discovery failures and are never treated as a missing role. The parser is installed alongside the runtime adapter so SDD policy and adapter routing share the same validation. If the plural command is unsupported, it falls back to OpenCode V1's `opencode debug agent <role>` probe. Optional roles may use the operator's default_agent or built-in build agent. OpenClaw, Codex, and Claude Code load the canonical definition from ~/.agents/agents/<role>.md, strip YAML frontmatter, and prepend its instructions when the file exists. A missing optional role file falls back to the selected backend's default; OpenClaw still invokes its configured main entry point. A role not allowed by Manul's agents[] configuration still fails before a runtime starts.

The per-task --auto flag can be placed immediately after /manul (for example, /manul --auto run add tests) or inside the run arguments. Manul stores the flag with the queued task and routes that task directly to OpenCode, passing its native opencode run --auto option. This remains an explicit per-task override; it does not create a second runtime setting. OpenClaw does not implement --auto.

### Task priority

A `priority=N` directive may appear anywhere on the `/manul` command line, for example `/manul priority=5 run fix the regression` or `/manul run priority=4 add tests`. Valid values are integers from 1 to 5; **5 is highest** and **3 is the default** when the directive is omitted. The directive is stored as task metadata and removed from the agent prompt.

The dispatcher considers eligible queued tasks in descending priority order. When priorities match, the task inserted into the local SQLite queue first runs first (FIFO, using the row insertion order). Priority does not interrupt a task that is already running; it determines which queued task gets the next available worker. Invalid values outside 1–5 are rejected.

## Event format

Structured events are posted as HTML comments:

```html
<!-- manul:event {"type":"TASK_DONE","timestamp":"2026-09-11T18:00:00Z","data":{"taskId":"t-1","conversationId":"conv-1","status":"completed","prNumber":100,"attempt":1}} -->
```

### Event types

| Type | Direction | Meaning |
|---|---|---|
| `TASK_STARTED` | Bot → GitHub | Execution began |
| `TASK_NEEDS_USER` | Bot → GitHub | Task is waiting for user input |
| `TASK_DONE` | Bot → GitHub | Task completed |
| `TASK_FAILED` | Bot → GitHub | Task failed after retry policy |
| `REVIEW_APPROVED` | Bot → GitHub | Review approved |
| `REVIEW_REQUESTED` | Orchestrator → Bot | Review feedback to address |

The result-comment marker is a separate deterministic correlation mechanism:

`<!-- manul-task:<COMMENT_ID>:attempt:<ATTEMPT> -->`

The daemon requires that marker when accepting an agent `TASK_DONE`.

## User-input semantics

An implementation agent may request user input only when a material decision cannot be resolved from repository context, documentation, skills, or established conventions.

When input is required:

1. the agent inspects the repository, documentation, skills, configuration, and conversation context before asking;
2. the agent emits exactly one `TASK_NEEDS_USER_BEGIN` / `TASK_NEEDS_USER_END` block with non-empty content between the markers;
3. the decision block explains what was checked, why the uncertainty is material, and the concrete options or decision required; a recommendation is allowed, but the user's choice is authoritative;
4. the agent must not emit `TASK_DONE`, `TASK_COMPLETED`, or `TASK_FAILED` in the same execution output as a user-decision block;
5. Manul records `blocked_user`;
6. the question is posted to the same GitHub conversation;
7. the original task/conversation context is retained;
8. `/manul continue <answer>` resumes the same task.

Malformed or partial decision blocks are execution failures, not `blocked_user`. Once the agent reaches a material user-decision point, it must not make further irreversible repository changes in that execution.

`blocked_user` is not a failure and does not consume another execution attempt until resumed.

## Conversation lifecycle

### Issue workflow

```
Issue -> /manul command -> task -> execution -> result
```

An issue is associated with a conversation ID. Multiple tasks may belong to the same conversation.

### PR review workflow

```
PR review -> /manul review-fix -> REVIEW_FIX task -> same PR branch -> updated PR
```

Review handling:

- `APPROVE` without inline comments -> record approval, no fix task;
- `REQUEST_CHANGES` -> create one `REVIEW_FIX` task for the submitted review;
- any newly submitted review (`APPROVE`, `COMMENT`, or `REQUEST_CHANGES`) with inline comments -> create one `REVIEW_FIX` task containing all inline comments with that `pull_request_review_id`;
- inline comments belonging to a submitted review are not separately queued as individual tasks;
- comments posted outside a review retain the independent comment-task behavior;
- the executor replies to each distinct inline thread and posts one canonical task result to the PR conversation;
- `DISMISS` -> no fix task.

### Proactive PR watcher

The existing GitHub poller also watches eligible open PRs independently of their
source task and independently of Todo MCP. The watcher creates/refreshes a
PR-level conversation mapping so new PRs can be monitored even when no source
task exists, and completed source tasks do not stop monitoring.

The watcher stores a one-time `meta.pr_watcher_baseline` when first enabled;
events older than that baseline are not backfilled. It deduplicates each
discussion/inline comment or reply through the existing processed-event state.
Submitted reviews continue to be grouped by review ID so a multi-comment review
does not fan out into one task per inline comment. New replies to an existing
inline thread are treated as separate feedback events and retain the original
thread root for the response.

Configuration:
- `proactivity.fixAndAnswerComments.enabled` enables proactive feedback
  analysis; missing values default to false for existing configurations.
- `proactivity.fixAndAnswerComments.prScope` and `ciFix.prScope` independently
  accept `OnlyManulPr` or `AllUserAuthoredPr`.
- `OnlyManulPr` requires an exact verified Manul deliverable PR record.
- `AllUserAuthoredPr` selects PRs authored by `proactivity.prAuthorAllowed`;
  an omitted/empty list inherits `allowedUsers`.
- CI-fix scope does not depend on whether proactive comment handling is enabled.
- `conflictResolveAndMerge.enabled` independently enables conflict-resolution tasks followed by a guarded merge of the same PR; it defaults to false.
- `conflictResolveAndMerge.prScope` independently accepts `OnlyManulPr` or `AllUserAuthoredPr`. User-authored scope uses `proactivity.prAuthorAllowed` and falls back to `allowedUsers`.
- Conflict tasks are keyed by the observed PR head/base SHA pair. They must not bypass required checks, reviews, or branch protection and must leave the PR open when GitHub refuses a normal merge.

Before changing code, proactive feedback must be classified as a bug, actionable
suggestion, nitpick, incorrect assumption, or human-decision-required. Only
currently applicable bugs and actionable suggestions are implemented. A
nitpick or incorrect assumption receives an explanation without code changes;
a material decision is surfaced to the user rather than guessed. Manul replies
in the original inline thread or PR conversation and ignores its own signed
feedback to prevent loops.

## Database schema

The following describes the effective logical schema used by the current Manul scripts. Individual schema initializers may create a subset and add columns incrementally.

### processed_comments

```sql
CREATE TABLE processed_comments (
  commentId TEXT PRIMARY KEY,
  repository TEXT NOT NULL,
  issueNumber INTEGER NOT NULL,
  commentUrl TEXT NOT NULL,
  author TEXT,
  agent TEXT,
  prompt TEXT NOT NULL,
  context TEXT,
  status TEXT NOT NULL DEFAULT 'queued',
  attempts INTEGER NOT NULL DEFAULT 0,
  createdAt TEXT,
  processedAt TEXT,
  heartbeatAt TEXT,
  leaseExpiresAt TEXT,
  workerPid INTEGER,
  claimToken TEXT,
  nextAttemptAt TEXT,
  conversationId TEXT,
  parentTaskId TEXT,
  workspaceId TEXT,
  action TEXT DEFAULT 'IMPLEMENT',
  prNumber INTEGER,
  prUrl TEXT,
  resultSummary TEXT,
  resultJson TEXT,
  baseId TEXT,
  taskId TEXT,
  session_id TEXT
);
```

Important execution fields:

- `attempts` — actual claims only;
- `heartbeatAt` / `leaseExpiresAt` — liveness;
- `workerPid` / `claimToken` — ownership;
- `conversationId` / `parentTaskId` — task graph/context;
- `workspaceId` — isolated workspace assignment;
- `session_id` — runtime session pointer retained only for an explicit continuation result;
- `resultSummary` / `resultJson` — result data;
- `baseId` — idempotency/deduplication support;
- `taskId` — review/orchestrator task association where present.

### conversations

```sql
CREATE TABLE conversations (
  conversationId TEXT PRIMARY KEY,
  repository TEXT NOT NULL,
  issueNumber INTEGER,
  issueUrl TEXT,
  activeTaskId TEXT,
  activePrNumber INTEGER,
  activePrUrl TEXT,
  status TEXT NOT NULL DEFAULT 'OPEN',
  createdAt TEXT NOT NULL,
  updatedAt TEXT NOT NULL
);
```

### conversation_links

```sql
CREATE TABLE conversation_links (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  conversationId TEXT NOT NULL,
  repo TEXT NOT NULL,
  issueNumber INTEGER,
  prNumber INTEGER,
  commentId TEXT,
  taskCommentId TEXT,
  linkType TEXT NOT NULL,
  createdAt TEXT NOT NULL,
  FOREIGN KEY (conversationId) REFERENCES conversations(conversationId)
);
```

SQLite is the source of truth for Manul task state.

## Security and integrity

- User inputs are SQL-escaped before SQL construction.
- Command parsing requires the `/manul` prefix.
- `commentId` and related idempotency mechanisms prevent duplicate event processing.
- Task/attempt markers prevent stale result comments from satisfying a later retry.
- Worker ownership checks prevent one worker from finalizing another worker's task.

## Result and PR verification

Repository-change tasks must:

- commit on a non-base task branch;
- push the branch;
- create/verify a concrete PR;
- report the verified PR URL.

The daemon may create a missing PR when `autoCreatePr` is enabled, but a `TASK_DONE` is still not accepted without verified PR identity.

Never treat `/compare` or `/pull/new` URLs as proof of a PR.

## Current runtime boundary

Manul executes tasks through
`AgentExecutionController` → `AgentExecutor` → a backend adapter; the daemon
never invokes an adapter script directly.

- Every task uses automation.agentRuntime (default openclaw), regardless of whether a canonical role was selected.
- OpenCode receives the role through native --agent <role>; OpenClaw, Codex, and Claude Code receive canonical role instructions in the task prompt. OpenClaw uses its main entry point and does not treat a canonical role as an OpenClaw config-agent ID.
- Unknown/unconfigured roles fail closed before dispatch. The installer removes the obsolete automation.roleRuntime key from existing configs.

The adapter owns runtime session mechanics. Manul persists
`processed_comments.session_id` only when the current claim returns
`NEEDS_CONTINUATION` with a non-empty ID, and clears it on any other result.
This write is scoped to the current task claim. The workspace/context mapping is
preserved when the runtime session pointer is cleared. This runtime continuation
is not the same as the user-input command `/manul continue <answer>`.

The canonical source for Manul code remains
`~/.manul-repo/skills/manul-github-bot/`; `~/.manul` is the runtime
directory for configuration, state, logs, locks, and workspace data. Existing configuration files are migrated by the installer to remove the obsolete automation.roleRuntime key. The sole backend selector is automation.agentRuntime; when omitted, manul-paths.sh defaults it to openclaw.

## Testing

Protocol tests:

```bash
bash skills/manul-github-bot/test_github_control_protocol.sh
bash skills/manul-github-bot/test_github_control_integration.sh
```

For behavioural changes, also run the relevant daemon/concurrency/review workflow tests.


## SDD routing and prerequisites

A repository opts into SDD only by merging the root
`/.specification/config.yaml` with `mode: specification-driven`. Missing
configuration leaves the standard workflow unchanged.

- Only explicit `/manul sdd bootstrap` may initialize a repository.
- `/manul sdd <task>` fails when configuration is missing; it does not
  bootstrap implicitly.
- Ordinary `IMPLEMENT` and `REVIEW_FIX` tasks in an initialized SDD
  repository are routed to the Orchestrator with the SDD skill context.
  The Orchestrator delegates the lifecycle to the `sdd` agent.
- `TEAM` tasks (`/manul team`) in an SDD repository are routed directly to
  the SDD lifecycle owner with both SDD and Team contracts. Team configuration
  cannot weaken SDD specification or human-approval gates.
- Direct implementation-role shorthand is blocked for these tasks.
- Manul verifies the `agents[]` allow-list, canonical role files and the
  shared SDD skill before model invocation. OpenCode native role availability
  is checked as well. Missing prerequisites fail closed, with no default-agent
  fallback.
- The same SDD agent and skill are used by local OpenCode and Manul. The agent
  must not depend on Manul's runtime session or database.

The task dispatcher persists SDD checkpoint blocks in Manul's SQLite workflow
registry. Checkpoints are keyed by workflow ID and conversation, and the latest
state is added to subsequent task context. Human approval remains a GitHub
PR/merge event and must be independently revalidated before progressing.
