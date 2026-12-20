# Agent instructions

## Project documentation
- Start with [docs/README.md](docs/README.md), then read the canonical
  [Manul skill instructions](skills/manul-github-bot/SKILL.md) and any nested
  `AGENTS.md` that applies to the files being changed.
- Keep runtime contracts, task lifecycle, worker orchestration, recovery,
  workspace ownership, CLI behavior, adapters, and installation semantics
  synchronized with implementation.
- Preserve the strict separation between source checkout and user runtime
  state. Never commit live databases, credentials, workspaces, logs, or
  machine-specific runtime files.

## Soft documentation sync
For every change, check whether the skill, architecture, contracts, operator
guides, or user-facing CLI documentation would become incomplete or misleading.
Update the affected canonical page in the same change. A behavior-neutral
refactor does not need a docs edit if behavior and contracts remain unchanged;
state why in the completion summary. Do not create a parallel SDD system or
duplicate the detailed skill specifications.

Before finishing, report tests/verification and documentation paths changed
(or why no update was required).
