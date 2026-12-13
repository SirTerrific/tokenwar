#!/usr/bin/env bash
# pxpipe-desktop.sh — route the Claude desktop app through pxpipe.
#
#   on      start the desktop proxy (pxpipe-desktop.mjs), register it to start
#           at logon (a shortcut in the user's Startup folder — schtasks
#           /SC ONLOGON needs admin rights), and point Claude Code at it:
#           HTTPS_PROXY + NO_PROXY + NODE_EXTRA_CA_CERTS in the env block of
#           ~/.claude/settings.json. Quit and reopen the desktop app afterwards.
#   off     undo all three. Use it first if Claude stops answering.
#   status  what is wired and what is running.
#   run     the watchdog the Startup shortcut runs: restarts the proxy whenever
#           it is down, logs each exit, one watchdog at a time.
#
# The CA is trusted only through NODE_EXTRA_CA_CERTS, i.e. by Claude Code
# processes; nothing is added to the Windows certificate store.
#
# Caveats, from DivyeshPatro/pxpipe-windows: while wired, Claude Code needs the
# proxy running (`off` restores direct access), and the desktop app may rewrite
# settings.json — `status` shows when the wiring was dropped; `on` restores it.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
# shellcheck source=lib/osdetect.sh
source "${SCRIPT_DIR}/lib/osdetect.sh"

readonly DAEMON="${SCRIPT_DIR}/pxpipe-desktop.mjs"
readonly CONNECT_PORT="${TW_PXPIPE_CONNECT_PORT:-47822}"
readonly PROXY_URL="http://127.0.0.1:${CONNECT_PORT}"
readonly NO_PROXY_HOSTS="localhost,127.0.0.1,::1"
readonly SETTINGS="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}/settings.json"
readonly LOG="${HOME}/.pxpipe/desktop.log"
readonly TASK_NAME="tokenwar-pxpipe-desktop"
readonly START_WAIT_SECS="${TW_PXPIPE_WAIT_SECS:-20}"
readonly RESTART_DELAY_SECS=5
readonly WATCH_SECS="${TW_PXPIPE_WATCH_SECS:-30}"
readonly WATCHDOG_PID="${HOME}/.pxpipe/watchdog.pid"
readonly LOG_MAX_BYTES=1048576

say()  { printf '==> %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }

# Listening is all we check: any HTTP answer at all, as opposed to curl's
# 7 (connection refused) or 28 (timeout).
daemon_up() {
    curl -s -o /dev/null -m 2 "http://127.0.0.1:${CONNECT_PORT}/" 2>/dev/null
    local rc=$?
    [[ $rc -ne 7 && $rc -ne 28 ]]
}
pxpipe_up() { [[ "$(curl -s -o /dev/null -m 2 -w '%{http_code}' http://127.0.0.1:47821/ 2>/dev/null)" == 200 ]]; }

# The command that runs `run` with no console window: mintty hidden on Windows.
launch_hidden() {
    if [[ -n "${TW_PXPIPE_LAUNCHER:-}" ]]; then   # tests: never start a real proxy
        "$TW_PXPIPE_LAUNCHER"; return
    fi
    if tw_is_windows; then
        "$(cygpath -u "$(mintty_path)")" -w hide -e /usr/bin/bash -l "$(tw_node_path "${SCRIPT_DIR}/pxpipe-desktop.sh")" run </dev/null >/dev/null 2>&1 &
    else
        nohup bash "${SCRIPT_DIR}/pxpipe-desktop.sh" run >/dev/null 2>&1 &
    fi
    disown 2>/dev/null || true
}
mintty_path() { cygpath -w /usr/bin/mintty.exe; }

# Set or clear our four keys in settings.json's env block. Only touches keys
# we own: HTTPS_PROXY is removed only while it still points at our proxy. Values
# the user had before "on" are kept in a sidecar file and put back by "off".
# Returns non-zero (file untouched) when settings.json is not valid JSON.
settings_env() {
    local mode="$1" ca="${2:-}"
    mkdir -p "$(dirname "$SETTINGS")"
    [[ -f "$SETTINGS" ]] || echo '{}' > "$SETTINGS"
    [[ "$mode" == on && ! -f "${SETTINGS}.tokenwar-pxpipe.bak" ]] && cp "$SETTINGS" "${SETTINGS}.tokenwar-pxpipe.bak"
    MODE="$mode" FILE="$(tw_node_path "$SETTINGS")" PREV="$(tw_node_path "${SETTINGS}.tokenwar-pxpipe.prev")" \
    URL="$PROXY_URL" CA="$ca" NOPROXY="$NO_PROXY_HOSTS" node -e '
        const fs = require("fs"), e = process.env, KEYS = ["HTTPS_PROXY", "NO_PROXY", "NODE_EXTRA_CA_CERTS", "CLAUDE_CODE_TETHER_LIVE"];
        let s;
        try { s = JSON.parse(fs.readFileSync(e.FILE, "utf8") || "{}"); }
        catch (err) { console.error("settings.json is not valid JSON: " + err.message); process.exit(1); }
        const env = s.env && typeof s.env === "object" ? s.env : {};
        if (e.MODE === "on") {
            // Not ours yet: remember what the user had, once.
            if (env.HTTPS_PROXY !== e.URL && !fs.existsSync(e.PREV)) {
                const prev = {};
                for (const k of KEYS) if (k in env) prev[k] = env[k];
                fs.writeFileSync(e.PREV, JSON.stringify(prev));
            }
            env.HTTPS_PROXY = e.URL; env.NO_PROXY = e.NOPROXY; env.NODE_EXTRA_CA_CERTS = e.CA;
            // Message Thread continues send pxpipe only the new delta, so history
            // cannot be imaged. pxpipe warp turns them off the same way (??=).
            env.CLAUDE_CODE_TETHER_LIVE ??= "0";
        } else if (env.HTTPS_PROXY === e.URL) {
            for (const k of KEYS) delete env[k];
            if (fs.existsSync(e.PREV)) {
                try { Object.assign(env, JSON.parse(fs.readFileSync(e.PREV, "utf8"))); } catch {}
                fs.unlinkSync(e.PREV);
            }
        }
        if (Object.keys(env).length) s.env = env; else delete s.env;
        fs.writeFileSync(e.FILE, JSON.stringify(s, null, 2) + "\n");
    '
}

settings_wired() {
    FILE="$(tw_node_path "$SETTINGS")" URL="$PROXY_URL" node -e '
        try { const s = JSON.parse(require("fs").readFileSync(process.env.FILE, "utf8"));
              process.exit(s.env && s.env.HTTPS_PROXY === process.env.URL && s.env.NODE_EXTRA_CA_CERTS ? 0 : 1); }
        catch { process.exit(1); }' 2>/dev/null
}

# Per-user Startup folder (TW_STARTUP_DIR overrides it for tests).
startup_shortcut() {
    local dir="${TW_STARTUP_DIR:-}"
    if [[ -z "$dir" ]]; then
        dir="$(powershell -NoProfile -Command "[Environment]::GetFolderPath('Startup')" 2>/dev/null | tw_strip_cr)"
        [[ -n "$dir" ]] || return 1
        dir="$(cygpath -u "$dir")"
    fi
    printf '%s/%s.lnk' "$dir" "$TASK_NAME"
}

task_registered() { local l; tw_is_windows && l="$(startup_shortcut)" && [[ -f "$l" ]]; }

# A .lnk to mintty with a hidden window: no admin rights, no console flash.
# Paths travel through the environment so nothing needs quoting for PowerShell.
install_startup_shortcut() {
    local lnk
    lnk="$(startup_shortcut)" || return 1
    mkdir -p "$(dirname "$lnk")"
    # shellcheck disable=SC2016  # $s and $env: are PowerShell's, not the shell's
    LNK="$(cygpath -w "$lnk")" TGT="$(mintty_path)" \
    ARGS="-w hide -e /usr/bin/bash -l \"$(tw_node_path "${SCRIPT_DIR}/pxpipe-desktop.sh")\" run" \
        powershell -NoProfile -Command '$s = (New-Object -ComObject WScript.Shell).CreateShortcut($env:LNK); $s.TargetPath = $env:TGT; $s.Arguments = $env:ARGS; $s.WindowStyle = 7; $s.Save()' >/dev/null 2>&1
    [[ -f "$lnk" ]]
}

# Backstop for when the whole watchdog tree is killed: a per-user scheduled task
# runs `run` every 5 minutes (it exits at once while a watchdog lives). No admin:
# InteractiveToken + a time trigger. schtasks /XML wants UTF-16LE with a BOM.
# ExecutionTimeLimit PT0S: the task it starts is the watchdog, never cut off.
readonly WATCH_TASK="tokenwar-pxpipe-watchdog"
schtasks_() { MSYS_NO_PATHCONV=1 MSYS2_ARG_CONV_EXCL='*' schtasks "$@"; }
watch_task_registered() { tw_is_windows && schtasks_ /Query /TN "$WATCH_TASK" >/dev/null 2>&1; }
# Quoted replacements: since bash 5.2 (patsub_replacement) a bare & in one means the match.
xml_escape() {
    local s="$1" amp='&amp;' lt='&lt;' gt='&gt;' quot='&quot;'
    s="${s//&/"$amp"}"; s="${s//</"$lt"}"; s="${s//>/"$gt"}"
    printf '%s' "${s//\"/"$quot"}"
}
install_watch_task() {
    local xml args rc
    xml="$(mktemp)"
    args="-w hide -e /usr/bin/bash -l \"$(tw_node_path "${SCRIPT_DIR}/pxpipe-desktop.sh")\" run"
    {
        printf '\xff\xfe'
        iconv -f UTF-8 -t UTF-16LE <<EOF
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo><Description>tokenwar: keeps the pxpipe desktop proxy running</Description></RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <StartBoundary>2026-01-01T00:00:00</StartBoundary>
      <Repetition><Interval>PT5M</Interval></Repetition>
      <Enabled>true</Enabled>
    </TimeTrigger>
  </Triggers>
  <Principals><Principal id="Author"><LogonType>InteractiveToken</LogonType><RunLevel>LeastPrivilege</RunLevel></Principal></Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <ExecutionTimeLimit>PT0S</ExecutionTimeLimit>
    <StartWhenAvailable>true</StartWhenAvailable>
  </Settings>
  <Actions Context="Author"><Exec><Command>$(xml_escape "$(mintty_path)")</Command><Arguments>$(xml_escape "$args")</Arguments></Exec></Actions>
</Task>
EOF
    } >"$xml"
    schtasks_ /Create /TN "$WATCH_TASK" /XML "$(cygpath -w "$xml")" /F >/dev/null 2>&1; rc=$?
    rm -f "$xml"
    return "$rc"
}

stamp() { printf '[%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >>"$LOG"; }

# The log only grows; keep its tail once it passes LOG_MAX_BYTES.
trim_log() {
    [[ -f "$LOG" ]] && (( $(wc -c <"$LOG") > LOG_MAX_BYTES )) || return 0
    # Rewrite in place, never mv: a proxy still running holds $LOG open in
    # append mode, and replacing the file would send its output to a dead copy.
    tail -n 2000 "$LOG" >"$LOG.tmp" && cat "$LOG.tmp" >"$LOG" && rm -f "$LOG.tmp"
}

watchdog_alive() { local p; p="$(cat "$WATCHDOG_PID" 2>/dev/null)" && [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; }

# The watchdog the Startup shortcut runs. It never stops on its own: when another
# instance holds the port it waits and takes over if that one dies, instead of
# exiting and leaving nobody to bring the proxy back. One watchdog at a time.
cmd_run() {
    mkdir -p "$(dirname "$LOG")"
    if watchdog_alive; then echo "watchdog already running (pid $(cat "$WATCHDOG_PID"))"; return 0; fi
    # Two launchers (Startup shortcut + scheduled task) can both pass the check
    # above. The gate is an exclusive create (noclobber, O_EXCL): atomic even where
    # mkdir is not (Docker Desktop/WSL2). A dead owner's lock is taken over.
    local lock="$WATCHDOG_PID.lock" owner
    if ! (set -C; echo $$ >"$lock") 2>/dev/null; then
        owner="$(cat "$lock" 2>/dev/null)"
        [[ -z "$owner" ]] && { sleep 1; owner="$(cat "$lock" 2>/dev/null)"; }   # owner between create and pid write
        if [[ -n "$owner" ]] && kill -0 "$owner" 2>/dev/null; then
            echo "watchdog already running (pid $owner)"; return 0
        fi
        # -r: versions before 0.3.0 locked with mkdir, so a stale lock can be a directory.
        rm -rf "$lock"
        if ! (set -C; echo $$ >"$lock") 2>/dev/null; then
            # Never exit silently: a launcher that just closes hides why no proxy runs.
            stamp "watchdog not started: cannot take lock $lock"
            echo "watchdog not started: cannot take lock $lock" >&2; return 1
        fi
    fi
    echo $$ >"$WATCHDOG_PID"
    trim_log
    stamp "watchdog started (pid $$)"
    trap 'stamp "watchdog stopped by signal"; rm -rf "$WATCHDOG_PID"; rm -f "$lock"; exit 0' TERM INT HUP
    local rc
    while :; do
        if daemon_up; then
            sleep "$WATCH_SECS"
        else
            node "$(tw_node_path "$DAEMON")" >>"$LOG" 2>&1; rc=$?
            stamp "desktop proxy exited ($rc); restarting in ${RESTART_DELAY_SECS}s"
            sleep "$RESTART_DELAY_SECS"
        fi
        [[ -n "${TW_PXPIPE_RUN_ONCE:-}" ]] && break   # tests: one pass
    done
    rm -rf "$WATCHDOG_PID"; rm -f "$lock"
}

cmd_on() {
    command -v pxpipe >/dev/null 2>&1 || { warn "pxpipe not installed — run: tokenwar upgrade, or install.sh --with-pxpipe"; return 1; }
    local ca
    ca="$(node "$(tw_node_path "$DAEMON")" --ca-path 2>/dev/null | tw_strip_cr)"
    [[ -n "$ca" ]] || { warn "could not load pxpipe's CA (is pxpipe 0.14+ installed?)"; return 1; }

    # Proxy first: wiring settings.json to a proxy that is not up would stall Claude.
    # No watchdog means nothing brings the proxy back if it dies: start one even
    # when a proxy already answers (it waits and takes over).
    if ! daemon_up || ! watchdog_alive; then
        say "Starting the desktop proxy watchdog on $PROXY_URL"
        launch_hidden
        local i
        for (( i = 0; i < START_WAIT_SECS; i++ )); do daemon_up && pxpipe_up && break; sleep 1; done
    fi
    if ! daemon_up || ! pxpipe_up; then
        warn "the proxy did not come up (see $LOG) — settings.json left unchanged"; return 1
    fi

    settings_env on "$ca" || { warn "could not update $SETTINGS — fix it (valid JSON?) and re-run: tokenwar pxpipe desktop on"; return 1; }

    if tw_is_windows; then
        if install_startup_shortcut; then
            say "Autostart at logon: $(startup_shortcut)"
        else
            warn "could not create the Startup shortcut — after a reboot, run: tokenwar pxpipe desktop on"
        fi
        if install_watch_task; then
            say "Watchdog backstop: scheduled task $WATCH_TASK (every 5 min)"
        else
            warn "could not create the scheduled task $WATCH_TASK — the proxy is restarted only at logon"
        fi
    else
        warn "no autostart off Windows — run \`tokenwar pxpipe desktop run\` under your own supervisor"
    fi

    say "Wired $SETTINGS (HTTPS_PROXY=$PROXY_URL, NODE_EXTRA_CA_CERTS=$ca, CLAUDE_CODE_TETHER_LIVE=0)"
    say "Quit the Claude desktop app from the tray and reopen it. Undo with: tokenwar pxpipe desktop off"
}

cmd_off() {
    if settings_env off; then
        say "Removed the proxy settings from $SETTINGS"
    else
        warn "could not update $SETTINGS (valid JSON?) — proxy settings left as they were"
    fi
    if task_registered; then
        rm -f "$(startup_shortcut)" && say "Removed the Startup shortcut"
    fi
    if watch_task_registered; then
        schtasks_ /Delete /TN "$WATCH_TASK" /F >/dev/null 2>&1 && say "Removed the scheduled task $WATCH_TASK"
    fi
    say "Restart the Claude desktop app. The proxy process, if running, is now unused; it stops at logoff."
}

cmd_status() {
    local ok=true
    if settings_wired; then say "settings.json: wired to $PROXY_URL"; else warn "settings.json: not wired"; ok=false; fi
    if daemon_up; then say "desktop proxy: up on $PROXY_URL"; else warn "desktop proxy: down"; ok=false; fi
    if pxpipe_up; then say "pxpipe proxy: up on :47821"; else warn "pxpipe proxy: down"; ok=false; fi
    if watchdog_alive; then say "watchdog: running (pid $(cat "$WATCHDOG_PID"))"; else warn "watchdog: not running — nothing restarts the proxy if it dies (run: tokenwar pxpipe desktop on)"; ok=false; fi
    if tw_is_windows; then
        if task_registered; then say "autostart: $(startup_shortcut)"; else warn "autostart: no Startup shortcut"; ok=false; fi
        if watch_task_registered; then say "backstop: scheduled task $WATCH_TASK (every 5 min)"; else warn "backstop: no scheduled task $WATCH_TASK"; ok=false; fi
    fi
    if settings_wired && ! daemon_up; then
        warn "Claude Code is wired to a proxy that is down — run \`tokenwar pxpipe desktop on\` (or \`off\`)"
    fi
    $ok
}

case "${1:-status}" in
    on)     cmd_on ;;
    off)    cmd_off ;;
    status) cmd_status ;;
    run)    cmd_run ;;
    *) echo "usage: tokenwar pxpipe desktop on|off|status" >&2; exit 2 ;;
esac
