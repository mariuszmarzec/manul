#!/usr/bin/env bash
# Independent source adapter for the remote Fiteo backend MCP endpoint.
set -uo pipefail

TODO_REMOTE_SOURCE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
source "$TODO_REMOTE_SOURCE_DIR/todo-task-source-utils.sh"

todo_source_expand_env_placeholders() {
  local template="$1"
  python3 - "$template" <<'PYTHON'
import os
import re
import sys

template = sys.argv[1]
placeholder = re.compile(r"\{env:([A-Za-z_][A-Za-z0-9_]*)\}")
unparsed = placeholder.sub("", template)
if "{env:" in unparsed:
    print("task-source: invalid environment placeholder in remote Fiteo MCP URL", file=sys.stderr)
    raise SystemExit(2)

def expand(match):
    name = match.group(1)
    value = os.environ.get(name)
    if not value:
        print(
            f"task-source: remote Fiteo MCP URL requires non-empty environment variable {name}",
            file=sys.stderr,
        )
        raise SystemExit(2)
    return value

sys.stdout.write(placeholder.sub(expand, template))
PYTHON
}

todo_source_remote_config() {
  local source_json="$1" url_template url manul_user_id_env manul_user_id
  url_template="$(jq -r '.url // empty' <<<"$source_json")"
  url="$(todo_source_expand_env_placeholders "$url_template")" || return $?
  [[ "$url" == https://* || "$url" == http://* ]] || {
    echo "task-source: remote Fiteo MCP requires an HTTP(S) URL after environment expansion" >&2
    return 2
  }

  manul_user_id_env="$(jq -r '.manulUserIdEnv // .userIdEnv // empty' <<<"$source_json")"
  if [ -n "$manul_user_id_env" ]; then
    [[ "$manul_user_id_env" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || {
      echo "task-source: manulUserIdEnv must be a valid environment variable name" >&2
      return 2
    }
    manul_user_id="${!manul_user_id_env:-}"
  else
    # Keep backward compatibility with existing numeric manulUserId configs.
    manul_user_id="$(jq -r '.manulUserId // empty' <<<"$source_json")"
  fi

  [[ "$manul_user_id" =~ ^[1-9][0-9]*$ ]] || {
    if [ -n "$manul_user_id_env" ]; then
      echo "task-source: todo_remote_mcp requires a positive numeric value in $manul_user_id_env" >&2
    else
      echo "task-source: todo_remote_mcp requires a positive numeric manulUserId or manulUserIdEnv" >&2
    fi
    return 2
  }

  local upper="$(printf '%s' "${MANUL_INSTANCE_NAME:-manul}" | tr '[:lower:]' '[:upper:]')"
  local default_token_env="FITEO_${upper}_PAT"
  local default_share_env="FITEO_${upper}_SHARE_USER_ID"
  local default_user_env="${upper}_USER_ID"
  jq -c \
    --arg url "$url" \
    --argjson manulUserId "$manul_user_id" \
    --arg defaultTokenEnv "$default_token_env" \
    --arg defaultShareEnv "$default_share_env" \
    --arg defaultUserEnv "$default_user_env" '
      .url = $url
      | .manulUserId = $manulUserId
      | .tokenEnv = (.tokenEnv // $defaultTokenEnv)
      | .shareUserIdEnv = (.shareUserIdEnv // $defaultShareEnv)
      | .manulUserIdEnv = (.manulUserIdEnv // $defaultUserEnv)
    ' <<<"$source_json"
}

task_source_todo_remote_poll() {
  local source_json manul_user_id tasks_json shared_task_json normalized resolution task_id
  source_json="$(todo_source_remote_config "$1")" || return $?
  manul_user_id="$(jq -r '.manulUserId // empty' <<<"$source_json")"
  [[ "$manul_user_id" =~ ^[1-9][0-9]*$ ]] || {
    echo "task-source: todo_remote_mcp requires a positive numeric manulUserId" >&2
    return 2
  }

  tasks_json="$(todo_mcp_source_list_tasks "$source_json" todo_remote_mcp)" || return $?
  # Fiteo returns both owned roots and tasks shared with the PAT owner. Select
  # only explicitly shared tasks with edit permission. If both an ancestor and
  # descendant are shared, queue the ancestor once and keep the returned tree.
  while IFS= read -r shared_task_json; do
    [ -n "$shared_task_json" ] || continue
    todo_task_is_active "$shared_task_json" || continue
    todo_task_has_remote_share "$shared_task_json" "$manul_user_id" || continue
    # Sharing grants visibility; execution requires this instance's configured
    # trigger in the root description or any nested subtask. Queue the root tree once.
    todo_task_has_remote_trigger "$shared_task_json" "$(jq -r '.trigger // "/manul"' <<<"$source_json")" || continue
    task_id="$(jq -r '.id // "unknown"' <<<"$shared_task_json")"
    local resolution_output resolution_rc task_fingerprint source_id update_status update_summary update_receipt
    task_fingerprint="$(todo_task_fingerprint "$shared_task_json")" || continue
    source_id="${task_id}@${task_fingerprint}"
    if todo_task_source_already_known todo_remote_mcp "$source_id"; then
      echo "task-source: remote Todo task $task_id already has an instance record for this task-tree version; skipping repeated routing" >&2
      continue
    fi
    if todo_task_has_verified_generated_update "$shared_task_json"; then
      echo "task-source: remote Todo task $task_id already has a verified instance update for this task-tree version; waiting for user edits" >&2
      continue
    fi
    resolution_output="$(todo_task_resolve_repository "$source_json" "$shared_task_json" 2>&1)"
    resolution_rc=$?
    if [ "$resolution_rc" -eq 0 ]; then
      resolution="$resolution_output"
    elif [ "$resolution_rc" -eq 3 ] && todo_task_is_answer_request "$shared_task_json"; then
      resolution='{"executionKind":"answer","method":"question_without_repository"}'
      echo "task-source: todo_remote_mcp Todo task $task_id routed to a direct answer; no repository is required" >&2
    else
      if [ "$resolution_rc" -eq 1 ] || [ "$resolution_rc" -eq 3 ]; then
        update_status="needs_input"
        update_summary="$(cat <<'TODO_ROUTING_BLOCKER'
Zadanie nie zostało uruchomione, ponieważ nie można jednoznacznie ustalić repozytorium docelowego.

Sprawdzone zostały opis zadania, podzadania oraz skonfigurowana lista repozytoriów. Uzupełnij to podzadanie o dokładne owner/repo (lub adres repozytorium GitHub) albo jednoznaczny alias projektu z katalogu projektów. Repozytorium musi znajdować się na globalnej liście .repositories.

Szczegóły routingu:
TODO_ROUTING_BLOCKER
)"
      else
        update_status="failed"
        update_summary="Routing repozytorium zakończył się błędem przed uruchomieniem agenta (rc=$resolution_rc). Szczegóły: ${resolution_output:-brak diagnostyki}. Sprawdź konfigurację repozytoriów i katalog projektów, a następnie zaktualizuj to podzadanie, aby wznowić pracę."
      fi
      local task_description
      task_description="$(jq -r '.description // empty' <<<"$shared_task_json")"
      if [ -n "$task_description" ]; then
        update_summary="Zadanie: $task_description"$'\n\n'"$update_summary"
      fi
      if [ -n "$resolution_output" ]; then
        update_summary+=$'\n\n'
        update_summary+="$resolution_output"
      fi
      if update_receipt="$(todo_task_publish_update "$source_json" todo_remote_mcp "$source_id" "$update_status" "$update_summary" 2>&1)"; then
        echo "task-source: remote Todo task $task_id was not queued; a verified $update_status subtask was saved" >&2
      else
        echo "ERROR: task-source: remote Todo task $task_id could not be queued and its routing update could not be saved: ${update_receipt:-unknown error}" >&2
      fi
      continue
    fi
    normalized="$(todo_task_to_source_json "$shared_task_json" todo_remote_mcp "$resolution")" || continue
    printf '%s\n' "$normalized"
  done < <(
    jq -c --arg userId "$manul_user_id" '
      [
        .[]
        | select(.isToDo == true)
        | select(.scheduler == null)
        | select(any(.shares[]?;
            ((.userId | tostring) == $userId)
            and .permission == "EDITOR_AND_VIEWER"
          ))
      ] as $shared
      | $shared[]
      | . as $task
      | select(
          $task.parentTaskId == null
          or all($shared[]; .id != $task.parentTaskId)
        )
    ' <<<"$tasks_json"
  )
}

task_source_todo_remote_revalidate() {
  local source_json="$1" source_id="$2"
  source_json="$(todo_source_remote_config "$source_json")" || return $?
  todo_task_still_current "$source_json" todo_remote_mcp "$source_id"
}

task_source_todo_remote_complete() {
  local source_json="$1" source_id="$2"
  source_json="$(todo_source_remote_config "$source_json")" || return $?
  todo_task_mark_done "$source_json" todo_remote_mcp "$source_id"
}
