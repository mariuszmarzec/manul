#!/usr/bin/env bash
# task-event-store.sh — durable, append-only task lifecycle history.
#
# The event triggers live in SQLite, not in individual worker code paths. This
# means every processed_comments status transition is captured, including
# transitions performed by recovery, retry and administrative scripts.

ensure_task_event_store() {
  local db="${1:-${DB:-}}"
  if [ -z "$db" ]; then
    echo "ERROR: ensure_task_event_store requires a database path" >&2
    return 2
  fi

  # Poller and consumers can start together. Serialize the additive schema
  # migration so two processes cannot race on the same ALTER TABLE operation.
  (
    umask 077
    exec 9>"${db}.task-event-store.lock" || exit 1
    if ! flock -w 15 9; then
      echo "ERROR: timed out waiting for task event store migration lock" >&2
      exit 1
    fi
    _ensure_task_event_store_locked "$db"
  )
}

_ensure_task_event_store_locked() {
  local db="$1"
  local has_tasks ready definition column
  has_tasks="$(sqlite3 "$db" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='processed_comments' LIMIT 1;" 2>/dev/null || true)"
  if [ "$has_tasks" != "1" ]; then
    echo "ERROR: processed_comments table is missing from $db" >&2
    return 1
  fi

  # The consumer can start recovery before the first poller cycle. Ensure the
  # columns used by lifecycle triggers exist even on older installed schemas.
  for definition in \
    "conversationId TEXT" \
    "parentTaskId TEXT" \
    "priority INTEGER NOT NULL DEFAULT 3 CHECK(priority BETWEEN 1 AND 5)" \
    "action TEXT DEFAULT 'IMPLEMENT'" \
    "agent TEXT" \
    "taskSourceType TEXT" \
    "taskSourceId TEXT"; do
    column="${definition%% *}"
    if ! sqlite3 "$db" "PRAGMA table_info(processed_comments);" 2>/dev/null |
      awk -F'|' -v name="$column" '$2 == name { found=1 } END { exit !found }'; then
      sqlite3 -bail "$db" "ALTER TABLE processed_comments ADD COLUMN $definition;" >/dev/null || return 1
    fi
  done

  ready="$(sqlite3 "$db" "
    SELECT
      (SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='task_events') || '|' ||
      (SELECT COUNT(*) FROM sqlite_master WHERE type='trigger' AND name IN (
        'task_events_after_task_insert',
        'task_events_after_status_change',
        'task_events_after_attempt_change',
        'task_events_before_task_delete',
        'task_events_prevent_update',
        'processed_comments_prevent_killed_resurrection'
      )) || '|' ||
      (SELECT CASE WHEN instr(COALESCE(sql,''), 'TASK_KILLED') > 0 THEN 1 ELSE 0 END
       FROM sqlite_master WHERE type='trigger' AND name='task_events_after_status_change') || '|' ||
      (SELECT COUNT(*) FROM sqlite_master WHERE type='index' AND name IN (
        'idx_task_events_task_time',
        'idx_task_events_repository_time',
        'idx_task_events_type_time',
        'idx_task_events_time'
      ));
  " 2>/dev/null || true)"
  if [ "$ready" = "1|6|1|4" ]; then
    return 0
  fi

  sqlite3 -bail "$db" <<'SQL' || return 1
.timeout 5000
PRAGMA busy_timeout=5000;
BEGIN IMMEDIATE;

CREATE TABLE IF NOT EXISTS task_events (
  eventId INTEGER PRIMARY KEY AUTOINCREMENT,
  taskId TEXT NOT NULL,
  repository TEXT,
  issueNumber INTEGER,
  conversationId TEXT,
  parentTaskId TEXT,
  eventType TEXT NOT NULL,
  fromStatus TEXT,
  toStatus TEXT,
  occurredAt TEXT NOT NULL,
  attempts INTEGER,
  action TEXT,
  agent TEXT,
  taskSourceType TEXT,
  taskSourceId TEXT,
  taskCreatedAt TEXT,
  taskProcessedAt TEXT,
  eventSource TEXT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_task_events_task_time
  ON task_events(taskId, occurredAt, eventId);
CREATE INDEX IF NOT EXISTS idx_task_events_repository_time
  ON task_events(repository, occurredAt);
CREATE INDEX IF NOT EXISTS idx_task_events_type_time
  ON task_events(eventType, occurredAt);
CREATE INDEX IF NOT EXISTS idx_task_events_time
  ON task_events(occurredAt, eventId);

CREATE TRIGGER IF NOT EXISTS task_events_after_task_insert
AFTER INSERT ON processed_comments
BEGIN
  INSERT INTO task_events (
    taskId, repository, issueNumber, conversationId, parentTaskId,
    eventType, fromStatus, toStatus, occurredAt, attempts, action, agent,
    taskSourceType, taskSourceId, taskCreatedAt, taskProcessedAt, eventSource
  ) VALUES (
    NEW.commentId, NEW.repository, NEW.issueNumber, NEW.conversationId, NEW.parentTaskId,
    'TASK_CREATED', NULL, NEW.status, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    NEW.attempts, NEW.action, NEW.agent, NEW.taskSourceType, NEW.taskSourceId,
    NEW.createdAt, NEW.processedAt, 'processed_comments_insert'
  );
END;

DROP TRIGGER IF EXISTS task_events_after_status_change;

CREATE TRIGGER IF NOT EXISTS task_events_after_status_change
AFTER UPDATE OF status ON processed_comments
WHEN OLD.status IS NOT NEW.status
BEGIN
  INSERT INTO task_events (
    taskId, repository, issueNumber, conversationId, parentTaskId,
    eventType, fromStatus, toStatus, occurredAt, attempts, action, agent,
    taskSourceType, taskSourceId, taskCreatedAt, taskProcessedAt, eventSource
  ) VALUES (
    NEW.commentId, NEW.repository, NEW.issueNumber, NEW.conversationId, NEW.parentTaskId,
    CASE
      WHEN NEW.status = 'queued' AND OLD.status = 'blocked_user' THEN 'TASK_RESUMED'
      WHEN NEW.status = 'queued' AND OLD.status IN ('running', 'failed', 'stale', 'waiting_children', 'delivery_pending') THEN 'TASK_REQUEUED'
      WHEN NEW.status = 'queued' THEN 'TASK_QUEUED'
      WHEN NEW.status = 'running' THEN 'TASK_STARTED'
      WHEN NEW.status = 'completed' THEN 'TASK_COMPLETED'
      WHEN NEW.status = 'failed' THEN 'TASK_FAILED'
      WHEN NEW.status = 'delivery_pending' THEN 'TASK_DELIVERY_PENDING'
      WHEN NEW.status = 'blocked_user' THEN 'TASK_BLOCKED_USER'
      WHEN NEW.status = 'waiting_children' THEN 'TASK_WAITING_CHILDREN'
      WHEN NEW.status = 'stale' THEN 'TASK_STALE'
      WHEN NEW.status = 'killed' THEN 'TASK_KILLED'
      ELSE 'TASK_STATUS_CHANGED'
    END,
    OLD.status, NEW.status, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    NEW.attempts, NEW.action, NEW.agent, NEW.taskSourceType, NEW.taskSourceId,
    NEW.createdAt, NEW.processedAt, 'processed_comments_status_update'
  );
END;

CREATE TRIGGER IF NOT EXISTS processed_comments_prevent_killed_resurrection
BEFORE UPDATE OF status ON processed_comments
WHEN OLD.status = 'killed' AND NEW.status <> 'killed'
BEGIN
  SELECT RAISE(ABORT, 'killed Manul tasks are terminal and cannot be requeued');
END;

CREATE TRIGGER IF NOT EXISTS task_events_after_attempt_change
AFTER UPDATE OF attempts ON processed_comments
WHEN OLD.status IS NEW.status AND OLD.attempts IS NOT NEW.attempts
BEGIN
  INSERT INTO task_events (
    taskId, repository, issueNumber, conversationId, parentTaskId,
    eventType, fromStatus, toStatus, occurredAt, attempts, action, agent,
    taskSourceType, taskSourceId, taskCreatedAt, taskProcessedAt, eventSource
  ) VALUES (
    NEW.commentId, NEW.repository, NEW.issueNumber, NEW.conversationId, NEW.parentTaskId,
    'TASK_ATTEMPT_COUNTER_CHANGED', OLD.status, NEW.status,
    strftime('%Y-%m-%dT%H:%M:%fZ', 'now'), NEW.attempts, NEW.action, NEW.agent,
    NEW.taskSourceType, NEW.taskSourceId, NEW.createdAt, NEW.processedAt,
    'processed_comments_attempt_update'
  );
END;

CREATE TRIGGER IF NOT EXISTS task_events_before_task_delete
BEFORE DELETE ON processed_comments
BEGIN
  INSERT INTO task_events (
    taskId, repository, issueNumber, conversationId, parentTaskId,
    eventType, fromStatus, toStatus, occurredAt, attempts, action, agent,
    taskSourceType, taskSourceId, taskCreatedAt, taskProcessedAt, eventSource
  ) VALUES (
    OLD.commentId, OLD.repository, OLD.issueNumber, OLD.conversationId, OLD.parentTaskId,
    'TASK_PURGED', OLD.status, NULL, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
    OLD.attempts, OLD.action, OLD.agent, OLD.taskSourceType, OLD.taskSourceId,
    OLD.createdAt, OLD.processedAt, 'processed_comments_delete'
  );
END;

-- Event rows may be pruned by the explicit retention job, but existing events
-- must never be edited in place.
CREATE TRIGGER IF NOT EXISTS task_events_prevent_update
BEFORE UPDATE ON task_events
BEGIN
  SELECT RAISE(ABORT, 'task_events is append-only');
END;

-- Existing rows predate the event store. Record their state at migration time;
-- do not pretend that this snapshot reconstructs their earlier transitions.
INSERT INTO task_events (
  taskId, repository, issueNumber, conversationId, parentTaskId,
  eventType, fromStatus, toStatus, occurredAt, attempts, action, agent,
  taskSourceType, taskSourceId, taskCreatedAt, taskProcessedAt, eventSource
)
SELECT
  task.commentId, task.repository, task.issueNumber, task.conversationId, task.parentTaskId,
  'TASK_HISTORY_BASELINE', NULL, task.status, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'),
  task.attempts, task.action, task.agent, task.taskSourceType, task.taskSourceId,
  task.createdAt, task.processedAt, 'task_event_store_migration'
FROM processed_comments AS task
WHERE NOT EXISTS (
  SELECT 1 FROM task_events AS existing WHERE existing.taskId = task.commentId
);

COMMIT;
SQL
}
