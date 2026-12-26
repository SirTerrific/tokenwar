#!/usr/bin/env bats
# Tests for upgrade.sh — bumps managed tools, reads the throttled cache.

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../scripts/upgrade.sh"
    [ -x "$SCRIPT" ] || skip "upgrade.sh not executable"
    export HOME="$(mktemp -d)"
    mkdir -p "$HOME/.claude/tokenwar"
    MOCK_BIN="$(mktemp -d)"
    export ORIG_PATH="$PATH"
    export PATH="$MOCK_BIN:$PATH"
    export CLAUDE_LOG="$HOME/claude-calls.log"
    export NPM_LOG="$HOME/npm-calls.log"
    # Stub the live registry check: it would hit the network and overwrite the
    # cache each test writes. Records its args so the refresh itself is tested.
    export CHECK_LOG="$HOME/check-calls.log"
    export TW_CHECK_UPDATES="$MOCK_BIN/check-updates.sh"
    printf '#!/usr/bin/env bash\necho "$*" >> "%s"\n' "$CHECK_LOG" > "$TW_CHECK_UPDATES"
    # Always stub npx: the real one would restart the developer's claude-mem worker.
    export NPX_LOG="$HOME/npx-calls.log"
    printf '#!/usr/bin/env bash\necho "$*" >> "%s"\nexit "${NPX_RC:-0}"\n' "$NPX_LOG" > "$MOCK_BIN/npx"
    chmod +x "$MOCK_BIN/npx"
}

teardown() {
    rm -rf "$HOME" "$MOCK_BIN"
    export PATH="$ORIG_PATH"
}

# Mock claude: records args; `plugin list --json` reports per-plugin scope.
mock_claude_scoped() {
    cat > "$MOCK_BIN/claude" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$CLAUDE_LOG"
if [[ "\$1 \$2 \$3" == "plugin list --json" ]]; then
cat <<'JSON'
[{"id":"context-mode@context-mode","scope":"user","enabled":true},
 {"id":"claude-mem@thedotmack","scope":"local","enabled":true},
 {"id":"caveman@caveman","scope":"user","enabled":true}]
JSON
fi
exit 0
EOF
    chmod +x "$MOCK_BIN/claude"
}

write_cache() {
    cat > "$HOME/.claude/tokenwar/upgrade-check.json"
}

@test "all up-to-date -> nothing to upgrade, exit 0" {
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"up-to-date"},"claude-mem":{"state":"up-to-date"},"caveman":{"state":"up-to-date"},"rtk":{"state":"up-to-date"}},"providers":{"codex":{"state":"update-available"}}}
EOF
    run bash "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to upgrade"* ]]
    [[ "$output" != *"codex"* ]]
}

@test "update available but no TTY -> skip safely, exit 0, no /dev/tty error" {
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"update-available"},"claude-mem":{"state":"up-to-date"},"caveman":{"state":"up-to-date"},"rtk":{"state":"up-to-date"}}}
EOF
    run bash "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"context-mode"* ]]
    [[ "$output" == *"No interactive terminal"* ]]
    [[ "$output" != *"No such device"* ]]
}

@test "lists only tools flagged update-available in the cache" {
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"up-to-date"},"claude-mem":{"state":"update-available"},"caveman":{"state":"update-available"},"rtk":{"state":"up-to-date"}}}
EOF
    run bash "$SCRIPT" </dev/null
    [[ "$output" == *"claude-mem"* ]]
    [[ "$output" == *"caveman"* ]]
    [[ "$output" != *"context-mode"* ]]
}

@test "--all ignores cache and targets every updater" {
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"up-to-date"},"claude-mem":{"state":"up-to-date"},"caveman":{"state":"up-to-date"},"rtk":{"state":"up-to-date"}}}
EOF
    run bash "$SCRIPT" --all </dev/null
    [[ "$output" == *"context-mode"* ]]
    [[ "$output" == *"claude-mem"* ]]
    [[ "$output" == *"caveman"* ]]
    [[ "$output" == *"rtk"* ]]
    [[ "$output" == *"pxpipe"* ]]
}

@test "plugin update passes each plugin's own --scope (local vs user)" {
    mock_claude_scoped
    # Flag only the two plugins (not rtk → upgrade_rtk, which touches cargo, never runs).
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"update-available"},"claude-mem":{"state":"update-available"},"caveman":{"state":"up-to-date"},"rtk":{"state":"up-to-date"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    # claude-mem is local-scoped → must be updated with --scope local (the bug:
    # without it, `plugin update` defaults to user scope and fails).
    grep -q "plugin update claude-mem@thedotmack --scope local" "$CLAUDE_LOG"
    grep -q "plugin update context-mode@context-mode --scope user" "$CLAUDE_LOG"
}

@test "claude-mem update restarts its worker" {
    mock_claude_scoped
    write_cache <<'EOF'
{"tools":{"claude-mem":{"state":"update-available"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    grep -qx -- "-y claude-mem@latest restart" "$NPX_LOG"
}

@test "claude-mem worker restart failure warns but does not fail the upgrade" {
    mock_claude_scoped
    write_cache <<'EOF'
{"tools":{"claude-mem":{"state":"update-available"}}}
EOF
    NPX_RC=1 run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"run: npx claude-mem restart"* ]]
}

@test "claude-mem worker is left alone when claude-mem is not updated" {
    mock_claude_scoped
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"update-available"},"claude-mem":{"state":"up-to-date"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    [ ! -f "$NPX_LOG" ]
}

@test "claude-mem worker is not restarted when the plugin update fails" {
    printf '#!/usr/bin/env bash\n[[ "$2" == update ]] && exit 1\nexit 0\n' > "$MOCK_BIN/claude"
    chmod +x "$MOCK_BIN/claude"
    write_cache <<'EOF'
{"tools":{"claude-mem":{"state":"update-available"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -ne 0 ]
    [ ! -f "$NPX_LOG" ]
}

@test "refreshes the update check live before reading the cache" {
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"up-to-date"}}}
EOF
    run bash "$SCRIPT" </dev/null
    [ "$status" -eq 0 ]
    grep -qx -- "--force --quiet" "$CHECK_LOG"
}

@test "re-checks after applying, so the cache drops the update just installed" {
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    write_cache <<'EOF'
{"tools":{"pxpipe":{"state":"update-available"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    [ "$(grep -cx -- "--force --quiet" "$CHECK_LOG")" -eq 2 ]
}

@test "--all skips the update check" {
    run bash "$SCRIPT" --all </dev/null
    [ ! -f "$CHECK_LOG" ]
}

@test "the refreshed cache decides what is upgraded" {
    # The stub plays a live check that finds a new pxpipe: whatever the stale
    # cache said, the fresh answer must win.
    write_cache <<'EOF'
{"tools":{"pxpipe":{"state":"up-to-date"}}}
EOF
    cat > "$TW_CHECK_UPDATES" <<EOF
#!/usr/bin/env bash
echo '{"tools":{"pxpipe":{"state":"update-available"},"openwiki":{"state":"update-available"}}}' > "$HOME/.claude/tokenwar/upgrade-check.json"
EOF
    run bash "$SCRIPT" </dev/null
    [[ "$output" == *"pxpipe"* ]]
    [[ "$output" == *"OpenWiki"* ]]
}

@test "OpenWiki and ponytail updates are applied" {
    mock_claude_scoped
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$NPM_LOG"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    write_cache <<'EOF'
{"tools":{"openwiki":{"state":"update-available"},"ponytail":{"state":"update-available"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    grep -q "install -g openwiki@latest" "$NPM_LOG"
    grep -q "plugin update ponytail@ponytail" "$CLAUDE_LOG"
}

@test "an upgrade that leaves a tool outdated fails instead of reporting complete" {
    # A tool still behind its latest after the apply is a miss: the re-check
    # exits 2, and the upgrade must say so (and exit non-zero) rather than
    # print "Upgrade complete".
    mock_claude_scoped
    write_cache <<'EOF'
{"tools":{"ponytail":{"state":"update-available"}}}
EOF
    cat > "$TW_CHECK_UPDATES" <<'EOF'
#!/usr/bin/env bash
echo "  ponytail       4.9.0            → 5.0.0            update-available"
exit 2
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"Still outdated"* ]]
    [[ "$output" == *"ponytail"*"update-available"* ]]
    [[ "$output" != *"Upgrade complete"* ]]
}

@test "an upgrade whose re-check itself fails does not report complete" {
    mock_claude_scoped
    write_cache <<'EOF'
{"tools":{"ponytail":{"state":"update-available"}}}
EOF
    # 1st call (pre-apply refresh) works; the 2nd (re-check) fails with exit 1.
    cat > "$TW_CHECK_UPDATES" <<'EOF'
#!/usr/bin/env bash
n="$HOME/recheck-n"
[[ -f "$n" ]] && exit 1
: > "$n"
exit 0
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 1 ]
    [[ "$output" == *"Could not re-check"* ]]
    [[ "$output" != *"Upgrade complete"* ]]
}

@test "a provider CLI left behind does not fail an otherwise complete upgrade" {
    mock_claude_scoped
    write_cache <<'EOF'
{"tools":{"ponytail":{"state":"update-available"}}}
EOF
    # 1st call (pre-apply refresh): cache untouched. 2nd call (re-check): ponytail
    # is current, codex (a provider, never upgraded here) is still behind, so it
    # exits 2.
    cat > "$TW_CHECK_UPDATES" <<'EOF'
#!/usr/bin/env bash
n="$HOME/recheck-n"
if [[ -f "$n" ]]; then
    echo '{"tools":{"ponytail":{"state":"up-to-date"}},"providers":{"codex":{"state":"update-available"}}}' > "$HOME/.claude/tokenwar/upgrade-check.json"
    exit 2
fi
: > "$n"
exit 0
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    [[ "$output" == *"Upgrade complete"* ]]
    [[ "$output" != *"Still outdated"* ]]
}

@test "tokenwar updates its own clone by fast-forward" {
    # A copy of the scripts inside a clone that is one commit behind.
    winpath() { cygpath -m "$1" 2>/dev/null || printf '%s' "$1"; }
    UP="$(winpath "$HOME/tw-upstream.git")"
    git init -q --bare -b main "$UP"
    SEED="$(winpath "$HOME/seed")"
    git init -q -b main "$SEED"
    git -C "$SEED" config user.email t@t; git -C "$SEED" config user.name t
    cp -r "$BATS_TEST_DIRNAME/../scripts" "$SEED/"
    git -C "$SEED" add -A; git -C "$SEED" commit -qm v1
    git -C "$SEED" remote add origin "$UP"; git -C "$SEED" push -q origin main
    TW="$(winpath "$HOME/tw-clone")"
    git clone -q "$UP" "$TW"
    echo v2 > "$SEED/marker"; git -C "$SEED" add marker; git -C "$SEED" commit -qm v2
    git -C "$SEED" push -q origin main

    write_cache <<'EOF'
{"tools":{"tokenwar":{"state":"update-available"}}}
EOF
    run bash "$TW/scripts/upgrade.sh" --yes </dev/null
    [ "$status" -eq 0 ]
    [ -f "$TW/marker" ]
}

@test "pxpipe update installs the latest npm package" {
    cat > "$MOCK_BIN/npm" <<EOF
#!/usr/bin/env bash
echo "\$*" >> "$NPM_LOG"
exit 0
EOF
    chmod +x "$MOCK_BIN/npm"
    write_cache <<'EOF'
{"tools":{"context-mode":{"state":"up-to-date"},"claude-mem":{"state":"up-to-date"},"caveman":{"state":"up-to-date"},"rtk":{"state":"up-to-date"},"pxpipe":{"state":"update-available"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    grep -q "install -g pxpipe-proxy@latest" "$NPM_LOG"
}

# Regression: the permanent-update loop. check-updates.sh reads "latest" from
# origin, but `claude plugin update` installs from the marketplace clone's LOCAL
# HEAD. If upgrade doesn't fast-forward the clone, a SHA-versioned plugin whose
# clone is behind origin reports update-available forever. Assert the clone is
# fast-forwarded to the upstream tip during upgrade.
@test "plugin update fast-forwards a stale marketplace clone before installing" {
    mock_claude_scoped
    # Bare upstream + a work tree with an initial commit.
    # git is a native Windows binary and cannot resolve an MSYS path once
    # MSYS_NO_PATHCONV=1 turns the implicit rewrite off. Normalise every fixture
    # path BEFORE the first git call — normalising afterwards would leave the
    # repo wherever the un-normalised path landed. No-op off Windows.
    winpath() { cygpath -m "$1" 2>/dev/null || printf '%s' "$1"; }
    UP="$(winpath "$HOME/upstream.git")"
    git init -q --bare -b main "$UP"
    WORK="$(winpath "$(mktemp -d)")"
    git init -q -b main "$WORK"
    git -C "$WORK" config user.email t@t; git -C "$WORK" config user.name t
    echo v1 > "$WORK/f"; git -C "$WORK" add f; git -C "$WORK" commit -qm v1
    git -C "$WORK" remote add origin "$UP"; git -C "$WORK" push -q origin main
    # Clone into the marketplace location, pinned at v1 (the "stale" clone).
    CLONE="$HOME/.claude/plugins/marketplaces/caveman"
    mkdir -p "$(dirname "$CLONE")"
    CLONE="$(winpath "$CLONE")"
    git clone -q "$UP" "$CLONE"
    stale_head=$(git -C "$CLONE" rev-parse HEAD)
    # Advance upstream by one commit — clone is now behind origin.
    echo v2 > "$WORK/f"; git -C "$WORK" commit -qam v2; git -C "$WORK" push -q origin main
    tip=$(git -C "$WORK" rev-parse HEAD)

    write_cache <<'EOF'
{"tools":{"caveman":{"state":"update-available"},"context-mode":{"state":"up-to-date"},"claude-mem":{"state":"up-to-date"},"rtk":{"state":"up-to-date"}}}
EOF
    run bash "$SCRIPT" --yes </dev/null
    [ "$status" -eq 0 ]
    # Clone HEAD must have advanced from the stale commit to the upstream tip.
    new_head=$(git -C "$CLONE" rev-parse HEAD)
    [ "$new_head" = "$tip" ]
    [ "$new_head" != "$stale_head" ]
    rm -rf "$WORK"
}

@test "unknown arg exits 2" {
    run bash "$SCRIPT" --bogus </dev/null
    [ "$status" -eq 2 ]
}
