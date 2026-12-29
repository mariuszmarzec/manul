#!/usr/bin/env bash
# Optional, dependency-light Manul browser control panel.
# HTTP transport is a single-request Bash loop backed by netcat. It never
# exposes a generic shell/command endpoint; every write maps to an audited CLI.
set -uo pipefail

GUI_SCRIPT_PATH="${BASH_SOURCE[0]:-$0}"
while [[ -L "$GUI_SCRIPT_PATH" ]]; do
    GUI_SCRIPT_PARENT="$(cd -P "$(dirname "$GUI_SCRIPT_PATH")" && pwd)"
    GUI_SCRIPT_TARGET="$(readlink "$GUI_SCRIPT_PATH")"
    case "$GUI_SCRIPT_TARGET" in
        /*) GUI_SCRIPT_PATH="$GUI_SCRIPT_TARGET" ;;
        *) GUI_SCRIPT_PATH="$GUI_SCRIPT_PARENT/$GUI_SCRIPT_TARGET" ;;
    esac
done
SCRIPT_DIR="$(cd -P "$(dirname "$GUI_SCRIPT_PATH")" && pwd)"
source "$SCRIPT_DIR/manul-paths.sh"

GUI_ENABLED_FILE="$MANUL_DIR/.gui-enabled"
GUI_PORT_FILE="$MANUL_DIR/.gui-port"
GUI_TOKEN_FILE="$MANUL_STATE_DIR/gui-token"
GUI_PID_FILE="$MANUL_LOCKS_DIR/gui.pid"
GUI_LISTENER_PID_FILE="$MANUL_LOCKS_DIR/gui-listener.pid"
GUI_LOCK_FILE="$MANUL_LOCKS_DIR/gui.lock"
GUI_LOG_FILE="$MANUL_LOG_DIR/gui.log"
GUI_PORT=""
GUI_NC_PID=""

log() { printf '[%s] %s\n' "$(date -Is)" "$*" >>"$GUI_LOG_FILE"; }

resolve_port() {
    local configured="${MANUL_GUI_PORT:-}"
    if [[ -z "$configured" && -f "$GUI_PORT_FILE" ]]; then
        configured="$(cat "$GUI_PORT_FILE" 2>/dev/null || true)"
    fi
    if [[ -z "$configured" ]]; then
        if [[ "${MANUL_INSTANCE_NAME:-manul}" == "manul" ]]; then
            configured=8765
        else
            local checksum
            checksum="$(printf '%s' "$MANUL_INSTANCE_NAME" | cksum | awk '{print $1}')"
            configured=$((8766 + checksum % 1000))
        fi
    fi
    [[ "$configured" =~ ^[0-9]{1,5}$ ]] && (( configured >= 1024 && configured <= 65535 )) || {
        echo "ERROR: GUI port must be an integer between 1024 and 65535" >&2
        return 2
    }
    GUI_PORT="$configured"
}

require_gui_tools() {
    local missing=() platform
    platform="$(uname -s 2>/dev/null || printf unknown)"
    for tool in jq flock ps; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    if [[ "$platform" == "Darwin" ]]; then
        command -v perl >/dev/null 2>&1 || missing+=(perl)
        if command -v perl >/dev/null 2>&1 && ! perl -MIO::Socket::INET -e 'exit 0' >/dev/null 2>&1; then
            echo "ERROR: Manul GUI requires Perl with the core IO::Socket::INET module on macOS." >&2
            return 1
        fi
    else
        command -v nc >/dev/null 2>&1 || missing+=(nc)
    fi
    if (("${#missing[@]}")); then
        echo "ERROR: Manul GUI requires: ${missing[*]}" >&2
        if [[ "$platform" == "Darwin" ]]; then
            echo "macOS uses its bundled Perl socket transport; no Homebrew netcat package is required." >&2
        else
            echo "Install netcat-openbsd (the optional Linux GUI transport); jq and flock are Manul requirements." >&2
        fi
        return 1
    fi
    if [[ "$platform" != "Darwin" ]]; then
        local version
        version="$(nc -h 2>&1 | head -n 2 || true)"
        if [[ "$version" != *OpenBSD* ]]; then
            echo "ERROR: unsupported netcat implementation. Use netcat-openbsd (OpenBSD netcat)." >&2
            return 1
        fi
    fi
}

make_token() {
    umask 077
    mkdir -p "$MANUL_STATE_DIR"
    if [[ ! -s "$GUI_TOKEN_FILE" ]]; then
        local token
        token="$(head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
        [[ "$token" =~ ^[a-f0-9]{64}$ ]] || return 1
        printf '%s\n' "$token" >"$GUI_TOKEN_FILE"
        chmod 600 "$GUI_TOKEN_FILE"
    fi
    [[ -f "$GUI_TOKEN_FILE" && ! -L "$GUI_TOKEN_FILE" ]] || {
        echo "ERROR: GUI token must be a regular, non-symlink file" >&2
        return 1
    }
    chmod 600 "$GUI_TOKEN_FILE"
}

install_gui() {
    require_gui_tools || return $?
    resolve_port || return $?
    mkdir -p "$MANUL_DIR" "$MANUL_STATE_DIR" "$MANUL_LOCKS_DIR" "$MANUL_LOG_DIR"
    local runtime_entry="$MANUL_DIR/manul-gui.sh"
    if [[ -e "$runtime_entry" || -L "$runtime_entry" ]]; then
        if [[ ! -L "$runtime_entry" || "$(readlink "$runtime_entry" 2>/dev/null || true)" != "$SCRIPT_DIR/manul-gui.sh" ]]; then
            echo "ERROR: refusing to replace an unrelated runtime entry: $runtime_entry" >&2
            return 1
        fi
    else
        ln -s "$SCRIPT_DIR/manul-gui.sh" "$runtime_entry" || return 1
    fi
    if [[ -f "$GUI_ENABLED_FILE" && -f "$MANUL_DIR/.enabled" ]]; then
        "$runtime_entry" stop || return $?
    fi
    make_token || return 1
    printf '%s\n' "$GUI_PORT" >"$GUI_PORT_FILE"
    chmod 600 "$GUI_PORT_FILE"
    touch "$GUI_ENABLED_FILE"
    chmod 600 "$GUI_ENABLED_FILE"
    echo "Manul GUI installed for instance '$MANUL_INSTANCE_NAME'."
    echo "Address: http://127.0.0.1:$GUI_PORT"
    if [[ -f "$MANUL_DIR/.enabled" ]]; then
        "$runtime_entry" start
    else
        echo "GUI will start automatically with: $MANUL_INSTANCE_NAME start"
    fi
}

uninstall_gui() {
    stop_gui || return $?
    local runtime_entry="$MANUL_DIR/manul-gui.sh"
    if [[ -L "$runtime_entry" && "$(readlink "$runtime_entry" 2>/dev/null || true)" == "$SCRIPT_DIR/manul-gui.sh" ]]; then
        rm -f -- "$runtime_entry"
    fi
    rm -f -- "$GUI_ENABLED_FILE" "$GUI_TOKEN_FILE" "$GUI_PORT_FILE" "$GUI_PID_FILE" "$GUI_LISTENER_PID_FILE"
    echo "Manul GUI removed for instance '$MANUL_INSTANCE_NAME'. Runtime tasks, monitors, configuration and logs were preserved."
}

process_is_gui_server() {
    local pid="$1" command_line process_state
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    process_state="$(ps -p "$pid" -o stat= 2>/dev/null || true)"
    [[ -n "$process_state" && "$process_state" != Z* ]] || return 1
    command_line="$(ps -ww -p "$pid" -o args= 2>/dev/null || true)"
    [[ "$command_line" == *"$SCRIPT_DIR/manul-gui.sh"* && "$command_line" == *"serve"* ]]
}

listener_is_ready() {
    # Probe loopback using Bash built-in TCP support; no extra package required.
    (exec 9<>"/dev/tcp/127.0.0.1/$GUI_PORT") >/dev/null 2>&1
}

gui_is_healthy() {
    local pid="$1" listener_pid
    process_is_gui_server "$pid" || return 1
    listener_pid="$(cat "$GUI_LISTENER_PID_FILE" 2>/dev/null || true)"
    process_is_gui_listener "$listener_pid" || return 1
    listener_is_ready
}

process_is_gui_listener() {
    local pid="$1" command_line process_state
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    process_state="$(ps -p "$pid" -o stat= 2>/dev/null || true)"
    [[ -n "$process_state" && "$process_state" != Z* ]] || return 1
    command_line="$(ps -ww -p "$pid" -o args= 2>/dev/null || true)"
    if [[ "$(uname -s 2>/dev/null || true)" == "Darwin" ]]; then
        [[ "$command_line" == *"manul-gui-listener-$GUI_PORT"* ]]
    else
        [[ "$command_line" == *"nc -l -p $GUI_PORT"* || "$command_line" == *"nc -l $GUI_PORT"* ]]
    fi
}

cleanup_stale_listener() {
    local listener_pid attempt
    listener_pid="$(cat "$GUI_LISTENER_PID_FILE" 2>/dev/null || true)"
    if process_is_gui_listener "$listener_pid"; then
        log "terminating orphaned GUI listener pid=$listener_pid port=$GUI_PORT"
        kill -TERM "$listener_pid" 2>/dev/null || true
        for ((attempt=0; attempt<20; attempt++)); do
            process_is_gui_listener "$listener_pid" || break
            sleep 0.1
        done
        process_is_gui_listener "$listener_pid" && kill -KILL "$listener_pid" 2>/dev/null || true
    fi
    rm -f "$GUI_LISTENER_PID_FILE"
}

terminate_gui_process() {
    local pid="$1" attempt
    process_is_gui_server "$pid" || return 0
    kill -TERM "$pid" 2>/dev/null || true
    for ((attempt=0; attempt<30; attempt++)); do
        process_is_gui_server "$pid" || return 0
        sleep 0.2
    done
    if process_is_gui_server "$pid"; then
        kill -KILL "$pid" 2>/dev/null || true
        sleep 0.2
    fi
    ! process_is_gui_server "$pid"
}

start_gui() {
    [[ -f "$GUI_ENABLED_FILE" ]] || {
        echo "ERROR: Manul GUI is not installed. Run: $MANUL_INSTANCE_NAME --install gui" >&2
        return 1
    }
    [[ -L "$MANUL_DIR/manul-gui.sh" && "$(readlink "$MANUL_DIR/manul-gui.sh" 2>/dev/null || true)" == "$SCRIPT_DIR/manul-gui.sh" ]] || {
        echo "ERROR: optional GUI entrypoint is missing; reinstall with: $MANUL_INSTANCE_NAME --install gui" >&2
        return 1
    }
    require_gui_tools || return $?
    resolve_port || return $?
    make_token || return $?
    mkdir -p "$MANUL_LOCKS_DIR" "$MANUL_LOG_DIR"
    local lock_fd old_pid
    exec {lock_fd}>"$GUI_LOCK_FILE"
    flock -n "$lock_fd" || {
        exec {lock_fd}>&-
        echo "Manul GUI lifecycle operation is already in progress" >&2
        return 1
    }
    old_pid="$(cat "$GUI_PID_FILE" 2>/dev/null || true)"
    if gui_is_healthy "$old_pid"; then
        log "start skipped: healthy GUI already running pid=$old_pid port=$GUI_PORT"
        echo "Manul GUI already running at http://127.0.0.1:$GUI_PORT (pid $old_pid)"
        flock -u "$lock_fd"; exec {lock_fd}>&-
        return 0
    fi
    if process_is_gui_server "$old_pid"; then
        log "stale GUI process detected pid=$old_pid (listener unavailable); terminating"
        terminate_gui_process "$old_pid" || {
            flock -u "$lock_fd"; exec {lock_fd}>&-
            echo "ERROR: stale Manul GUI process $old_pid could not be stopped" >&2
            return 1
        }
    elif [[ -n "$old_pid" ]]; then
        log "removing stale GUI PID file pid=$old_pid"
    fi
    cleanup_stale_listener
    rm -f "$GUI_PID_FILE"
    log "GUI startup attempt instance=$MANUL_INSTANCE_NAME port=$GUI_PORT script=$SCRIPT_DIR/manul-gui.sh"
    nohup bash "$SCRIPT_DIR/manul-gui.sh" serve </dev/null >>"$GUI_LOG_FILE" 2>&1 &
    local pid=$!
    printf '%s\n' "$pid" >"$GUI_PID_FILE"
    chmod 600 "$GUI_PID_FILE"
    local attempt ready=false
    for ((attempt=0; attempt<50; attempt++)); do
        if gui_is_healthy "$pid"; then ready=true; break; fi
        if ! process_is_gui_server "$pid"; then break; fi
        sleep 0.1
    done
    if [[ "$ready" != true ]]; then
        local exit_state="still-running"
        if ! kill -0 "$pid" 2>/dev/null; then exit_state="process-exited"; fi
        log "GUI startup failed pid=$pid state=$exit_state port=$GUI_PORT"
        terminate_gui_process "$pid" || true
        rm -f "$GUI_PID_FILE"
        flock -u "$lock_fd"; exec {lock_fd}>&-
        echo "ERROR: Manul GUI failed its listener health check. Inspect $GUI_LOG_FILE." >&2
        return 1
    fi
    flock -u "$lock_fd"; exec {lock_fd}>&-
    log "GUI server healthy pid=$pid address=http://127.0.0.1:$GUI_PORT"
    echo "Manul GUI: http://127.0.0.1:$GUI_PORT"
}

stop_gui() {
    local lock_fd pid attempt
    mkdir -p "$MANUL_LOCKS_DIR"
    exec {lock_fd}>"$GUI_LOCK_FILE"
    flock -n "$lock_fd" || {
        exec {lock_fd}>&-
        echo "Manul GUI lifecycle operation is already in progress" >&2
        return 1
    }
    pid="$(cat "$GUI_PID_FILE" 2>/dev/null || true)"
    if ! process_is_gui_server "$pid"; then
        cleanup_stale_listener
        rm -f "$GUI_PID_FILE"
        flock -u "$lock_fd"; exec {lock_fd}>&-
        echo "Manul GUI is not running"
        return 0
    fi
    kill -TERM "$pid" 2>/dev/null || true
    for ((attempt=0; attempt<30; attempt++)); do
        process_is_gui_server "$pid" || break
        sleep 0.2
    done
    if process_is_gui_server "$pid"; then
        # Only signal again while the command line still identifies our server.
        kill -KILL "$pid" 2>/dev/null || true
        sleep 0.2
    fi
    if process_is_gui_server "$pid"; then
        flock -u "$lock_fd"; exec {lock_fd}>&-
        echo "ERROR: Manul GUI process $pid did not stop" >&2
        return 1
    fi
    cleanup_stale_listener
    rm -f "$GUI_PID_FILE"
    flock -u "$lock_fd"; exec {lock_fd}>&-
    log "GUI server stopped pid=$pid"
    echo "Manul GUI stopped"
}

render_html() {
    local token instance
    token="$(cat "$GUI_TOKEN_FILE")"
    instance="${MANUL_INSTANCE_NAME^}"
    cat <<'HTML' | sed "s/__GUI_TOKEN__/$token/g; s/__INSTANCE__/$instance/g"
<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<meta name="color-scheme" content="dark"><title>Manul Control</title>
<style>
:root{color-scheme:dark;--bg:#0b0e14;--panel:#121722;--panel2:#171e2b;--line:#252e3d;--muted:#8793a7;--text:#e9eef7;--accent:#a7f36b;--accent2:#79c8ff;--red:#ff737f;--yellow:#f4c76b;--shadow:0 20px 60px #0005;font-family:Inter,ui-sans-serif,system-ui,-apple-system,"Segoe UI",sans-serif}
*{box-sizing:border-box}body{margin:0;background:radial-gradient(ellipse at 74% -15%,#20304b 0,transparent 42%),var(--bg);color:var(--text);min-height:100vh}button,input{font:inherit}button{cursor:pointer}.shell{max-width:1480px;margin:auto;padding:28px 34px 50px}.topbar{display:flex;align-items:center;justify-content:space-between;margin-bottom:38px;gap:20px}.brand{display:flex;align-items:center;gap:13px}.mark{width:42px;height:42px;border-radius:14px;background:linear-gradient(145deg,#b6ff78,#69ba54);display:grid;place-items:center;color:#142015;font-size:23px;font-weight:900;box-shadow:0 8px 26px #a7f36b30}.brand strong{letter-spacing:.15em;font-size:13px}.brand small{display:block;color:var(--muted);font-size:11px;letter-spacing:.08em;margin-top:3px}.top-actions{display:flex;align-items:center;gap:10px}.connection{display:inline-flex;align-items:center;gap:8px;color:#b5c0d0;font-size:12px;padding:9px 13px;border:1px solid var(--line);border-radius:999px;background:#111722}.dot{width:7px;height:7px;border-radius:50%;background:var(--accent);box-shadow:0 0 12px var(--accent)}.dot.off{background:var(--red);box-shadow:none}.button{border:1px solid var(--line);background:#192231;color:var(--text);border-radius:10px;padding:10px 14px;font-size:12px;font-weight:650;transition:.18s}.button:hover{border-color:#52617a;transform:translateY(-1px)}.button.primary{background:var(--accent);color:#15200f;border-color:transparent}.button.danger{background:#3a2028;color:#ffabb2;border-color:#60303d}.button.ghost{background:transparent}.button:disabled{opacity:.5;cursor:wait;transform:none}.heading{display:flex;justify-content:space-between;align-items:end;gap:20px;margin-bottom:25px}.eyebrow{font-size:10px;text-transform:uppercase;letter-spacing:.19em;color:var(--accent);font-weight:750;margin-bottom:9px}h1{font-size:30px;letter-spacing:-.04em;margin:0;font-weight:720} .subtitle{font-size:13px;color:var(--muted);margin-top:8px}.instance{font-size:11px;color:#aab7ca;border:1px solid var(--line);background:#111722;padding:8px 12px;border-radius:9px}.stats{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:14px;margin-bottom:25px}.stat{position:relative;overflow:hidden;padding:18px 19px;border:1px solid var(--line);background:linear-gradient(145deg,#171f2d,#111722);border-radius:15px;box-shadow:var(--shadow)}.stat:after{content:"";position:absolute;right:-20px;top:-35px;width:95px;height:95px;border-radius:50%;background:#a7f36b0d}.stat label{display:block;font-size:11px;color:var(--muted);margin-bottom:13px}.stat strong{font-size:29px;font-weight:700;letter-spacing:-.04em}.stat span{font-size:10px;color:var(--muted);margin-left:7px}.tabs{display:flex;gap:5px;border-bottom:1px solid var(--line);margin-bottom:18px}.tab{padding:12px 16px;color:var(--muted);font-size:12px;border:0;border-bottom:2px solid transparent;background:transparent}.tab.active{color:var(--text);border-color:var(--accent)}.toolbar{display:flex;justify-content:space-between;gap:12px;align-items:center;margin-bottom:15px}.toolbar h2{font-size:15px;margin:0}.toolbar p{font-size:11px;color:var(--muted);margin:5px 0 0}.controls{display:flex;gap:8px;align-items:center}.search{width:230px;background:#101722;color:var(--text);border:1px solid var(--line);border-radius:9px;padding:10px 12px;font-size:12px;outline:none}.search:focus{border-color:#698b69}.filter{background:#101722;color:#cbd5e3;border:1px solid var(--line);border-radius:9px;padding:10px;font-size:12px}.tablewrap{border:1px solid var(--line);border-radius:14px;overflow:hidden;background:linear-gradient(150deg,#141b27,#10151e);box-shadow:var(--shadow)}table{width:100%;border-collapse:collapse;text-align:left}th{font-size:10px;letter-spacing:.08em;text-transform:uppercase;color:#8290a5;font-weight:650;background:#ffffff03;padding:13px 15px;border-bottom:1px solid var(--line)}td{font-size:12px;color:#cbd5e2;padding:14px 15px;border-bottom:1px solid #222b38}tr:last-child td{border-bottom:0}tbody tr:hover{background:#ffffff04}.taskid{font-family:ui-monospace,SFMono-Regular,monospace;font-size:11px;color:#d9e3f2}.repo{color:#e0e8f4;font-weight:600}.muted{color:var(--muted)}.pill{display:inline-flex;align-items:center;gap:6px;border-radius:999px;padding:5px 9px;font-size:10px;font-weight:700;background:#27303d;color:#c2ccda;white-space:nowrap}.pill.running,.pill.active,.pill.completed{background:#213326;color:#b8f58f}.pill.queued{background:#2b2d42;color:#bfc3ff}.pill.failed,.pill.killed,.pill.stale,.pill.deleted{background:#3a252d;color:#ffabb4}.pill.paused,.pill.blocked_user,.pill.delivery_pending,.pill.waiting_children{background:#3a3220;color:#f3d48b}.actions{display:flex;justify-content:end}.mini{padding:7px 10px;font-size:10px;border-radius:8px}.empty{padding:42px 20px;text-align:center;color:var(--muted);font-size:12px}.monitor-grid{display:grid;grid-template-columns:repeat(3,minmax(0,1fr));gap:13px}.monitor{padding:17px;border-radius:14px;background:linear-gradient(145deg,#171f2d,#111722);border:1px solid var(--line);box-shadow:var(--shadow)}.monitor-head{display:flex;justify-content:space-between;gap:10px;align-items:center}.monitor h3{margin:0;font-size:13px}.monitor .id{font-family:ui-monospace,monospace;color:var(--muted);font-size:10px;margin-top:5px}.monitor-meta{display:grid;grid-template-columns:1fr 1fr;gap:12px;margin:18px 0}.monitor-meta label{display:block;color:var(--muted);font-size:10px;margin-bottom:5px}.monitor-meta strong{font-size:12px;font-weight:600}.monitor-foot{border-top:1px solid var(--line);padding-top:12px;display:flex;justify-content:space-between;align-items:center}.detail{white-space:pre-wrap;overflow-wrap:anywhere;max-height:58vh;overflow:auto;background:#0b1018;border:1px solid var(--line);border-radius:10px;padding:14px;font:11px/1.6 ui-monospace,monospace;color:#c9d6e8}.overlay{position:fixed;inset:0;background:#05080dcc;display:none;place-items:center;padding:20px;z-index:5}.overlay.open{display:grid}.dialog{width:min(720px,100%);background:#151d29;border:1px solid #344155;border-radius:17px;box-shadow:0 35px 100px #000b;padding:20px}.dialog-head{display:flex;justify-content:space-between;align-items:center;margin-bottom:14px}.dialog h2{font-size:16px;margin:0}.toast{position:fixed;right:26px;bottom:24px;padding:12px 16px;background:#202b39;border:1px solid #40516a;border-radius:10px;box-shadow:var(--shadow);font-size:12px;display:none;z-index:10}.toast.show{display:block}.footer{display:flex;justify-content:space-between;color:#637087;font-size:10px;margin-top:22px}.hidden{display:none!important}
@media(max-width:980px){.shell{padding:22px 18px}.stats{grid-template-columns:repeat(2,1fr)}.monitor-grid{grid-template-columns:repeat(2,minmax(0,1fr))}.tablewrap{overflow-x:auto}table{min-width:800px}}
@media(max-width:620px){.shell{padding:17px 12px}.topbar{align-items:flex-start;margin-bottom:28px}.connection{display:none}.heading{align-items:flex-start;flex-direction:column}h1{font-size:25px}.stats{gap:8px}.stat{padding:14px}.stat strong{font-size:25px}.toolbar{align-items:flex-start;flex-direction:column}.controls{width:100%}.search{width:100%;flex:1}.monitor-grid{grid-template-columns:1fr}.top-actions .button{padding:9px}.footer{gap:10px;flex-direction:column}}
</style>
</head>
<body>
<div class="shell">
<header class="topbar">
 <div class="brand"><div class="mark">⌁</div><div><strong>MANUL CONTROL</strong><small>LOCAL RUNTIME CONSOLE</small></div></div>
 <div class="top-actions"><div class="connection"><i class="dot" id="daemonDot"></i><span id="daemonLabel">Connecting…</span></div><button class="button ghost" id="refresh">↻ Refresh</button><button class="button danger" id="restart">Restart Manul</button></div>
</header>
<section class="heading"><div><div class="eyebrow">Operations / Live overview</div><h1>Runtime at a glance.</h1><div class="subtitle">Tasks, execution health and scheduled monitors — all in one place.</div></div><div class="instance">INSTANCE&nbsp; / &nbsp;__INSTANCE__</div></section>
<section class="stats">
 <div class="stat"><label>Running now</label><strong id="statRunning">—</strong><span>active executions</span></div>
 <div class="stat"><label>Queued</label><strong id="statQueued">—</strong><span>waiting for a worker</span></div>
 <div class="stat"><label>Completed</label><strong id="statCompleted">—</strong><span>recent history</span></div>
 <div class="stat"><label>Needs attention</label><strong id="statAttention">—</strong><span>failed / stale</span></div>
</section>
<nav class="tabs"><button class="tab active" data-tab="tasks">Tasks <span id="taskCount"></span></button><button class="tab" data-tab="monitors">Monitors <span id="monitorCount"></span></button></nav>
<section id="tasksView">
 <div class="toolbar"><div><h2>Task queue</h2><p>Live queue and recent task history from manul-status.</p></div><div class="controls"><input class="search" id="taskSearch" placeholder="Search task, repository…"><select class="filter" id="taskFilter"><option value="all">All states</option><option>running</option><option>queued</option><option>blocked_user</option><option>delivery_pending</option><option>failed</option><option>stale</option><option>completed</option><option>killed</option></select></div></div>
 <div class="tablewrap"><table><thead><tr><th>Task / Repository</th><th>State</th><th>Source</th><th>Attempts</th><th>Created</th><th></th></tr></thead><tbody id="taskRows"><tr><td colspan="6" class="empty">Loading tasks…</td></tr></tbody></table></div>
</section>
<section id="monitorsView" class="hidden">
 <div class="toolbar"><div><h2>Prompt monitors</h2><p>Active schedules, latest run state and persistent monitor history.</p></div><div class="controls"><input class="search" id="monitorSearch" placeholder="Search monitors…"></div></div>
 <div class="monitor-grid" id="monitorGrid"><div class="empty">Loading monitors…</div></div>
</section>
<footer class="footer"><span>MANUL CONTROL · LOOPBACK ONLY</span><span id="updatedAt">Waiting for first snapshot</span></footer>
</div>
<div class="overlay" id="overlay"><div class="dialog"><div class="dialog-head"><h2 id="dialogTitle">Monitor details</h2><button class="button ghost mini" id="closeDialog">Close ×</button></div><pre class="detail" id="dialogBody"></pre></div></div><div class="toast" id="toast"></div>
<script>
'use strict';
const TOKEN='__GUI_TOKEN__';
let snapshot={tasks:[],monitors:[]};let busy=false;
const $=id=>document.getElementById(id);
const esc=value=>String(value??'').replace(/[&<>"']/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
function time(value){if(!value)return '—';const d=new Date(value);return Number.isNaN(d.getTime())?String(value):d.toLocaleString([], {month:'short',day:'2-digit',hour:'2-digit',minute:'2-digit'});}
function pill(status){return `<span class="pill ${esc(status)}">${esc(String(status||'unknown').replaceAll('_',' '))}</span>`;}
function toast(message){$('toast').textContent=message;$('toast').classList.add('show');setTimeout(()=>$('toast').classList.remove('show'),3200);}
async function api(path,method='GET',body){const options={method,headers:{'X-Manul-GUI-Token':TOKEN}};if(body!==undefined){options.headers['Content-Type']='application/json';options.body=JSON.stringify(body);}const response=await fetch(path,options);const value=await response.json().catch(()=>({error:'Invalid server response'}));if(!response.ok)throw new Error(value.error||`Request failed (${response.status})`);return value;}
function renderTasks(){const search=$('taskSearch').value.toLowerCase();const state=$('taskFilter').value;const tasks=snapshot.tasks.filter(t=>(state==='all'||t.status===state)&&`${t.taskId} ${t.repo} ${t.source}`.toLowerCase().includes(search));$('taskCount').textContent=`(${snapshot.tasks.length})`;if(!tasks.length){$('taskRows').innerHTML='<tr><td colspan="6" class="empty">No tasks match this view.</td></tr>';return;}
 $('taskRows').innerHTML=tasks.map(t=>{const canKill=['queued','running','waiting_children','blocked_user','delivery_pending'].includes(t.status);return `<tr><td><div class="taskid">${esc(t.taskId)}</div><div class="repo">${esc(t.repo||'Local task')}${t.issue?` #${esc(t.issue)}`:''}</div></td><td>${pill(t.status)}</td><td>${esc(t.source||'CLI')}</td><td>${esc(t.attempts??0)}</td><td class="muted">${esc(time(t.createdAt))}</td><td><div class="actions">${canKill?`<button class="button danger mini kill" data-task="${esc(t.taskId)}">Kill task</button>`:'<span class="muted">—</span>'}</div></td></tr>`;}).join('');
 document.querySelectorAll('.kill').forEach(button=>button.addEventListener('click',()=>killTask(button.dataset.task)));
}
function renderMonitors(){const search=$('monitorSearch').value.toLowerCase();const monitors=snapshot.monitors.filter(m=>`${m.id} ${m.name}`.toLowerCase().includes(search));$('monitorCount').textContent=`(${snapshot.monitors.length})`;if(!monitors.length){$('monitorGrid').innerHTML='<div class="empty">No monitors found. Create them with manul-monitor.</div>';return;}
 $('monitorGrid').innerHTML=monitors.map(m=>`<article class="monitor"><div class="monitor-head"><h3>${esc(m.name)}</h3>${pill(m.status)}</div><div class="id">${esc(m.id)}</div><div class="monitor-meta"><div><label>Schedule</label><strong>Every ${Math.round((m.intervalSeconds||0)/60)} min</strong></div><div><label>Last run</label><strong>${esc(time(m.lastRunAt))}</strong></div><div><label>Last result</label><strong>${esc(m.lastStatus||'Not run yet')}</strong></div><div><label>Next run</label><strong>${esc(time(m.nextRunAt))}</strong></div></div><div class="monitor-foot"><span class="muted">${m.enabled?'Scheduling enabled':'Scheduling paused'}</span><button class="button mini monitor-detail" data-monitor="${esc(m.id)}">View details →</button></div></article>`).join('');
 document.querySelectorAll('.monitor-detail').forEach(button=>button.addEventListener('click',()=>showMonitor(button.dataset.monitor)));
}
function render(){const tasks=snapshot.tasks||[];const count=s=>tasks.filter(t=>t.status===s).length;$('statRunning').textContent=count('running')+count('waiting_children');$('statQueued').textContent=count('queued');$('statCompleted').textContent=count('completed');$('statAttention').textContent=count('failed')+count('stale')+count('blocked_user');$('daemonDot').classList.toggle('off',!snapshot.daemon?.running);$('daemonLabel').textContent=snapshot.daemon?.running?'Daemon online':'Daemon offline';$('updatedAt').textContent=`Updated ${new Date().toLocaleTimeString()}`;renderTasks();renderMonitors();}
async function refresh(){if(busy)return;try{snapshot=await api('/api/status');render();}catch(error){$('daemonDot').classList.add('off');$('daemonLabel').textContent='API unavailable';toast(error.message);}}
async function killTask(taskId){if(!confirm(`Permanently kill task ${taskId}? It will not be retried.`))return;try{await api('/api/tasks/kill','POST',{taskId,reason:'Stopped from Manul Control GUI'});toast(`Task ${taskId} killed`);await refresh();}catch(error){toast(error.message);}}
async function showMonitor(id){try{const detail=await api(`/api/monitors/${encodeURIComponent(id)}`);$('dialogTitle').textContent=`${detail.name} · ${detail.id}`;$('dialogBody').textContent=JSON.stringify(detail,null,2);$('overlay').classList.add('open');}catch(error){toast(error.message);}}
$('refresh').addEventListener('click',refresh);$('taskSearch').addEventListener('input',renderTasks);$('taskFilter').addEventListener('change',renderTasks);$('monitorSearch').addEventListener('input',renderMonitors);$('closeDialog').addEventListener('click',()=>$('overlay').classList.remove('open'));$('overlay').addEventListener('click',e=>{if(e.target===$('overlay'))$('overlay').classList.remove('open');});
document.querySelectorAll('.tab').forEach(tab=>tab.addEventListener('click',()=>{document.querySelectorAll('.tab').forEach(t=>t.classList.toggle('active',t===tab));$('tasksView').classList.toggle('hidden',tab.dataset.tab!=='tasks');$('monitorsView').classList.toggle('hidden',tab.dataset.tab!=='monitors');}));
$('restart').addEventListener('click',async()=>{if(!confirm('Restart Manul automation now? Active tasks may be interrupted.'))return;busy=true;$('restart').disabled=true;try{await api('/api/restart','POST',{});toast('Manul restart completed');await refresh();}catch(error){toast(error.message);}finally{busy=false;$('restart').disabled=false;}});
refresh();setInterval(()=>{if(!document.hidden)refresh();},10000);
</script>
</body></html>
HTML
}

json_error() {
    local message="$1"
    HTTP_STATUS="400 Bad Request"
    HTTP_TYPE="application/json; charset=utf-8"
    HTTP_BODY="$(jq -cn --arg error "$message" '{error:$error}')"
}

api_status() {
    local tasks monitors daemon_output running
    tasks="$("$MANUL_DIR/manul-status.sh" --list --json 2>&1)" || {
        json_error "Could not read Manul task status: ${tasks:0:300}"
        HTTP_STATUS="503 Service Unavailable"
        return
    }
    jq -e 'type == "array"' >/dev/null 2>&1 <<<"$tasks" || {
        json_error "manul-status returned invalid JSON"
        HTTP_STATUS="503 Service Unavailable"
        return
    }
    monitors='[]'
    if [[ -s "$MANUL_STATE_DIR/monitors.db" ]]; then
        monitors="$("$MANUL_DIR/manul-monitor.sh" list --json 2>&1)" || {
            json_error "Could not read monitor registry: ${monitors:0:300}"
            HTTP_STATUS="503 Service Unavailable"
            return
        }
        jq -e 'type == "array"' >/dev/null 2>&1 <<<"$monitors" || {
            json_error "manul-monitor returned invalid JSON"
            HTTP_STATUS="503 Service Unavailable"
            return
        }
    fi
    daemon_output="$("$MANUL_DIR/manul-daemon.sh" status 2>&1 || true)"
    [[ "$daemon_output" == running* ]] && running=true || running=false
    HTTP_STATUS="200 OK"
    HTTP_TYPE="application/json; charset=utf-8"
    HTTP_BODY="$(jq -cn --arg instance "$MANUL_INSTANCE_NAME" --arg address "http://127.0.0.1:$GUI_PORT" --arg daemonText "$daemon_output" --argjson running "$running" --argjson tasks "$tasks" --argjson monitors "$monitors" '{instance:$instance,address:$address,daemon:{running:$running,description:$daemonText},tasks:$tasks,monitors:$monitors}')"
}

api_monitor_detail() {
    local monitor_id="$1" output
    [[ "$monitor_id" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || {
        json_error "Invalid monitor id"
        return
    }
    [[ -s "$MANUL_STATE_DIR/monitors.db" ]] || {
        HTTP_STATUS="404 Not Found"; HTTP_TYPE="application/json; charset=utf-8"; HTTP_BODY='{"error":"Monitor registry not found"}'; return
    }
    output="$("$MANUL_DIR/manul-monitor.sh" show "$monitor_id" --json 2>&1)" || {
        json_error "Could not read monitor: ${output:0:300}"
        HTTP_STATUS="404 Not Found"
        return
    }
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$output" || {
        json_error "manul-monitor returned invalid monitor JSON"; HTTP_STATUS="503 Service Unavailable"; return
    }
    HTTP_STATUS="200 OK"; HTTP_TYPE="application/json; charset=utf-8"; HTTP_BODY="$output"
}

api_kill_task() {
    local body="$1" task_id reason task_json task_status output rc
    jq -e 'type=="object" and (.taskId|type=="string" and length>0 and length<=300) and ((.reason // "Stopped from Manul Control GUI")|type=="string" and length<=300)' >/dev/null 2>&1 <<<"$body" || {
        json_error "Request must contain a taskId and an optional reason (max 300 characters)"; return
    }
    task_id="$(jq -r '.taskId' <<<"$body")"
    reason="$(jq -r '.reason // "Stopped from Manul Control GUI"' <<<"$body")"
    task_json="$("$MANUL_DIR/manul-status.sh" --list --json 2>/dev/null)" || {
        json_error "Could not verify task state"; HTTP_STATUS="503 Service Unavailable"; return
    }
    task_status="$(jq -r --arg id "$task_id" '[.[] | select(.taskId==$id)] | if length==1 then .[0].status else "missing" end' <<<"$task_json")"
    case "$task_status" in
        queued|running|waiting_children|blocked_user|delivery_pending) ;;
        missing) json_error "Task not found in current status list"; HTTP_STATUS="404 Not Found"; return ;;
        *) json_error "Task is not killable from the GUI (current state: $task_status)"; HTTP_STATUS="409 Conflict"; return ;;
    esac
    output="$("$MANUL_DIR/manul-task-kill.sh" "$task_id" --reason "$reason" 2>&1)"; rc=$?
    if (( rc != 0 )); then
        json_error "Task kill failed: ${output:0:500}"; HTTP_STATUS="409 Conflict"; return
    fi
    HTTP_STATUS="200 OK"; HTTP_TYPE="application/json; charset=utf-8"
    HTTP_BODY="$(jq -cn --arg taskId "$task_id" --arg output "$output" '{ok:true,taskId:$taskId,output:$output}')"
}

api_restart() {
    # The normal stop lifecycle also stops the GUI process. Detach the restart
    # supervisor before returning, otherwise this HTTP handler would kill itself.
    setsid nohup bash -c 'sleep 1; exec "$1" restart' manul-gui-restart \
        "$MANUL_DIR/start-manul-automation.sh" >>"$GUI_LOG_FILE" 2>&1 </dev/null &
    local restart_pid=$!
    log "restart requested from GUI supervisor_pid=$restart_pid"
    HTTP_STATUS="202 Accepted"; HTTP_TYPE="application/json; charset=utf-8"
    HTTP_BODY="$(jq -cn --arg pid "$restart_pid" '{ok:true,status:"restart_requested",supervisorPid:($pid|tonumber)}')"
}

handle_request() {
    local method="$1" path="$2" body="$3" host="$4" origin="$5" supplied_token="$6"
    HTTP_STATUS="404 Not Found"; HTTP_TYPE="application/json; charset=utf-8"; HTTP_BODY='{"error":"Not found"}'
    [[ "$host" == "127.0.0.1:$GUI_PORT" || "$host" == "localhost:$GUI_PORT" ]] || { json_error "Invalid Host header"; HTTP_STATUS="403 Forbidden"; return; }
    if [[ "$method" == "GET" ]]; then
        case "$path" in
            /|/index.html)
                HTTP_STATUS="200 OK"; HTTP_TYPE="text/html; charset=utf-8"; HTTP_BODY="$(render_html)" ;;
            /api/status) api_status ;;
            /api/monitors/*) api_monitor_detail "${path#/api/monitors/}" ;;
            *) ;;
        esac
        return
    fi
    [[ "$method" == "POST" ]] || { json_error "Method not allowed"; HTTP_STATUS="405 Method Not Allowed"; return; }
    [[ "$origin" == "http://127.0.0.1:$GUI_PORT" || "$origin" == "http://localhost:$GUI_PORT" ]] || { json_error "Request origin rejected"; HTTP_STATUS="403 Forbidden"; return; }
    local expected_token
    expected_token="$(cat "$GUI_TOKEN_FILE" 2>/dev/null || true)"
    [[ -n "$expected_token" && "$supplied_token" == "$expected_token" ]] || { json_error "Missing or invalid GUI token"; HTTP_STATUS="403 Forbidden"; return; }
    case "$path" in
        /api/tasks/kill) api_kill_task "$body" ;;
        /api/restart) api_restart ;;
        *) ;;
    esac
}

send_response() {
    local fd="$1" status="$2" content_type="$3" body="$4" length
    length="$(printf '%s' "$body" | wc -c | tr -d ' ')"
    printf 'HTTP/1.1 %s\r\nContent-Type: %s\r\nContent-Length: %s\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\nContent-Security-Policy: default-src '\''self'\''; style-src '\''self'\'' '\''unsafe-inline'\''; script-src '\''self'\'' '\''unsafe-inline'\''; connect-src '\''self'\''; base-uri '\''none'\''; frame-ancestors '\''none'\''\r\nConnection: close\r\n\r\n' "$status" "$content_type" "$length" >&"$fd"
    printf '%s' "$body" >&"$fd"
}

serve_macos_listener() {
    # Keep one local socket listener alive across requests. Apple's bundled
    # nc lacks OpenBSD's -N half-close option, so Perl relays the HTTP stream
    # while Bash continues to own all routing and authorization decisions.
    coproc GUI_CONN {
        exec perl -MIO::Socket::INET -e '
            use strict;
            use warnings;
            $| = 1;
            my ($marker, $port) = @ARGV;
            my $server = IO::Socket::INET->new(
                LocalAddr => "127.0.0.1",
                LocalPort => $port,
                Proto => "tcp",
                Listen => 8,
                ReuseAddr => 1,
            ) or die "GUI listener bind failed: $!\n";
            while (my $client = $server->accept()) {
                $client->autoflush(1);
                my $request_length = 0;
                my $headers_complete = 0;
                while (my $line = <$client>) {
                    print STDOUT $line or die "GUI request relay failed\n";
                    $request_length = $1 if $line =~ /^Content-Length:\s*(\d+)/i;
                    if ($line =~ /^\r?\n$/) {
                        $headers_complete = 1;
                        last;
                    }
                }
                if (!$headers_complete) {
                    # Empty TCP probes are used by the GUI health check.
                    print STDOUT "__MANUL_EMPTY_PROBE__\n";
                    close $client;
                    next;
                }
                while ($request_length > 0) {
                    my $count = read($client, my $buffer, $request_length > 8192 ? 8192 : $request_length);
                    last unless defined($count) && $count > 0;
                    print STDOUT $buffer or die "GUI request body relay failed\n";
                    $request_length -= $count;
                }
                if ($request_length > 0) {
                    close $client;
                    next;
                }
                my $response_length = 0;
                my $response_headers_complete = 0;
                while (my $line = <STDIN>) {
                    print {$client} $line or last;
                    $response_length = $1 if $line =~ /^Content-Length:\s*(\d+)/i;
                    if ($line =~ /^\r?\n$/) {
                        $response_headers_complete = 1;
                        last;
                    }
                }
                if (!$response_headers_complete) {
                    close $client;
                    last;
                }
                while ($response_length > 0) {
                    my $count = read(STDIN, my $buffer, $response_length > 8192 ? 8192 : $response_length);
                    last unless defined($count) && $count > 0;
                    last unless print {$client} $buffer;
                    $response_length -= $count;
                }
                close $client;
            }
        ' "manul-gui-listener-$GUI_PORT" "$GUI_PORT"
    }
    GUI_NC_PID="\${GUI_CONN_PID:-}"
    local fd_in fd_out req_line method path protocol header host origin token content_length header_bytes body
    if [[ -z "$GUI_NC_PID" || -z "\${GUI_CONN[0]:-}" || -z "\${GUI_CONN[1]:-}" ]]; then
        log "ERROR: macOS Perl listener failed to spawn pid/fds unavailable port=$GUI_PORT"
        GUI_SHUTDOWN_REASON="listener-spawn-failed"
        return 1
    fi
    fd_in="\${GUI_CONN[0]}"; fd_out="\${GUI_CONN[1]}"
    printf '%s\n' "$GUI_NC_PID" >"$GUI_LISTENER_PID_FILE"
    log "macOS Perl listener spawned pid=$GUI_NC_PID port=$GUI_PORT"
    while [[ -f "$GUI_ENABLED_FILE" ]]; do
        req_line=""
        if ! IFS= read -r -t 5 req_line <&"$fd_in"; then
            if ! kill -0 "$GUI_NC_PID" 2>/dev/null; then
                log "ERROR: macOS Perl listener exited unexpectedly"
                break
            fi
            continue
        fi
        if [[ "$req_line" == "__MANUL_EMPTY_PROBE__" ]]; then
            continue
        fi
        req_line="\${req_line%    require_gui_tools || exit 1
    resolve_port || exit 1
    [[ -f "$GUI_ENABLED_FILE" ]] || { echo "GUI is not enabled" >&2; exit 1; }
    make_token || exit 1
    umask 077
    GUI_SHUTDOWN_REASON="unexpected-exit"
    handle_gui_signal() {
        GUI_SHUTDOWN_REASON="signal"
        log "GUI shutdown requested by signal listener_pid=${GUI_NC_PID:-none}"
        if [[ -n "${GUI_NC_PID:-}" ]]; then kill "$GUI_NC_PID" 2>/dev/null || true; fi
        exit 0
    }
    trap handle_gui_signal TERM INT
    trap 'serve_rc=$?; log "GUI process exiting reason=$GUI_SHUTDOWN_REASON rc=$serve_rc"; rm -f "$GUI_PID_FILE" "$GUI_LISTENER_PID_FILE"' EXIT
    log "GUI serve process started pid=${BASHPID} instance=$MANUL_INSTANCE_NAME port=$GUI_PORT"
    while true; do
        if [[ "$(uname -s 2>/dev/null || true)" == "Darwin" ]]; then
            # Apple's bundled nc is OpenBSD-derived but lacks OpenBSD's -N
            # half-close flag. Relay one HTTP exchange through Perl's core
            # IO::Socket::INET so the response is closed cleanly on EOF.
            coproc GUI_CONN {
                exec perl -MIO::Socket::INET -e '
                    use strict;
                    use warnings;
                    $| = 1;
                    my ($marker, $port) = @ARGV;
                    my $server = IO::Socket::INET->new(
                        LocalAddr => "127.0.0.1",
                        LocalPort => $port,
                        Proto => "tcp",
                        Listen => 1,
                        ReuseAddr => 1,
                    ) or die "GUI listener bind failed: $!\n";
                    my $client = $server->accept() or die "GUI listener accept failed: $!\n";
                    $client->autoflush(1);
                    my $content_length = 0;
                    my $headers_complete = 0;
                    while (my $line = <$client>) {
                        print STDOUT $line or die "GUI request relay failed\n";
                        $content_length = $1 if $line =~ /^Content-Length:\s*(\d+)/i;
                        if ($line =~ /^\r?\n$/) {
                            $headers_complete = 1;
                            last;
                        }
                    }
                    # The health probe opens and immediately closes a TCP
                    # connection without sending HTTP. Release that probe
                    # instead of waiting for a response that Bash cannot send.
                    if (!$headers_complete) {
                        close $client;
                        exit 0;
                    }
                    while ($content_length > 0) {
                        my $count = read($client, my $buffer, $content_length > 8192 ? 8192 : $content_length);
                        last unless defined($count) && $count > 0;
                        print STDOUT $buffer or die "GUI body relay failed\n";
                        $content_length -= $count;
                    }
                    if ($content_length > 0) {
                        close $client;
                        exit 0;
                    }
                    while (1) {
                        my $count = read(STDIN, my $buffer, 8192);
                        last unless defined($count) && $count > 0;
                        last unless print {$client} $buffer;
                    }
                    close $client;
                ' "manul-gui-listener-$GUI_PORT" "$GUI_PORT"
            }
        else
            coproc GUI_CONN { exec nc -l -p "$GUI_PORT" -s 127.0.0.1 -N; }
        fi
        GUI_NC_PID="${GUI_CONN_PID:-}"
        local req_line method path protocol header host origin token content_length header_bytes body fd_in fd_out listener_rc
        if [[ -z "$GUI_NC_PID" || -z "${GUI_CONN[0]:-}" || -z "${GUI_CONN[1]:-}" ]]; then
            log "ERROR: netcat listener failed to spawn pid/fds unavailable port=$GUI_PORT"
            GUI_SHUTDOWN_REASON="listener-spawn-failed"
            sleep 1
            [[ -f "$GUI_ENABLED_FILE" ]] || break
            continue
        fi
        fd_in="${GUI_CONN[0]}"; fd_out="${GUI_CONN[1]}"
        printf '%s\n' "$GUI_NC_PID" >"$GUI_LISTENER_PID_FILE"
        log "listener spawned pid=$GUI_NC_PID port=$GUI_PORT"
        req_line=""
        if ! IFS= read -r req_line <&"$fd_in"; then
            wait "$GUI_NC_PID"; listener_rc=$?
            log "listener exited without HTTP request pid=$GUI_NC_PID rc=$listener_rc"
            rm -f "$GUI_LISTENER_PID_FILE"
            GUI_NC_PID=""
            eval "exec ${fd_in}<&-" 2>/dev/null || true
            eval "exec ${fd_out}>&-" 2>/dev/null || true
            [[ -f "$GUI_ENABLED_FILE" ]] || break
            if (( listener_rc != 0 )); then sleep 1; fi
            continue
        fi
        req_line="${req_line%$'\r'}"
        method="${req_line%% *}"; path="${req_line#* }"; path="${path%% *}"; protocol="${req_line##* }"
        host=""; origin=""; token=""; content_length=0; header_bytes=0; body=""
        while IFS= read -r -t 5 header <&"$fd_in"; do
            header_bytes=$((header_bytes + ${#header} + 1))
            header="${header%$'\r'}"
            [[ -z "$header" ]] && break
            (( header_bytes <= 16384 )) || break
            case "${header,,}" in
                host:*) host="${header#*:}"; host="${host# }" ;;
                origin:*) origin="${header#*:}"; origin="${origin# }" ;;
                x-manul-gui-token:*) token="${header#*:}"; token="${token# }" ;;
                content-length:*) content_length="${header#*:}"; content_length="${content_length//[[:space:]]/}" ;;
            esac
        done
        if ! [[ "$content_length" =~ ^[0-9]{1,5}$ ]] || (( content_length > 8192 )); then
            json_error "Invalid or oversized request body"
        elif (( content_length > 0 )); then
            body="$(head -c "$content_length" <&"$fd_in" 2>/dev/null || true)"
        fi
        if (( header_bytes > 16384 )); then
            json_error "Request headers too large"
        elif [[ "$protocol" != HTTP/1.1 && "$protocol" != HTTP/1.0 ]]; then
            json_error "Unsupported HTTP protocol"; HTTP_STATUS="400 Bad Request"
        else
            handle_request "$method" "$path" "$body" "$host" "$origin" "$token"
        fi
        send_response "$fd_out" "$HTTP_STATUS" "$HTTP_TYPE" "$HTTP_BODY" || true
        # Closing the writer sends EOF to netcat; -N lets it flush and close.
        eval "exec ${fd_out}>&-" 2>/dev/null || true
        # Keep the read side open until netcat exits; closing it early causes
        # SIGPIPE while netcat is still flushing a larger HTML response.
        wait "$GUI_NC_PID"; listener_rc=$?
        log "listener completed pid=$GUI_NC_PID rc=$listener_rc request_method=$method"
        rm -f "$GUI_LISTENER_PID_FILE"
        eval "exec ${fd_in}<&-" 2>/dev/null || true
        GUI_NC_PID=""
        [[ -f "$GUI_ENABLED_FILE" ]] || { GUI_SHUTDOWN_REASON="disabled"; break; }
        if (( listener_rc != 0 )); then sleep 1; fi
    done
}

case "${1:-}" in
    install) install_gui ;;
    uninstall) uninstall_gui ;;
    start) start_gui ;;
    stop) stop_gui ;;
    status)
        resolve_port || exit $?
        status_pid="$(cat "$GUI_PID_FILE" 2>/dev/null || true)"
        if gui_is_healthy "$status_pid"; then
            echo "running (http://127.0.0.1:$GUI_PORT, pid $status_pid)"
        else
            if [[ -n "$status_pid" ]]; then
                log "status detected unhealthy GUI pid=$status_pid; cleaning stale process state"
                if process_is_gui_server "$status_pid"; then
                    terminate_gui_process "$status_pid" || log "ERROR: unhealthy GUI process $status_pid could not be stopped"
                fi
                cleanup_stale_listener
                rm -f "$GUI_PID_FILE"
            fi
            echo "not running"
        fi
        ;;
    serve) serve ;;
    *)
        echo "Usage: manul-gui.sh {install|uninstall|start|stop|status|serve}" >&2
        exit 2
        ;;
esac
\r'}"
        method="\${req_line%% *}"; path="\${req_line#* }"; path="\${path%% *}"; protocol="\${req_line##* }"
        host=""; origin=""; token=""; content_length=0; header_bytes=0; body=""
        while IFS= read -r -t 5 header <&"$fd_in"; do
            header_bytes=$((header_bytes + \${#header} + 1))
            header="\${header%    require_gui_tools || exit 1
    resolve_port || exit 1
    [[ -f "$GUI_ENABLED_FILE" ]] || { echo "GUI is not enabled" >&2; exit 1; }
    make_token || exit 1
    umask 077
    GUI_SHUTDOWN_REASON="unexpected-exit"
    handle_gui_signal() {
        GUI_SHUTDOWN_REASON="signal"
        log "GUI shutdown requested by signal listener_pid=${GUI_NC_PID:-none}"
        if [[ -n "${GUI_NC_PID:-}" ]]; then kill "$GUI_NC_PID" 2>/dev/null || true; fi
        exit 0
    }
    trap handle_gui_signal TERM INT
    trap 'serve_rc=$?; log "GUI process exiting reason=$GUI_SHUTDOWN_REASON rc=$serve_rc"; rm -f "$GUI_PID_FILE" "$GUI_LISTENER_PID_FILE"' EXIT
    log "GUI serve process started pid=${BASHPID} instance=$MANUL_INSTANCE_NAME port=$GUI_PORT"
    while true; do
        if [[ "$(uname -s 2>/dev/null || true)" == "Darwin" ]]; then
            # Apple's bundled nc is OpenBSD-derived but lacks OpenBSD's -N
            # half-close flag. Relay one HTTP exchange through Perl's core
            # IO::Socket::INET so the response is closed cleanly on EOF.
            coproc GUI_CONN {
                exec perl -MIO::Socket::INET -e '
                    use strict;
                    use warnings;
                    $| = 1;
                    my ($marker, $port) = @ARGV;
                    my $server = IO::Socket::INET->new(
                        LocalAddr => "127.0.0.1",
                        LocalPort => $port,
                        Proto => "tcp",
                        Listen => 1,
                        ReuseAddr => 1,
                    ) or die "GUI listener bind failed: $!\n";
                    my $client = $server->accept() or die "GUI listener accept failed: $!\n";
                    $client->autoflush(1);
                    my $content_length = 0;
                    my $headers_complete = 0;
                    while (my $line = <$client>) {
                        print STDOUT $line or die "GUI request relay failed\n";
                        $content_length = $1 if $line =~ /^Content-Length:\s*(\d+)/i;
                        if ($line =~ /^\r?\n$/) {
                            $headers_complete = 1;
                            last;
                        }
                    }
                    # The health probe opens and immediately closes a TCP
                    # connection without sending HTTP. Release that probe
                    # instead of waiting for a response that Bash cannot send.
                    if (!$headers_complete) {
                        close $client;
                        exit 0;
                    }
                    while ($content_length > 0) {
                        my $count = read($client, my $buffer, $content_length > 8192 ? 8192 : $content_length);
                        last unless defined($count) && $count > 0;
                        print STDOUT $buffer or die "GUI body relay failed\n";
                        $content_length -= $count;
                    }
                    if ($content_length > 0) {
                        close $client;
                        exit 0;
                    }
                    while (1) {
                        my $count = read(STDIN, my $buffer, 8192);
                        last unless defined($count) && $count > 0;
                        last unless print {$client} $buffer;
                    }
                    close $client;
                ' "manul-gui-listener-$GUI_PORT" "$GUI_PORT"
            }
        else
            coproc GUI_CONN { exec nc -l -p "$GUI_PORT" -s 127.0.0.1 -N; }
        fi
        GUI_NC_PID="${GUI_CONN_PID:-}"
        local req_line method path protocol header host origin token content_length header_bytes body fd_in fd_out listener_rc
        if [[ -z "$GUI_NC_PID" || -z "${GUI_CONN[0]:-}" || -z "${GUI_CONN[1]:-}" ]]; then
            log "ERROR: netcat listener failed to spawn pid/fds unavailable port=$GUI_PORT"
            GUI_SHUTDOWN_REASON="listener-spawn-failed"
            sleep 1
            [[ -f "$GUI_ENABLED_FILE" ]] || break
            continue
        fi
        fd_in="${GUI_CONN[0]}"; fd_out="${GUI_CONN[1]}"
        printf '%s\n' "$GUI_NC_PID" >"$GUI_LISTENER_PID_FILE"
        log "listener spawned pid=$GUI_NC_PID port=$GUI_PORT"
        req_line=""
        if ! IFS= read -r req_line <&"$fd_in"; then
            wait "$GUI_NC_PID"; listener_rc=$?
            log "listener exited without HTTP request pid=$GUI_NC_PID rc=$listener_rc"
            rm -f "$GUI_LISTENER_PID_FILE"
            GUI_NC_PID=""
            eval "exec ${fd_in}<&-" 2>/dev/null || true
            eval "exec ${fd_out}>&-" 2>/dev/null || true
            [[ -f "$GUI_ENABLED_FILE" ]] || break
            if (( listener_rc != 0 )); then sleep 1; fi
            continue
        fi
        req_line="${req_line%$'\r'}"
        method="${req_line%% *}"; path="${req_line#* }"; path="${path%% *}"; protocol="${req_line##* }"
        host=""; origin=""; token=""; content_length=0; header_bytes=0; body=""
        while IFS= read -r -t 5 header <&"$fd_in"; do
            header_bytes=$((header_bytes + ${#header} + 1))
            header="${header%$'\r'}"
            [[ -z "$header" ]] && break
            (( header_bytes <= 16384 )) || break
            case "${header,,}" in
                host:*) host="${header#*:}"; host="${host# }" ;;
                origin:*) origin="${header#*:}"; origin="${origin# }" ;;
                x-manul-gui-token:*) token="${header#*:}"; token="${token# }" ;;
                content-length:*) content_length="${header#*:}"; content_length="${content_length//[[:space:]]/}" ;;
            esac
        done
        if ! [[ "$content_length" =~ ^[0-9]{1,5}$ ]] || (( content_length > 8192 )); then
            json_error "Invalid or oversized request body"
        elif (( content_length > 0 )); then
            body="$(head -c "$content_length" <&"$fd_in" 2>/dev/null || true)"
        fi
        if (( header_bytes > 16384 )); then
            json_error "Request headers too large"
        elif [[ "$protocol" != HTTP/1.1 && "$protocol" != HTTP/1.0 ]]; then
            json_error "Unsupported HTTP protocol"; HTTP_STATUS="400 Bad Request"
        else
            handle_request "$method" "$path" "$body" "$host" "$origin" "$token"
        fi
        send_response "$fd_out" "$HTTP_STATUS" "$HTTP_TYPE" "$HTTP_BODY" || true
        # Closing the writer sends EOF to netcat; -N lets it flush and close.
        eval "exec ${fd_out}>&-" 2>/dev/null || true
        # Keep the read side open until netcat exits; closing it early causes
        # SIGPIPE while netcat is still flushing a larger HTML response.
        wait "$GUI_NC_PID"; listener_rc=$?
        log "listener completed pid=$GUI_NC_PID rc=$listener_rc request_method=$method"
        rm -f "$GUI_LISTENER_PID_FILE"
        eval "exec ${fd_in}<&-" 2>/dev/null || true
        GUI_NC_PID=""
        [[ -f "$GUI_ENABLED_FILE" ]] || { GUI_SHUTDOWN_REASON="disabled"; break; }
        if (( listener_rc != 0 )); then sleep 1; fi
    done
}

case "${1:-}" in
    install) install_gui ;;
    uninstall) uninstall_gui ;;
    start) start_gui ;;
    stop) stop_gui ;;
    status)
        resolve_port || exit $?
        status_pid="$(cat "$GUI_PID_FILE" 2>/dev/null || true)"
        if gui_is_healthy "$status_pid"; then
            echo "running (http://127.0.0.1:$GUI_PORT, pid $status_pid)"
        else
            if [[ -n "$status_pid" ]]; then
                log "status detected unhealthy GUI pid=$status_pid; cleaning stale process state"
                if process_is_gui_server "$status_pid"; then
                    terminate_gui_process "$status_pid" || log "ERROR: unhealthy GUI process $status_pid could not be stopped"
                fi
                cleanup_stale_listener
                rm -f "$GUI_PID_FILE"
            fi
            echo "not running"
        fi
        ;;
    serve) serve ;;
    *)
        echo "Usage: manul-gui.sh {install|uninstall|start|stop|status|serve}" >&2
        exit 2
        ;;
esac
\r'}"
            [[ -z "$header" ]] && break
            (( header_bytes <= 16384 )) || break
            case "\${header,,}" in
                host:*) host="\${header#*:}"; host="\${host# }" ;;
                origin:*) origin="\${header#*:}"; origin="\${origin# }" ;;
                x-manul-gui-token:*) token="\${header#*:}"; token="\${token# }" ;;
                content-length:*) content_length="\${header#*:}"; content_length="\${content_length//[[:space:]]/}" ;;
            esac
        done
        if ! [[ "$content_length" =~ ^[0-9]{1,5}$ ]] || (( content_length > 8192 )); then
            json_error "Invalid or oversized request body"
        elif (( content_length > 0 )); then
            body="$(head -c "$content_length" <&"$fd_in" 2>/dev/null || true)"
        fi
        if (( header_bytes > 16384 )); then
            json_error "Request headers too large"
        elif [[ "$protocol" != HTTP/1.1 && "$protocol" != HTTP/1.0 ]]; then
            json_error "Unsupported HTTP protocol"; HTTP_STATUS="400 Bad Request"
        else
            handle_request "$method" "$path" "$body" "$host" "$origin" "$token"
        fi
        send_response "$fd_out" "$HTTP_STATUS" "$HTTP_TYPE" "$HTTP_BODY" || true
        log "macOS listener completed request_method=$method"
    done
    eval "exec \${fd_in}<&-" 2>/dev/null || true
    eval "exec \${fd_out}>&-" 2>/dev/null || true
    if [[ -n "$GUI_NC_PID" ]] && kill -0 "$GUI_NC_PID" 2>/dev/null; then
        kill -TERM "$GUI_NC_PID" 2>/dev/null || true
    fi
    wait "$GUI_NC_PID" 2>/dev/null || true
    GUI_NC_PID=""
    rm -f "$GUI_LISTENER_PID_FILE"
}

serve() {
    require_gui_tools || exit 1
    resolve_port || exit 1
    [[ -f "$GUI_ENABLED_FILE" ]] || { echo "GUI is not enabled" >&2; exit 1; }
    make_token || exit 1
    umask 077
    GUI_SHUTDOWN_REASON="unexpected-exit"
    handle_gui_signal() {
        GUI_SHUTDOWN_REASON="signal"
        log "GUI shutdown requested by signal listener_pid=${GUI_NC_PID:-none}"
        if [[ -n "${GUI_NC_PID:-}" ]]; then kill "$GUI_NC_PID" 2>/dev/null || true; fi
        exit 0
    }
    trap handle_gui_signal TERM INT
    trap 'serve_rc=$?; log "GUI process exiting reason=$GUI_SHUTDOWN_REASON rc=$serve_rc"; rm -f "$GUI_PID_FILE" "$GUI_LISTENER_PID_FILE"' EXIT
    log "GUI serve process started pid=${BASHPID} instance=$MANUL_INSTANCE_NAME port=$GUI_PORT"
    if [[ "$(uname -s 2>/dev/null || true)" == "Darwin" ]]; then
        serve_macos_listener
        return $?
    fi
    while true; do
        coproc GUI_CONN { exec nc -l -p "$GUI_PORT" -s 127.0.0.1 -N; }
        GUI_NC_PID="${GUI_CONN_PID:-}"
        local req_line method path protocol header host origin token content_length header_bytes body fd_in fd_out listener_rc
        if [[ -z "$GUI_NC_PID" || -z "${GUI_CONN[0]:-}" || -z "${GUI_CONN[1]:-}" ]]; then
            log "ERROR: netcat listener failed to spawn pid/fds unavailable port=$GUI_PORT"
            GUI_SHUTDOWN_REASON="listener-spawn-failed"
            sleep 1
            [[ -f "$GUI_ENABLED_FILE" ]] || break
            continue
        fi
        fd_in="${GUI_CONN[0]}"; fd_out="${GUI_CONN[1]}"
        printf '%s\n' "$GUI_NC_PID" >"$GUI_LISTENER_PID_FILE"
        log "listener spawned pid=$GUI_NC_PID port=$GUI_PORT"
        req_line=""
        if ! IFS= read -r req_line <&"$fd_in"; then
            wait "$GUI_NC_PID"; listener_rc=$?
            log "listener exited without HTTP request pid=$GUI_NC_PID rc=$listener_rc"
            rm -f "$GUI_LISTENER_PID_FILE"
            GUI_NC_PID=""
            eval "exec ${fd_in}<&-" 2>/dev/null || true
            eval "exec ${fd_out}>&-" 2>/dev/null || true
            [[ -f "$GUI_ENABLED_FILE" ]] || break
            if (( listener_rc != 0 )); then sleep 1; fi
            continue
        fi
        req_line="${req_line%$'\r'}"
        method="${req_line%% *}"; path="${req_line#* }"; path="${path%% *}"; protocol="${req_line##* }"
        host=""; origin=""; token=""; content_length=0; header_bytes=0; body=""
        while IFS= read -r -t 5 header <&"$fd_in"; do
            header_bytes=$((header_bytes + ${#header} + 1))
            header="${header%$'\r'}"
            [[ -z "$header" ]] && break
            (( header_bytes <= 16384 )) || break
            case "${header,,}" in
                host:*) host="${header#*:}"; host="${host# }" ;;
                origin:*) origin="${header#*:}"; origin="${origin# }" ;;
                x-manul-gui-token:*) token="${header#*:}"; token="${token# }" ;;
                content-length:*) content_length="${header#*:}"; content_length="${content_length//[[:space:]]/}" ;;
            esac
        done
        if ! [[ "$content_length" =~ ^[0-9]{1,5}$ ]] || (( content_length > 8192 )); then
            json_error "Invalid or oversized request body"
        elif (( content_length > 0 )); then
            body="$(head -c "$content_length" <&"$fd_in" 2>/dev/null || true)"
        fi
        if (( header_bytes > 16384 )); then
            json_error "Request headers too large"
        elif [[ "$protocol" != HTTP/1.1 && "$protocol" != HTTP/1.0 ]]; then
            json_error "Unsupported HTTP protocol"; HTTP_STATUS="400 Bad Request"
        else
            handle_request "$method" "$path" "$body" "$host" "$origin" "$token"
        fi
        send_response "$fd_out" "$HTTP_STATUS" "$HTTP_TYPE" "$HTTP_BODY" || true
        # Closing the writer sends EOF to netcat; -N lets it flush and close.
        eval "exec ${fd_out}>&-" 2>/dev/null || true
        # Keep the read side open until netcat exits; closing it early causes
        # SIGPIPE while netcat is still flushing a larger HTML response.
        wait "$GUI_NC_PID"; listener_rc=$?
        log "listener completed pid=$GUI_NC_PID rc=$listener_rc request_method=$method"
        rm -f "$GUI_LISTENER_PID_FILE"
        eval "exec ${fd_in}<&-" 2>/dev/null || true
        GUI_NC_PID=""
        [[ -f "$GUI_ENABLED_FILE" ]] || { GUI_SHUTDOWN_REASON="disabled"; break; }
        if (( listener_rc != 0 )); then sleep 1; fi
    done
}

case "${1:-}" in
    install) install_gui ;;
    uninstall) uninstall_gui ;;
    start) start_gui ;;
    stop) stop_gui ;;
    status)
        resolve_port || exit $?
        status_pid="$(cat "$GUI_PID_FILE" 2>/dev/null || true)"
        if gui_is_healthy "$status_pid"; then
            echo "running (http://127.0.0.1:$GUI_PORT, pid $status_pid)"
        else
            if [[ -n "$status_pid" ]]; then
                log "status detected unhealthy GUI pid=$status_pid; cleaning stale process state"
                if process_is_gui_server "$status_pid"; then
                    terminate_gui_process "$status_pid" || log "ERROR: unhealthy GUI process $status_pid could not be stopped"
                fi
                cleanup_stale_listener
                rm -f "$GUI_PID_FILE"
            fi
            echo "not running"
        fi
        ;;
    serve) serve ;;
    *)
        echo "Usage: manul-gui.sh {install|uninstall|start|stop|status|serve}" >&2
        exit 2
        ;;
esac
