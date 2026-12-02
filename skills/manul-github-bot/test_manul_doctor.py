#!/usr/bin/env python3
"""Regression tests for the read-only Manul doctor command."""

from __future__ import annotations

import hashlib
import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT_DIR = Path(__file__).resolve().parent
DOCTOR = SCRIPT_DIR / "manul-doctor.py"
RUNTIME_LINKS = (
    "manul-daemon.sh",
    "manul-status.sh",
    "manul-doctor.py",
    "poll.sh",
    "watchdog.sh",
    "task-event-store.sh",
)


class ManulDoctorTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="manul-doctor-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.runtime = self.root / "manul"
        self.state = self.runtime / "state"
        self.logs = self.runtime / "logs"
        self.locks = self.state / "locks"
        self.workspaces = self.runtime / "workspace"
        for directory in (self.state, self.logs, self.locks, self.workspaces):
            directory.mkdir(parents=True, exist_ok=True)

        self.config_path = self.runtime / "config.json"
        self.config = {
            "enabled": True,
            "repositories": ["owner/repo"],
            "automation": {
                "enabled": True,
                "agentRuntime": "opencode",
                "maxConcurrentTasks": 1,
                "heartbeatTimeout": 900,
                "leaseTimeout": 900,
            },
        }
        self.write_config()
        self.db_path = self.state / "manul.db"
        self.create_database()
        for name in RUNTIME_LINKS:
            target = SCRIPT_DIR / name
            self.assertTrue(target.is_file(), f"fixture target missing: {target}")
            (self.runtime / name).symlink_to(target)

    def write_config(self) -> None:
        self.config_path.write_text(json.dumps(self.config, indent=2), encoding="utf-8")

    def create_database(self, *, legacy: bool = False) -> None:
        connection = sqlite3.connect(self.db_path)
        connection.executescript(
            """
            CREATE TABLE processed_comments (
              commentId TEXT PRIMARY KEY,
              status TEXT NOT NULL,
              repository TEXT,
              issueNumber INTEGER,
              attempts INTEGER NOT NULL DEFAULT 0,
              workerPid INTEGER,
              heartbeatAt TEXT,
              leaseExpiresAt TEXT,
              agentStartedAt TEXT,
              workspaceId TEXT,
              claimToken TEXT,
              createdAt TEXT
            );
            CREATE TABLE task_events (
              eventId INTEGER PRIMARY KEY,
              taskId TEXT NOT NULL,
              repository TEXT,
              eventType TEXT,
              occurredAt TEXT
            );
            CREATE INDEX idx_task_events_task_time ON task_events(taskId, occurredAt, eventId);
            CREATE INDEX idx_task_events_repository_time ON task_events(repository, occurredAt);
            CREATE INDEX idx_task_events_type_time ON task_events(eventType, occurredAt);
            CREATE INDEX idx_task_events_time ON task_events(occurredAt, eventId);
            CREATE TRIGGER task_events_after_task_insert AFTER INSERT ON processed_comments
              BEGIN SELECT 1; END;
            CREATE TRIGGER task_events_after_status_change AFTER UPDATE OF status ON processed_comments
              BEGIN SELECT 1; END;
            CREATE TRIGGER task_events_after_attempt_change AFTER UPDATE OF attempts ON processed_comments
              BEGIN SELECT 1; END;
            CREATE TRIGGER task_events_before_task_delete BEFORE DELETE ON processed_comments
              BEGIN SELECT 1; END;
            CREATE TRIGGER task_events_prevent_update BEFORE UPDATE ON task_events
              BEGIN SELECT RAISE(ABORT, 'task_events is append-only'); END;
            CREATE TABLE workspaces (
              workspaceId TEXT PRIMARY KEY,
              workspacePath TEXT NOT NULL,
              status TEXT NOT NULL,
              currentTaskId TEXT,
              lastUsedAt TEXT
            );
            CREATE TABLE workspace_contexts (
              contextId TEXT PRIMARY KEY,
              parentContextId TEXT,
              workspaceId TEXT NOT NULL,
              repository TEXT,
              prNumber INTEGER,
              createdAt TEXT,
              lastUsedAt TEXT
            );
            """
        )
        connection.execute(
            "INSERT INTO task_events(taskId, repository, eventType, occurredAt) VALUES ('old-task', 'owner/repo', 'TASK_HISTORY_BASELINE', '2026-12-01T10:00:00Z')"
        )
        connection.commit()
        connection.close()

    def env(self) -> dict[str, str]:
        result = os.environ.copy()
        result.update(
            {
                "MANUL_DIR": str(self.runtime),
                "MANUL_STATE_DIR": str(self.state),
                "MANUL_DB": str(self.db_path),
                "MANUL_LOG_DIR": str(self.logs),
                "MANUL_LOCKS_DIR": str(self.locks),
                "MANUL_WORKSPACE": str(self.workspaces),
                "MANUL_CONFIG": str(self.config_path),
            }
        )
        return result

    def run_doctor(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(DOCTOR), *args],
            env=self.env(),
            text=True,
            capture_output=True,
            check=False,
            timeout=15,
        )

    @staticmethod
    def digest(path: Path) -> str:
        return hashlib.sha256(path.read_bytes()).hexdigest()

    def test_healthy_runtime_reports_ok_and_is_read_only(self) -> None:
        db_digest = self.digest(self.db_path)
        config_digest = self.digest(self.config_path)
        db_mtime = self.db_path.stat().st_mtime_ns
        config_mtime = self.config_path.stat().st_mtime_ns
        result = self.run_doctor("--json")

        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["overall"], "ok", payload)
        by_name = {item["name"]: item for item in payload["checks"]}
        self.assertEqual(by_name["SQLite integrity"]["status"], "ok")
        self.assertEqual(by_name["task event store"]["status"], "ok")
        self.assertEqual(by_name["workspace pool"]["status"], "ok")
        self.assertEqual(by_name["automation marker"]["status"], "info")
        self.assertEqual(self.digest(self.db_path), db_digest)
        self.assertEqual(self.digest(self.config_path), config_digest)
        self.assertEqual(self.db_path.stat().st_mtime_ns, db_mtime)
        self.assertEqual(self.config_path.stat().st_mtime_ns, config_mtime)
        self.assertFalse((self.runtime / ".enabled").exists())

    def test_running_task_with_expired_heartbeat_and_lease_is_reported(self) -> None:
        self.config["automation"]["heartbeatTimeout"] = 60
        self.config["automation"]["leaseTimeout"] = 60
        self.write_config()
        connection = sqlite3.connect(self.db_path)
        connection.execute(
            """
            INSERT INTO processed_comments
              (commentId, status, repository, issueNumber, attempts, workerPid,
               heartbeatAt, leaseExpiresAt, agentStartedAt, createdAt)
            VALUES (?, 'running', ?, ?, 2, ?, ?, ?, ?, ?)
            """,
            (
                "issue:42",
                "owner/repo",
                42,
                os.getpid(),
                "2000-01-01T00:00:00Z",
                "2000-01-01T00:00:00Z",
                "2000-01-01T00:00:00Z",
                "2000-01-01T00:00:00Z",
            ),
        )
        connection.commit()
        connection.close()
        db_digest = self.digest(self.db_path)

        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["overall"], "warning")
        lease_check = next(item for item in payload["checks"] if item["name"] == "running task leases")
        self.assertEqual(lease_check["status"], "warn")
        issue = lease_check["details"]["issues"][0]
        self.assertEqual(issue["task_id"], "issue:42")
        self.assertIn("heartbeat is missing or stale", issue["reasons"])
        self.assertIn("lease is missing or expired", issue["reasons"])
        self.assertEqual(self.digest(self.db_path), db_digest)

    def test_invalid_agent_runtime_is_a_failure(self) -> None:
        self.config["automation"]["agentRuntime"] = "unknown-runtime"
        self.write_config()
        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        self.assertEqual(payload["overall"], "failed")
        runtime_check = next(item for item in payload["checks"] if item["name"] == "agent runtime")
        self.assertEqual(runtime_check["status"], "fail")

    def test_invalid_json_config_is_reported_without_crashing(self) -> None:
        self.config_path.write_text('{"automation": ', encoding="utf-8")
        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        config_check = next(item for item in payload["checks"] if item["name"] == "configuration")
        self.assertEqual(config_check["status"], "fail")

    def test_missing_database_is_reported(self) -> None:
        self.db_path.unlink()
        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 2, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        database_check = next(item for item in payload["checks"] if item["name"] == "SQLite database")
        self.assertEqual(database_check["status"], "fail")

    def test_legacy_task_schema_without_created_at_is_tolerated(self) -> None:
        self.db_path.unlink()
        connection = sqlite3.connect(self.db_path)
        connection.execute(
            "CREATE TABLE processed_comments (commentId TEXT PRIMARY KEY, status TEXT NOT NULL)"
        )
        connection.execute(
            "INSERT INTO processed_comments(commentId, status) VALUES ('legacy-task', 'running')"
        )
        connection.commit()
        connection.close()

        result = self.run_doctor("--json")
        self.assertNotEqual(result.returncode, 2, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        queue_check = next(item for item in payload["checks"] if item["name"] == "task queue")
        self.assertEqual(queue_check["status"], "ok")
        self.assertNotIn(
            "SQLite diagnostics",
            [item["name"] for item in payload["checks"]],
        )

    def test_enabled_marker_without_supervisor_is_reported(self) -> None:
        (self.runtime / ".enabled").touch()
        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        daemon_check = next(item for item in payload["checks"] if item["name"] == "daemon supervision")
        self.assertEqual(daemon_check["status"], "warn")

    def test_malformed_automation_object_is_reported_without_crashing(self) -> None:
        self.config["automation"] = []
        self.write_config()
        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        automation_check = next(item for item in payload["checks"] if item["name"] == "automation configuration")
        self.assertEqual(automation_check["status"], "warn")

    def test_config_disabled_while_marker_enabled_is_reported(self) -> None:
        self.config["automation"]["enabled"] = False
        self.write_config()
        (self.runtime / ".enabled").touch()
        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        marker_check = next(item for item in payload["checks"] if item["name"] == "automation marker consistency")
        self.assertEqual(marker_check["status"], "warn")

    def test_live_daemon_without_enabled_marker_is_reported_and_not_stopped(self) -> None:
        fake_daemon = self.root / "manul-daemon.sh"
        fake_daemon.write_text("#!/usr/bin/env bash\nsleep 30 &\nchild=$!\ntrap 'kill \\"$child\\" 2>/dev/null || true; wait \\"$child\\" 2>/dev/null || true; exit 0' TERM\nwait \\"$child\\"\n", encoding="utf-8")
        fake_daemon.chmod(0o755)
        process = subprocess.Popen(
            ["bash", str(fake_daemon)],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        def stop_fixture_process() -> None:
            if process.poll() is None:
                process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)

        self.addCleanup(stop_fixture_process)
        (self.locks / "daemon.pid").write_text(str(process.pid), encoding="utf-8")

        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        disabled_check = next(item for item in payload["checks"] if item["name"] == "disabled process state")
        self.assertEqual(disabled_check["status"], "warn")
        self.assertIsNone(process.poll(), "doctor must not stop or signal live processes")

    def test_directory_cannot_masquerade_as_runtime_symlink(self) -> None:
        poll_link = self.runtime / "poll.sh"
        poll_link.unlink()
        poll_link.mkdir()
        result = self.run_doctor("--json")
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        entry_check = next(item for item in payload["checks"] if item["name"] == "runtime entrypoints")
        self.assertEqual(entry_check["status"], "warn")
        self.assertIn("poll.sh", entry_check["details"]["invalid"])

    def test_text_output_states_read_only_contract(self) -> None:
        result = self.run_doctor()
        self.assertIn("Manul Doctor — read-only diagnostics", result.stdout)
        self.assertIn("Read-only: no tasks, leases, processes, files or configuration were changed.", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=2)
