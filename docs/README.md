# Manul documentation

Manul is a local GitHub task orchestrator. It polls configured task sources,
maintains a durable SQLite queue, provisions isolated repository workspaces,
runs configured agent runtimes, verifies delivery, and reports results to the
originating task conversation.

## Canonical sources

- [Root README](../README.md) — ownership model, installation, update and operator commands.
- [Canonical Manul skill](../skills/manul-github-bot/SKILL.md) — task orchestration behavior and operational contract.
- [Skill-level agent instructions](../skills/manul-github-bot/AGENTS.md) — detailed change rules for the runtime skill.
- [Architecture](../skills/manul-github-bot/ARCHITECTURE.md) — components and lifecycle.
- [Contracts](../skills/manul-github-bot/CONTRACTS.md) — detailed behavioral contracts.
- [GitHub control protocol](../skills/manul-github-bot/GITHUB_CONTROL_PROTOCOL.md) — control-plane protocol.
- [Local interface](../skills/manul-github-bot/LOCAL_INTERFACE.md) — CLI/local interface.
- [Monitors](../skills/manul-github-bot/MONITORS.md) — monitor lifecycle and behavior.

## Ownership boundary

This repository owns Manul runtime, installer, adapter, operational-contract,
and runtime-test sources. Shared agent definitions and host-specific launcher
integrations are maintained in their owning repositories. Runtime state lives
outside the source repository and must not be overwritten by source updates.

## Documentation maintenance

Update the canonical skill pages when runtime contracts change. Update the
root README for operator-visible install/update or ownership changes. Keep this
page as a navigation index; do not duplicate the detailed contracts here.
