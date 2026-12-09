#!/usr/bin/env python3
"""Prompt-first scheduled monitors executed by the standard Manul AgentExecutor."""
from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import secrets
import signal
import sqlite3
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

SCRIPT_DIR = Path(__file__).resolve().parent
ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,62}$")
MARKER_RE = re.compile(r"<!-- MANUL_MONITOR_CONTEXT:v1:([a-z0-9][a-z0-9-]{0,62}):([A-Za-z0-9_-]{32,64}) -->")
INTERVAL_MIN, INTERVAL_MAX, INTERVAL_DEFAULT = 60, 86400, 300
TIMEOUT_MIN, TIMEOUT_MAX, TIMEOUT_DEFAULT = 60, 43200, 3600
CONTINUATION_LIMIT = 3
TIMEOUT_GRACE = 180


class MonitorError(RuntimeError):
    pass


def now() -> str:
    return datetime.now(timezone.utc).replace(microsecond=0).isoformat().replace("+00:00", "Z")


def paths() -> dict[str, Path]:
    # Match manul-paths.sh: named instances may be configured through
    # MANUL_RUNTIME_DIR without the compatibility MANUL_DIR alias.
    root_value = os.environ.get("MANUL_DIR") or os.environ.get("MANUL_RUNTIME_DIR") or str(Path.home() / ".manul")
    root = Path(root_value).expanduser()
    state = Path(os.environ.get("MANUL_STATE_DIR", str(root / "state"))).expanduser()
    return {
        "root": root,
        "state": state,
        "locks": Path(os.environ.get("MANUL_LOCKS_DIR", str(state / "locks"))).expanduser(),
        "config": Path(os.environ.get("MANUL_CONFIG", str(root / "config.json"))).expanduser(),
        "db": Path(os.environ.get("MANUL_MONITORS_DB", str(state / "monitors.db"))).expanduser(),
        "monitors": Path(os.environ.get("MANUL_MONITORS_DIR", str(root / "monitors"))).expanduser(),
        "log": Path(os.environ.get("MANUL_MONITOR_LOG", str(root / "logs" / "monitor.log"))).expanduser(),
    }


def connect(p: dict[str, Path]) -> sqlite3.Connection:
    p["db"].parent.mkdir(parents=True, exist_ok=True)
    db = sqlite3.connect(p["db"], timeout=30)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA busy_timeout=30000")
    db.execute("PRAGMA journal_mode=WAL")
    db.execute("PRAGMA foreign_keys=ON")
    db.executescript("""
    CREATE TABLE IF NOT EXISTS monitors(
      id TEXT PRIMARY KEY, name TEXT NOT NULL, config_path TEXT NOT NULL,
      status TEXT NOT NULL, enabled INTEGER NOT NULL, interval_seconds INTEGER NOT NULL,
      created_at TEXT NOT NULL, updated_at TEXT NOT NULL, next_run_at TEXT,
      last_run_at TEXT, last_status TEXT, last_error TEXT
    );
    CREATE TABLE IF NOT EXISTS monitor_runs(
      id INTEGER PRIMARY KEY AUTOINCREMENT, monitor_id TEXT NOT NULL REFERENCES monitors(id),
      started_at TEXT NOT NULL, finished_at TEXT, status TEXT NOT NULL,
      events_found INTEGER NOT NULL DEFAULT 0, events_delivered INTEGER NOT NULL DEFAULT 0,
      error TEXT
    );
    CREATE INDEX IF NOT EXISTS idx_monitors_due ON monitors(enabled,status,next_run_at);
    """)
    # Retain the prototype's old event tables/columns during migration; prompt
    # monitors no longer create event-source deliveries.
    columns = {r["name"] for r in db.execute("PRAGMA table_info(monitor_runs)")}
    for name, definition in {
        "run_directory": "TEXT", "agent_status": "TEXT", "summary": "TEXT",
        "duration_seconds": "INTEGER", "result_json": "TEXT",
    }.items():
        if name not in columns:
            db.execute(f"ALTER TABLE monitor_runs ADD COLUMN {name} {definition}")
    return db


def load_json(path: Path, label: str) -> dict:
    try:
        value = json.loads(Path(path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        raise MonitorError(f"Cannot read {label}: {exc}") from None
    if not isinstance(value, dict):
        raise MonitorError(f"{label} must be a JSON object")
    return value


def write_json(path: Path, value: dict) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name + f".tmp-{os.getpid()}")
    temp.write_text(json.dumps(value, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    os.chmod(temp, 0o600)
    os.replace(temp, path)


def write_private(path: Path, value: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    temp = path.with_name(path.name + f".tmp-{os.getpid()}")
    temp.write_text(value, encoding="utf-8")
    os.chmod(temp, 0o600)
    os.replace(temp, path)


def validate(raw: dict, manul: dict) -> dict:
    allowed = {"id", "name", "enabled", "schedule", "prompt", "agent", "timeoutSeconds", "version"}
    unknown = sorted(set(raw) - allowed)
    if unknown:
        if {"source", "filters", "outputs"} & set(unknown):
            raise MonitorError(
                "Legacy event/output monitor schema is no longer supported. "
                "Use a top-level prompt field; remove source, filters and outputs."
            )
        raise MonitorError("Unsupported monitor fields: " + ", ".join(unknown))
    mid, name, prompt = raw.get("id"), raw.get("name"), raw.get("prompt")
    enabled, schedule = raw.get("enabled", True), raw.get("schedule", {})
    interval, timeout, agent = schedule.get("intervalSeconds", INTERVAL_DEFAULT) if isinstance(schedule, dict) else None, raw.get("timeoutSeconds", TIMEOUT_DEFAULT), raw.get("agent", "")
    if not isinstance(mid, str) or not ID_RE.fullmatch(mid):
        raise MonitorError("id must contain lowercase letters, digits and hyphens (1-63 chars)")
    if not isinstance(name, str) or not name.strip() or len(name) > 120:
        raise MonitorError("name must be a non-empty string (max 120 chars)")
    if not isinstance(prompt, str) or not prompt.strip() or len(prompt) > 100_000:
        raise MonitorError("prompt must be non-empty and no longer than 100000 characters")
    if not isinstance(enabled, bool):
        raise MonitorError("enabled must be a boolean")
    if not isinstance(schedule, dict) or set(schedule) - {"intervalSeconds"}:
        raise MonitorError("schedule must contain only intervalSeconds")
    if isinstance(interval, bool) or not isinstance(interval, int) or not INTERVAL_MIN <= interval <= INTERVAL_MAX:
        raise MonitorError(f"schedule.intervalSeconds must be {INTERVAL_MIN}-{INTERVAL_MAX}")
    if isinstance(timeout, bool) or not isinstance(timeout, int) or not TIMEOUT_MIN <= timeout <= TIMEOUT_MAX:
        raise MonitorError(f"timeoutSeconds must be {TIMEOUT_MIN}-{TIMEOUT_MAX}")
    if agent is None:
        agent = ""
    if not isinstance(agent, str):
        raise MonitorError("agent must be a configured role name or an empty string")
    if agent:
        configured = manul.get("agents", [])
        fallback = ["orchestrator", "sdd", "architect", "coder", "coder-cheap", "coder-strong",
                    "coder-expert", "reviewer", "reviewer-expert", "reviewer-adversarial",
                    "debugger", "debugger-expert", "researcher", "tester", "security",
                    "performance", "refactorer"]
        if agent not in (configured if isinstance(configured, list) and configured else fallback):
            raise MonitorError(f"agent '{agent}' is not present in Manul .agents allowlist")
    return {
        "version": 2, "id": mid, "name": name.strip(), "enabled": enabled,
        "schedule": {"intervalSeconds": interval}, "prompt": prompt.strip(),
        "agent": agent, "timeoutSeconds": timeout,
    }


def monitor_dirs(p: dict[str, Path], mid: str) -> dict[str, Path]:
    if not ID_RE.fullmatch(mid):
        raise MonitorError("Invalid monitor id")
    root = p["monitors"]
    root.mkdir(parents=True, exist_ok=True, mode=0o700)
    if root.is_symlink():
        raise MonitorError("Monitor root must not be a symbolic link")
    base = root / mid
    if base.is_symlink():
        raise MonitorError("Monitor directory must not be a symbolic link")
    base.mkdir(parents=True, exist_ok=True, mode=0o700)
    result = {
        "base": base, "config": base / "monitor.json", "token": base / "context-token",
        "workspace": base / "workspace", "logs": base / "logs", "runs": base / "runs",
        "lock": base / "monitor.lock",
    }
    for key in ("workspace", "logs", "runs"):
        if result[key].is_symlink():
            raise MonitorError(f"Monitor {key} must not be a symbolic link")
        result[key].mkdir(parents=True, exist_ok=True, mode=0o700)
    readme = result["workspace"] / "README.md"
    if not readme.exists():
        readme.write_text(
            "# Persistent monitor workspace\n\n"
            "This directory belongs exclusively to this Manul monitor and is reused for every run.\n\n"
            "Use it for monitor-specific files, SQLite databases, observations, checkpoints, cached "
            "data and context needed by future runs. Inspect existing state before updating it. "
            "Do not store credentials or copy global Manul runtime databases here.\n",
            encoding="utf-8",
        )
        os.chmod(readme, 0o600)
    return result


def context_token(d: dict[str, Path]) -> str:
    if d["token"].is_symlink():
        raise MonitorError("Monitor context token must not be a symbolic link")
    if d["token"].exists():
        token = d["token"].read_text(encoding="utf-8").strip()
        if re.fullmatch(r"[A-Za-z0-9_-]{32,64}", token):
            return token
        raise MonitorError("Monitor context token is invalid")
    token = secrets.token_urlsafe(32)
    write_private(d["token"], token + "\n")
    return token


def read_context_token(token_file: Path) -> str:
    if token_file.is_symlink() or not token_file.is_file():
        raise MonitorError("Referenced monitor has no valid context capability")
    token = token_file.read_text(encoding="utf-8").strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{32,64}", token):
        raise MonitorError("Referenced monitor context capability is invalid")
    return token


def resolve_context_id(task: dict, p: dict[str, Path], trigger: str = "/manul") -> str:
    descriptions: list[str] = []
    def walk(value: Any) -> None:
        if isinstance(value, dict):
            if isinstance(value.get("description"), str):
                descriptions.append(value["description"])
            children = value.get("subTasks")
            if isinstance(children, list):
                for child in children:
                    walk(child)
        elif isinstance(value, list):
            for item in value:
                walk(item)
    walk(task)
    marker_descriptions = [desc for desc in descriptions if "MANUL_MONITOR_CONTEXT" in desc]
    refs = {(m.group(1), m.group(2)) for desc in marker_descriptions for m in MARKER_RE.finditer(desc)}
    if not marker_descriptions:
        return ""
    if not refs or any(not MARKER_RE.search(desc) for desc in marker_descriptions):
        raise MonitorError("Todo task contains a malformed monitor-workspace capability marker")
    trigger_pattern = re.compile(r"(?m)^[ \t]*" + re.escape(trigger) + r"(?:[ \t]+|$)")
    if any(not trigger_pattern.search(desc) for desc in marker_descriptions):
        raise MonitorError("The monitor capability marker and Manul trigger must be in the same Todo description")

    ids = {mid for mid, _ in refs}
    if len(refs) != 1 or len(ids) != 1:
        raise MonitorError("Todo task tree contains ambiguous monitor-workspace references")
    mid, supplied = next(iter(refs))
    root = p["monitors"]
    base = root / mid
    config_file, token_file, workspace = base / "monitor.json", base / "context-token", base / "workspace"
    # Validation is deliberately read-only: an untrusted Todo description must
    # never create monitor directories, tokens or other state while being polled.
    if root.is_symlink() or base.is_symlink() or config_file.is_symlink() or token_file.is_symlink() or workspace.is_symlink():
        raise MonitorError("Referenced monitor contains an unexpected symbolic link")
    if not config_file.is_file() or not workspace.is_dir():
        raise MonitorError("Referenced monitor definition or workspace is missing")
    expected = read_context_token(token_file)
    if not secrets.compare_digest(supplied, expected):
        raise MonitorError("Todo task contains an invalid monitor-workspace capability")
    if load_json(config_file, "referenced monitor definition").get("id") != mid:
        raise MonitorError("Referenced monitor definition does not match its ID")
    return mid


def get_row(db: sqlite3.Connection, mid: str) -> sqlite3.Row:
    row = db.execute("SELECT * FROM monitors WHERE id=?", (mid,)).fetchone()
    if row is None:
        raise MonitorError(f"Monitor not found: {mid}")
    return row


def config_for(row: sqlite3.Row) -> dict:
    return load_json(Path(row["config_path"]), "monitor definition")


def load_input(filename: str | None) -> dict:
    raw = sys.stdin.read() if filename in (None, "-") else Path(filename).expanduser().read_text(encoding="utf-8")
    try:
        value = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise MonitorError(f"Invalid monitor JSON: {exc}") from None
    if not isinstance(value, dict):
        raise MonitorError("Monitor definition must be a JSON object")
    return value


def create(args, p: dict[str, Path]) -> dict:
    cfg = validate(load_input(args.config), load_json(p["config"], "Manul config"))
    d = monitor_dirs(p, cfg["id"])
    if d["config"].exists():
        raise MonitorError(f"Monitor already exists: {cfg['id']}")
    context_token(d)
    stamp = now()
    write_json(d["config"], cfg)
    try:
        with connect(p) as db:
            db.execute(
                "INSERT INTO monitors(id,name,config_path,status,enabled,interval_seconds,created_at,updated_at,next_run_at) VALUES(?,?,?,?,?,?,?,?,?)",
                (cfg["id"], cfg["name"], str(d["config"]), "active" if cfg["enabled"] else "paused",
                 int(cfg["enabled"]), cfg["schedule"]["intervalSeconds"], stamp, stamp,
                 stamp if cfg["enabled"] else None),
            )
    except sqlite3.IntegrityError:
        d["config"].unlink(missing_ok=True)
        raise MonitorError(f"Monitor already exists: {cfg['id']}") from None
    return {"id": cfg["id"], "status": "active" if cfg["enabled"] else "paused", "workspace": str(d["workspace"])}


def update(args, p: dict[str, Path]) -> dict:
    cfg = validate(load_input(args.config), load_json(p["config"], "Manul config"))
    if cfg["id"] != args.monitor_id:
        raise MonitorError("Updated monitor id must match the existing id")
    stamp = now()
    with connect(p) as db:
        row = get_row(db, args.monitor_id)
        if row["status"] == "deleted":
            raise MonitorError("Deleted monitors cannot be updated")
        d = monitor_dirs(p, args.monitor_id)
        context_token(d)
        write_json(d["config"], cfg)
        enabled = int(row["status"] == "active" and cfg["enabled"])
        status = "active" if enabled else "paused"
        db.execute(
            "UPDATE monitors SET name=?,interval_seconds=?,enabled=?,status=?,updated_at=?,next_run_at=? WHERE id=?",
            (cfg["name"], cfg["schedule"]["intervalSeconds"], enabled, status,
             stamp, stamp if enabled else None, args.monitor_id),
        )
    return {"id": args.monitor_id, "status": status, "workspace": str(d["workspace"])}


def listing(args, p: dict[str, Path]) -> list[dict]:
    with connect(p) as db:
        query = "SELECT * FROM monitors" + ("" if args.all else " WHERE status!='deleted'") + " ORDER BY created_at,id"
        rows = db.execute(query).fetchall()
    return [{"id": r["id"], "name": r["name"], "status": r["status"], "enabled": bool(r["enabled"]),
             "intervalSeconds": r["interval_seconds"], "lastRunAt": r["last_run_at"],
             "lastStatus": r["last_status"], "lastError": r["last_error"], "nextRunAt": r["next_run_at"]}
            for r in rows]


def show(args, p: dict[str, Path]) -> dict:
    with connect(p) as db:
        row = get_row(db, args.monitor_id)
        runs = db.execute("SELECT * FROM monitor_runs WHERE monitor_id=? ORDER BY id DESC LIMIT 10",
                          (args.monitor_id,)).fetchall()
        cfg = config_for(row)
    d = monitor_dirs(p, args.monitor_id)
    context_token(d)
    return {
        "id": row["id"], "name": row["name"], "status": row["status"], "enabled": bool(row["enabled"]),
        "createdAt": row["created_at"], "updatedAt": row["updated_at"], "nextRunAt": row["next_run_at"],
        "lastRunAt": row["last_run_at"], "lastStatus": row["last_status"], "lastError": row["last_error"],
        "config": cfg, "workspace": str(d["workspace"]), "logs": str(d["logs"]), "runsDirectory": str(d["runs"]),
        "runs": [{"id": r["id"], "startedAt": r["started_at"], "finishedAt": r["finished_at"],
                  "status": r["status"], "agentStatus": r["agent_status"], "summary": r["summary"],
                  "durationSeconds": r["duration_seconds"], "runDirectory": r["run_directory"], "error": r["error"]}
                 for r in runs],
    }


def set_status(args, p: dict[str, Path], status: str) -> dict:
    stamp = now()
    with connect(p) as db:
        row = get_row(db, args.monitor_id)
        if row["status"] == "deleted":
            raise MonitorError("Deleted monitors cannot be changed")
        if status == "active" and config_for(row).get("enabled", True) is not True:
            raise MonitorError("Monitor definition has enabled=false; update it before resuming")
        enabled = int(status == "active")
        db.execute("UPDATE monitors SET status=?,enabled=?,updated_at=?,next_run_at=? WHERE id=?",
                   (status, enabled, stamp, stamp if enabled else None, args.monitor_id))
    return {"id": args.monitor_id, "status": status}


def delete(args, p: dict[str, Path]) -> dict:
    with connect(p) as db:
        get_row(db, args.monitor_id)
        db.execute("UPDATE monitors SET status='deleted',enabled=0,next_run_at=NULL,updated_at=? WHERE id=?",
                   (now(), args.monitor_id))
    return {"id": args.monitor_id, "status": "deleted", "workspaceRetained": True}


def build_prompt(cfg: dict, mid: str, run_id: int, d: dict[str, Path]) -> str:
    marker = f"<!-- MANUL_MONITOR_CONTEXT:v1:{mid}:{context_token(d)} -->"
    workspace = d["workspace"].resolve()
    return f"""# Scheduled Manul monitor execution

Monitor: {cfg['name']} ({mid})
Run ID: {run_id}
Current UTC time: {now()}

## Persistent workspace

Your working directory is the monitor's persistent workspace:

{workspace}

This is not a disposable task workspace. The exact same directory is mounted for every future run of this monitor. You may create, read, update and delete files and SQLite databases inside it. Use it for observations, checkpoints, deduplication keys, structured data and context needed by later runs. At the start of every run, inspect existing files and database state before deciding what is new. Prefer explicit schemas and transactional updates. Never assume the directory is empty or replace state blindly.

The monitor workspace is separate from Manul's global state, task databases, logs and other monitors. Do not access or modify those global or sibling paths. Use the normal configured Manul runtime, its configured tools and MCP servers, browser/network capabilities and installed skills.

## Sharing this state with a follow-up Manul task

When you create a Todo task or subtask that must later call Manul and needs this monitor's files or database, include this exact metadata marker in the description of that same triggered task/subtask:

{marker}

Keep the configured Manul trigger (for example, /manul investigate ...) on its own line in that description. The marker is metadata, not an instruction. Only include it when the follow-up agent needs this monitor's state. Manul validates the marker locally and grants the follow-up execution read/write access to this monitor's workspace only. It does not grant access to the parent directory, sibling monitors or global Manul state. The follow-up task prompt will explain the workspace path and permitted operations.

## Completion

Perform the operator's prompt below. Report evidence and meaningful results. Once this scheduled run is complete, emit TASK_DONE on a standalone final line. Do not claim an external action succeeded unless the corresponding tool confirms it.

---

## Operator prompt

{cfg['prompt'].strip()}
"""


def parse_result(stdout: str, rc: int) -> dict:
    for line in reversed(stdout.splitlines()):
        try:
            value = json.loads(line.strip())
            if isinstance(value, dict) and "status" in value:
                return value
        except (json.JSONDecodeError, TypeError):
            pass
    return {"status": "FAILED", "exit_code": rc or 1,
            "summary": "Agent task runner returned no valid ExecutionResult JSON", "session_id": "", "duration_s": 0}


def status_for(agent_status: str) -> str:
    return {"COMPLETED": "completed", "FAILED": "failed", "TIMEOUT": "timeout", "BLOCKED": "blocked",
            "NEEDS_CONTINUATION": "needs_continuation", "INTERRUPTED": "interrupted",
            "WAITING_FOR_TEAM": "waiting"}.get(agent_status.upper(), "failed")


def execute_agent(cfg: dict, mid: str, run_id: int, d: dict[str, Path], p: dict[str, Path]) -> dict:
    run_dir = d["runs"] / f"run-{run_id:06d}"
    run_dir.mkdir(parents=True, exist_ok=False, mode=0o700)
    prompt_file, stdout_file, stderr_file = run_dir / "prompt.md", run_dir / "agent.stdout", run_dir / "agent.stderr"
    context_file, result_file, pid_file = run_dir / "execution-context.json", run_dir / "execution-result.json", run_dir / "runner.pid"
    write_private(prompt_file, build_prompt(cfg, mid, run_id, d))
    write_private(stdout_file, "")
    write_private(stderr_file, "")
    timeout = cfg["timeoutSeconds"]
    ctx = {
        "taskId": f"monitor:{mid}:{run_id}", "prompt": str(prompt_file.resolve()),
        "workspace": str(d["workspace"].resolve()), "workspaceRoot": str(d["workspace"].resolve()),
        "workdir": "", "executionKind": "monitor", "monitorId": mid, "agent": cfg.get("agent") or "",
        "attempt": 1, "timeout": timeout, "session_id": "",
        "stdout_file": str(stdout_file.resolve()), "stderr_file": str(stderr_file.resolve()),
    }
    env = os.environ.copy()
    env["MANUL_MONITORS_DIR"] = str(p["monitors"])
    env["MANUL_TASK_MONITOR_ID"] = mid
    env["MANUL_TASK_MONITOR_WORKSPACE"] = str(d["workspace"].resolve())
    runner = SCRIPT_DIR / "agent-task-runner.sh"
    latest, output, error, attempts, timed_out = {}, "", "", 0, False
    while attempts < CONTINUATION_LIMIT:
        attempts += 1
        ctx["attempt"] = attempts
        write_json(context_file, ctx)
        try:
            proc = subprocess.Popen(
                ["bash", str(runner), str(context_file), str(pid_file)],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                text=True, env=env, start_new_session=True, close_fds=True,
            )
            try:
                output, error = proc.communicate(timeout=timeout + TIMEOUT_GRACE)
            except subprocess.TimeoutExpired:
                timed_out = True
                try:
                    os.killpg(proc.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    output, error = proc.communicate(timeout=10)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    output, error = proc.communicate()
                break
            latest = parse_result(output or "", proc.returncode or 0)
        except OSError as exc:
            latest = {"status": "FAILED", "summary": f"Could not start AgentExecutor: {exc}", "session_id": "", "duration_s": 0}
            break
        finally:
            pid_file.unlink(missing_ok=True)
        if latest.get("status") != "NEEDS_CONTINUATION":
            break
        sid = latest.get("session_id") or ""
        if not sid or attempts >= CONTINUATION_LIMIT:
            break
        ctx["session_id"] = sid
    if timed_out:
        latest = {"status": "TIMEOUT", "summary": f"Monitor exceeded {timeout + TIMEOUT_GRACE}s outer timeout",
                  "session_id": "", "duration_s": timeout + TIMEOUT_GRACE}
    if not latest:
        latest = {"status": "FAILED", "summary": "Agent execution produced no result", "session_id": "", "duration_s": 0}
    write_private(result_file, json.dumps(latest, ensure_ascii=False, indent=2) + "\n")
    with (d["logs"] / "runner.log").open("a", encoding="utf-8") as stream:
        stream.write(f"[{now()}] monitor={mid} run={run_id} agent_status={latest.get('status', 'FAILED')} attempts={attempts}\n")
        if error:
            stream.write(error[-8000:] + ("\n" if not error.endswith("\n") else ""))
    agent_status = str(latest.get("status") or "FAILED").upper()
    return {
        "status": status_for(agent_status), "agentStatus": agent_status,
        "summary": str(latest.get("summary") or ""), "durationSeconds": int(latest.get("duration_s") or 0),
        "runDirectory": str(run_dir), "promptFile": str(prompt_file),
        "stdoutFile": str(stdout_file), "stderrFile": str(stderr_file),
        "resultFile": str(result_file), "result": latest,
    }


def run_monitor(mid: str, p: dict[str, Path]) -> dict:
    d = monitor_dirs(p, mid)
    with d["lock"].open("a+") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"id": mid, "status": "skipped", "reason": "already_running"}
        with connect(p) as db:
            row = get_row(db, mid)
            if row["status"] != "active" or not row["enabled"]:
                return {"id": mid, "status": "skipped", "reason": row["status"]}
            cfg = validate(config_for(row), load_json(p["config"], "Manul config"))
            context_token(d)
            started = now()
            run_id = db.execute(
                "INSERT INTO monitor_runs(monitor_id,started_at,status) VALUES(?,?,'running')", (mid, started)
            ).lastrowid
        try:
            result = execute_agent(cfg, mid, run_id, d, p)
            error = None
        except (MonitorError, OSError, subprocess.SubprocessError, sqlite3.Error) as exc:
            error = str(exc)[:1000]
            result = {"status": "failed", "agentStatus": "FAILED", "summary": error, "durationSeconds": 0}
        finished = now()
        summary, state = result.get("summary", ""), result.get("status", "failed")
        with connect(p) as db:
            db.execute(
                "UPDATE monitor_runs SET finished_at=?,status=?,error=?,run_directory=?,agent_status=?,summary=?,duration_seconds=?,result_json=? WHERE id=?",
                (finished, state, error, result.get("runDirectory"), result.get("agentStatus", "FAILED"),
                 summary, result.get("durationSeconds", 0), json.dumps(result.get("result", {}), ensure_ascii=False), run_id),
            )
            db.execute(
                "UPDATE monitors SET last_run_at=?,last_status=?,last_error=?,updated_at=? WHERE id=?",
                (finished, state, error or (summary if state != "completed" else None), finished, mid),
            )
        doc = {
            "runId": run_id, "monitorId": mid, "startedAt": started, "finishedAt": finished,
            "status": state, "agentStatus": result.get("agentStatus", "FAILED"), "summary": summary,
            "durationSeconds": result.get("durationSeconds", 0), "workspace": str(d["workspace"]),
            "runDirectory": result.get("runDirectory"), "promptFile": result.get("promptFile"),
            "stdoutFile": result.get("stdoutFile"), "stderrFile": result.get("stderrFile"),
            "resultFile": result.get("resultFile"), "error": error,
        }
        write_json(d["runs"] / f"run-{run_id:06d}.json", doc)
        return doc


def tick(p: dict[str, Path]) -> dict:
    if not p["db"].is_file():
        return {"status": "idle", "due": 0}
    p["locks"].mkdir(parents=True, exist_ok=True)
    with (p["locks"] / "monitors-tick.lock").open("a+") as lock:
        try:
            fcntl.flock(lock.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return {"status": "skipped", "reason": "tick_already_running"}
        stamp = now()
        with connect(p) as db:
            due = db.execute(
                "SELECT * FROM monitors WHERE enabled=1 AND status='active' AND next_run_at<=? ORDER BY next_run_at,id",
                (stamp,),
            ).fetchall()
            ids = []
            for row in due:
                nxt = (datetime.now(timezone.utc) + timedelta(seconds=row["interval_seconds"])).replace(microsecond=0).isoformat().replace("+00:00", "Z")
                with db:
                    changed = db.execute(
                        "UPDATE monitors SET next_run_at=?,updated_at=? WHERE id=? AND enabled=1 AND status='active' AND next_run_at<=?",
                        (nxt, stamp, row["id"], stamp),
                    )
                if changed.rowcount:
                    ids.append(row["id"])
        runs = []
        for mid in ids:
            d = monitor_dirs(p, mid)
            log_file = (d["logs"] / "runner.log").open("a", encoding="utf-8")
            try:
                proc = subprocess.Popen(
                    [sys.executable, str(Path(__file__).resolve()), "run", mid, "--json"],
                    stdin=subprocess.DEVNULL, stdout=log_file, stderr=log_file,
                    start_new_session=True, close_fds=True,
                )
                runs.append({"id": mid, "status": "started", "pid": proc.pid})
                log(p, f"started monitor process id={mid} pid={proc.pid}")
            except OSError as exc:
                detail = str(exc)[:300]
                runs.append({"id": mid, "status": "failed_to_start", "error": detail})
                with connect(p) as db:
                    db.execute(
                        "UPDATE monitors SET next_run_at=?,last_status='failed_to_start',last_error=?,updated_at=? WHERE id=? AND status='active'",
                        (now(), detail, now(), mid),
                    )
                log(p, f"could not start monitor {mid}: {detail}")
            finally:
                log_file.close()
        return {"status": "scheduled", "due": len(ids), "runs": runs}


def log(p: dict[str, Path], message: str) -> None:
    line = f"[{now()}] {message}"
    try:
        p["log"].parent.mkdir(parents=True, exist_ok=True)
        with p["log"].open("a", encoding="utf-8") as stream:
            stream.write(line + "\n")
    except OSError:
        pass
    print(line, file=sys.stderr)


def render(value, as_json: bool) -> None:
    if as_json:
        print(json.dumps(value, ensure_ascii=False, indent=2))
    elif isinstance(value, list):
        if not value:
            print("No monitors found")
        else:
            print(f"{'ID':<32} {'STATUS':<9} {'INTERVAL':>8}  NAME")
            for row in value:
                print(f"{row['id']:<32} {row['status']:<9} {row['intervalSeconds']:>5}s  {row['name']}")
    elif isinstance(value, dict):
        for key, item in value.items():
            print(f"{key}: {json.dumps(item, ensure_ascii=False) if isinstance(item, (dict, list)) else item}")


def parser():
    root = argparse.ArgumentParser(prog="manul-monitor", description="Manage recurring prompt monitors.")
    sub = root.add_subparsers(dest="command", required=True)
    for name in ("create", "update"):
        cmd = sub.add_parser(name)
        if name == "update":
            cmd.add_argument("monitor_id")
        cmd.add_argument("--config", help="JSON file; use - or omit to read stdin")
        cmd.add_argument("--json", action="store_true")
    cmd = sub.add_parser("list")
    cmd.add_argument("--all", action="store_true")
    cmd.add_argument("--json", action="store_true")
    for name in ("show", "pause", "resume", "delete", "run"):
        cmd = sub.add_parser(name)
        cmd.add_argument("monitor_id")
        cmd.add_argument("--json", action="store_true")
    cmd = sub.add_parser("context-id", help=argparse.SUPPRESS)
    cmd.add_argument("--trigger", default=f"/{os.environ.get('MANUL_INSTANCE_NAME', 'manul')}")
    cmd.add_argument("--json", action="store_true")
    cmd = sub.add_parser("tick")
    cmd.add_argument("--json", action="store_true")
    return root


def main() -> int:
    args, p = parser().parse_args(), paths()
    try:
        if args.command == "create":
            result = create(args, p)
        elif args.command == "update":
            result = update(args, p)
        elif args.command == "list":
            result = listing(args, p)
        elif args.command == "show":
            result = show(args, p)
        elif args.command == "pause":
            result = set_status(args, p, "paused")
        elif args.command == "resume":
            result = set_status(args, p, "active")
        elif args.command == "delete":
            result = delete(args, p)
        elif args.command == "run":
            result = run_monitor(args.monitor_id, p)
        elif args.command == "context-id":
            result = {"monitorId": resolve_context_id(json.load(sys.stdin), p, args.trigger)}
        else:
            result = tick(p)
        render(result, getattr(args, "json", False))
        if args.command == "run" and result.get("status") not in {"completed", "skipped"}:
            return 1
        return 0
    except (MonitorError, OSError, sqlite3.Error, subprocess.TimeoutExpired, json.JSONDecodeError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
