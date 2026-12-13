#!/usr/bin/env bats
# Tests for pxpipe-desktop.sh — wiring the Claude desktop app through pxpipe.
# Nothing here starts a real proxy: pxpipe's warp modules are stubbed and the
# launcher is a mock.

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../scripts/pxpipe-desktop.sh"
    export HOME="$(mktemp -d)"
    MOCK_BIN="$(mktemp -d)"
    export ORIG_PATH="$PATH"
    export PATH="$MOCK_BIN:$PATH"
    export CALLS="$HOME/calls.log"
    export TW_PXPIPE_WAIT_SECS=2
    export SETTINGS="$HOME/.claude/settings.json"
    mkdir -p "$HOME/.claude"

    # pxpipe's warp modules, stubbed: only the CA path matters for wiring.
    local root="$HOME/pxpipe-proxy"
    mkdir -p "$root/dist/warp"
    printf 'export class CertificateAuthority { static loadOrCreate() { return { certPath: "C:/fake/warp-ca.pem" }; } }\n' > "$root/dist/warp/ca.js"
    printf 'export function createWarpHandlers() { return {}; }\n' > "$root/dist/warp/connect.js"
    printf 'export function parseRoute(s) { return s; }\n' > "$root/dist/warp/route.js"
    export TW_PXPIPE_ROOT="$(cygpath -m "$root" 2>/dev/null || printf '%s' "$root")"

    printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCK_BIN/pxpipe"
    # PowerShell's shortcut writer, mocked: logs the env it got, writes the .lnk.
    export TW_STARTUP_DIR="$HOME/Startup"
    printf '#!/usr/bin/env bash\necho "powershell LNK=$LNK TGT=$TGT ARGS=$ARGS" >> "%s"\n[[ -n "$LNK" ]] && touch "$(cygpath -u "$LNK")"\nexit 0\n' "$CALLS" > "$MOCK_BIN/powershell"
    # The launcher "starts" both proxies and the watchdog (the test's own live
    # pid stands in for it); curl answers once they are up.
    printf '#!/usr/bin/env bash\necho launched >> "%s"; touch "%s/up"; mkdir -p "%s/.pxpipe"; echo %s > "%s/.pxpipe/watchdog.pid"\n' "$CALLS" "$HOME" "$HOME" "$$" "$HOME" > "$MOCK_BIN/launcher"
    cat > "$MOCK_BIN/curl" <<EOF
#!/usr/bin/env bash
[[ -f "$HOME/up" ]] || exit 7
printf 200
EOF
    # schtasks, mocked: /Create keeps the XML, /Query answers, /Delete forgets.
    cat > "$MOCK_BIN/schtasks" <<EOF
#!/usr/bin/env bash
echo "schtasks \$*" >> "$CALLS"
case "\$1" in
    /Create) cp "\$(cygpath -u "\$5")" "$HOME/task.xml" ;;
    /Query)  [[ -f "$HOME/task.xml" ]] ;;
    /Delete) rm -f "$HOME/task.xml" ;;
esac
EOF
    chmod +x "$MOCK_BIN"/*
    export TW_PXPIPE_LAUNCHER="$MOCK_BIN/launcher"
}

teardown() {
    rm -rf "$HOME" "$MOCK_BIN"
    export PATH="$ORIG_PATH"
}

env_of() {
    FILE="$(cygpath -m "$SETTINGS" 2>/dev/null || printf '%s' "$SETTINGS")" node -e '
        const s = JSON.parse(require("fs").readFileSync(process.env.FILE, "utf8"));
        process.stdout.write(JSON.stringify(s.env || {}));'
}

@test "on: starts the proxy, then wires settings.json, keeping other settings" {
    echo '{"statusLine":{"command":"x"},"env":{"FOO":"1"}}' > "$SETTINGS"
    run bash "$SCRIPT" on
    [ "$status" -eq 0 ]
    grep -qx launched "$CALLS"
    [ "$(env_of)" = '{"FOO":"1","HTTPS_PROXY":"http://127.0.0.1:47822","NO_PROXY":"localhost,127.0.0.1,::1","NODE_EXTRA_CA_CERTS":"C:/fake/warp-ca.pem","CLAUDE_CODE_TETHER_LIVE":"0"}' ]
    grep -q '"statusLine"' "$SETTINGS"
    [ -f "$SETTINGS.tokenwar-pxpipe.bak" ]
}

@test "on: never wires settings.json to a proxy that did not start" {
    printf '#!/usr/bin/env bash\necho launched >> "%s"\n' "$CALLS" > "$MOCK_BIN/launcher"
    echo '{"env":{"FOO":"1"}}' > "$SETTINGS"
    run bash "$SCRIPT" on
    [ "$status" -eq 1 ]
    [[ "$output" == *"settings.json left unchanged"* ]]
    [ "$(env_of)" = '{"FOO":"1"}' ]
}

@test "on: autostarts via a Startup shortcut on Windows; off removes it" {
    case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) ;; *) skip "Windows Startup folder" ;; esac
    run bash "$SCRIPT" on
    [ "$status" -eq 0 ]
    [ -f "$HOME/Startup/tokenwar-pxpipe-desktop.lnk" ]
    grep -q 'powershell LNK=.*tokenwar-pxpipe-desktop.lnk TGT=.*mintty.exe ARGS=-w hide -e /usr/bin/bash -l ".*pxpipe-desktop.sh" run' "$CALLS"
    grep -q 'schtasks /Create /TN tokenwar-pxpipe-watchdog /XML .* /F' "$CALLS"
    local xml; xml="$(iconv -f UTF-16 -t UTF-8 "$HOME/task.xml")"
    [[ "$xml" == *"<Interval>PT5M</Interval>"* ]]
    [[ "$xml" == *"<LogonType>InteractiveToken</LogonType>"* ]]
    [[ "$xml" == *"<ExecutionTimeLimit>PT0S</ExecutionTimeLimit>"* ]]
    [[ "$xml" == *'<Command>'*'mintty.exe</Command>'* ]]
    [[ "$xml" == *'<Arguments>-w hide -e /usr/bin/bash -l &quot;'*'pxpipe-desktop.sh&quot; run</Arguments>'* ]]
    run bash "$SCRIPT" status
    [ "$status" -eq 0 ]
    [[ "$output" == *"backstop: scheduled task tokenwar-pxpipe-watchdog"* ]]
    run bash "$SCRIPT" off
    [ ! -e "$HOME/Startup/tokenwar-pxpipe-desktop.lnk" ]
    [ ! -f "$HOME/task.xml" ]
    grep -q 'schtasks /Delete /TN tokenwar-pxpipe-watchdog /F' "$CALLS"
}

@test "off: removes only our keys, and leaves a foreign proxy alone" {
    touch "$HOME/up"
    bash "$SCRIPT" on >/dev/null 2>&1
    run bash "$SCRIPT" off
    [ "$status" -eq 0 ]
    [ "$(env_of)" = '{}' ]
    # A corporate HTTPS_PROXY is not ours to remove.
    echo '{"env":{"HTTPS_PROXY":"http://corp:3128","NO_PROXY":".corp"}}' > "$SETTINGS"
    run bash "$SCRIPT" off
    [ "$(env_of)" = '{"HTTPS_PROXY":"http://corp:3128","NO_PROXY":".corp"}' ]
}

@test "on then off puts back the proxy settings the user already had" {
    echo '{"env":{"NO_PROXY":"corp.local","NODE_EXTRA_CA_CERTS":"C:/corp-ca.pem","FOO":"1"}}' > "$SETTINGS"
    run bash "$SCRIPT" on
    [ "$status" -eq 0 ]
    run bash "$SCRIPT" off
    [ "$status" -eq 0 ]
    [ "$(env_of)" = '{"FOO":"1","NO_PROXY":"corp.local","NODE_EXTRA_CA_CERTS":"C:/corp-ca.pem"}' ]
    [ ! -e "$SETTINGS.tokenwar-pxpipe.prev" ]
}

@test "on keeps a CLAUDE_CODE_TETHER_LIVE the user set; off puts it back" {
    echo '{"env":{"CLAUDE_CODE_TETHER_LIVE":"1"}}' > "$SETTINGS"
    run bash "$SCRIPT" on
    [ "$status" -eq 0 ]
    [[ "$(env_of)" == *'"CLAUDE_CODE_TETHER_LIVE":"1"'* ]]
    run bash "$SCRIPT" off
    [ "$(env_of)" = '{"CLAUDE_CODE_TETHER_LIVE":"1"}' ]
}

@test "re-running on over an older wiring adds CLAUDE_CODE_TETHER_LIVE; off removes it" {
    echo '{"env":{"HTTPS_PROXY":"http://127.0.0.1:47822","NO_PROXY":"x","NODE_EXTRA_CA_CERTS":"C:/old.pem"}}' > "$SETTINGS"
    run bash "$SCRIPT" on
    [ "$status" -eq 0 ]
    [[ "$(env_of)" == *'"CLAUDE_CODE_TETHER_LIVE":"0"'* ]]
    run bash "$SCRIPT" off
    [ "$(env_of)" = '{}' ]
}

@test "on fails and says so when settings.json is not valid JSON" {
    printf '{"env":{"FOO":"1",}}\n' > "$SETTINGS"
    run bash "$SCRIPT" on
    [ "$status" -eq 1 ]
    [[ "$output" == *"could not update"* ]]
    [[ "$output" != *"Wired"* ]]
    [ "$(cat "$SETTINGS")" = '{"env":{"FOO":"1",}}' ]
    # No autostart for a proxy that settings.json does not point at.
    [ ! -e "$HOME/Startup/tokenwar-pxpipe-desktop.lnk" ]
}

@test "off does not claim success when settings.json is not valid JSON" {
    printf '{"env":{"FOO":"1",}}\n' > "$SETTINGS"
    run bash "$SCRIPT" off
    [[ "$output" == *"could not update"* ]]
    [[ "$output" != *"Removed the proxy settings"* ]]
}

@test "status flags settings wired to a proxy that is down" {
    touch "$HOME/up"
    bash "$SCRIPT" on >/dev/null 2>&1
    rm -f "$HOME/up"
    run bash "$SCRIPT" status
    [ "$status" -ne 0 ]
    [[ "$output" == *"wired to a proxy that is down"* ]]
}

@test "tokenwar pxpipe desktop dispatches to the script" {
    run bash "$BATS_TEST_DIRNAME/../scripts/tokenwar.sh" pxpipe desktop bogus
    [ "$status" -eq 2 ]
    [[ "$output" == *"usage: tokenwar pxpipe desktop on|off|status"* ]]
}

@test "run: restarts a dead proxy and logs its exit code" {
    printf '#!/usr/bin/env bash\necho node-ran >> "%s"; exit 3\n' "$CALLS" > "$MOCK_BIN/node"
    chmod +x "$MOCK_BIN/node"
    TW_PXPIPE_RUN_ONCE=1 run bash "$SCRIPT" run
    [ "$status" -eq 0 ]
    grep -qx node-ran "$CALLS"
    grep -q 'desktop proxy exited (3)' "$HOME/.pxpipe/desktop.log"
    [ ! -f "$HOME/.pxpipe/watchdog.pid" ]
}

@test "run: waits without restarting while a proxy answers" {
    touch "$HOME/up"
    printf '#!/usr/bin/env bash\necho node-ran >> "%s"\n' "$CALLS" > "$MOCK_BIN/node"
    chmod +x "$MOCK_BIN/node"
    TW_PXPIPE_RUN_ONCE=1 TW_PXPIPE_WATCH_SECS=0 run bash "$SCRIPT" run
    [ "$status" -eq 0 ]
    ! grep -q node-ran "$CALLS" 2>/dev/null
}

@test "run: a second watchdog exits at once" {
    mkdir -p "$HOME/.pxpipe"
    sleep 30 & local pid=$!
    echo "$pid" > "$HOME/.pxpipe/watchdog.pid"
    run bash "$SCRIPT" run
    kill "$pid" 2>/dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"watchdog already running (pid $pid)"* ]]
}

@test "run: two simultaneous watchdogs leave exactly one" {
    touch "$HOME/up"
    export TW_PXPIPE_WATCH_SECS=1
    local a b
    # Kill both even when an assertion fails: a leaked watchdog keeps bats from exiting.
    trap 'kill "$a" "$b" 2>/dev/null; wait 2>/dev/null; true' EXIT
    bash "$SCRIPT" run >/dev/null 2>&1 & a=$!
    bash "$SCRIPT" run >/dev/null 2>&1 & b=$!
    sleep 3
    local alive=0
    kill -0 "$a" 2>/dev/null && alive=$((alive + 1))
    kill -0 "$b" 2>/dev/null && alive=$((alive + 1))
    kill "$a" "$b" 2>/dev/null
    wait 2>/dev/null
    [ "$alive" -eq 1 ]
    [ "$(grep -c "watchdog started" "$HOME/.pxpipe/desktop.log")" -eq 1 ]
}

@test "run: takes over a stale directory lock left by a pre-0.3.0 watchdog" {
    touch "$HOME/up"
    mkdir -p "$HOME/.pxpipe/watchdog.pid.lock"
    echo 999999 > "$HOME/.pxpipe/watchdog.pid"
    TW_PXPIPE_RUN_ONCE=1 TW_PXPIPE_WATCH_SECS=0 run bash "$SCRIPT" run
    [ "$status" -eq 0 ]
    grep -q 'watchdog started' "$HOME/.pxpipe/desktop.log"
    [ ! -e "$HOME/.pxpipe/watchdog.pid.lock" ]
}

@test "run: takes over a lock whose owner is dead" {
    touch "$HOME/up"
    mkdir -p "$HOME/.pxpipe"
    echo 999999 > "$HOME/.pxpipe/watchdog.pid.lock"
    TW_PXPIPE_RUN_ONCE=1 TW_PXPIPE_WATCH_SECS=0 run bash "$SCRIPT" run
    [ "$status" -eq 0 ]
    grep -q 'watchdog started' "$HOME/.pxpipe/desktop.log"
    [ ! -e "$HOME/.pxpipe/watchdog.pid.lock" ]
}

@test "run: trims a log past 1 MB to its tail" {
    touch "$HOME/up"
    mkdir -p "$HOME/.pxpipe"
    yes 'old log line padding padding padding padding' | head -n 30000 > "$HOME/.pxpipe/desktop.log"
    TW_PXPIPE_RUN_ONCE=1 TW_PXPIPE_WATCH_SECS=0 run bash "$SCRIPT" run
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$HOME/.pxpipe/desktop.log")" -le 2001 ]
    grep -q 'watchdog started' "$HOME/.pxpipe/desktop.log"
}

@test "run: trimming keeps the log file a running proxy has open" {
    touch "$HOME/up"
    mkdir -p "$HOME/.pxpipe"
    yes 'old log line padding padding padding padding' | head -n 30000 > "$HOME/.pxpipe/desktop.log"
    # Stand-in for the proxy: holds the log open in append mode across the trim.
    exec 7>>"$HOME/.pxpipe/desktop.log"
    TW_PXPIPE_RUN_ONCE=1 TW_PXPIPE_WATCH_SECS=0 run bash "$SCRIPT" run
    echo 'written-after-trim' >&7
    exec 7>&-
    [ "$status" -eq 0 ]
    [ "$(wc -l < "$HOME/.pxpipe/desktop.log")" -le 2002 ]
    grep -qx 'written-after-trim' "$HOME/.pxpipe/desktop.log"
}

@test "status flags a missing watchdog" {
    touch "$HOME/up"
    run bash "$SCRIPT" status
    [[ "$output" == *"watchdog: not running"* ]]
}
