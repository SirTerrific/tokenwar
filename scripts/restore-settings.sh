#!/usr/bin/env bash
# tokenwar restore-settings — merge ~/.claude/settings.local.json INTO
# ~/.claude/settings.json. Run before `claude` if Claude Code wiped your
# settings on session start (known regression with new model migrations).
#
# Strategy: take the current settings.json (whatever Claude Code wrote),
# overlay settings.local.json one level deep: object values (hooks,
# permissions, enabledPlugins, env) are merged key by key, and lists inside
# them keep every entry of both files. On a conflict local.json wins.
# This preserves any new key Claude Code added (e.g. migration flags)
# while restoring our enabledPlugins / hooks / statusLine.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
# shellcheck source=lib/osdetect.sh
source "${SCRIPT_DIR}/lib/osdetect.sh"

readonly CONFIG_DIR="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
readonly SETTINGS="${CONFIG_DIR}/settings.json"
readonly LOCAL="${CONFIG_DIR}/settings.local.json"

# Nothing to merge is not a failure: docs/operations.md chains this script
# before `claude` with &&, so a non-zero exit would stop Claude from starting.
if [[ ! -f "$LOCAL" ]]; then
    echo "[tokenwar restore] no settings.local.json at $LOCAL - nothing to merge" >&2
    exit 0
fi

if [[ ! -f "$SETTINGS" ]]; then
    echo "[tokenwar restore] settings.json missing — copying local as fresh"
    cp "$LOCAL" "$SETTINGS"
    chmod 600 "$SETTINGS"
    exit 0
fi

# A timestamped backup is taken only when the merge changes something, so
# running this before every `claude` neither piles up copies nor overwrites
# the last good one with an already-damaged file.
STAMP="$(date +%Y%m%d-%H%M%S)" SETTINGS_PATH="$(tw_node_path "$SETTINGS")" LOCAL_PATH="$(tw_node_path "$LOCAL")" node --input-type=module -e '
    import { readFileSync, writeFileSync, renameSync, copyFileSync } from "fs";
    const read = (p) => {
        try { return JSON.parse(readFileSync(p, "utf8")); }
        catch (e) { console.error("[tokenwar restore] " + p + " is not valid JSON, nothing changed: " + e.message); process.exit(1); }
    };
    const cur   = read(process.env.SETTINGS_PATH);
    const local = read(process.env.LOCAL_PATH);
    const isObj = (v) => v !== null && typeof v === "object" && !Array.isArray(v);
    const union = (a, b) => {
        const seen = new Set(a.map((x) => JSON.stringify(x)));
        return [...a, ...b.filter((x) => !seen.has(JSON.stringify(x)))];
    };
    // One level deep: a local "hooks" object must not wipe the PreToolUse hook
    // rtk wrote into settings.json, nor permissions.allow lose entries.
    const merged = { ...cur };
    for (const [k, v] of Object.entries(local)) {
        if (isObj(cur[k]) && isObj(v)) {
            const inner = { ...cur[k] };
            for (const [ik, iv] of Object.entries(v)) {
                inner[ik] = Array.isArray(cur[k][ik]) && Array.isArray(iv) ? union(cur[k][ik], iv) : iv;
            }
            merged[k] = inner;
        } else {
            merged[k] = v;  // local wins on conflict
        }
    }
    const restored = Object.keys(local).filter(k => !(k in cur));
    if (JSON.stringify(merged) === JSON.stringify(cur)) {
        console.log("[tokenwar restore] restored keys: (all present, no-op)");
        process.exit(0);
    }
    const settings = process.env.SETTINGS_PATH;
    const backup = settings + ".tokenwar-bak-" + process.env.STAMP;
    copyFileSync(settings, backup);
    // Write then rename, so a Claude Code starting in parallel never reads half a file.
    const tmp = settings + ".tokenwar-tmp";
    writeFileSync(tmp, JSON.stringify(merged, null, 2) + "\n", "utf8");
    renameSync(tmp, settings);
    console.log("[tokenwar restore] restored keys:", restored.length ? restored.join(", ") : "(none new, values merged)");
    console.log("[tokenwar restore] backup: " + backup);
'
