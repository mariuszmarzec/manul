#!/usr/bin/env python3
"""Capture and publish real agent progress checkpoints for GitHub issue tasks.

The runtime adapter feeds this process a live JSONL event file. Only explicit
MANUL_PROGRESS records from agent text are persisted; heartbeats and runtime
activity are never treated as work progress.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sqlite3
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

MARKER = "MANUL_PROGRESS:"
FIELDS = ("completed", "doing", "blockers", "next")


def utc_now() -> str:
    return datetime.now(timezone.utc).isoformat(timespec="seconds")


def parse_timestamp(value: str) -> datetime:
    parsed = datetime.fromisoformat(value.replace("Z", "+00:00"))
    return parsed if parsed.tzinfo is not None else parsed.replace(tzinfo=timezone.utc)


def connect(path: str) -> sqlite3.Connection:
    db = sqlite3.connect(path, timeout=5)
    db.row_factory = sqlite3.Row
    db.execute("PRAGMA busy_timeout=5000")
    db.execute("""
        CREATE TABLE IF NOT EXISTS task_progress_checkpoints (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            taskId TEXT NOT NULL,
            claimToken TEXT NOT NULL,
            attempt INTEGER NOT NULL,
            eventHash TEXT NOT NULL,
            payloadJson TEXT NOT NULL,
            createdAt TEXT NOT NULL,
            publishedAt TEXT,
            UNIQUE(taskId, claimToken, attempt, eventHash)
        )
    """)
    db.execute("CREATE INDEX IF NOT EXISTS idx_task_progress_due ON task_progress_checkpoints(taskId, publishedAt, id)")
    db.execute("""
        CREATE TABLE IF NOT EXISTS task_progress_publish_locks (
            taskId TEXT PRIMARY KEY,
            claimToken TEXT NOT NULL,
            acquiredAt TEXT NOT NULL
        )
    """)
    db.execute("DELETE FROM task_progress_checkpoints WHERE datetime(createdAt) < datetime('now', '-90 days')")
    db.commit()
    return db


def config_for_task(db: sqlite3.Connection, task_id: str, config_path: str) -> tuple[sqlite3.Row, int, bool]:
    task = db.execute(
        "SELECT commentId, repository, issueNumber, status, claimToken, attempts, "
        "COALESCE(taskSourceType,'github_issues') AS sourceType, agentStartedAt "
        "FROM processed_comments WHERE commentId=?", (task_id,)
    ).fetchone()
    if task is None:
        raise ValueError("task does not exist")
    cfg = {}
    try:
        cfg = json.loads(Path(config_path).read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError):
        pass
    sources = cfg.get("taskSources", [])
    source_cfg = next((x for x in sources if x.get("type") == task["sourceType"]), {})
    override = source_cfg.get("progressUpdates")
    if isinstance(override, dict) and isinstance(override.get("enabled"), bool):
        enabled = override["enabled"]
    else:
        enabled = task["sourceType"] == "github_issues"
    interval = 30
    if isinstance(override, dict):
        raw = override.get("intervalMinutes", 30)
        if isinstance(raw, int) and 1 <= raw <= 1440:
            interval = raw
    return task, interval, enabled


def normalize_checkpoint(raw: str) -> dict | None:
    try:
        value = json.loads(raw)
    except json.JSONDecodeError:
        return None
    if not isinstance(value, dict):
        return None
    clean = {}
    for key in FIELDS:
        item = value.get(key, "")
        if isinstance(item, list):
            item = "; ".join(str(x) for x in item[:8])
        if not isinstance(item, str):
            return None
        item = re.sub(r"(?i)(authorization *[:=] *bearer +)[^ ,;]+", lambda m: m.group(1) + "[REDACTED]", item)
        item = re.sub(r"(?i)(password|passwd|token|secret|api[_-]?key|access[_-]?key)( *[:=] *)[^ ,;]+", lambda m: m.group(1) + m.group(2) + "[REDACTED]", item)
        item = re.sub(r"\s+", " ", item).strip()
        if len(item) > 700:
            item = item[:697] + "..."
        clean[key] = item
    if not any(clean.values()):
        return None
    return clean


def store_checkpoint(db: sqlite3.Connection, task_id: str, token: str, attempt: int, payload: dict) -> bool:
    row = db.execute(
        "SELECT status, claimToken, attempts FROM processed_comments WHERE commentId=?",
        (task_id,),
    ).fetchone()
    if row is None or row["status"] != "running" or row["claimToken"] != token or row["attempts"] != attempt:
        return False
    encoded = json.dumps(payload, ensure_ascii=False, sort_keys=True, separators=(",", ":"))
    digest = hashlib.sha256(encoded.encode()).hexdigest()
    cur = db.execute(
        "INSERT OR IGNORE INTO task_progress_checkpoints(taskId,claimToken,attempt,eventHash,payloadJson,createdAt) "
        "VALUES(?,?,?,?,?,?)",
        (task_id, token, attempt, digest, encoded, utc_now()),
    )
    db.commit()
    return cur.rowcount == 1


def render_report(task: sqlite3.Row, attempt: int, payload: dict, timestamp: str, event_hash: str) -> str:
    labels = {"completed": "Completed", "doing": "In progress", "blockers": "Blockers", "next": "Next"}
    marker = f"<!-- manul:progress {task['commentId']} {attempt} {event_hash} -->"
    lines = [marker, "### Manul progress update", "", f"**Attempt:** {attempt}", f"**Checkpoint:** {timestamp}"]
    for key in FIELDS:
        value = payload.get(key, "")
        if value:
            lines.extend(["", f"**{labels[key]}:** {value}"])
    lines.extend(["", "_This update reflects an explicit agent checkpoint; it is not a heartbeat._"])
    return "\n".join(lines)


def publish_due(db: sqlite3.Connection, task_id: str, token: str, interval: int, mode: str) -> bool:
    if mode == "human":
        return False
    task = db.execute(
        "SELECT commentId, repository, issueNumber, status, claimToken, attempts, "
        "COALESCE(taskSourceType,'github_issues') AS sourceType, agentStartedAt "
        "FROM processed_comments WHERE commentId=?", (task_id,)
    ).fetchone()
    if task is None or task["status"] != "running" or task["claimToken"] != token or task["sourceType"] != "github_issues":
        return False
    row = db.execute(
        "SELECT id, attempt, eventHash, payloadJson, createdAt FROM task_progress_checkpoints "
        "WHERE taskId=? AND claimToken=? AND publishedAt IS NULL ORDER BY id DESC LIMIT 1",
        (task_id, token),
    ).fetchone()
    if row is None:
        return False
    # The cadence is measured from agent start, then from the previous
    # publication—not from the newest checkpoint. Frequent real checkpoints
    # must not keep pushing the next 30-minute report out indefinitely.
    last_published = db.execute(
        "SELECT MAX(publishedAt) FROM task_progress_checkpoints "
        "WHERE taskId=? AND claimToken=? AND attempt=? AND publishedAt IS NOT NULL",
        (task_id, token, row["attempt"]),
    ).fetchone()[0]
    cadence_anchor = last_published or task["agentStartedAt"] or row["createdAt"]
    age = (datetime.now(timezone.utc) - parse_timestamp(cadence_anchor)).total_seconds()
    if age < interval * 60:
        return False

    # Serialize publishers across workers/restarts. A bounded stale-lock expiry
    # recovers from a publisher killed while talking to GitHub.
    db.execute("BEGIN IMMEDIATE")
    db.execute("DELETE FROM task_progress_publish_locks WHERE datetime(acquiredAt) < datetime('now', '-10 minutes')")
    lock = db.execute(
        "INSERT OR IGNORE INTO task_progress_publish_locks(taskId,claimToken,acquiredAt) VALUES(?,?,?)",
        (task_id, token, utc_now()),
    )
    db.commit()
    if lock.rowcount != 1:
        return False

    try:
        # Revalidate ownership after acquiring the publisher lock.
        current = db.execute(
            "SELECT status, claimToken, attempts FROM processed_comments WHERE commentId=?",
            (task_id,),
        ).fetchone()
        if current is None or current["status"] != "running" or current["claimToken"] != token or current["attempts"] != row["attempt"]:
            return False

        body = render_report(task, row["attempt"], json.loads(row["payloadJson"]), row["createdAt"], row["eventHash"])
        endpoint = f"repos/{task['repository']}/issues/{task['issueNumber']}/comments"
        # Recover the ambiguous post-success/process-crash case before creating
        # a comment. The deterministic marker makes retries idempotent.
        try:
            lookup = subprocess.run(
                ["gh", "api", endpoint + "?per_page=100", "--paginate", "--slurp"],
                text=True, capture_output=True, timeout=45,
            )
        except (OSError, subprocess.TimeoutExpired):
            print("progress publisher: GitHub comment lookup failed or timed out", file=sys.stderr)
            return False
        if lookup.returncode != 0:
            print("progress publisher: cannot verify existing comments; failing closed", file=sys.stderr)
            return False
        marker = f"<!-- manul:progress {task_id} {row['attempt']} {row['eventHash']} -->"
        try:
            pages = json.loads(lookup.stdout)
            comments = [item for page in pages for item in (page if isinstance(page, list) else [])]
            exists = any(marker in str(item.get("body", "")) for item in comments)
        except (json.JSONDecodeError, AttributeError, TypeError):
            print("progress publisher: cannot parse existing comments; failing closed", file=sys.stderr)
            return False
        if not exists:
            current = db.execute(
                "SELECT status, claimToken, attempts FROM processed_comments WHERE commentId=?",
                (task_id,),
            ).fetchone()
            if current is None or current["status"] != "running" or current["claimToken"] != token or current["attempts"] != row["attempt"]:
                return False
            try:
                result = subprocess.run(
                    ["gh", "api", endpoint, "-f", f"body={body}"],
                    text=True, capture_output=True, timeout=45,
                )
            except (OSError, subprocess.TimeoutExpired):
                print("progress publisher: GitHub comment creation failed or timed out", file=sys.stderr)
                return False
            if result.returncode != 0:
                print("progress publisher: GitHub comment failed", file=sys.stderr)
                return False
        db.execute(
            "UPDATE task_progress_checkpoints SET publishedAt=? "
            "WHERE taskId=? AND claimToken=? AND attempt=? AND id<=? AND publishedAt IS NULL",
            (utc_now(), task_id, token, row["attempt"], row["id"]),
        )
        db.commit()
        return True
    finally:
        db.execute(
            "DELETE FROM task_progress_publish_locks WHERE taskId=? AND claimToken=?",
            (task_id, token),
        )
        db.commit()


def watch(args: argparse.Namespace) -> int:
    db = connect(args.db)
    try:
        task, interval, enabled = config_for_task(db, args.task_id, args.config)
        if not enabled or task["sourceType"] != "github_issues":
            return 0
        token = task["claimToken"]
        if not token or task["status"] != "running":
            return 0
        offset = 0
        pending = ""
        while True:
            current = db.execute(
                "SELECT status, claimToken, attempts FROM processed_comments WHERE commentId=?",
                (args.task_id,),
            ).fetchone()
            if current is None or current["status"] != "running" or current["claimToken"] != token or current["attempts"] != args.attempt:
                break
            try:
                with open(args.event_file, "r", encoding="utf-8", errors="replace") as stream:
                    stream.seek(offset)
                    chunk = stream.read()
                    offset = stream.tell()
            except OSError:
                chunk = ""
            if chunk:
                pending += chunk
                complete = pending.splitlines(keepends=True)
                pending = ""
                if complete and not complete[-1].endswith(("\n", "\r")):
                    pending = complete.pop()
                for line in complete:
                    if args.format == "text":
                        text = line
                    else:
                        try:
                            event = json.loads(line)
                        except json.JSONDecodeError:
                            continue
                        event_type = event.get("type")
                        if event_type == "text":
                            text = event.get("part", {}).get("text", event.get("text", ""))
                        elif event_type == "item.completed" and event.get("item", {}).get("type") == "agent_message":
                            text = event.get("item", {}).get("text", "")
                        elif event_type == "assistant":
                            text = "\n".join(
                                part.get("text", "") for part in event.get("message", {}).get("content", [])
                                if isinstance(part, dict) and part.get("type") == "text"
                            )
                        else:
                            continue
                    if not isinstance(text, str):
                        continue
                    for candidate in text.splitlines():
                        marker = candidate.strip()
                        if marker.startswith(MARKER):
                            payload = normalize_checkpoint(marker[len(MARKER):].strip())
                            if payload:
                                store_checkpoint(db, args.task_id, token, args.attempt, payload)
            publish_due(db, args.task_id, token, interval, args.mode)
            time.sleep(30)
    finally:
        db.close()
    return 0


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--db", required=True)
    parser.add_argument("--task-id", required=True)
    parser.add_argument("--attempt", required=True, type=int)
    parser.add_argument("--event-file", required=True)
    parser.add_argument("--config", required=True)
    parser.add_argument("--mode", choices=("bot", "human"), default="bot")
    parser.add_argument("--format", choices=("jsonl", "text"), default="jsonl")
    args = parser.parse_args()
    return watch(args)


if __name__ == "__main__":
    raise SystemExit(main())
