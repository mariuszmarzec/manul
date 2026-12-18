#!/usr/bin/env bash
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
TMPROOT="$(mktemp -d /tmp/manul-task-sources-XXXXXX)"
BIN="$TMPROOT/bin"
WORK="$TMPROOT/work"
mkdir -p "$BIN" "$WORK"
trap 'rm -rf "$TMPROOT"' EXIT
PASS=0
FAIL=0
ok(){ PASS=$((PASS+1)); echo "PASS: $1"; }
fail(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
assert_contains(){ [[ "$2" == *"$3"* ]] && ok "$1" || fail "$1"; }
assert_not_contains(){ [[ "$2" != *"$3"* ]] && ok "$1" || fail "$1"; }
assert_eq(){ [[ "$2" == "$3" ]] && ok "$1" || fail "$1 (expected $2, got $3)"; }
source "$SCRIPT_DIR/task-source.sh"
for todo_type in todo_local_mcp todo_remote_mcp; do
  if task_source_type_is_supported "$todo_type"; then
    ok "$todo_type is registered as an independent task source"
  else
    fail "$todo_type is missing from the task-source registry"
  fi
done

assert_eq "Todo Remote workspace context strips source-version fingerprint" "conv-source-todo_remote_mcp-116715" "$(task_source_workspace_context_id "todo_remote_mcp" "116715@9a5c8c0760d6597b")"
assert_eq "Todo Local workspace context strips source-version fingerprint" "conv-source-todo_local_mcp-42" "$(task_source_workspace_context_id "todo_local_mcp" "42@0123456789abcdef")"
assert_eq "GitHub source workspace context uses stable provider identity" "conv-source-github_issues-owner/issues#13" "$(task_source_workspace_context_id "github_issues" "owner/issues#13")"

cat >"$WORK/config.json" <<'JSON'
{"repositories":["legacy/repo","owner/global-only"],"taskSources":[{"type":"github_issues","enabled":true,"repositories":["owner/stale-nested"]},{"type":"jira_tasks","enabled":false,"baseUrl":"http://jira.local","repository":"owner/jira-repo"}]}
JSON
sources="$(task_source_configured_sources "$WORK/config.json")"
assert_contains "enabled GitHub source appears" "$sources" '"type":"github_issues"'
assert_contains "GitHub provider receives top-level repositories" "$sources" '"repositories":["legacy/repo","owner/global-only"]'
assert_not_contains "nested GitHub list cannot override global repositories" "$sources" "owner/stale-nested"
assert_not_contains "disabled Jira source is omitted" "$sources" '"type":"jira_tasks"'

example_repo_list_count="$(jq '[.repositories, .taskSources[]?.repositories, .repositoryAllowlist] | map(select(type == "array")) | length' "$SCRIPT_DIR/config.json.example")"
assert_eq "canonical config example has exactly one repository list" "1" "$example_repo_list_count"

cat >"$WORK/todo-sources.json" <<'JSON'
{
  "repositories": ["owner/catalog-a", "owner/catalog-b"],
  "taskSources": [
    {"type":"todo_local_mcp","enabled":true,"tokenEnv":"TODO_LOCAL_MCP_TOKEN","repositories":["owner/local-stale"]},
    {"type":"todo_remote_mcp","enabled":true,"tokenEnv":"FITEO_MANUL_PAT","manulUserId":77,"shareUserIdEnv":"FITEO_MANUL_SHARE_USER_ID","url":"https://fiteo.example.test/mcp","repositories":[]},
    {"type":"github_issues","enabled":true,"repositories":["owner/issues-stale"]}
  ]
}
JSON
todo_sources="$(task_source_configured_sources "$WORK/todo-sources.json")"
assert_contains "global repositories override local Todo source list" "$todo_sources" '"type":"todo_local_mcp","enabled":true,"repositories":["owner/catalog-a","owner/catalog-b"]'
assert_not_contains "legacy local Todo token configuration is discarded" "$todo_sources" '"tokenEnv":"TODO_LOCAL_MCP_TOKEN"'
assert_contains "global repositories override remote Todo source list" "$todo_sources" '"type":"todo_remote_mcp","enabled":true,"tokenEnv":"FITEO_MANUL_PAT","manulUserId":77,"shareUserIdEnv":"FITEO_MANUL_SHARE_USER_ID","url":"https://fiteo.example.test/mcp","repositories":["owner/catalog-a","owner/catalog-b"]'
assert_contains "GitHub Issues uses the same global repository list" "$todo_sources" '"type":"github_issues","enabled":true,"repositories":["owner/catalog-a","owner/catalog-b"]'
assert_not_contains "stale GitHub source repository list is ignored" "$todo_sources" "owner/issues-stale"

cat >"$WORK/todo-allowlist-intersection.json" <<'JSON'
{
  "repositories": ["owner/catalog-a"],
  "taskSources": [
    {"type":"todo_local_mcp","enabled":true,"repositories":["owner/catalog-a","owner/catalog-b"]},
    {"type":"todo_remote_mcp","enabled":true,"repositories":[]}
  ]
}
JSON
intersected_todo_sources="$(task_source_configured_sources "$WORK/todo-allowlist-intersection.json")"
assert_contains "global repositories override local source list" "$intersected_todo_sources" '"type":"todo_local_mcp","enabled":true,"repositories":["owner/catalog-a"]'
assert_contains "global repositories override empty remote source list" "$intersected_todo_sources" '"type":"todo_remote_mcp","enabled":true,"repositories":["owner/catalog-a"]'



cat >"$WORK/legacy.json" <<'JSON'
{"repositories":["owner/legacy"]}
JSON
legacy="$(task_source_configured_sources "$WORK/legacy.json")"
assert_contains "legacy config maps to GitHub Issues" "$legacy" '"type":"github_issues"'
assert_contains "legacy repository preserved" "$legacy" "owner/legacy"

cat >"$WORK/multi.json" <<'JSON'
{"repositories":["owner/global"],"taskSources":[{"type":"github_issues","enabled":true,"repositories":["owner/b"]},{"type":"github_issues","enabled":true,"repositories":["owner/a","owner/b"]},{"type":"jira_tasks","enabled":true,"baseUrl":"http://todo.local"}]}
JSON
multi="$(task_source_configured_sources "$WORK/multi.json")"
count="$(printf "%s\n" "$multi" | wc -l | tr -d " ")"
assert_eq "multiple source entries are preserved" "3" "$count"
assert_contains "GitHub provider instances use global repositories" "$multi" '"repositories":["owner/global"]'
assert_not_contains "provider-local repositories cannot add targets" "$multi" "owner/a"
assert_contains "Jira source is preserved when enabled" "$multi" '"type":"jira_tasks"'
assert_contains "Jira provider receives the same global repository allowlist" "$multi" '"type":"jira_tasks","enabled":true,"baseUrl":"http://todo.local","repositories":["owner/global"]'

cat >"$WORK/jira.json" <<'JSON'
{"type":"jira_tasks","enabled":true,"baseUrl":"http://jira.local","repository":"owner/jira-repo","repositories":["owner/jira-repo"],"userEnv":"CUSTOM_JIRA_USER","passwordEnv":"CUSTOM_JIRA_PASSWORD","jql":"project = DEMO"}
JSON
cat >"$BIN/curl" <<'CURL'
#!/usr/bin/env bash
cat <<'JSON'
{"issues":[{"id":"10001","key":"DEMO-7","fields":{"summary":"Fix sync","description":"Fix sync","created":"2026-10-08T10:00:00.000+0000","updated":"2026-10-08T11:00:00.000+0000","status":{"name":"To Do"},"project":{"key":"DEMO"},"issuetype":{"name":"Task"}}},{"id":"10002","key":"DEMO-8","fields":{"summary":"Do not run","description":"ordinary Jira task","status":{"name":"Done"},"project":{"key":"DEMO"},"issuetype":{"name":"Task"}}}]}
JSON
CURL
chmod +x "$BIN/curl"
export PATH="$BIN:$PATH"
export CUSTOM_JIRA_USER="jira-user"
export CUSTOM_JIRA_PASSWORD="jira-password"
source "$SCRIPT_DIR/task-source-jira-tasks.sh"
jira_source="$(cat "$WORK/jira.json")"
jira_tasks="$(task_source_jira_tasks_poll "$jira_source")"
assert_contains "Jira task is discovered without /manul" "$jira_tasks" '"taskSourceType":"jira_tasks"'
assert_contains "Jira issue key is stable id" "$jira_tasks" '"taskSourceId":"DEMO-7"'
assert_contains "Jira browse url is normalized" "$jira_tasks" '"http://jira.local/browse/DEMO-7"'
assert_not_contains "completed Jira task is ignored" "$jira_tasks" '"taskSourceId":"DEMO-8"'
assert_not_contains "Jira user is not emitted" "$jira_tasks" "jira-user"
assert_not_contains "Jira password is not emitted" "$jira_tasks" "jira-password"
assert_contains "Jira repository execution target is normalized" "$jira_tasks" '"repository":"owner/jira-repo"'
if task_source_type_is_supported github_pr; then fail "PR must not be a task source"; else ok "PR is not a task source"; fi
assert_eq "stable Jira source identity" "jira_tasks:DEMO-7" "$(task_source_identity '{"taskSourceType":"jira_tasks","taskSourceId":"DEMO-7"}')"

cat >"$BIN/gh" <<'GH'
#!/usr/bin/env bash
cat <<'JSON'
[
  {"number":11,"html_url":"https://github.com/owner/issues/issues/11","user":{"login":"alice"},"created_at":"2026-10-08T10:00:00Z","updated_at":"2026-10-08T10:00:00Z","title":"Run root task","body":"/manul implement this"},
  {"number":13,"html_url":"https://github.com/owner/issues/issues/13","user":{"login":"alice"},"created_at":"2026-10-08T10:00:00Z","updated_at":"2026-10-08T10:00:00Z","title":"Diagnostics only","body":"/manul verify\nDiagnose only and report findings without changing code"},
  {"number":14,"html_url":"https://github.com/owner/issues/issues/14","user":{"login":"alice"},"created_at":"2026-10-08T10:00:00Z","updated_at":"2026-10-08T10:00:00Z","title":"Investigate only","body":"/manul Investigate\nInvestigate only and report findings without changing code"},
  {"number":15,"html_url":"https://github.com/owner/issues/issues/15","user":{"login":"alice"},"created_at":"2026-10-08T10:00:00Z","updated_at":"2026-10-08T10:00:00Z","title":"Team workflow","body":"/manul team add notification center"},
  {"number":12,"html_url":"https://github.com/owner/issues/pull/12","user":{"login":"alice"},"created_at":"2026-10-08T10:00:00Z","updated_at":"2026-10-08T10:00:00Z","title":"PR is not root","body":"/manul should never be a source","pull_request":{"url":"https://api.github.com/repos/owner/issues/pulls/12"}}
]
JSON
GH
chmod +x "$BIN/gh"
cat >"$WORK/github.json" <<'JSON'
{"type":"github_issues","enabled":true,"repositories":["owner/issues"],"trigger":"/manul","baseline":"2026-10-01T00:00:00Z","allowedUsers":[]}
JSON
source "$SCRIPT_DIR/task-source-github-issues.sh"
github_tasks="$(task_source_github_issues_poll "$(cat "$WORK/github.json")")"
assert_contains "GitHub /manul issue is normalized" "$github_tasks" '"taskSourceType":"github_issues"'
assert_contains "GitHub source id is stable" "$github_tasks" '"taskSourceId":"owner/issues#11"'
assert_contains "GitHub trigger is removed from normalized prompt" "$github_tasks" '"prompt":"implement this"'
assert_not_contains "GitHub PR is never a root source" "$github_tasks" '"taskSourceId":"owner/issues#12"'
assert_contains "explicit verify command is normalized as report-only" "$github_tasks" '"action":"VERIFY"'
assert_contains "verify command is removed from the agent prompt" "$github_tasks" '"prompt":"Diagnose only and report findings without changing code"'
investigate_task="$(printf '%s\n' "$github_tasks" | jq -c 'select(.taskSourceId == "owner/issues#14")')"
assert_contains "GitHub /manul investigate issue is discovered" "$github_tasks" '"taskSourceId":"owner/issues#14"'
assert_contains "investigate command is mapped to VERIFY" "$investigate_task" '"action":"VERIFY"'
assert_eq "investigate prefix is removed from the task prompt" "Investigate only and report findings without changing code" "$(jq -r '.prompt' <<<"$investigate_task")"

team_task="$(printf '%s\\n' "$github_tasks" | jq -c 'select(.taskSourceId == "owner/issues#15")')"
assert_contains "GitHub /manul team is discovered" "$team_task" '"taskSourceId":"owner/issues#15"'
assert_contains "GitHub /manul team keeps its dedicated action" "$team_task" '"action":"TEAM"'
assert_eq "GitHub Team command prefix is removed from prompt" "add notification center" "$(jq -r '.prompt' <<<"$team_task")"

# Queue a normalized VERIFY source through the production queueing function and assert
# the explicit delivery action survives persistence in processed_comments.
sql_escape() { printf '%s' "$1" | sed "s/'/''/g"; }
sql_num() { [[ "$1" =~ ^[0-9]+$ ]] && printf '%s' "$1" || printf ''; }
log() { :; }
eval "$(sed -n '/^queue_normalized_source_task() {/,/^}/p' "$SCRIPT_DIR/poll.sh")"
DB="$WORK/queue.db"
LOG="$WORK/poll.log"
LEASE_TIMEOUT=900
NEW=0
sqlite3 "$DB" "CREATE TABLE processed_comments (
  commentId TEXT PRIMARY KEY, repository TEXT, issueNumber INTEGER, commentUrl TEXT,
  author TEXT, agent TEXT, prompt TEXT, status TEXT, createdAt TEXT, heartbeatAt TEXT,
  leaseExpiresAt TEXT, conversationId TEXT, baseId TEXT, taskSourceType TEXT,
  taskSourceId TEXT, taskSourceUrl TEXT, taskSourceTitle TEXT, taskSourceUpdatedAt TEXT,
  context TEXT, action TEXT DEFAULT 'IMPLEMENT',
  priority INTEGER NOT NULL DEFAULT 3 CHECK(priority BETWEEN 1 AND 5)
);"
sqlite3 "$DB" "INSERT INTO processed_comments(commentId,conversationId,taskSourceType,taskSourceId) VALUES('legacy-todo-task',NULL,'todo_remote_mcp','116715@9a5c8c0760d6597b');"
legacy_context="$(task_source_ensure_workspace_context "$DB" "legacy-todo-task" "todo_remote_mcp" "116715@9a5c8c0760d6597b")"
assert_eq "legacy queued Todo row is repaired without requeueing" "conv-source-todo_remote_mcp-116715" "$legacy_context"
legacy_persisted_context="$(sqlite3 "$DB" "SELECT coalesce(conversationId,'') FROM processed_comments WHERE commentId='legacy-todo-task';")"
assert_eq "legacy Todo context repair is persisted" "$legacy_context" "$legacy_persisted_context"
assert_contains "dispatcher repairs old source rows before workspace acquisition" "$(cat "$SCRIPT_DIR/manul-daemon.sh")" 'task_source_ensure_workspace_context'
verify_task="$(printf '%s\n' "$github_tasks" | jq -c 'select(.taskSourceId == "owner/issues#13")')"
queue_normalized_source_task "$verify_task"
if [ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE commentId='source:github_issues:owner/issues#13';")" -eq 0 ]; then
  echo "DEBUG: source task was not inserted; queue log follows:" >&2
  cat "$LOG" >&2 2>/dev/null || true
  echo "DEBUG: normalized source payload:" >&2
  printf '%s\n' "$verify_task" >&2
fi
actual_action="$(sqlite3 "$DB" "SELECT action FROM processed_comments WHERE commentId='source:github_issues:owner/issues#13';")"
actual_prompt="$(sqlite3 "$DB" "SELECT prompt FROM processed_comments WHERE commentId='source:github_issues:owner/issues#13';")"
assert_eq "VERIFY action persists through source queueing" "VERIFY" "$actual_action"
assert_eq "verify prompt persists without command prefix" "Diagnose only and report findings without changing code" "$actual_prompt"
team_task="$(printf '%s\\n' "$github_tasks" | jq -c 'select(.taskSourceId == "owner/issues#15")')"
queue_normalized_source_task "$team_task"
team_action="$(sqlite3 "$DB" "SELECT action FROM processed_comments WHERE commentId='source:github_issues:owner/issues#15';")"
team_prompt="$(sqlite3 "$DB" "SELECT prompt FROM processed_comments WHERE commentId='source:github_issues:owner/issues#15';")"
assert_eq "TEAM action survives GitHub source queueing" "TEAM" "$team_action"
assert_eq "TEAM prompt survives GitHub source queueing" "add notification center" "$team_prompt"

actual_heartbeat="$(sqlite3 "$DB" "SELECT coalesce(heartbeatAt,'') FROM processed_comments WHERE commentId='source:github_issues:owner/issues#13';")"
actual_lease="$(sqlite3 "$DB" "SELECT coalesce(leaseExpiresAt,'') FROM processed_comments WHERE commentId='source:github_issues:owner/issues#13';")"
assert_eq "queued source task starts without heartbeat" "" "$actual_heartbeat"
assert_eq "queued source task starts without lease" "" "$actual_lease"
actual_conversation_id="$(sqlite3 "$DB" "SELECT coalesce(conversationId,'') FROM processed_comments WHERE commentId='source:github_issues:owner/issues#13';")"
assert_eq "GitHub source task receives a stable workspace conversation" "conv-source-github_issues-owner/issues#13" "$actual_conversation_id"

# Different providers can describe the same repository/issue. Race two poller
# workers and prove that the SQLite transaction admits only one active task.
race_github_task="$(jq -cn '{
  taskSourceType:"github_issues", taskSourceId:"owner/issues#77",
  taskSourceUrl:"https://github.com/owner/issues/issues/77",
  title:"Shared target", body:"Shared target", prompt:"Implement shared target",
  createdAt:"2026-11-26T10:00:00Z", updatedAt:"2026-11-26T10:00:00Z",
  state:"OPEN", action:"IMPLEMENT",
  metadata:{repository:"owner/issues",issueNumber:77}, execution:{kind:"repository"}
}')"
race_jira_task="$(jq -cn '{
  taskSourceType:"jira_tasks", taskSourceId:"DEMO-77",
  taskSourceUrl:"https://jira.example.test/browse/DEMO-77",
  title:"Same shared target", body:"Same shared target", prompt:"Implement the same target",
  createdAt:"2026-11-26T10:00:00Z", updatedAt:"2026-11-26T10:00:00Z",
  state:"OPEN", action:"IMPLEMENT",
  metadata:{repository:"OWNER/ISSUES",issueNumber:77}, execution:{kind:"repository"}
}')"
queue_normalized_source_task "$race_github_task" &
race_github_pid=$!
queue_normalized_source_task "$race_jira_task" &
race_jira_pid=$!
wait "$race_github_pid" || fail "GitHub source enqueue worker failed"
wait "$race_jira_pid" || fail "Jira source enqueue worker failed"
race_active_count="$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE lower(repository)=lower('owner/issues') AND issueNumber=77 AND status IN ('queued','running','blocked_user','waiting_children','delivery_pending');")"
assert_eq "concurrent source pollers queue only one active task for the same repo/issue" "1" "$race_active_count"

# Completed history is retained but must not block a newly reopened work item.
sqlite3 "$DB" "UPDATE processed_comments SET status='completed' WHERE lower(repository)=lower('owner/issues') AND issueNumber=77;"
reopened_todo_task="$(jq -cn '{
  taskSourceType:"todo_remote_mcp", taskSourceId:"77@fingerprint",
  taskSourceUrl:"fiteo-todo://task/77@fingerprint",
  title:"Reopened shared target", body:"Reopened shared target", prompt:"Revisit shared target",
  createdAt:"2026-11-26T11:00:00Z", updatedAt:"2026-11-26T11:00:00Z",
  state:"OPEN", action:"IMPLEMENT",
  metadata:{repository:"owner/issues",issueNumber:77}, execution:{kind:"repository"}
}')"
queue_normalized_source_task "$reopened_todo_task"
race_total_count="$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE lower(repository)=lower('owner/issues') AND issueNumber=77;")"
race_active_count="$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE lower(repository)=lower('owner/issues') AND issueNumber=77 AND status IN ('queued','running','blocked_user','waiting_children','delivery_pending');")"
assert_eq "terminal task history is preserved when a new source task is queued" "2" "$race_total_count"
assert_eq "terminal tasks do not block reopened work" "1" "$race_active_count"

# The same Todo root must not run twice when it is visible through local and
# remote MCP providers, but fingerprint updates within one provider are new
# source versions and intentionally retain their own row/context.
todo_remote_cross_source="$(jq -cn '{
  taskSourceType:"todo_remote_mcp", taskSourceId:"88@remote-fingerprint",
  taskSourceUrl:"fiteo-todo://task/88@remote-fingerprint",
  title:"Shared Todo root", body:"Shared Todo root", prompt:"Process shared Todo root",
  createdAt:"2026-11-26T12:00:00Z", updatedAt:"2026-11-26T12:00:00Z",
  state:"OPEN", action:"IMPLEMENT",
  metadata:{repository:"mariuszmarzec/todo",issueNumber:0}, execution:{kind:"repository"}
}')"
todo_local_cross_source="$(jq -cn '{
  taskSourceType:"todo_local_mcp", taskSourceId:"88@local-fingerprint",
  taskSourceUrl:"fiteo-todo://task/88@local-fingerprint",
  title:"Same Todo root", body:"Same Todo root", prompt:"Process same Todo root",
  createdAt:"2026-11-26T12:01:00Z", updatedAt:"2026-11-26T12:01:00Z",
  state:"OPEN", action:"IMPLEMENT",
  metadata:{repository:"mariuszmarzec/todo",issueNumber:0}, execution:{kind:"repository"}
}')"
queue_normalized_source_task "$todo_remote_cross_source"
queue_normalized_source_task "$todo_local_cross_source"
todo_cross_source_count="$(sqlite3 "$DB" "SELECT COUNT(*) FROM processed_comments WHERE taskSourceType IN ('todo_local_mcp','todo_remote_mcp') AND taskSourceId LIKE '88@%' AND status IN ('queued','running','blocked_user','waiting_children','delivery_pending');")"
assert_eq "same Todo root is deduplicated across local and remote providers" "1" "$todo_cross_source_count"

# Todo fingerprints identify a source version, not the durable root task context.
todo_remote_task="$(jq -cn '{
  taskSourceType:"todo_remote_mcp",
  taskSourceId:"116715@9a5c8c0760d6597b",
  taskSourceUrl:"fiteo-todo://task/116715@9a5c8c0760d6597b",
  title:"Todo workspace context regression",
  body:"Todo workspace context regression",
  prompt:"Run the Todo task",
  createdAt:"2026-11-03T17:45:26",
  updatedAt:"2026-11-03T17:45:26",
  state:"OPEN",
  metadata:{repository:"mariuszmarzec/todo",issueNumber:0},
  execution:{kind:"repository"}
}')"
queue_normalized_source_task "$todo_remote_task"
actual_todo_conversation_id="$(sqlite3 "$DB" "SELECT coalesce(conversationId,'') FROM processed_comments WHERE commentId='source:todo_remote_mcp:116715@9a5c8c0760d6597b';")"
assert_eq "Todo Remote task gets a stable root-task workspace context" "conv-source-todo_remote_mcp-116715" "$actual_todo_conversation_id"

todo_remote_updated_task="$(jq -c '.taskSourceId = "116715@fedcba9876543210" | .taskSourceUrl = "fiteo-todo://task/116715@fedcba9876543210"' <<<"$todo_remote_task")"
queue_normalized_source_task "$todo_remote_updated_task"
updated_todo_conversation_id="$(sqlite3 "$DB" "SELECT coalesce(conversationId,'') FROM processed_comments WHERE commentId='source:todo_remote_mcp:116715@fedcba9876543210';")"
assert_eq "Todo workspace context survives a structural fingerprint change" "$actual_todo_conversation_id" "$updated_todo_conversation_id"

# Guard every poller enqueue path, including the synthetic CI-fix path that is
# not practical to exercise through the GitHub integration fixture above.
queued_insert_lines="$(grep -F 'INSERT OR IGNORE INTO processed_comments(' "$SCRIPT_DIR/poll.sh" | grep -F "'queued'" || true)"
queued_insert_count="$(printf '%s\n' "$queued_insert_lines" | sed '/^[[:space:]]*$/d' | wc -l | tr -d ' ')"
queued_insert_null_count="$(printf '%s\n' "$queued_insert_lines" | grep -Ec "'queued','[^']*',NULL,NULL," || true)"
assert_eq "all five poller enqueue paths are checked" "5" "$queued_insert_count"
assert_eq "every queued enqueue leaves heartbeat and lease NULL" "$queued_insert_count" "$queued_insert_null_count"

echo "Results: $PASS passed, $FAIL failed"
exit "$FAIL"
