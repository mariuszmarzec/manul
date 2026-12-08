#!/usr/bin/env python3
"""Hermetic tests for prompt-first Manul monitors."""
from __future__ import annotations

import importlib.util
import json
import os
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from unittest.mock import patch

SCRIPT = Path(__file__).with_name("manul-monitor.py")
SPEC = importlib.util.spec_from_file_location("manul_monitor", SCRIPT)
assert SPEC and SPEC.loader
monitor = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(monitor)


class MonitorTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        root = Path(self.temp.name)
        self.manul_config = root / "config.json"
        self.manul_config.write_text(json.dumps({"agents": ["reviewer", "researcher"]}), encoding="utf-8")
        os.environ.update({
            "MANUL_DIR": str(root / "manul"),
            "MANUL_STATE_DIR": str(root / "manul" / "state"),
            "MANUL_LOCKS_DIR": str(root / "manul" / "state" / "locks"),
            "MANUL_CONFIG": str(self.manul_config),
            "MANUL_MONITORS_DB": str(root / "manul" / "state" / "monitors.db"),
            "MANUL_MONITORS_DIR": str(root / "manul" / "monitors"),
            "MANUL_MONITOR_LOG": str(root / "manul" / "logs" / "monitor.log"),
        })
        self.paths = monitor.paths()
        self.definition = {
            "id": "site-and-pr-watch",
            "name": "Site and PR watcher",
            "schedule": {"intervalSeconds": 1800},
            "prompt": "Check the configured sources for new information and create actionable Todo tasks without duplicates.",
            "timeoutSeconds": 600,
        }
        self.definition_file = root / "monitor.json"
        self.definition_file.write_text(json.dumps(self.definition), encoding="utf-8")

    def tearDown(self):
        self.temp.cleanup()
        for key in (
            "MANUL_DIR", "MANUL_STATE_DIR", "MANUL_LOCKS_DIR", "MANUL_CONFIG",
            "MANUL_MONITORS_DB", "MANUL_MONITORS_DIR", "MANUL_MONITOR_LOG",
        ):
            os.environ.pop(key, None)

    def create_monitor(self):
        return monitor.create(Namespace(config=str(self.definition_file)), self.paths)

    def test_validation_requires_prompt_and_rejects_old_event_schema(self):
        manul = monitor.load_json(self.manul_config, "test config")
        missing = dict(self.definition)
        missing.pop("prompt")
        with self.assertRaises(monitor.MonitorError):
            monitor.validate(missing, manul)
        legacy = dict(self.definition)
        legacy.pop("prompt")
        legacy.update({
            "source": {"type": "github_pull_requests", "repositories": "configured"},
            "outputs": ["todo_local"],
        })
        with self.assertRaisesRegex(monitor.MonitorError, "Legacy event/output"):
            monitor.validate(legacy, manul)

    def test_validation_checks_interval_timeout_and_configured_agent(self):
        manul = monitor.load_json(self.manul_config, "test config")
        bad = dict(self.definition)
        bad["schedule"] = {"intervalSeconds": 30}
        with self.assertRaises(monitor.MonitorError):
            monitor.validate(bad, manul)
        bad = dict(self.definition)
        bad["timeoutSeconds"] = 20
        with self.assertRaises(monitor.MonitorError):
            monitor.validate(bad, manul)
        bad = dict(self.definition)
        bad["agent"] = "not-allowed"
        with self.assertRaises(monitor.MonitorError):
            monitor.validate(bad, manul)
        good = dict(self.definition)
        good["agent"] = "reviewer"
        self.assertEqual(monitor.validate(good, manul)["agent"], "reviewer")

    def test_create_update_pause_resume_soft_delete_and_workspace_retention(self):
        created = self.create_monitor()
        self.assertEqual(created["id"], "site-and-pr-watch")
        self.assertEqual(created["status"], "active")
        workspace = Path(created["workspace"])
        self.assertTrue((workspace / "README.md").is_file())
        token_before = (workspace.parent / "context-token").read_text(encoding="utf-8")

        paused = monitor.set_status(Namespace(monitor_id="site-and-pr-watch"), self.paths, "paused")
        self.assertEqual(paused["status"], "paused")
        resumed = monitor.set_status(Namespace(monitor_id="site-and-pr-watch"), self.paths, "active")
        self.assertEqual(resumed["status"], "active")

        self.definition["name"] = "Updated prompt monitor"
        self.definition["prompt"] = "Updated instructions."
        self.definition_file.write_text(json.dumps(self.definition), encoding="utf-8")
        updated = monitor.update(
            Namespace(monitor_id="site-and-pr-watch", config=str(self.definition_file)), self.paths
        )
        self.assertEqual(updated["status"], "active")
        self.assertEqual(monitor.show(Namespace(monitor_id="site-and-pr-watch"), self.paths)["name"], "Updated prompt monitor")
        self.assertEqual((workspace.parent / "context-token").read_text(encoding="utf-8"), token_before)

        deleted = monitor.delete(Namespace(monitor_id="site-and-pr-watch"), self.paths)
        self.assertTrue(deleted["workspaceRetained"])
        self.assertEqual(monitor.listing(Namespace(all=True), self.paths)[0]["status"], "deleted")
        self.assertEqual(monitor.listing(Namespace(all=False), self.paths), [])
        self.assertTrue(workspace.is_dir())

    def test_prompt_describes_persistent_workspace_and_todo_handoff_marker(self):
        self.create_monitor()
        d = monitor.monitor_dirs(self.paths, "site-and-pr-watch")
        cfg = monitor.validate(self.definition, monitor.load_json(self.manul_config, "test config"))
        prompt = monitor.build_prompt(cfg, "site-and-pr-watch", 7, d)
        marker = f"<!-- MANUL_MONITOR_CONTEXT:v1:site-and-pr-watch:{monitor.context_token(d)} -->"
        self.assertIn("exact same directory is mounted for every future run of this monitor", prompt)
        self.assertIn("SQLite databases", prompt)
        self.assertIn(marker, prompt)
        self.assertIn("read/write access to this monitor's workspace only", prompt)
        self.assertIn(cfg["prompt"], prompt)

    def test_valid_marker_on_nested_manul_subtask_resolves_monitor_id(self):
        self.create_monitor()
        d = monitor.monitor_dirs(self.paths, "site-and-pr-watch")
        token = monitor.context_token(d)
        marker = f"<!-- MANUL_MONITOR_CONTEXT:v1:site-and-pr-watch:{token} -->"
        task = {
            "id": 101,
            "description": "Review the new upstream change",
            "subTasks": [{"id": 102, "description": "/manul investigate the PR using monitor state\n" + marker, "subTasks": []}],
        }
        self.assertEqual(monitor.resolve_context_id(task, self.paths, "/manul"), "site-and-pr-watch")

    def test_invalid_or_ambiguous_marker_fails_closed_without_creating_directories(self):
        bad = {
            "id": 1,
            "description": "/manul inspect this <!-- MANUL_MONITOR_CONTEXT:v1:nonexistent-monitor:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA -->",
        }
        with self.assertRaises(monitor.MonitorError):
            monitor.resolve_context_id(bad, self.paths)
        self.assertFalse((self.paths["monitors"] / "nonexistent-monitor").exists())

        self.create_monitor()
        d = monitor.monitor_dirs(self.paths, "site-and-pr-watch")
        token = monitor.context_token(d)
        valid = f"<!-- MANUL_MONITOR_CONTEXT:v1:site-and-pr-watch:{token} -->"
        another = f"<!-- MANUL_MONITOR_CONTEXT:v1:another-monitor:{token} -->"
        task = {"description": "/manul investigate " + valid, "subTasks": [{"description": another}]}
        with self.assertRaises(monitor.MonitorError):
            monitor.resolve_context_id(task, self.paths, "/manul")

    def test_monitor_marker_must_share_description_with_manul_trigger(self):
        self.create_monitor()
        d = monitor.monitor_dirs(self.paths, "site-and-pr-watch")
        token = monitor.context_token(d)
        marker = f"<!-- MANUL_MONITOR_CONTEXT:v1:site-and-pr-watch:{token} -->"
        task = {
            "id": 103,
            "description": "/manul inspect the PR",
            "subTasks": [{"id": 104, "description": marker, "subTasks": []}],
        }
        with self.assertRaisesRegex(monitor.MonitorError, "same Todo description"):
            monitor.resolve_context_id(task, self.paths, "/manul")

    def test_run_reuses_the_same_persistent_workspace_between_prompt_executions(self):
        self.create_monitor()
        seen = []

        def fake_execute(cfg, monitor_id, run_id, dirs, paths):
            state_file = dirs["workspace"] / "observations.json"
            previous = json.loads(state_file.read_text(encoding="utf-8")) if state_file.exists() else []
            seen.append({"workspace": dirs["workspace"], "previous": list(previous)})
            previous.append({"run": run_id})
            state_file.write_text(json.dumps(previous), encoding="utf-8")
            return {
                "status": "completed", "agentStatus": "COMPLETED",
                "summary": "No new actionable items.", "durationSeconds": 2,
                "runDirectory": str(dirs["runs"] / f"run-{run_id:06d}"),
            }

        with patch.object(monitor, "execute_agent", side_effect=fake_execute):
            first = monitor.run_monitor("site-and-pr-watch", self.paths)
            second = monitor.run_monitor("site-and-pr-watch", self.paths)

        self.assertEqual(first["status"], "completed")
        self.assertEqual(second["status"], "completed")
        self.assertEqual(seen[0]["workspace"], seen[1]["workspace"])
        self.assertEqual(seen[1]["previous"], [{"run": 1}])
        final_state = json.loads((seen[1]["workspace"] / "observations.json").read_text(encoding="utf-8"))
        self.assertEqual(final_state, [{"run": 1}, {"run": 2}])
        shown = monitor.show(Namespace(monitor_id="site-and-pr-watch"), self.paths)
        self.assertEqual(len(shown["runs"]), 2)
        self.assertEqual(shown["runs"][0]["agentStatus"], "COMPLETED")

    def test_agent_execution_uses_standard_manul_task_runner_and_monitor_context(self):
        self.create_monitor()
        d = monitor.monitor_dirs(self.paths, "site-and-pr-watch")

        class FakeProcess:
            pid = 123456
            returncode = 0

            def communicate(self, timeout=None):
                return ('{"status":"COMPLETED","summary":"ok","session_id":"","duration_s":1}\n', "")

        cfg = monitor.validate(self.definition, monitor.load_json(self.manul_config, "test config"))
        with patch.object(monitor.subprocess, "Popen", return_value=FakeProcess()) as popen:
            result = monitor.execute_agent(cfg, "site-and-pr-watch", 9, d, self.paths)

        self.assertEqual(result["status"], "completed")
        args, kwargs = popen.call_args
        self.assertEqual(args[0][0:2], ["bash", str(monitor.SCRIPT_DIR / "agent-task-runner.sh")])
        self.assertTrue(kwargs["start_new_session"])
        context_file = d["runs"] / "run-000009" / "execution-context.json"
        context = json.loads(context_file.read_text(encoding="utf-8"))
        self.assertEqual(context["executionKind"], "monitor")
        self.assertEqual(context["monitorId"], "site-and-pr-watch")
        self.assertEqual(context["workspace"], str(d["workspace"].resolve()))
        self.assertEqual(context["workspaceRoot"], str(d["workspace"].resolve()))
        self.assertEqual(context["workdir"], "")

    def test_manual_run_of_paused_monitor_is_skipped(self):
        self.create_monitor()
        monitor.set_status(Namespace(monitor_id="site-and-pr-watch"), self.paths, "paused")
        with patch.object(monitor, "execute_agent") as execute:
            result = monitor.run_monitor("site-and-pr-watch", self.paths)
        self.assertEqual(result["status"], "skipped")
        execute.assert_not_called()


if __name__ == "__main__":
    unittest.main(verbosity=2)
