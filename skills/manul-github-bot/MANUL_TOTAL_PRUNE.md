# Total prune of the default Manul runtime

`manul-total-prune.sh` is an intentionally destructive operator tool for
permanently disabling and clearing the **default** Manul runtime.

## Run

From the canonical source checkout:

```bash
bash "$HOME/.manul-repo/skills/manul-github-bot/manul-total-prune.sh"
```

The script requires the operator to type the exact confirmation
`PRUNE MANUL`. It does not have a dry-run mode.

## Exact scope

The script removes all top-level contents of `~/.manul/` except:

- `~/.manul/config.json`
- `~/.manul/.env` (when present)

This includes the default runtime's SQLite databases and journals, task queue
and history, logs, locks, workspaces, monitor state, PID files, runtime scripts
and symlinks, and the `.enabled` marker. It creates a persistent
`~/.manul.disabled` guard so existing Manul shell functions refuse to invoke
self-repair after the runtime has been intentionally removed. Recovery archives
matching `~/.manul-archive-*` are preserved by default because they may be the
only remaining copy of the old database and workspaces.

It does **not** remove:

- named runtime instances such as `~/.serval` or `~/.lion`;
- the shared source checkout at `~/.manul-repo/`;
- shell configuration such as `~/.zshrc`;
- global OpenCode configuration or other applications' data.

The marker `~/.manul.disabled` is the only file created outside the runtime.
A successful explicit run of `install-manul.sh` removes it after the runtime,
database, symlinks, and active Zsh integration have all passed verification.
Recovery archives are left untouched; review and remove them separately only
after deciding that the old task/workspace state is no longer needed.

This is a runtime prune, not a source-code uninstall. The preserved checkout
can be used to reinstall Manul later. Runtime task history, logs, workspaces,
and archives are permanently discarded.

## Safety sequence

Before deleting runtime contents, the script:

1. Validates that `~/.manul` and `config.json` are real, non-symlinked
   paths, and validates the expected canonical stop/platform scripts.
2. Calls the canonical `start-manul-automation.sh stop` lifecycle path.
3. Requires the `.enabled` marker to be absent, the daemon to report stopped,
   and the Manul watchdog cron entry to be gone.
4. Reads quarantined OpenCode session IDs from the runtime database. If any
   exist, it queries `/api/session/active` and checks the current `.data`
   session-map response shape as well as compatible array responses.
5. Aborts without deleting runtime contents if OpenCode cannot be queried,
   returns an unknown response shape, or reports any quarantined session as
   active.

The lifecycle stop is performed before the session verification. Therefore,
a refused prune can still leave automation stopped, but it retains the runtime
data and workspaces for inspection. The disabled marker is created only after
the stop and session checks succeed, immediately before runtime deletion. The
Zsh integration itself is not edited; the marker makes both already-loaded and
newly-loaded CLI functions fail closed rather than attempting runtime repair.

The script is covered by the hermetic regression test:

```bash
bash skills/manul-github-bot/test_manul_total_prune.sh
```
