#!/usr/bin/env python3
"""Read-only Manul runtime diagnostics.

This command intentionally does not import the runtime shell libraries,
because those libraries may create directories or normalize files as a side
effect. All database connections use SQLite read-only mode.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any


VERSION = 1
EXPECTED_EVENT_TRIGGERS = {
    "task_events_after_task_insert",
    "task_events_after_status_change",
    "task_events_after_attempt_change",
    "task_events_before_task_delete",
    "task_events_prevent_update",
}
EXPECTED_EVENT_INDEXES = {
    "idx_task_events_task_time",
    "idx_task_events_repository_time",
    "idx_task_events_type_time",
    "idx_task_events_time",
}
REQUIRED_RUNTIME_LINKS = (
    "manul-daemon.sh",
    "manul-status.sh",
    "manul-doctor.py",
    "poll.sh",
    "watchdog.sh",
    "task-event-store.sh",
)
REQUIRED_COMMANDS = ("bash", "zsh", "git", "gh", "jq", "sqlite3", "curl", "flock", "ps")


def utc_now() -> dt.datetime:
    return dt.datetime.now(dt.timezone.utc)


def parse_timestamp(value: Any) -> dt.datetime | None:
    if value is None:
        return None
    text = str(value).strip()
    if not text:
        return None
    try:
        parsed = dt.datetime.fromisoformat(text.replace("Z", "+00:00"))
    except ValueError:
        try:
            parsed = dt.datetime.strptime(text, "%Y-%m-%d %H:%M:%S")
        except ValueError:
            return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=dt.timezone.utc)
    return parsed.astimezone(dt.timezone.utc)


class Doctor:
    def __init__(self) -> None:
        self.manul_dir = Path(os.environ.get("MANUL_DIR", str(Path.home() / ".manul"))).expanduser()
        self.state_dir = Path(os.environ.get("MANUL_STATE_DIR", str(self.manul_dir / "state"))).expanduser()
        self.db_path = Path(os.environ.get("MANUL_DB", str(self.state_dir / "manul.db"))).expanduser()
        self.log_dir = Path(os.environ.get("MANUL_LOG_DIR", str(self.manul_dir / "logs"))).expanduser()
        self.locks_dir = Path(os.environ.get("MANUL_LOCKS_DIR", str(self.state_dir / "locks"))).expanduser()
        self.workspace_dir = Path(os.environ.get("MANUL_WORKSPACE", str(self.manul_dir / "workspace"))).expanduser()
        self.config_path = Path(os.environ.get("MANUL_CONFIG", str(self.manul_dir / "config.json"))).expanduser()
        self.checks: list[dict[str, Any]] = []
        self.config: dict[str, Any] = {}
        self.db = None

    def add(self, name: str, status: str, message: str, **details: Any) -> None:
        record: dict[str, Any] = {"name": name, "status": status, "message": message}
        if details:
            record["details"] = details
        self.checks.append(record)

    def inspect_dependencies(self) -> None:
        missing = [command for command in REQUIRED_COMMANDS if shutil.which(command) is None]
        if missing:
            self.add("runtime dependencies", "fail", "Required commands are missing", missing=missing)
        else:
            self.add("runtime dependencies", "ok", "Required runtime commands are available")

        if shutil.which("python3") is None:
            self.add("python runtime", "fail", "python3 is not available")
        else:
            self.add("python runtime", "ok", f"Python {sys.version_info.major}.{sys.version_info.minor} is available")

    def inspect_config(self) -> None:
        if not self.config_path.is_file():
            self.add("configuration", "fail", "config.json is missing", path=str(self.config_path))
            return
        try:
            with self.config_path.open("r", encoding="utf-8") as handle:
                loaded = json.load(handle)
        except (OSError, UnicodeError, json.JSONDecodeError) as error:
            self.add("configuration", "fail", "config.json cannot be read as valid JSON", error=str(error))
            return
        if not isinstance(loaded, dict):
            self.add("configuration", "fail", "config.json root must be a JSON object")
            return
        self.config = loaded
        self.add("configuration", "ok", "config.json is valid JSON", path=str(self.config_path))

        raw_automation = loaded.get("automation")
        if not isinstance(raw_automation, dict):
            self.add("automation configuration", "warn", "automation must be a JSON object; defaults will be used")
            automation = {}
        else:
            automation = raw_automation
        runtime = os.environ.get(
            "AGENT_RUNTIME",
            os.environ.get("MANUL_AGENT_RUNTIME", str(automation.get("agentRuntime", "openclaw"))),
        )
        if runtime not in {"openclaw", "opencode", "codex", "claude-code"}:
            self.add("agent runtime", "fail", "Configured agent runtime is unsupported", runtime=runtime)
        else:
            self.add("agent runtime", "ok", f"Agent runtime: {runtime}", runtime=runtime)

        max_workers = automation.get("maxConcurrentTasks", 1)
        if not isinstance(max_workers, int) or isinstance(max_workers, bool) or max_workers < 1:
            self.add("worker configuration", "fail", "automation.maxConcurrentTasks must be a positive integer")
        else:
            self.add("worker configuration", "ok", f"Configured worker concurrency: {max_workers}", expected_workers=max_workers)

        for key, default in (("heartbeatTimeout", 900), ("leaseTimeout", 900)):
            value = automation.get(key, default)
            if not isinstance(value, int) or isinstance(value, bool) or value < 1:
                self.add(f"automation.{key}", "warn", f"{key} should be a positive integer", value=value)

        repositories = loaded.get("repositories")
        if isinstance(repositories, list):
            self.add("repository configuration", "ok", f"Configured repositories: {len(repositories)}", count=len(repositories))
        else:
            self.add("repository configuration", "warn", "repositories is missing or is not an array")

        automation_enabled = automation.get("enabled", True)
        if automation_enabled is False:
            self.add("automation setting", "info", "automation.enabled is false in config.json")

    def inspect_runtime_directory(self) -> None:
        if not self.manul_dir.is_dir():
            self.add("runtime directory", "fail", "Manul runtime directory is missing", path=str(self.manul_dir))
            return
        self.add("runtime directory", "ok", "Manul runtime directory exists", path=str(self.manul_dir))

        missing: list[str] = []
        broken: list[str] = []
        regular: list[str] = []
        invalid: list[str] = []
        for name in REQUIRED_RUNTIME_LINKS:
            entry = self.manul_dir / name
            if not entry.exists() and not entry.is_symlink():
                missing.append(name)
            elif entry.is_symlink():
                try:
                    resolved = entry.resolve(strict=True)
                    if not resolved.is_file():
                        invalid.append(name)
                except (OSError, RuntimeError):
                    broken.append(name)
            elif entry.is_file():
                regular.append(name)
            else:
                invalid.append(name)
        if missing or broken or regular or invalid:
            self.add(
                "runtime entrypoints",
                "warn",
                "One or more runtime entrypoints are missing, broken or not symlinked",
                missing=missing,
                broken=broken,
                regular_files=regular,
                invalid=invalid,
            )
        else:
            self.add("runtime entrypoints", "ok", "Core runtime entrypoints are deployed as valid symlinks")

    @staticmethod
    def read_pid_file(path: Path) -> int | None:
        try:
            value = path.read_text(encoding="utf-8").strip()
        except OSError:
            return None
        if not value.isdigit() or int(value) < 1:
            return -1
        return int(value)

    @staticmethod
    def process_info(pid: int) -> tuple[bool, str]:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return False, ""
        except PermissionError:
            pass
        except OSError:
            return False, ""
        try:
            result = subprocess.run(
                ["ps", "-ww", "-p", str(pid), "-o", "command="],
                check=False,
                capture_output=True,
                text=True,
                timeout=3,
            )
        except (OSError, subprocess.TimeoutExpired):
            return True, ""
        command = result.stdout.strip()
        if not command:
            return False, ""
        return True, command

    def inspect_pid_marker(self, label: str, path: Path, expected_tokens: tuple[str, ...]) -> tuple[str, int | None, str]:
        pid = self.read_pid_file(path)
        if pid is None:
            return "missing", None, ""
        if pid == -1:
            self.add(label, "warn", "PID file contains an invalid PID", path=str(path))
            return "invalid", None, ""
        alive, command = self.process_info(pid)
        if not alive:
            self.add(label, "warn", "PID file points to a process that is not running", pid=pid, path=str(path))
            return "stale", pid, ""
        if expected_tokens and not all(token in command for token in expected_tokens):
            self.add(label, "warn", "PID is alive but does not match the expected Manul process", pid=pid, command=command[:240])
            return "mismatch", pid, command
        self.add(label, "ok", "Process is running", pid=pid, command=command[:240])
        return "running", pid, command

    def inspect_processes(self) -> None:
        enabled = (self.manul_dir / ".enabled").is_file()
        if enabled:
            self.add("automation marker", "ok", "Manul is intentionally enabled")
        else:
            self.add("automation marker", "info", "Manul is intentionally disabled (.enabled marker is absent)")

        automation = self.config.get("automation")
        if not isinstance(automation, dict):
            automation = {}
        if automation.get("enabled") is False and enabled:
            self.add("automation marker consistency", "warn", "config.json disables automation but the .enabled marker is present")

        daemon_state, daemon_pid, _ = self.inspect_pid_marker(
            "daemon supervisor", self.locks_dir / "daemon.pid", ("manul-daemon.sh",)
        )
        poller_state, poller_pid, _ = self.inspect_pid_marker(
            "poller", self.manul_dir / "poller.pid", ("manul-daemon.sh", "--poller")
        )

        worker_files = sorted(self.manul_dir.glob("worker-*.pid"), key=lambda item: item.name)
        worker_states: list[str] = []
        for worker_file in worker_files:
            match = __import__("re").fullmatch(r"worker-(\d+)\.pid", worker_file.name)
            worker_name = f"worker {match.group(1)}" if match else worker_file.name
            state, pid, _ = self.inspect_pid_marker(worker_name, worker_file, ("manul-daemon.sh", "--worker"))
            worker_states.append(state)

        if daemon_state == "running":
            if not enabled:
                self.add("disabled process state", "warn", "Daemon process is running while the .enabled marker is absent")
            if poller_state != "running":
                self.add("poller supervision", "warn", "Daemon is running but its poller process is not confirmed")
            try:
                expected = int(automation.get("maxConcurrentTasks", 1))
            except (TypeError, ValueError):
                expected = 1
            running_workers = sum(state == "running" for state in worker_states)
            if running_workers < expected:
                self.add("worker supervision", "warn", "Fewer live workers than configured", expected=expected, running=running_workers)
            else:
                self.add("worker supervision", "ok", f"Live workers: {running_workers}", expected=expected)
        elif enabled:
            self.add("daemon supervision", "warn", "Manul is enabled but the daemon supervisor is not confirmed running")
            if poller_state == "running" or any(state == "running" for state in worker_states):
                self.add("orphan processes", "warn", "Poller or worker process is running without a confirmed supervisor")
        elif poller_state == "running" or any(state == "running" for state in worker_states):
            self.add("disabled child processes", "warn", "Poller or worker is running while automation is disabled")

    def open_database(self):
        if not self.db_path.is_file() or self.db_path.stat().st_size == 0:
            self.add("SQLite database", "fail", "Manul database is missing or empty", path=str(self.db_path))
            return None
        try:
            import sqlite3

            uri = self.db_path.resolve().as_uri() + "?mode=ro"
            connection = sqlite3.connect(uri, uri=True, timeout=5.0)
            connection.row_factory = sqlite3.Row
            connection.execute("PRAGMA query_only = ON")
            quick_check = [row[0] for row in connection.execute("PRAGMA quick_check(1)").fetchall()]
            if quick_check != ["ok"]:
                self.add("SQLite integrity", "fail", "SQLite quick_check reported a problem", results=quick_check[:10])
            else:
                self.add("SQLite integrity", "ok", "SQLite quick_check passed")
            self.add("SQLite database", "ok", "Manul database opened read-only", path=str(self.db_path))
            return connection
        except Exception as error:  # SQLite exceptions vary by runtime version.
            self.add("SQLite database", "fail", "Manul database could not be opened read-only", error=str(error))
            return None

    @staticmethod
    def table_names(connection) -> set[str]:
        rows = connection.execute("SELECT name FROM sqlite_master WHERE type='table'").fetchall()
        return {str(row[0]) for row in rows}

    @staticmethod
    def table_columns(connection, table: str) -> set[str]:
        rows = connection.execute(f'PRAGMA table_info("{table}")').fetchall()
        return {str(row[1]) for row in rows}

    def inspect_database(self) -> None:
        connection = self.open_database()
        if connection is None:
            return
        self.db = connection
        try:
            tables = self.table_names(connection)
            if "processed_comments" not in tables:
                self.add("task queue schema", "fail", "processed_comments table is missing")
                return

            columns = self.table_columns(connection, "processed_comments")
            if not {"commentId", "status"}.issubset(columns):
                self.add("task queue schema", "fail", "processed_comments is missing required task identity/status columns")
                return
            status_rows = connection.execute(
                "SELECT status, COUNT(*) AS count FROM processed_comments GROUP BY status ORDER BY status"
            ).fetchall()
            counts = {str(row["status"]): int(row["count"]) for row in status_rows}
            self.add("task queue", "ok", "Task queue is readable", statuses=counts, total=sum(counts.values()))

            if "task_events" in tables:
                triggers = {
                    str(row[0])
                    for row in connection.execute(
                        "SELECT name FROM sqlite_master WHERE type='trigger' AND name LIKE 'task_events_%'"
                    ).fetchall()
                }
                indexes = {
                    str(row[0])
                    for row in connection.execute(
                        "SELECT name FROM sqlite_master WHERE type='index' AND name LIKE 'idx_task_events_%'"
                    ).fetchall()
                }
                event_count = int(connection.execute("SELECT COUNT(*) FROM task_events").fetchone()[0])
                missing_triggers = sorted(EXPECTED_EVENT_TRIGGERS - triggers)
                missing_indexes = sorted(EXPECTED_EVENT_INDEXES - indexes)
                if missing_triggers or missing_indexes:
                    self.add(
                        "task event store",
                        "warn",
                        "Lifecycle event store exists but its schema is incomplete",
                        events=event_count,
                        missing_triggers=missing_triggers,
                        missing_indexes=missing_indexes,
                    )
                else:
                    self.add("task event store", "ok", "Lifecycle event store and indexes are installed", events=event_count)
            else:
                self.add("task event store", "warn", "task_events table is missing; lifecycle history is not available")

            if "workspaces" in tables:
                workspace_rows = connection.execute(
                    "SELECT status, COUNT(*) AS count FROM workspaces GROUP BY status ORDER BY status"
                ).fetchall()
                workspace_counts = {str(row["status"]): int(row["count"]) for row in workspace_rows}
                busy = workspace_counts.get("BUSY", 0)
                self.add(
                    "workspace pool",
                    "ok",
                    f"Workspace pool is readable ({busy} busy)",
                    statuses=workspace_counts,
                    contexts=(
                        int(connection.execute("SELECT COUNT(*) FROM workspace_contexts").fetchone()[0])
                        if "workspace_contexts" in tables
                        else None
                    ),
                )
            else:
                self.add("workspace pool", "warn", "workspaces table is missing")

            self.inspect_running_tasks(connection, columns)
        except Exception as error:
            self.add("SQLite diagnostics", "fail", "Could not inspect the Manul database schema", error=str(error))
        finally:
            connection.close()
            self.db = None

    def inspect_running_tasks(self, connection, columns: set[str]) -> None:
        if "status" not in columns:
            return
        optional = ("repository", "issueNumber", "workerPid", "heartbeatAt", "leaseExpiresAt", "agentStartedAt", "workspaceId", "claimToken")
        selections = ["commentId", "status"]
        for name in optional:
            selections.append(f'"{name}"' if name in columns else f'NULL AS "{name}"')
        order_by = "createdAt" if "createdAt" in columns else "commentId"
        query = "SELECT " + ", ".join(selections) + f" FROM processed_comments WHERE status='running' ORDER BY \"{order_by}\""
        rows = connection.execute(query).fetchall()
        if not rows:
            self.add("running tasks", "ok", "No task is currently marked running", count=0)
            return

        automation = self.config.get("automation") if isinstance(self.config.get("automation"), dict) else {}
        heartbeat_timeout = automation.get("heartbeatTimeout", 900)
        lease_timeout = automation.get("leaseTimeout", 900)
        heartbeat_timeout = heartbeat_timeout if isinstance(heartbeat_timeout, int) and heartbeat_timeout > 0 else 900
        lease_timeout = lease_timeout if isinstance(lease_timeout, int) and lease_timeout > 0 else 900
        now = utc_now()
        issues: list[dict[str, Any]] = []
        healthy = 0

        for row in rows:
            task_id = str(row["commentId"])
            worker_pid = row["workerPid"]
            worker_alive: bool | None = None
            if isinstance(worker_pid, int) and worker_pid > 0:
                worker_alive, _ = self.process_info(worker_pid)

            heartbeat_at = parse_timestamp(row["heartbeatAt"])
            lease_until = parse_timestamp(row["leaseExpiresAt"])
            agent_started = parse_timestamp(row["agentStartedAt"])
            heartbeat_age = int((now - heartbeat_at).total_seconds()) if heartbeat_at else None
            lease_remaining = int((lease_until - now).total_seconds()) if lease_until else None
            heartbeat_stale = heartbeat_age is None or heartbeat_age > heartbeat_timeout
            lease_expired = lease_remaining is None or lease_remaining < 0

            # A worker can briefly own a task before it has entered agent
            # execution and started its heartbeat. Do not flag that startup gap
            # when its worker PID is alive and its lease remains valid.
            pre_execution = agent_started is None and worker_alive is True and not lease_expired
            if pre_execution:
                healthy += 1
                continue

            reasons: list[str] = []
            if worker_alive is False:
                reasons.append("worker process is not running")
            elif worker_pid is None:
                reasons.append("worker PID is missing")
            if heartbeat_stale:
                reasons.append("heartbeat is missing or stale")
            if lease_expired:
                reasons.append("lease is missing or expired")

            if reasons:
                issues.append(
                    {
                        "task_id": task_id,
                        "repository": row["repository"],
                        "issue": row["issueNumber"],
                        "worker_pid": worker_pid,
                        "heartbeat_age_seconds": heartbeat_age,
                        "lease_remaining_seconds": lease_remaining,
                        "reasons": reasons,
                    }
                )
            else:
                healthy += 1

        if issues:
            self.add(
                "running task leases",
                "warn",
                f"{len(issues)} running task(s) have suspicious worker/heartbeat/lease state",
                running=len(rows),
                healthy=healthy,
                issues=issues,
            )
        else:
            self.add("running task leases", "ok", f"Running task ownership looks healthy ({len(rows)})", running=len(rows))

    def result(self) -> dict[str, Any]:
        statuses = [check["status"] for check in self.checks]
        failures = statuses.count("fail")
        warnings = statuses.count("warn")
        overall = "failed" if failures else "warning" if warnings else "ok"
        return {
            "tool": "manul-doctor",
            "version": VERSION,
            "overall": overall,
            "summary": {
                "ok": statuses.count("ok") + statuses.count("info"),
                "warnings": warnings,
                "failures": failures,
            },
            "checks": self.checks,
        }

    def run(self) -> dict[str, Any]:
        self.inspect_dependencies()
        self.inspect_runtime_directory()
        self.inspect_config()
        self.inspect_processes()
        self.inspect_database()
        return self.result()


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Inspect Manul configuration, processes, SQLite state and task leases without changing anything."
    )
    parser.add_argument("--json", action="store_true", help="print machine-readable JSON")
    args = parser.parse_args()

    doctor = Doctor()
    result = doctor.run()
    if args.json:
        print(json.dumps(result, indent=2, sort_keys=True))
    else:
        print("Manul Doctor — read-only diagnostics")
        print(f"Runtime: {doctor.manul_dir}")
        print()
        for check in result["checks"]:
            status = check["status"].upper()
            print(f"[{status:<4}] {check['name']}: {check['message']}")
            details = check.get("details")
            if details:
                print("       " + json.dumps(details, ensure_ascii=False, sort_keys=True))
        print()
        summary = result["summary"]
        print(
            f"Overall: {result['overall'].upper()} "
            f"({summary['ok']} ok/info, {summary['warnings']} warning(s), {summary['failures']} failure(s))"
        )
        print("Read-only: no tasks, leases, processes, files or configuration were changed.")

    if result["overall"] == "failed":
        return 2
    if result["overall"] == "warning":
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
