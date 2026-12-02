#!/usr/bin/env python3
"""Hermetic regression tests for post-update Manul feedback reports."""

from __future__ import annotations

import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_DIR = Path(__file__).resolve().parent
FEEDBACK = SCRIPT_DIR / "manul-feedback.py"
STATUS = SCRIPT_DIR / "manul-status.sh"


class ManulFeedbackTests(unittest.TestCase):
    def setUp(self) -> None:
        self.temp = tempfile.TemporaryDirectory(prefix="manul-feedback-test-")
        self.root = Path(self.temp.name)
        self.runtime = self.root / "runtime"
        self.logs = self.runtime / "logs"
        self.state = self.runtime / "state"
        self.logs.mkdir(parents=True)
        self.state.mkdir(parents=True)
        self.db = self.state / "manul.db"
        connection = sqlite3.connect(self.db)
        connection.executescript(
            """
            CREATE TABLE system_updates (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                version TEXT NOT NULL, git_sha TEXT NOT NULL, previous_sha TEXT,
                deployed_at TEXT NOT NULL, branch TEXT, reason TEXT NOT NULL
            );
            INSERT INTO system_updates
                (version, git_sha, previous_sha, deployed_at, branch, reason)
            VALUES
                ('v-test', 'new-sha-123456', 'old-sha-654321',
                 '2026-12-01T10:00:00Z', 'master', 'update');
            CREATE TABLE processed_comments (
                commentId TEXT PRIMARY KEY, repository TEXT, issueNumber INTEGER,
                status TEXT, attempts INTEGER DEFAULT 0,
                preExecutionFailures INTEGER DEFAULT 0, createdAt TEXT,
                processedAt TEXT, agentStartedAt TEXT, heartbeatAt TEXT,
                leaseExpiresAt TEXT, workerPid INTEGER
            );
            INSERT INTO processed_comments
                (commentId, repository, issueNumber, status, attempts,
                 preExecutionFailures, createdAt, processedAt)
            VALUES
                ('task-after-failed', 'owner/repo', 10, 'failed', 3, 1,
                 '2026-12-01T10:05:00Z', '2026-12-01T10:30:00Z'),
                ('task-after-done', 'owner/repo', 11, 'completed', 1, 0,
                 '2026-12-01T10:10:00Z', '2026-12-01T10:20:00Z'),
                ('task-before-done', 'owner/repo', 12, 'completed', 1, 0,
                 '2026-12-01T08:00:00Z', '2026-12-01T09:00:00Z'),
                ('task-active-carry', 'owner/repo', 13, 'running', 2, 0,
                 '2026-12-01T09:00:00Z', NULL);
            """
        )
        connection.commit()
        connection.close()
        (self.runtime / "config.json").write_text(
            '{"automation":{"heartbeatTimeout":60,"leaseTimeout":60,"operatorQueryTimeoutSeconds":10}}',
            encoding="utf-8",
        )
        (self.logs / "daemon.log").write_text(
            "[2026-12-01T09:30:00Z] ERROR: old error must be excluded\n"
            "[2026-12-01T10:15:00Z] ERROR: provider.no-route for model test-model\n"
            "[2026-12-01T10:25:00Z] WARN: MCP connection unavailable\n",
            encoding="utf-8",
        )

    def tearDown(self) -> None:
        self.temp.cleanup()

    def run_feedback(self, *args: str, cwd: Path | None = None, extra_env: dict[str, str] | None = None):
        env = os.environ.copy()
        env.pop("DB", None)
        env.pop("MANUL_DB", None)
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [sys.executable, str(FEEDBACK), "--db", str(self.db), "--runtime-dir", str(self.runtime), *args],
            cwd=str(cwd or self.root), env=env, text=True, capture_output=True, check=False,
        )

    def test_report_contains_update_window_and_detected_evidence(self) -> None:
        output = self.root / "report.md"
        result = self.run_feedback("--no-llm", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("new-sha-123456", report)
        self.assertIn("old-sha-654321", report)
        self.assertIn("task-after-failed", report)
        self.assertIn("task-active-carry", report)
        self.assertNotIn("task-before-done", report)
        self.assertNotIn("old error must be excluded", report)
        self.assertIn("provider routing / model", report)
        self.assertIn("MCP connectivity / tools", report)
        self.assertIn("Skipped by --no-llm", report)

    def test_default_output_is_created_in_current_directory(self) -> None:
        output_dir = self.root / "cwd"
        output_dir.mkdir()
        result = self.run_feedback("--no-llm", cwd=output_dir)
        self.assertEqual(result.returncode, 0, result.stderr)
        reports = list(output_dir.glob("manul-feedback-*.md"))
        self.assertEqual(len(reports), 1)
        self.assertIn("Manul post-update feedback report", reports[0].read_text(encoding="utf-8"))

    def test_llm_analysis_uses_runtime_read_only_query_entrypoint(self) -> None:
        query = self.runtime / "manul-query.sh"
        query.write_text(
            "#!/usr/bin/env bash\n"
            "printf '%s\\n' \"$*\" >\"$MANUL_FEEDBACK_TEST_ARGS\"\n"
            "printf '%s\\n' '## LLM conclusion' '- Evidence suggests a provider routing issue.'\n",
            encoding="utf-8",
        )
        query.chmod(0o700)
        output = self.root / "llm-report.md"
        result = self.run_feedback("--out", str(output), extra_env={"MANUL_FEEDBACK_TEST_ARGS": str(self.root / "llm-args.txt")})
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("--analysis-only", (self.root / "llm-args.txt").read_text(encoding="utf-8"))
        report = output.read_text(encoding="utf-8")
        self.assertIn("LLM conclusion", report)
        self.assertIn("provider routing issue", report)

    def test_secrets_are_redacted_from_log_evidence(self) -> None:
        with (self.logs / "daemon.log").open("a", encoding="utf-8") as handle:
            handle.write("[2026-12-01T10:40:00Z] ERROR: token=super-secret-value\n")
            handle.write("[2026-12-01T10:41:00Z] ERROR: ghp_abcdefghijklmnopqrstuvwxyz0123456789\n")
        output = self.root / "redacted.md"
        result = self.run_feedback("--no-llm", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertNotIn("super-secret-value", report)
        self.assertNotIn("ghp_abcdefghijklmnopqrstuvwxyz0123456789", report)
        self.assertIn("[REDACTED]", report)

    def test_status_cli_exposes_feedback_and_default_output(self) -> None:
        output_dir = self.root / "status-cwd"
        output_dir.mkdir()
        env = os.environ.copy()
        env.update({"MANUL_DIR": str(self.runtime), "DB": str(self.db)})
        env.pop("MANUL_DB", None)
        result = subprocess.run(
            ["bash", str(STATUS), "--feedback", "--no-llm"],
            cwd=str(output_dir), env=env, text=True, capture_output=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Feedback report written:", result.stdout)
        self.assertEqual(len(list(output_dir.glob("manul-feedback-*.md"))), 1)

    def test_invalid_update_id_fails_clearly(self) -> None:
        result = self.run_feedback("--no-llm", "--update-id", "999")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Update id 999 was not found", result.stderr)

    def test_since_overrides_update_deployment_timestamp(self) -> None:
        output = self.root / "since-report.md"
        result = self.run_feedback("--no-llm", "--since", "2026-12-01T09:30:00Z", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("Feedback window: 2026-12-01 09:30:00 UTC", report)
        self.assertIn("old error must be excluded", report)
        self.assertIn("task-after-failed", report)
        self.assertNotIn("task-before-done", report)

    def test_since_accepts_date_only_as_utc_midnight(self) -> None:
        output = self.root / "date-report.md"
        result = self.run_feedback("--no-llm", "--since", "2026-12-01", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("Feedback window: 2026-12-01 00:00:00 UTC", report)
        self.assertIn("old error must be excluded", report)

    def test_invalid_since_fails_with_iso8601_hint(self) -> None:
        result = self.run_feedback("--no-llm", "--since", "yesterday")
        self.assertEqual(result.returncode, 2)
        self.assertIn("expected an ISO-8601 date", result.stderr)

    def test_status_cli_forwards_since_date(self) -> None:
        output_dir = self.root / "status-since-cwd"
        output_dir.mkdir()
        env = os.environ.copy()
        env.update({"MANUL_DIR": str(self.runtime), "DB": str(self.db)})
        env.pop("MANUL_DB", None)
        result = subprocess.run(
            ["bash", str(STATUS), "--feedback", "--no-llm", "--since=2026-12-01"],
            cwd=str(output_dir), env=env, text=True, capture_output=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = next(output_dir.glob("manul-feedback-*.md")).read_text(encoding="utf-8")
        self.assertIn("Feedback window: 2026-12-01 00:00:00 UTC", report)

    def test_task_event_history_survives_task_row_retention_and_respects_window(self) -> None:
        connection = sqlite3.connect(self.db)
        connection.executescript(
            """
            CREATE TABLE task_events (
                eventId INTEGER PRIMARY KEY,
                taskId TEXT NOT NULL,
                repository TEXT,
                issueNumber INTEGER,
                eventType TEXT NOT NULL,
                fromStatus TEXT,
                toStatus TEXT,
                occurredAt TEXT NOT NULL,
                attempts INTEGER,
                action TEXT,
                agent TEXT,
                taskSourceType TEXT,
                taskSourceId TEXT
            );
            -- No matching processed_comments row exists: these events are the
            -- retained history after the terminal task row was purged.
            INSERT INTO task_events
                (taskId, repository, issueNumber, eventType, fromStatus, toStatus, occurredAt, attempts)
            VALUES
                ('purged-task', 'owner/repo', 42, 'TASK_HISTORY_BASELINE',
                 NULL, 'running', '2026-12-01T10:01:00Z', 1),
                ('purged-task', 'owner/repo', 42, 'TASK_REQUEUED',
                 'running', 'queued', '2026-12-01T10:03:00Z', 2),
                ('purged-task', 'owner/repo', 42, 'TASK_PURGED',
                 'completed', NULL, '2026-12-01T10:05:00Z', 2),
                ('future-task', 'owner/repo', 43, 'TASK_CREATED',
                 NULL, 'queued', '2026-12-01T10:07:00Z', 0);
            """
        )
        connection.commit()
        connection.close()

        output = self.root / "lifecycle-history.md"
        result = self.run_feedback(
            "--no-llm", "--since", "2026-12-01T10:00:00Z",
            "--until", "2026-12-01T10:06:00Z", "--out", str(output),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("## Task lifecycle history", report)
        self.assertIn("Recorded **3** lifecycle event(s)", report)
        self.assertIn("purged-task", report)
        self.assertIn("TASK_HISTORY_BASELINE", report)
        self.assertIn("TASK_REQUEUED", report)
        self.assertIn("TASK_PURGED", report)
        self.assertIn("Baseline snapshots show each task's state", report)
        self.assertNotIn("future-task", report)

    def test_lifecycle_events_are_classified_and_counted(self) -> None:
        with (self.logs / "lifecycle.log").open("a", encoding="utf-8") as handle:
            handle.write("[2026-12-01T10:16:00Z] TASK_REQUEUED task=issue:10 reason=COMPLETION_MARKER_MISSING\n")
            handle.write("[2026-12-01T10:17:00Z] RECOVERY_START worker=1\n")
            handle.write("[2026-12-01T10:18:00Z] RECOVERY_SKIPPED reason=requeue_transition_not_applied\n")
            handle.write("[2026-12-01T10:19:00Z] VERIFICATION_FAILED task=issue:10\n")
            handle.write("[2026-12-01T10:20:00Z] RUNTIME_FAILURE failure_code=PROVIDER_TRANSIENT_ERROR\n")
            handle.write("[2026-12-01T10:21:00Z] PRE_EXECUTION_FAILURE stage=mcp_preflight\n")
        output = self.root / "lifecycle-report.md"
        result = self.run_feedback("--no-llm", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("recovery / retry", report)
        self.assertIn("task lifecycle / completion protocol", report)
        self.assertIn("runtime / execution failure codes", report)
        self.assertIn("### Lifecycle log event counts", report)
        self.assertIn("| TASK_REQUEUED | 1 |", report)
        self.assertIn("| RECOVERY_START | 1 |", report)
        self.assertIn("| RECOVERY_SKIPPED | 1 |", report)
        self.assertIn("| VERIFICATION_FAILED | 1 |", report)

    def test_log_larger_than_four_mib_is_scanned_streaming(self) -> None:
        large_log = self.logs / "large-daemon.log"
        with large_log.open("w", encoding="utf-8") as handle:
            handle.write("[2026-12-01T10:16:00Z] ERROR: large log fixture marker\n")
            handle.write("x" * (5 * 1024 * 1024))
            handle.write("\n")
        output = self.root / "large-log-report.md"
        result = self.run_feedback("--no-llm", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("large-daemon.log:1", report)

    def test_active_tasks_are_not_lost_behind_terminal_history(self) -> None:
        connection = sqlite3.connect(self.db)
        connection.executemany(
            """INSERT INTO processed_comments
               (commentId, repository, issueNumber, status, attempts, createdAt, processedAt)
               VALUES (?, 'owner/repo', ?, 'completed', 1,
                       '2026-12-01T10:12:00Z', '2026-12-01T10:20:00Z')""",
            [(f"terminal-{index}", 100 + index) for index in range(45)],
        )
        connection.commit()
        connection.close()
        output = self.root / "active-not-truncated.md"
        result = self.run_feedback("--no-llm", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("task-active-carry", report)
        self.assertIn("Active queue size in report: **1**", report)

    def test_until_excludes_later_log_events_and_task_updates(self) -> None:
        with (self.logs / "daemon.log").open("a", encoding="utf-8") as handle:
            handle.write("[2026-12-01T10:35:00Z] ERROR: outside selected interval\n")
        output = self.root / "bounded-report.md"
        result = self.run_feedback(
            "--no-llm", "--since", "2026-12-01T10:00:00Z",
            "--until", "2026-12-01T10:30:00Z", "--out", str(output),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("Feedback window: 2026-12-01 10:00:00 UTC – 2026-12-01 10:30:00 UTC", report)
        self.assertNotIn("outside selected interval", report)
        self.assertIn("task-after-failed", report)

    def test_older_update_defaults_until_next_deployment(self) -> None:
        connection = sqlite3.connect(self.db)
        connection.execute(
            """INSERT INTO system_updates
               (version, git_sha, previous_sha, deployed_at, branch, reason)
               VALUES ('v-test-2', 'newer-sha', 'new-sha-123456',
                       '2026-12-01T10:45:00Z', 'master', 'update')"""
        )
        connection.commit()
        connection.close()
        with (self.logs / "daemon.log").open("a", encoding="utf-8") as handle:
            handle.write("[2026-12-01T10:50:00Z] ERROR: belongs to later deployment\n")
        output = self.root / "update-window-report.md"
        result = self.run_feedback("--no-llm", "--update-id", "1", "--out", str(output))
        self.assertEqual(result.returncode, 0, result.stderr)
        report = output.read_text(encoding="utf-8")
        self.assertIn("Feedback window: 2026-12-01 10:00:00 UTC – 2026-12-01 10:45:00 UTC", report)
        self.assertNotIn("belongs to later deployment", report)

    def test_until_must_be_after_since_and_not_in_future(self) -> None:
        same = self.run_feedback("--no-llm", "--since", "2026-12-01", "--until", "2026-12-01")
        self.assertEqual(same.returncode, 1)
        self.assertIn("--until must be later than --since", same.stderr)
        future = self.run_feedback(
            "--no-llm", "--since", "2026-12-01",
            "--until", "2099-01-01T00:00:00Z",
        )
        self.assertEqual(future.returncode, 1)
        self.assertIn("--until cannot be in the future", future.stderr)

    def test_status_cli_forwards_until_date(self) -> None:
        output_dir = self.root / "status-until-cwd"
        output_dir.mkdir()
        env = os.environ.copy()
        env.update({"MANUL_DIR": str(self.runtime), "DB": str(self.db)})
        env.pop("MANUL_DB", None)
        result = subprocess.run(
            ["bash", str(STATUS), "--feedback", "--no-llm",
             "--since=2026-12-01", "--until=2026-12-01T10:30:00Z"],
            cwd=str(output_dir), env=env, text=True, capture_output=True, check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        report = next(output_dir.glob("manul-feedback-*.md")).read_text(encoding="utf-8")
        self.assertIn("2026-12-01 10:30:00 UTC", report)


if __name__ == "__main__":
    unittest.main(verbosity=2)
