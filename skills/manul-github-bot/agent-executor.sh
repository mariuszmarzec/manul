#!/usr/bin/env bash
# agent-executor.sh — Runtime-neutral dispatcher for Manul agent execution.
#
# Selects the correct adapter based on AGENT_RUNTIME (set in manul-paths.sh)
# and delegates execution. Core Manul never calls adapters directly; it always
# goes through this dispatcher.
#
# Public API:
#   AgentExecutor.execute <execution_context_json_file>
#     → writes ExecutionResult JSON to stdout
#
# execution_context fields (required):
#   taskId     — unique Manul task identifier (commentId)
#   prompt     — absolute path to the prompt file
#   workspace  — absolute path to the workspace directory
#   agent      — agent name / session key (optional, adapter-specific)
#   attempt    — current attempt number
#   timeout    — max wall-clock seconds for this execution
#
# ExecutionResult fields (JSON on stdout):
#   status     — COMPLETED | FAILED | TIMEOUT | INTERRUPTED | BLOCKED | NEEDS_CONTINUATION | WAITING_FOR_TEAM
#   task_id    — echoed back
#   exit_code  — integer (0 if status=COMPLETED)
#   summary    — human-readable summary
#   session_id — adapter-specific session identifier (for continuation)
#   duration_s — wall-clock duration
#
# The dispatcher is intentionally thin. Adapter selection and result mapping
# happen inside each adapter; the executor merely wires them together.

MANUL_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
source "$MANUL_SCRIPT_DIR/manul-paths.sh"
source "$MANUL_SCRIPT_DIR/process-runner.sh"

AgentExecutor_ExitCode=0

AgentExecutor.execute() {
    local ctx_file="$1"
    if [ -z "$ctx_file" ] || [ ! -f "$ctx_file" ]; then
        printf '{"status":"FAILED","task_id":"","exit_code":1,"summary":"Missing or unreadable execution context file","session_id":"","duration_s":0}\n'
        AgentExecutor_ExitCode=1
        return 1
    fi

    local task_id prompt workspace workspace_root workdir execution_kind agent attempt timeout session_id stdout_file stderr_file auto_accept preflight_only monitor_id monitor_workspace
    task_id="$(jq -r '.taskId // ""' "$ctx_file" 2>/dev/null)"
    prompt="$(jq -r '.prompt // ""' "$ctx_file" 2>/dev/null)"
    workspace="$(jq -r '.workspace // ""' "$ctx_file" 2>/dev/null)"
    workspace_root="$(jq -r '.workspaceRoot // ""' "$ctx_file" 2>/dev/null)"
    workdir="$(jq -r '.workdir // ""' "$ctx_file" 2>/dev/null)"
    execution_kind="$(jq -r '.executionKind // "repository"' "$ctx_file" 2>/dev/null)"
    monitor_id="$(jq -r '.monitorId // ""' "$ctx_file" 2>/dev/null)"
    agent="$(jq -r '.agent // ""' "$ctx_file" 2>/dev/null)"
    attempt="$(jq -r '.attempt // 1' "$ctx_file" 2>/dev/null)"
    timeout="$(jq -r '.timeout // 0' "$ctx_file" 2>/dev/null)"
    session_id="$(jq -r '.session_id // ""' "$ctx_file" 2>/dev/null)"
    auto_accept="$(jq -r '.autoAccept // false' "$ctx_file" 2>/dev/null)"
    preflight_only="$(jq -r '.preflight_only // false' "$ctx_file" 2>/dev/null)"

    # Derive stdout/stderr files. The caller (daemon) may supply explicit paths
    # in the context JSON; otherwise fall back to MANUL_TASKS_DIR. The daemon
    # inspects these exact files for result markers, so they MUST be honoured.
    stdout_file="$(jq -r '.stdout_file // ""' "$ctx_file" 2>/dev/null)"
    stderr_file="$(jq -r '.stderr_file // ""' "$ctx_file" 2>/dev/null)"
    if [ -z "$stdout_file" ] || [ "$stdout_file" = "null" ]; then
        stdout_file="$(manul_task_file_path "$MANUL_TASKS_DIR" "$task_id" "stdout")"
    fi
    if [ -z "$stderr_file" ] || [ "$stderr_file" = "null" ]; then
        stderr_file="$(manul_task_file_path "$MANUL_TASKS_DIR" "$task_id" "stderr")"
    fi
    mkdir -p "$(dirname "$stdout_file")" "$(dirname "$stderr_file")" 2>/dev/null || true
    mkdir -p "$MANUL_TASKS_DIR" 2>/dev/null || true

    # Validate inputs before dispatching
    case "$execution_kind" in
        repository|report_only|operator_query|repository_resolver|slack_intake|answer|monitor) ;;
        *)
            printf '{"status":"FAILED","task_id":"%s","exit_code":1,"summary":"Unsupported task execution kind","session_id":"","duration_s":0}\n' "$task_id"
            AgentExecutor_ExitCode=1
            return 1
            ;;
    esac
    if [ -z "$task_id" ] || [ "$task_id" = "null" ]; then
        printf '{"status":"FAILED","task_id":"%s","exit_code":1,"summary":"Missing taskId in execution context","session_id":"","duration_s":0}\n' "$task_id"
        AgentExecutor_ExitCode=1
        return 1
    fi
    if [ -z "$prompt" ] || [ "$prompt" = "null" ]; then
        printf '{"status":"FAILED","task_id":"%s","exit_code":1,"summary":"Missing prompt file path","session_id":"","duration_s":0}\n' "$task_id"
        AgentExecutor_ExitCode=1
        return 1
    fi
    if [ ! -f "$prompt" ]; then
        printf '{"status":"FAILED","task_id":"%s","exit_code":1,"summary":"Prompt file not found: %s","session_id":"","duration_s":0}\n' "$task_id" "$prompt"
        AgentExecutor_ExitCode=1
        return 1
    fi


    monitor_workspace=""
    if [ -n "$monitor_id" ] || [ "$execution_kind" = "monitor" ]; then
        if ! [[ "$monitor_id" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]]; then
            jq -cn --arg taskId "$task_id" '{status:"FAILED",task_id:$taskId,exit_code:66,summary:"Invalid or missing monitor context ID",failure_code:"MONITOR_CONTEXT_INVALID"}'
            AgentExecutor_ExitCode=66
            return 1
        fi
        local monitor_root monitor_dir monitor_config expected_workspace root_real dir_real workspace_real supplied_workspace_real supplied_root_real
        monitor_root="${MANUL_MONITORS_DIR:-$MANUL_DIR/monitors}"
        monitor_dir="$monitor_root/$monitor_id"
        monitor_config="$monitor_dir/monitor.json"
        expected_workspace="$monitor_dir/workspace"
        if [ -L "$monitor_root" ] || [ -L "$monitor_dir" ] || [ -L "$monitor_config" ] || [ -L "$expected_workspace" ] ||
           [ ! -f "$monitor_config" ] || [ ! -d "$expected_workspace" ] ||
           ! jq -e --arg id "$monitor_id" '.id == $id' "$monitor_config" >/dev/null 2>&1; then
            jq -cn --arg taskId "$task_id" '{status:"FAILED",task_id:$taskId,exit_code:66,summary:"Monitor context does not resolve to an existing Manul-owned workspace",failure_code:"MONITOR_CONTEXT_UNAVAILABLE"}'
            AgentExecutor_ExitCode=66
            return 1
        fi
        root_real="$(realpath -e -- "$monitor_root" 2>/dev/null || true)"
        dir_real="$(realpath -e -- "$monitor_dir" 2>/dev/null || true)"
        workspace_real="$(realpath -e -- "$expected_workspace" 2>/dev/null || true)"
        if [ -z "$root_real" ] || [ "$dir_real" != "$root_real/$monitor_id" ] ||
           [ "$workspace_real" != "$dir_real/workspace" ]; then
            jq -cn --arg taskId "$task_id" '{status:"FAILED",task_id:$taskId,exit_code:66,summary:"Monitor workspace path failed canonical ownership validation",failure_code:"MONITOR_CONTEXT_INVALID"}'
            AgentExecutor_ExitCode=66
            return 1
        fi
        monitor_workspace="$workspace_real"
        if [ "$execution_kind" = "monitor" ]; then
            supplied_workspace_real="$(realpath -e -- "$workspace" 2>/dev/null || true)"
            supplied_root_real="$(realpath -e -- "$workspace_root" 2>/dev/null || true)"
            if [ "$supplied_workspace_real" != "$monitor_workspace" ] ||
               [ "$supplied_root_real" != "$monitor_workspace" ] ||
               [ -n "$workdir" ]; then
                jq -cn --arg taskId "$task_id" '{status:"FAILED",task_id:$taskId,exit_code:66,summary:"Prompt monitor must execute directly inside its own persistent workspace and without a repository workdir",failure_code:"MONITOR_WORKSPACE_INVALID"}'
                AgentExecutor_ExitCode=66
                return 1
            fi
        fi
    fi

    # "main" is a legacy runtime entry-point label, not a canonical OpenCode role.
    # When used with OpenCode, translate it to automatic selection so the default
    # primary agent configured by OpenCode (normally orchestrator) is selected.
    if [ "$agent" = "main" ] && [ "$AGENT_RUNTIME" != "openclaw" ]; then
        agent=""
    fi

    # Every task uses the same configured backend. A selected role changes the
    # adapter's role handling, never the runtime chosen for execution.
    local execution_runtime="$AGENT_RUNTIME"
    # --auto is an explicit task-level OpenCode override. Resolve it before
    # runtime-specific prerequisite checks so they follow the actual adapter.
    if [ "$auto_accept" = "true" ]; then
        execution_runtime="opencode"
    fi
    if [ "$execution_kind" = "slack_intake" ]; then
        if [ "$agent" != "manul-slack-intake" ]; then
            jq -cn --arg taskId "$task_id" \
              '{status:"FAILED",task_id:$taskId,exit_code:65,summary:"Slack intake requires the dedicated manul-slack-intake role",failure_code:"SLACK_INTAKE_ROLE_INVALID"}'
            AgentExecutor_ExitCode=65
            return 1
        fi
    elif [ "$agent" = "manul-slack-intake" ]; then
        jq -cn --arg taskId "$task_id" \
          '{status:"FAILED",task_id:$taskId,exit_code:65,summary:"The manul-slack-intake role is reserved for Slack intake execution",failure_code:"SLACK_INTAKE_ROLE_INVALID"}'
        AgentExecutor_ExitCode=65
        return 1
    fi

    # Repository resolution is an internal, read-only intake execution.
    # It uses the configured default OpenCode agent, is not a user-selectable
    # coding role, and cannot use a repository workspace or another runtime.
    if [ "$execution_kind" = "repository_resolver" ]; then
        if [ "$AGENT_RUNTIME" != "opencode" ]; then
            jq -cn --arg taskId "$task_id" \
              '{status:"FAILED",task_id:$taskId,exit_code:65,summary:"Repository resolver requires the configured OpenCode runtime",failure_code:"REPOSITORY_RESOLVER_RUNTIME_INVALID"}'
            AgentExecutor_ExitCode=65
            return 1
        fi
        # Use OpenCode's configured default agent. The resolver is constrained
        # by its prompt and Manul's output validation, not a separately
        # installed or discovered native agent.
        agent=""
    elif [ "$agent" = "repository-resolver" ]; then
        jq -cn --arg taskId "$task_id" \
          '{status:"FAILED",task_id:$taskId,exit_code:65,summary:"The repository-resolver role is retired; use the configured default OpenCode agent",failure_code:"REPOSITORY_RESOLVER_ROLE_RETIRED"}'
        AgentExecutor_ExitCode=65
        return 1
    elif [ -n "$agent" ] && [ "$agent" != "main" ] && [ "$agent" != "manul-slack-intake" ]; then
        local allowed_agents_json
        allowed_agents_json="$(jq -c '.agents // []' "$MANUL_CONFIG" 2>/dev/null || printf '[]')"
        if ! jq -e 'type == "array" and length > 0' <<<"$allowed_agents_json" >/dev/null 2>&1; then
            allowed_agents_json='["orchestrator","sdd","architect","coder","coder-cheap","coder-strong","coder-expert","reviewer","reviewer-expert","reviewer-adversarial","debugger","debugger-expert","researcher","tester","security","performance","refactorer"]'
        fi
        if ! jq -e --arg agent "$agent" 'type == "array" and index($agent) != null' <<<"$allowed_agents_json" >/dev/null 2>&1; then
            local routing_error
            routing_error="Unknown or unconfigured agent role: $agent"
            jq -cn --arg taskId "$task_id" --arg summary "$routing_error" \
              '{status:"FAILED",task_id:$taskId,exit_code:1,summary:$summary,session_id:"",duration_s:0}'
            AgentExecutor_ExitCode=1
            return 1
        fi
    fi


    local sdd_policy
    sdd_policy="$(jq -r '.sddPolicy // false' "$ctx_file" 2>/dev/null || echo false)"
    if [ "$execution_kind" != "answer" ] && [ "$execution_kind" != "monitor" ] && { [ "$agent" = "sdd" ] || [ "$sdd_policy" = "true" ]; }; then
        local role_dir skill_dir required_role
        role_dir="${MANUL_AGENT_DEFINITIONS_DIR:-$HOME/.agents/agents}"
        skill_dir="${MANUL_AGENT_SKILLS_DIR:-$HOME/.agents/skills}"
        # OpenCode owns native agent discovery and may load agents from any
        # supported config/project location. Its adapter verifies the selected
        # native role; do not make a shared ~/.agents path a prerequisite.
        if [ "$execution_runtime" != "opencode" ]; then
            for required_role in sdd orchestrator; do
                if [ ! -r "$role_dir/$required_role.md" ]; then
                    jq -cn --arg taskId "$task_id" --arg path "$role_dir/$required_role.md" \
                      '{status:"FAILED",task_id:$taskId,exit_code:66,summary:("Required SDD agent definition missing: " + $path),failure_code:"SDD_PREREQUISITE_MISSING",diagnostics:{stage:"sdd_prerequisite"}}'
                    AgentExecutor_ExitCode=66
                    return 1
                fi
            done
        fi
        if [ ! -r "$skill_dir/specification-driven-development/SKILL.md" ]; then
            jq -cn --arg taskId "$task_id" --arg path "$skill_dir/specification-driven-development/SKILL.md" \
              '{status:"FAILED",task_id:$taskId,exit_code:66,summary:("Required SDD skill missing: " + $path),failure_code:"SDD_PREREQUISITE_MISSING",diagnostics:{stage:"sdd_prerequisite"}}'
            AgentExecutor_ExitCode=66
            return 1
        fi
        if [ "$sdd_policy" = "true" ] && [ "$agent" != "orchestrator" ] && [ "$agent" != "sdd" ]; then
            jq -cn --arg taskId "$task_id" --arg role "$agent" \
              '{status:"FAILED",task_id:$taskId,exit_code:65,summary:("SDD policy requires orchestrator/sdd entrypoint; refusing direct role: " + $role),failure_code:"SDD_POLICY_BYPASS",diagnostics:{stage:"sdd_policy"}}'
            AgentExecutor_ExitCode=65
            return 1
        fi
    fi

    # Codex does not yet have a verified restricted read-only operator-query profile.
    # Never run a repository-free Todo answer with an unreviewed backend access
    # policy; fail closed so the daemon records a normal Todo failure.
    if [ "$execution_kind" = "answer" ] && [ "$execution_runtime" = "codex" ]; then
        jq -cn --arg taskId "$task_id" \
          '{status:"FAILED",task_id:$taskId,exit_code:65,summary:"The configured Codex runtime does not support the required restricted read-only informational-answer mode",failure_code:"ANSWER_RUNTIME_UNSUPPORTED",diagnostics:{stage:"answer_runtime_policy"}}'
        AgentExecutor_ExitCode=65
        return 1
    fi

    # Route through the single configured runtime (or explicit task override).
    local adapter_script
    case "$execution_runtime" in
        openclaw)
            adapter_script="$MANUL_SCRIPT_DIR/openclaw-adapter.sh"
            ;;
        opencode)
            adapter_script="$MANUL_SCRIPT_DIR/opencode-adapter.sh"
            ;;
        codex)
            adapter_script="$MANUL_SCRIPT_DIR/codex-adapter.sh"
            ;;
        claude-code)
            adapter_script="$MANUL_SCRIPT_DIR/claude-code-adapter.sh"
            ;;
        *)
            printf '{"status":"FAILED","task_id":"%s","exit_code":1,"summary":"Unknown execution runtime: %s","session_id":"","duration_s":0}\n' "$task_id" "$execution_runtime"
            AgentExecutor_ExitCode=1
            return 1
            ;;
    esac

    if [ ! -f "$adapter_script" ]; then
        printf '{"status":"FAILED","task_id":"%s","exit_code":1,"summary":"Adapter script not found: %s","session_id":"","duration_s":0}\n' "$task_id" "$adapter_script"
        AgentExecutor_ExitCode=1
        return 1
    fi

    if [ "$preflight_only" = "true" ] && [ "$execution_runtime" != "opencode" ]; then
        # Only OpenCode currently has a separate live MCP preflight. Other
        # runtimes retain their existing startup behavior.
        jq -cn --arg task_id "$task_id" \
            '{status:"READY",task_id:$task_id,exit_code:0,summary:"Runtime has no separate preflight phase",session_id:"",duration_s:0,diagnostics:{stage:"runtime_preflight",agent_started:false,preflight:"not_required"}}'
        AgentExecutor_ExitCode=0
        return 0
    fi

    local -a adapter_auto_args=() adapter_preflight_args=()
    if [ "$auto_accept" = "true" ]; then
        adapter_auto_args=(--auto)
    fi
    if [ "$preflight_only" = "true" ]; then
        adapter_preflight_args=(--preflight-only)
    fi
    # Todo answer tasks reuse the read-only skill/discovery operator-query
    # runtime contract, while remaining a distinct queued/task-delivery kind.
    local adapter_execution_kind="$execution_kind"
    if [ "$execution_kind" = "answer" ]; then
        adapter_execution_kind="operator_query"
    fi

    # Execute the adapter; it writes its ExecutionResult JSON to stdout.
    local adapter_output
    adapter_output="$( \
        MANUL_DIR="$MANUL_DIR" \
        MANUL_WORKSPACE="$MANUL_WORKSPACE" \
        MANUL_TASK_WORKSPACE_ROOT="$workspace_root" \
        MANUL_TASK_WORKDIR="$workdir" \
        MANUL_TASK_MONITOR_ID="$monitor_id" \
        MANUL_TASK_MONITOR_WORKSPACE="$monitor_workspace" \
        MANUL_TASK_EXECUTION_KIND="$adapter_execution_kind" \
        bash "$adapter_script" \
        --task-id "$task_id" \
        --prompt "$prompt" \
        --workspace "$workspace" \
        --agent "$agent" \
        --attempt "$attempt" \
        --timeout "$timeout" \
        --session-id "$session_id" \
        --stdout-file "$stdout_file" \
        --stderr-file "$stderr_file" \
        "${adapter_auto_args[@]}" \
        "${adapter_preflight_args[@]}" \
        2>"$stderr_file")"

    local rc=$?
    printf '%s\n' "$adapter_output"
    AgentExecutor_ExitCode="$rc"
    return "$rc"
}

# Allow sourcing for testing
if [ "${1:-}" = "--test" ]; then
    echo "AgentExecutor loaded successfully"
fi
