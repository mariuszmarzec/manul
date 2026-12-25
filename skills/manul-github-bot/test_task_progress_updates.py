import importlib.util
import json
import sqlite3
import tempfile
import unittest
from pathlib import Path

SPEC = importlib.util.spec_from_file_location(
    "task_progress_updates", Path(__file__).with_name("task-progress-updates.py")
)
module = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(module)


class TaskProgressUpdatesTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.db_path = str(Path(self.temp.name) / "manul.db")
        self.db = module.connect(self.db_path)
        self.db.row_factory = sqlite3.Row
        self.db.execute("""
            CREATE TABLE processed_comments(
                commentId TEXT PRIMARY KEY, repository TEXT, issueNumber INTEGER,
                status TEXT, claimToken TEXT, attempts INTEGER, taskSourceType TEXT, agentStartedAt TEXT
            )
        """)
        self.db.execute(
            "INSERT INTO processed_comments VALUES(?,?,?,?,?,?,?,?)",
            ("task-1", "owner/repo", 12, "running", "claim-a", 2, "github_issues", "2026-12-25 12:00:00"),
        )
        self.db.commit()
        self.config_path = str(Path(self.temp.name) / "config.json")
        Path(self.config_path).write_text(json.dumps({"taskSources": []}), encoding="utf-8")

    def tearDown(self):
        self.db.close()
        self.temp.cleanup()

    def test_sqlite_and_iso_timestamps_are_normalized_to_utc(self):
        self.assertEqual(
            module.parse_timestamp("2026-12-25 12:00:00").utcoffset().total_seconds(),
            0,
        )
        self.assertEqual(
            module.parse_timestamp("2026-12-25T12:00:00+00:00").utcoffset().total_seconds(),
            0,
        )

    def test_only_explicit_nonempty_checkpoint_is_accepted(self):
        self.assertIsNone(module.normalize_checkpoint("not json"))
        self.assertIsNone(module.normalize_checkpoint('{"completed":"","doing":""}'))
        self.assertEqual(
            module.normalize_checkpoint('{"completed":"Tests passed","doing":"Reviewing"}'),
            {"completed": "Tests passed", "doing": "Reviewing", "blockers": "", "next": ""},
        )

    def test_checkpoint_secret_values_are_redacted(self):
        payload = module.normalize_checkpoint(
            '{"completed":"Tests passed","doing":"token=supersecret Authorization: Bearer abc123"}'
        )
        self.assertEqual(payload["doing"], "token=[REDACTED] Authorization: Bearer [REDACTED]")

    def test_checkpoint_is_bound_to_current_claim_and_attempt(self):
        payload = {"completed": "Tests passed", "doing": "", "blockers": "", "next": ""}
        self.assertTrue(module.store_checkpoint(self.db, "task-1", "claim-a", 2, payload))
        self.assertFalse(module.store_checkpoint(self.db, "task-1", "claim-a", 2, payload))
        self.assertFalse(module.store_checkpoint(self.db, "task-1", "old-claim", 2, payload))
        self.assertFalse(module.store_checkpoint(self.db, "task-1", "claim-a", 1, payload))
        self.db.execute("UPDATE processed_comments SET claimToken='claim-b' WHERE commentId='task-1'")
        self.db.commit()
        self.assertFalse(module.store_checkpoint(self.db, "task-1", "claim-a", 2, payload))

    def test_github_defaults_on_and_todo_defaults_off(self):
        github, interval, enabled = module.config_for_task(self.db, "task-1", self.config_path)
        self.assertTrue(enabled)
        self.assertEqual(interval, 30)
        self.db.execute("UPDATE processed_comments SET taskSourceType='todo_local_mcp' WHERE commentId='task-1'")
        self.db.commit()
        _, _, enabled = module.config_for_task(self.db, "task-1", self.config_path)
        self.assertFalse(enabled)

    def test_adapter_override_controls_enablement_and_interval(self):
        Path(self.config_path).write_text(json.dumps({
            "taskSources": [{
                "type": "github_issues",
                "progressUpdates": {"enabled": False, "intervalMinutes": 7}
            }]
        }), encoding="utf-8")
        _, interval, enabled = module.config_for_task(self.db, "task-1", self.config_path)
        self.assertFalse(enabled)
        self.assertEqual(interval, 7)

    def test_unknown_adapter_defaults_off(self):
        self.db.execute("UPDATE processed_comments SET taskSourceType='future_adapter' WHERE commentId='task-1'")
        self.db.commit()
        _, _, enabled = module.config_for_task(self.db, "task-1", self.config_path)
        self.assertFalse(enabled)

    def test_report_contains_deterministic_checkpoint_marker_and_truthful_fields(self):
        task = self.db.execute(
            "SELECT commentId, repository, issueNumber FROM processed_comments WHERE commentId='task-1'"
        ).fetchone()
        report = module.render_report(
            task, 2,
            {"completed": "Tests passed", "doing": "Reviewing diff", "blockers": "", "next": "Run CI"},
            "2026-12-25T12:00:00+00:00",
            "abc123",
        )
        self.assertIn("<!-- manul:progress task-1 2 abc123 -->", report)
        self.assertIn("**Completed:** Tests passed", report)
        self.assertIn("**In progress:** Reviewing diff", report)
        self.assertIn("**Next:** Run CI", report)
        self.assertIn("not a heartbeat", report)


if __name__ == "__main__":
    unittest.main()
