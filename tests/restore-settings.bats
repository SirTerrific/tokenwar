#!/usr/bin/env bats
# restore-settings.sh merges settings.local.json into settings.json.

setup() {
    SCRIPT="$BATS_TEST_DIRNAME/../scripts/restore-settings.sh"
    export CLAUDE_CONFIG_DIR="$(mktemp -d)"
}

teardown() {
    rm -rf "$CLAUDE_CONFIG_DIR"
}

@test "no settings.local.json exits 0 so 'restore && claude' still launches" {
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"nothing to merge"* ]]
}

@test "local keys win and keys falsy in settings.json are not reported as restored" {
    echo '{"a":1,"b":false}' > "$CLAUDE_CONFIG_DIR/settings.json"
    echo '{"b":true,"c":2}' > "$CLAUDE_CONFIG_DIR/settings.local.json"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    [[ "$output" == *"restored keys: c"* ]]
    run node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(s.a,s.b,s.c)' "$(cygpath -m "$CLAUDE_CONFIG_DIR/settings.json" 2>/dev/null || echo "$CLAUDE_CONFIG_DIR/settings.json")"
    [ "$output" = "1 true 2" ]
}

@test "invalid settings.json is left untouched and reported" {
    echo '{bad' > "$CLAUDE_CONFIG_DIR/settings.json"
    echo '{"c":2}' > "$CLAUDE_CONFIG_DIR/settings.local.json"
    run bash "$SCRIPT"
    [ "$status" -eq 1 ]
    [[ "$output" == *"not valid JSON"* ]]
    [ "$(cat "$CLAUDE_CONFIG_DIR/settings.json")" = "{bad" ]
}

@test "nested objects merge one level deep and lists keep entries from both files" {
    echo '{"hooks":{"PreToolUse":[{"m":"rtk"}]},"permissions":{"allow":["A"]}}' > "$CLAUDE_CONFIG_DIR/settings.json"
    echo '{"hooks":{"Stop":[{"m":"x"}],"PreToolUse":[{"m":"rtk"},{"m":"y"}]},"permissions":{"allow":["B"]}}' > "$CLAUDE_CONFIG_DIR/settings.local.json"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    run node -e 'const s=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"));console.log(JSON.stringify([s.hooks.PreToolUse,s.hooks.Stop,s.permissions.allow]))' "$(cygpath -m "$CLAUDE_CONFIG_DIR/settings.json" 2>/dev/null || echo "$CLAUDE_CONFIG_DIR/settings.json")"
    [ "$output" = '[[{"m":"rtk"},{"m":"y"}],[{"m":"x"}],["A","B"]]' ]
}

@test "backup is timestamped and only taken when the merge changes something" {
    echo '{"a":1}' > "$CLAUDE_CONFIG_DIR/settings.json"
    echo '{"c":2}' > "$CLAUDE_CONFIG_DIR/settings.local.json"
    run bash "$SCRIPT"
    [ "$status" -eq 0 ]
    run bash -c 'ls "$1"/settings.json.tokenwar-bak-* | wc -l' _ "$CLAUDE_CONFIG_DIR"
    [ "$output" -eq 1 ]
    grep -q '"a":1' "$CLAUDE_CONFIG_DIR"/settings.json.tokenwar-bak-*
    # Second run: nothing to change, so no new backup over the good one.
    run bash "$SCRIPT"
    [[ "$output" == *"no-op"* ]]
    run bash -c 'ls "$1"/settings.json.tokenwar-bak-* | wc -l' _ "$CLAUDE_CONFIG_DIR"
    [ "$output" -eq 1 ]
}
