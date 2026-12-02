#!/usr/bin/env bats
# Tests for install.sh --with-plugins — verifies the opt-in plugin install path
# and the anti-clobber re-enable. Mocks `git` (no-op) and `claude` (records args).

# Mirrors tw_is_windows in scripts/lib/osdetect.sh; the tests cannot source it
# because install.sh is exercised as the standalone curl-piped script it is.
is_windows() {
    [[ "${OS:-}" == "Windows_NT" ]] && return 0
    case "$(uname -s 2>/dev/null)" in
        MINGW*|MSYS*|CYGWIN*) return 0 ;;
    esac
    return 1
}

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../install.sh"
    [ -f "$SCRIPT" ] || skip "install.sh not found"

    MOCK_BIN="$(mktemp -d)"
    export ORIG_PATH="$PATH"
    export PATH="$MOCK_BIN:$PATH"          # keeps real node; shadows git + claude
    export HOME="$(mktemp -d)"
    export CLAUDE_LOG="$HOME/claude-calls.log"
    export NPM_LOG="$HOME/npm-calls.log"

    # Fake existing checkout so install.sh takes the `git pull` path (no clone).
    export TOKENWAR_DIR="$HOME/.claude/skills/tokenwar"
    mkdir -p "$TOKENWAR_DIR/.git" "$TOKENWAR_DIR/scripts"
    printf '#!/usr/bin/env bash\n' > "$TOKENWAR_DIR/scripts/dummy.sh"

    printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCK_BIN/git"
    chmod +x "$MOCK_BIN/git"

    # Mock rtk (records args) so tests never touch the real rtk / real settings.
    export RTK_LOG="$HOME/rtk-calls.log"
    cat > "$MOCK_BIN/rtk" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$RTK_LOG"
[[ "\$1" == "--version" ]] && echo "rtk 0.0.0-test"
exit 0
EOF
    chmod +x "$MOCK_BIN/rtk"

    # Mock graphify (records args). Present by default so every test that is NOT
    # about graphify takes the "already installed — skipping" short-circuit
    # instead of reaching a real uv/pipx/pip on the runner.
    export GRAPHIFY_LOG="$HOME/graphify-calls.log"
    cat > "$MOCK_BIN/graphify" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$GRAPHIFY_LOG"
[[ "\$1" == "--version" ]] && echo "graphify 0.0.0-test"
exit 0
EOF
    chmod +x "$MOCK_BIN/graphify"

    export OPENWIKI_LOG="$HOME/openwiki-calls.log"
    cat > "$MOCK_BIN/openwiki" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$OPENWIKI_LOG"
[[ "\$1" == "--version" ]] && echo "openwiki 0.5.1-test"
exit 0
EOF
    chmod +x "$MOCK_BIN/openwiki"
}

# Write a fake rtk binary at $1 that records its args to $RTK_LOG.
make_fake_rtk() {
    cat > "$1" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$RTK_LOG"
[[ "\$1" == "--version" ]] && echo "rtk 9.9.9"
exit 0
EOF
    chmod +x "$1"
}

teardown() {
    rm -rf "$MOCK_BIN" "$HOME"
    export PATH="$ORIG_PATH"
}

# Default claude mock: records every invocation, returns an empty plugin list.
mock_claude_empty() {
    cat > "$MOCK_BIN/claude" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$CLAUDE_LOG"
if [[ "\$1 \$2 \$3" == "plugin list --json" ]]; then echo '[]'; fi
exit 0
EOF
    chmod +x "$MOCK_BIN/claude"
}

@test "--with-plugins installs+enables the 4 plugins incl. ponytail" {
    mock_claude_empty
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    grep -q "plugin marketplace add DietrichGebert/ponytail" "$CLAUDE_LOG"
    grep -q "plugin install ponytail@ponytail" "$CLAUDE_LOG"
    grep -q "plugin enable ponytail@ponytail" "$CLAUDE_LOG"
    grep -q "plugin install context-mode@context-mode" "$CLAUDE_LOG"
}

@test "bare install (no flag) never touches plugins - opt-in only" {
    mock_claude_empty
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$CLAUDE_LOG" ] || ! grep -q "plugin install" "$CLAUDE_LOG"
}

@test "bare install wires codex gemini kimi and opencode launch wrappers" {
    mock_claude_empty
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q "codex()" "$HOME/.bashrc"
    grep -q "gemini()" "$HOME/.bashrc"
    grep -q "kimi()" "$HOME/.bashrc"
    grep -q "opencode()" "$HOME/.bashrc"
}

@test "shell-integration block routes claude through pxpipe-claude.sh" {
    mock_claude_empty
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -q 'claude() { command bash "$HOME/.claude/skills/tokenwar/scripts/pxpipe-claude.sh" "$@"; }' "$HOME/.bashrc"
}

@test "shell-integration block exports ~/.local/bin on PATH" {
    mock_claude_empty
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    # ~/.local/bin is where --with-rtk and --with-pxpipe drop binaries; on macOS
    # it is not on PATH by default, so the block must export it.
    grep -q "export PATH=" "$HOME/.bashrc"
    grep -q '\.local/bin' "$HOME/.bashrc"
}

@test "wire_rtk_hook uses the non-interactive --auto-patch --hook-only form" {
    mock_claude_empty
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    # Must NOT use the interactive bare `init -g` (blocks waiting for input).
    ! grep -qx "init -g" "$RTK_LOG"
    grep -q "init -g --auto-patch --hook-only" "$RTK_LOG"
}

@test "--with-plugins re-enables a plugin clobbered by the first enable" {
    # Stateful mock: extern@mp is enabled until one of OUR plugins is enabled,
    # which flips it to disabled (the documented enable-clobber). install.sh must
    # detect the flip and re-enable extern@mp.
    cat > "$MOCK_BIN/claude" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$CLAUDE_LOG"
STATE="$HOME/.clobber-state"
if [[ "\$1 \$2 \$3" == "plugin list --json" ]]; then
    if [[ -f "\$STATE" ]]; then echo '[{"id":"extern@mp","enabled":false}]';
    else echo '[{"id":"extern@mp","enabled":true}]'; fi
    exit 0
fi
if [[ "\$1" == "plugin" && "\$2" == "enable" && "\$3" != "extern@mp" ]]; then : > "\$STATE"; fi
exit 0
EOF
    chmod +x "$MOCK_BIN/claude"

    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    grep -q "plugin enable extern@mp" "$CLAUDE_LOG"
    [[ "$output" == *"re-enabling extern@mp"* ]]
}

@test "--with-plugins wires the rtk hook when the rtk binary is present" {
    mock_claude_empty
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    grep -q "init -g" "$RTK_LOG"
}

@test "--with-plugins installs the rtk opencode plugin when opencode is present" {
    mock_claude_empty
    printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCK_BIN/opencode"  # opencode on PATH
    chmod +x "$MOCK_BIN/opencode"
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    grep -q "init -g --opencode" "$RTK_LOG"
}

@test "--with-plugins skips the rtk opencode plugin when opencode is absent" {
    mock_claude_empty
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"  # keep node reachable (rtk mock already in MOCK_BIN)
    PATH="$MOCK_BIN:/usr/bin:/bin"                # excludes ~/.bun/bin → opencode not found
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    grep -q "init -g" "$RTK_LOG"
    ! grep -q -- "--opencode" "$RTK_LOG"
}

@test "--with-plugins warns + skips the hook when the rtk binary is absent" {
    mock_claude_empty
    rm -f "$MOCK_BIN/rtk"                       # drop our mock
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node" # keep node reachable
    PATH="$MOCK_BIN:/usr/bin:/bin"              # excludes ~/.cargo/bin → real rtk not found
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    [[ "$output" == *"rtk binary not found"* ]]
    [ ! -f "$RTK_LOG" ]
}

@test "--with-rtk installs rtk through the checkout's rtk-update.sh when absent" {
    rm -f "$MOCK_BIN/rtk"                          # rtk not yet installed
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    PATH="$MOCK_BIN:/usr/bin:/bin"                 # excludes ~/.cargo/bin → real rtk hidden
    make_fake_rtk "$HOME/fake-rtk"
    # Stub rtk-update.sh (tested on its own in rtk-update.bats): drops the
    # binary into ~/.local/bin, as the real one does.
    cat > "$TOKENWAR_DIR/scripts/rtk-update.sh" <<EOF
#!/usr/bin/env bash
echo called >> "$HOME/rtk-update.log"
mkdir -p "$HOME/.local/bin"
cp "$HOME/fake-rtk" "$HOME/.local/bin/rtk"
EOF

    run bash "$SCRIPT" --with-rtk
    [ "$status" -eq 0 ]
    [ -f "$HOME/rtk-update.log" ]                    # went through the shared script
    [ -x "$HOME/.local/bin/rtk" ]                    # binary landed
    grep -q "init -g" "$RTK_LOG"                     # hook wired afterwards
}

@test "--with-rtk warns instead of failing when rtk-update.sh is missing" {
    rm -f "$MOCK_BIN/rtk"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-rtk
    [ "$status" -eq 0 ]
    [[ "$output" == *"RTK installer script not found"* ]]
}

@test "--with-rtk skips install when rtk already present, still wires the hook" {
    mock_claude_empty
    run bash "$SCRIPT" --with-rtk
    [ "$status" -eq 0 ]
    [[ "$output" == *"already installed"* ]]
    grep -q "init -g" "$RTK_LOG"
}

@test "--with-pxpipe installs the latest pxpipe-proxy package when absent" {
    mock_claude_empty
    rm -f "$MOCK_BIN/pxpipe"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "config get prefix" ]]; then
    echo "$HOME/.local"
    exit 0
fi
echo "\$*" >> "$NPM_LOG"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/pxpipe" <<'PXPIPE'
#!/usr/bin/env bash
[[ "$1" == "--version" ]] && echo "0.10.0"
PXPIPE
chmod +x "$HOME/.local/bin/pxpipe"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-pxpipe
    [ "$status" -eq 0 ]
    grep -q "install -g pxpipe-proxy@latest" "$NPM_LOG"
    [ -x "$HOME/.local/bin/pxpipe" ]
    # Regression: when npm prefix == USER_LOCAL_BIN, must NOT create a self-referential
    # symlink (pxpipe -> pxpipe) which breaks `command -v pxpipe` / `[ -x ]` checks.
    [[ ! -L "$HOME/.local/bin/pxpipe" || "$(readlink "$HOME/.local/bin/pxpipe")" != "$HOME/.local/bin/pxpipe" ]]
}

@test "install exits non-zero and explains the user prefix when npm hits EACCES" {
    mock_claude_empty
    rm -f "$MOCK_BIN/pxpipe"
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "config get prefix" ]]; then echo /usr; exit 0; fi
echo "npm error code EACCES" >&2
exit 243
EOF
    chmod +x "$MOCK_BIN/npm"
    printf '#!/bin/sh
exec "%s" "$@"
' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-pxpipe
    [ "$status" -eq 1 ]
    [[ "$output" == *"pxpipe install failed"* ]]
    [[ "$output" == *"npm config set prefix ~/.npm-global"* ]]
    [[ "$output" == *"these requested tools are NOT"* ]]
    # tokenwar itself still got wired
    grep -q "tokenwar" "$HOME/.bashrc"
}

@test "a failed OpenWiki install does not blame the Node version when npm hit EACCES" {
    mock_claude_empty
    rm -f "$MOCK_BIN/openwiki"
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "config get prefix" ]]; then echo /usr; exit 0; fi
echo "EACCES: permission denied" >&2
exit 243
EOF
    chmod +x "$MOCK_BIN/npm"
    printf '#!/bin/sh
exec "%s" "$@"
' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-openwiki
    [ "$status" -eq 1 ]
    [[ "$output" == *"OpenWiki install failed"* ]]
    [[ "$output" == *"global prefix"* ]]
    [[ "$output" != *"Node.js 22+ is required; see"* ]]
}

@test "a skipped prerequisite (no claude CLI) is listed but keeps exit 0" {
    printf '#!/bin/sh
exec "%s" "$@"
' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    [[ "$output" == *"Skipped (prerequisite missing"* ]]
}

@test "--with-pxpipe links pxpipe into ~/.local/bin when npm prefix differs" {
    # Regression for the same-file guard: when npm's prefix is NOT ~/.local
    # (the common case — Homebrew, a custom npm prefix…), pxpipe lands in npm's
    # bin directory and MUST be placed into ~/.local/bin. A guard that `cd`s onto
    # the file path yields "" == "" for both sides and wrongly skips the step,
    # leaving pxpipe unreachable. This test fails in that case.
    #
    # The two platforms differ in both halves of the operation:
    #   - npm's global bin is <prefix>/bin on POSIX, but <prefix> itself on Windows.
    #   - MSYS turns `ln -s` into a silent file copy unless Developer Mode or
    #     MSYS=winsymlinks:nativestrict is set, so install.sh copies there on
    #     purpose rather than claiming a link it did not make.
    mock_claude_empty
    rm -f "$MOCK_BIN/pxpipe"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    local npm_prefix="$HOME/.npm-global"
    local npm_bindir="$npm_prefix/bin"
    if is_windows; then npm_bindir="$npm_prefix"; fi
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "config get prefix" ]]; then
    echo "$npm_prefix"
    exit 0
fi
echo "\$*" >> "$NPM_LOG"
mkdir -p "$npm_bindir"
cat > "$npm_bindir/pxpipe" <<'PXPIPE'
#!/usr/bin/env bash
[[ "\$1" == "--version" ]] && echo "0.10.0"
PXPIPE
chmod +x "$npm_bindir/pxpipe"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-pxpipe
    [ "$status" -eq 0 ]
    grep -q "install -g pxpipe-proxy@latest" "$NPM_LOG"
    [ -x "$HOME/.local/bin/pxpipe" ]
    if is_windows; then
        # A real copy, not a link that MSYS would have faked.
        [ ! -L "$HOME/.local/bin/pxpipe" ]
        cmp -s "$HOME/.local/bin/pxpipe" "$npm_bindir/pxpipe"
    else
        [ -L "$HOME/.local/bin/pxpipe" ]
        [ "$(readlink "$HOME/.local/bin/pxpipe")" == "$npm_bindir/pxpipe" ]
    fi
}

@test "--all installs plugins AND handles rtk and pxpipe" {
    mock_claude_empty
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "config get prefix" ]]; then
    echo "$HOME/.local"
    exit 0
fi
echo "\$*" >> "$NPM_LOG"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --all
    [ "$status" -eq 0 ]
    grep -q "plugin install ponytail@ponytail" "$CLAUDE_LOG"
    grep -q "init -g" "$RTK_LOG"
    grep -q "install -g pxpipe-proxy@latest" "$NPM_LOG"
}

@test "statusLine command is spawnable by the host Claude Code" {
    # Claude Code runs this command itself, outside any Git Bash session. On
    # Windows a bare `bash` may not resolve and `~` is not expanded by the
    # caller, so the command must name a bash.exe by full Windows path.
    mock_claude_empty
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    local cmd
    cmd="$(node -e 'const c=JSON.parse(require("fs").readFileSync(0,"utf8"));process.stdout.write((c.statusLine||{}).command||"")' < "$HOME/.claude/settings.json")"
    [[ "$cmd" == *"tokenwar-statusline.sh"* ]]
    if is_windows; then
        [[ "$cmd" == *"bash.exe"* ]]
        # Quoted, because the Git install path contains a space.
        [[ "$cmd" == '"'* ]]
    else
        [ "$cmd" = "bash ~/.claude/skills/tokenwar/scripts/tokenwar-statusline.sh" ]
    fi
}

@test "--with-graphify installs via uv tool and registers the skill when absent" {
    mock_claude_empty
    rm -f "$MOCK_BIN/graphify"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    export UV_LOG="$HOME/uv-calls.log"
    cat > "$MOCK_BIN/uv" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$UV_LOG"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/graphify" <<'GRAPHIFY'
#!/usr/bin/env bash
echo "\$*" >> "$GRAPHIFY_LOG"
[[ "\$1" == "--version" ]] && echo "graphify 0.9.53"
exit 0
GRAPHIFY
chmod +x "$HOME/.local/bin/graphify"
exit 0
EOF
    chmod +x "$MOCK_BIN/uv"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-graphify
    [ "$status" -eq 0 ]
    grep -qx "tool install graphifyy" "$UV_LOG"
    # The CLI alone is half the tool — the skill has to be registered too.
    grep -qx "install" "$GRAPHIFY_LOG"
    [ -x "$HOME/.local/bin/graphify" ]
}

@test "--with-graphify skips the install when graphify is already present" {
    mock_claude_empty
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    export UV_LOG="$HOME/uv-calls.log"
    cat > "$MOCK_BIN/uv" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$UV_LOG"
exit 0
EOF
    chmod +x "$MOCK_BIN/uv"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-graphify
    [ "$status" -eq 0 ]
    [[ "$output" == *"graphify already installed"* ]]
    [ ! -s "${UV_LOG:-/dev/null}" ]
}

@test "--all also covers graphify" {
    mock_claude_empty
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2 \$3" == "config get prefix" ]]; then
    echo "$HOME/.local"
    exit 0
fi
echo "\$*" >> "$NPM_LOG"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --all
    [ "$status" -eq 0 ]
    grep -qx "install" "$GRAPHIFY_LOG"
}

@test "--with-openwiki installs the latest CLI without initializing a repository" {
    mock_claude_empty
    rm -f "$MOCK_BIN/openwiki"
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$NPM_LOG"
mkdir -p "$HOME/.local/bin"
cat > "$HOME/.local/bin/openwiki" <<'OPENWIKI'
#!/usr/bin/env bash
[[ "\$1" == "--version" ]] && echo "openwiki 0.5.1"
OPENWIKI
chmod +x "$HOME/.local/bin/openwiki"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-openwiki
    [ "$status" -eq 0 ]
    grep -qx "install -g openwiki@latest" "$NPM_LOG"
    [ ! -s "$OPENWIKI_LOG" ]
    [[ "$output" == *"openwiki --init"* ]]
}

@test "--all includes OpenWiki" {
    mock_claude_empty
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$NPM_LOG"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    rm -f "$MOCK_BIN/openwiki"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --all
    [ "$status" -eq 0 ]
    grep -q "install -g openwiki@latest" "$NPM_LOG"
}

@test "--with-copilot delegates to scripts/copilot.sh rather than re-implementing it" {
    # One implementation of the wiring, shared with `tokenwar copilot wire`.
    # If install.sh ever grows its own copy, this test stops seeing the call.
    mock_claude_empty
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    export COPILOT_WIRE_LOG="$HOME/copilot-wire.log"
    cat > "$TOKENWAR_DIR/scripts/copilot.sh" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$COPILOT_WIRE_LOG"
exit 0
EOF
    chmod +x "$TOKENWAR_DIR/scripts/copilot.sh"
    printf '#!/usr/bin/env bash\nexit 0\n' > "$MOCK_BIN/copilot"
    chmod +x "$MOCK_BIN/copilot"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-copilot
    [ "$status" -eq 0 ]
    grep -qx "wire --yes" "$COPILOT_WIRE_LOG"
}

@test "--with-copilot warns and skips when the Copilot CLI is absent" {
    mock_claude_empty
    printf '#!/bin/sh\nexec "%s" "$@"\n' "$(command -v node)" > "$MOCK_BIN/node" && chmod +x "$MOCK_BIN/node"
    rm -f "$MOCK_BIN/copilot"
    PATH="$MOCK_BIN:/usr/bin:/bin"
    run bash "$SCRIPT" --with-copilot
    [ "$status" -eq 0 ]
    [[ "$output" == *"Copilot CLI not found"* ]]
}

@test "--with-plugins writes the context-mode routing block into CLAUDE.md once" {
    mock_claude_empty
    mkdir -p "$HOME/.claude"
    printf '%s\n' '# my own rules' 'keep me' > "$HOME/.claude/CLAUDE.md"
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    local md="$HOME/.claude/CLAUDE.md"
    # Re-running replaces the block, never duplicates it — and never touches
    # the user's own lines.
    [ "$(grep -c 'tokenwar context-mode routing >>>' "$md")" -eq 1 ]
    grep -q 'ctx_execute' "$md"
    grep -qx 'keep me' "$md"
}

@test "bare install leaves CLAUDE.md alone" {
    mock_claude_empty
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ ! -f "$HOME/.claude/CLAUDE.md" ] || ! grep -q 'tokenwar context-mode routing' "$HOME/.claude/CLAUDE.md"
}

@test "uninstall.sh removes the routing block and keeps the user's CLAUDE.md lines" {
    mock_claude_empty
    mkdir -p "$HOME/.claude"
    printf '%s\n' '# my own rules' 'keep me' > "$HOME/.claude/CLAUDE.md"
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    grep -q 'tokenwar context-mode routing' "$HOME/.claude/CLAUDE.md"
    run bash "$BATS_TEST_DIRNAME/../uninstall.sh"
    [ "$status" -eq 0 ]
    # `run` + status, not a bare `! grep`: bats does not fail a test on a
    # negated command unless it is the last line.
    run grep -cE 'ctx_execute|tokenwar context-mode routing' "$HOME/.claude/CLAUDE.md"
    [ "$output" = "0" ]
    grep -qx 'keep me' "$HOME/.claude/CLAUDE.md"
}

@test "unknown argument exits non-zero" {
    mock_claude_empty
    run bash "$SCRIPT" --bogus
    [ "$status" -ne 0 ]
}

@test "an unparseable settings.json is left untouched, install carries on" {
    mock_claude_empty
    mkdir -p "$HOME/.claude"
    printf '{\n  "hooks": {"PreToolUse": []},\n}\n' > "$HOME/.claude/settings.json"
    cp "$HOME/.claude/settings.json" "$HOME/before.json"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"not valid JSON"* ]]
    cmp -s "$HOME/before.json" "$HOME/.claude/settings.json"
}

@test "uninstall.sh unwires the pxpipe desktop proxy before deleting its script" {
    mock_claude_empty
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    # The fake checkout has no scripts: give it the real pxpipe-desktop.sh.
    cp "$BATS_TEST_DIRNAME/../scripts/pxpipe-desktop.sh" "$TOKENWAR_DIR/scripts/"
    mkdir -p "$TOKENWAR_DIR/scripts/lib"
    cp "$BATS_TEST_DIRNAME/../scripts/lib/osdetect.sh" "$TOKENWAR_DIR/scripts/lib/"
    export TW_STARTUP_DIR="$HOME/startup"; mkdir -p "$TW_STARTUP_DIR"
    # `off` deletes the scheduled task: never let it reach the real one on the host.
    printf '#!/usr/bin/env bash\necho "schtasks $*" >> "%s/schtasks.calls"\nexit 0\n' "$HOME" > "$MOCK_BIN/schtasks"
    chmod +x "$MOCK_BIN/schtasks"
    node -e '
        const fs = require("fs"), f = process.argv[1];
        const s = JSON.parse(fs.readFileSync(f, "utf8"));
        s.env = { HTTPS_PROXY: "http://127.0.0.1:47822", NO_PROXY: "localhost", NODE_EXTRA_CA_CERTS: "/x/ca.pem", KEEP: "1" };
        fs.writeFileSync(f, JSON.stringify(s));
    ' "$(cygpath -m "$HOME/.claude/settings.json" 2>/dev/null || echo "$HOME/.claude/settings.json")"
    run bash "$BATS_TEST_DIRNAME/../uninstall.sh"
    [ "$status" -eq 0 ]
    run grep -c 'HTTPS_PROXY' "$HOME/.claude/settings.json"
    [ "$output" = "0" ]
    grep -q '"KEEP"' "$HOME/.claude/settings.json"
    if [[ "$(uname -s)" == MINGW* || "$(uname -s)" == MSYS* ]]; then
        grep -q 'schtasks /Query /TN tokenwar-pxpipe-watchdog' "$HOME/schtasks.calls"
    fi
}

@test "a CLAUDE.md block with BEGIN but no END is left untouched, not truncated" {
    mock_claude_empty
    mkdir -p "$HOME/.claude"
    printf '%s\n' '# mine' '<!-- >>> tokenwar context-mode routing >>> -->' 'user text after' > "$HOME/.claude/CLAUDE.md"
    cp "$HOME/.claude/CLAUDE.md" "$HOME/before.md"
    run bash "$SCRIPT" --with-plugins
    [[ "$output" == *"no END marker"* ]]
    cmp -s "$HOME/before.md" "$HOME/.claude/CLAUDE.md"
    run bash "$BATS_TEST_DIRNAME/../uninstall.sh"
    cmp -s "$HOME/before.md" "$HOME/.claude/CLAUDE.md"
    # A broken block is a warning, not a stop: uninstall still finishes.
    [ "$status" -eq 0 ]
    [ ! -d "$TOKENWAR_DIR" ]
}

@test "a .bashrc block with BEGIN but no END is not truncated by install" {
    mock_claude_empty
    printf '%s\n' '# my aliases' '# >>> tokenwar shell integration >>>' 'alias ll="ls -l"' > "$HOME/.bashrc"
    rm -f "$HOME/.zshrc"
    cp "$HOME/.bashrc" "$HOME/before.rc"
    run bash "$SCRIPT"
    [[ "$output" == *"no END marker"* ]]
    cmp -s "$HOME/before.rc" "$HOME/.bashrc"
}

@test "uninstall.sh keeps a symlinked .bashrc a symlink" {
    is_windows && skip "symlinks need privileges on Windows"
    mock_claude_empty
    mkdir -p "$HOME/dotfiles"
    printf '%s\n' '# my bashrc' > "$HOME/dotfiles/bashrc"
    ln -s "$HOME/dotfiles/bashrc" "$HOME/.bashrc"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [ -L "$HOME/.bashrc" ]
    grep -q 'tokenwar shell integration' "$HOME/dotfiles/bashrc"
    run bash "$BATS_TEST_DIRNAME/../uninstall.sh"
    [ -L "$HOME/.bashrc" ]
    grep -qx '# my bashrc' "$HOME/dotfiles/bashrc"
}

@test "a custom TOKENWAR_DIR is used by the rc functions and the statusLine" {
    mock_claude_empty
    export TOKENWAR_DIR="$HOME/opt/tw"
    mkdir -p "$TOKENWAR_DIR/.git" "$TOKENWAR_DIR/scripts"
    printf '#!/usr/bin/env bash
' > "$TOKENWAR_DIR/scripts/dummy.sh"
    printf '# rc\n' > "$HOME/.bashrc"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    grep -qF "$TOKENWAR_DIR/scripts/tokenwar.sh" "$HOME/.bashrc"
    run grep -c '.claude/skills/tokenwar' "$HOME/.bashrc"
    [ "$output" = "0" ]
    grep -qF "$TOKENWAR_DIR/scripts/tokenwar-statusline.sh" "$HOME/.claude/settings.json"
}

@test "--with-plugins enables a plugin at the scope it is installed at" {
    cat > "$MOCK_BIN/claude" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$CLAUDE_LOG"
if [[ "\$1 \$2 \$3" == "plugin list --json" ]]; then
    echo '[{"id":"claude-mem@thedotmack","enabled":true,"scope":"local"}]'
fi
exit 0
EOF
    chmod +x "$MOCK_BIN/claude"
    run bash "$SCRIPT" --with-plugins
    [ "$status" -eq 0 ]
    grep -qF "plugin enable claude-mem@thedotmack --scope local" "$CLAUDE_LOG"
    grep -qx "plugin enable ponytail@ponytail" "$CLAUDE_LOG"
}
