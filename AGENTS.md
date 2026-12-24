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

## Shared documentation standard

This repository uses the shared Globalskills `documentation-standard` skill
for documentation quality and lifecycle rules. Before creating, updating,
reviewing, or reorganizing project documentation, load and follow that skill
from the local agent skill system. Its canonical source is
https://github.com/mariuszmarzec/globalskills/tree/master/skills/documentation-standard.

If the skill is unavailable, report the missing prerequisite and do not claim
to have applied the standard. If documentation changes are required for the
task, treat the missing skill as a blocker rather than guessing. Globalskills
owns the shared standard; this repository owns its documentation and source
of truth. Do not copy the full skill into this repository or impose a
one-size-fits-all documentation layout.

If `.specification/config.yaml` enables Full SDD, also load and follow the
Globalskills `specification-driven-development` skill. Full SDD approval and
traceability gates take precedence; Soft SDD must never weaken them.

## Soft documentation sync
For every change, check whether the skill, architecture, contracts, operator
guides, or user-facing CLI documentation would become incomplete or misleading.
Update the affected canonical page in the same change. A behavior-neutral
refactor does not need a docs edit if behavior and contracts remain unchanged;
state why in the completion summary. Do not create a parallel SDD system or
duplicate the detailed skill specifications.

Before finishing, report tests/verification and documentation paths changed
(or why no update was required).
