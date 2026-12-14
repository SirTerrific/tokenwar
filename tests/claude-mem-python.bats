#!/usr/bin/env bats
# Tests for claude-mem-python.sh — picks a Python that starts for claude-mem's
# Chroma. uv is a stub: versions listed in $BROKEN fail to start.

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../scripts/claude-mem-python.sh"
    [ -f "$SCRIPT" ] || skip "claude-mem-python.sh not found"
    export HOME="$(mktemp -d)"
    MOCK_BIN="$(mktemp -d)"
    unset CLAUDE_CONFIG_DIR CLAUDE_MEM_PYTHON_VERSION
    mkdir -p "$HOME/.claude/plugins" "$HOME/.claude-mem"
    printf '{"plugins":{"claude-mem@thedotmack":[{}]}}\n' > "$HOME/.claude/plugins/installed_plugins.json"
    # Stub: `uv run --no-project --quiet --python <v> -- python -c ...`
    cat > "$MOCK_BIN/uv" <<'EOF'
#!/usr/bin/env bash
v=""; while (( $# )); do [[ "$1" == "--python" ]] && { v="$2"; break; }; shift; done
echo "$v" >> "$HOME/uv-calls"
case " ${BROKEN:-} " in *" $v "*) exit 2 ;; esac
exit 0
EOF
    chmod +x "$MOCK_BIN/uv"
    export TW_UV_BIN="$MOCK_BIN/uv"
}

teardown() {
    rm -rf "$HOME" "$MOCK_BIN"
}

setting() {
    local f="$HOME/.claude-mem/settings.json"
    command -v cygpath >/dev/null 2>&1 && f="$(cygpath -m "$f")"
    node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));process.stdout.write(String(s.CLAUDE_MEM_PYTHON_VERSION??"unset"))' "$f"
}

@test "working default 3.13 leaves settings untouched" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/.claude-mem/settings.json" ]
    [ "$(cat "$HOME/uv-calls")" = "3.13" ]
}

@test "broken 3.13 falls back to 3.12 and keeps other settings" {
    printf '{"CLAUDE_MEM_LOG_LEVEL":"INFO"}\n' > "$HOME/.claude-mem/settings.json"
    BROKEN="3.13" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(setting)" = "3.12" ]
    grep -q '"CLAUDE_MEM_LOG_LEVEL": "INFO"' "$HOME/.claude-mem/settings.json"
}

@test "broken 3.13 and 3.12 falls back to 3.11" {
    BROKEN="3.13 3.12" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(setting)" = "3.11" ]
}

@test "configured working version is probed, not the default" {
    printf '{"CLAUDE_MEM_PYTHON_VERSION":"3.12"}\n' > "$HOME/.claude-mem/settings.json"
    BROKEN="3.13" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ "$(setting)" = "3.12" ]
    [ "$(cat "$HOME/uv-calls")" = "3.12" ]
}

@test "nothing starts: exit 1, settings untouched" {
    BROKEN="3.13 3.12 3.11" run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [ ! -f "$HOME/.claude-mem/settings.json" ]
}

@test "skipped when claude-mem is not installed" {
    printf '{"plugins":{}}\n' > "$HOME/.claude/plugins/installed_plugins.json"
    BROKEN="3.13" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/uv-calls" ]
}

@test "skipped when the environment pins the version" {
    CLAUDE_MEM_PYTHON_VERSION=3.13 BROKEN="3.13" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/uv-calls" ]
}

@test "skipped when uv is missing" {
    TW_UV_BIN="$MOCK_BIN/no-such-uv" BROKEN="3.13" run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/.claude-mem/settings.json" ]
}
