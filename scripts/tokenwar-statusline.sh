#!/usr/bin/env bash
# tokenwar statusline — combined badge for the 7-tool token-saving stack.
# Emits: [ctx vX] [mem vY] [rtk SAVED] [caveman vZ] [ponytail on] [pxpipe vX] [graphify vX]
# Each badge: GREEN if active, RED if inactive. A yellow ⬆ is appended to any
# tool with an available update (per the check-updates.sh cache), and when at
# least one update exists the bar ends with a "⬆ N updates · /tokenwar upgrade"
# call-to-action.
# Stdin: receives Claude Code statusline JSON (ignored).
#
# Cache strategy: `claude plugin list --json` and `rtk gain` are spawned at
# most once per CACHE_TTL_SECS. Atomic write via mktemp+mv. On spawn
# timeout/failure, fall back to stale cache so a cold CC daemon never paints
# the bar red.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# shellcheck source=lib/plugins.sh
source "${SCRIPT_DIR}/lib/plugins.sh"

# On Windows this script is spawned by Claude Code, a native Windows process, so
# it inherits the Windows PATH and not a Git Bash login environment. rtk installs
# into ~/.local/bin, which its own installer usually — but not always — adds to
# that PATH; without it the rtk badge renders red on a perfectly good install.
if tw_is_windows; then
    case ":$PATH:" in
        *":${HOME}/.local/bin:"*) : ;;
        *) PATH="${HOME}/.local/bin:$PATH" ;;
    esac
fi

readonly LOOKUP_TIMEOUT_SECS=1
readonly CACHE_TTL_SECS=30
readonly CACHE_DIR="${TMPDIR:-/tmp}"
# $USER is empty under Git Bash, which would collapse every account's cache onto
# the same "tokenwar-plugins-.json" path — tw_user falls back to $USERNAME.
TW_USER="$(tw_user)"
readonly TW_USER
readonly PLUGIN_CACHE="${CACHE_DIR}/tokenwar-plugins-${TW_USER}.json"
readonly RTK_GAIN_CACHE="${CACHE_DIR}/tokenwar-rtk-gain-${TW_USER}.txt"
readonly PXPIPE_VER_CACHE="${CACHE_DIR}/tokenwar-pxpipe-ver-${TW_USER}.txt"
readonly GRAPHIFY_VER_CACHE="${CACHE_DIR}/tokenwar-graphify-ver-${TW_USER}.txt"
mkdir -p "$CACHE_DIR" 2>/dev/null || true
readonly RTK_BIN="rtk"
readonly PXPIPE_BIN="pxpipe"
readonly GRAPHIFY_BIN="graphify"
readonly CLAUDE_BIN="claude"
readonly SLUG_CTX="context-mode@context-mode"
readonly SLUG_MEM="claude-mem@thedotmack"
readonly SLUG_CAVE="caveman@caveman"

readonly VERSION_HASH_TRIM_LEN=7

# ponytail (lazy-dev ruleset): now a real Claude Code plugin with a runtime mode
# toggle. Its SessionStart hook writes ~/.claude/.ponytail-active with the live
# intensity (off mode clears the file). Badge is green with the active mode iff
# the plugin is enabled AND the flag reports a live mode (full renders as a plain
# "on"); red [ponytail off] when disabled or toggled off. Still presence-only —
# no token telemetry, exactly like caveman.
readonly SLUG_PONY="ponytail@ponytail"
readonly PONYTAIL_FLAG="${HOME}/.claude/.ponytail-active"
readonly PONYTAIL_LABEL="ponytail"
readonly PONYTAIL_FULL_MODE="full"
readonly PONYTAIL_ON_VALUE="on"
readonly PONYTAIL_OFF_VALUE="off"

# Portable timeout: GNU coreutils ships `timeout`, BSD/macOS doesn't.
if command -v timeout >/dev/null 2>&1; then
    _TIMEOUT_CMD="timeout"
elif command -v gtimeout >/dev/null 2>&1; then
    _TIMEOUT_CMD="gtimeout"
else
    _TIMEOUT_CMD=""
fi

# Update badge: read the throttled upgrade-check cache (written by
# check-updates.sh) and append a ⬆ marker to any tool with an available update.
# Read-only at render time; a background refresh is kicked off only when the
# cache is older than UPDATE_CACHE_TTL_SECS, never blocking the bar.
readonly UPDATE_CACHE="${HOME}/.claude/tokenwar/upgrade-check.json"
readonly UPDATE_CHECK_SCRIPT="${SCRIPT_DIR}/check-updates.sh"
readonly UPDATE_REFRESH_LOCK="${UPDATE_CACHE}.refresh.lock"
readonly UPDATE_CACHE_TTL_SECS=86400      # 24h — match check-updates.sh
readonly UPDATE_REFRESH_LOCK_TTL_SECS=600 # don't re-spawn a refresh within 10m
readonly UPDATE_STATE_AVAILABLE="update-available" # cross-script contract w/ check-updates.sh
readonly UPDATE_MARKER="⬆"
readonly UPDATE_CTA_CMD="/tokenwar upgrade"
readonly UPDATE_WORD_SINGULAR="update"
readonly UPDATE_WORD_PLURAL="updates"
readonly KEY_CTX="context-mode"
readonly KEY_MEM="claude-mem"
readonly KEY_RTK="rtk"
readonly KEY_CAVE="caveman"
readonly KEY_PXPIPE="pxpipe"
readonly KEY_GRAPHIFY="graphify"

readonly COL_GREEN=$'\033[32m'
readonly COL_RED=$'\033[31m'
readonly COL_YELLOW=$'\033[33m'
readonly COL_RESET=$'\033[0m'

# Drain stdin (Claude Code passes session JSON we don't need)
read -r -t "$LOOKUP_TIMEOUT_SECS" _ 2>/dev/null || true

# Epoch seconds without spawning `date` (bash >= 4.2); bash 3.2 falls back.
printf -v NOW '%(%s)T' -1 2>/dev/null || NOW=$(date +%s)

# cache_or_run <outvar> <cache_file> <ttl_secs> <timeout_secs> <cmd...>
# Fast path: cache hit within TTL → content into outvar, no spawn.
# Slow path: spawn cmd with timeout, atomically write cache, result into outvar.
# Degraded: spawn failed/empty → stale cache if any, else "".
# Sets the caller's variable directly: no command-substitution fork per call.
cache_or_run() {
    local _dest="$1" cache_file="$2" ttl="$3" timeout_secs="$4"
    shift 4
    if [[ -f "$cache_file" ]]; then
        local mtime
        # Portable stat: GNU is `-c %Y`, BSD/macOS is `-f %m`.
        mtime=$(stat -c %Y "$cache_file" 2>/dev/null || stat -f %m "$cache_file" 2>/dev/null || echo 0)
        if (( NOW - mtime < ttl )); then
            IFS= read -r -d '' "$_dest" < "$cache_file"
            return 0
        fi
    fi
    local fresh
    if [[ -n "$_TIMEOUT_CMD" ]]; then
        fresh=$("$_TIMEOUT_CMD" "$timeout_secs" "$@" 2>/dev/null)
    else
        fresh=$("$@" 2>/dev/null)
    fi
    # A native Windows build (rtk, or claude behind an npm .cmd shim) emits CRLF.
    # Strip here, before the cache write, so neither the cached copy nor any
    # downstream parse ever sees a trailing \r. Pure bash — a statusline
    # should not spawn `tr` on every render.
    fresh="${fresh//$'\r'/}"
    if [[ -n "$fresh" ]]; then
        local tmp
        if tmp=$(mktemp "${cache_file}.XXXXXX" 2>/dev/null); then
            printf '%s' "$fresh" > "$tmp"
            mv -f "$tmp" "$cache_file"
        fi
        printf -v "$_dest" '%s' "$fresh"
        return 0
    fi
    # Degraded: fall back to stale cache rather than empty result. Touch the file
    # (creating an empty one if none) so a failing command is retried once per TTL,
    # not on every render — each retry can cost the whole timeout.
    touch "$cache_file" 2>/dev/null || true
    printf -v "$_dest" '%s' ''
    if [[ -f "$cache_file" ]]; then
        IFS= read -r -d '' "$_dest" < "$cache_file"
    fi
    return 0
}

# first_version <outvar> <text> — first line, leading non-digits dropped, first word.
# Pure-bash form of: head -1 | sed 's/^[^0-9]*//' | awk '{print $1}'
first_version() {
    local _o="$1"; shift
    local v="${1%%$'\n'*}"
    v="${v#"${v%%[0-9]*}"}"
    printf -v "$_o" "%s" "${v%%[[:space:]]*}"
}

# Kick a background refresh of the upgrade-check cache when it's stale, guarded
# by a short-lived lock so concurrent renders don't spawn a storm. Detached —
# the render never waits on it.
maybe_refresh_updates() {
    local cache_age lock_age
    if [[ -f "$UPDATE_CACHE" ]]; then
        cache_age=$(( NOW - $(stat -c %Y "$UPDATE_CACHE" 2>/dev/null || stat -f %m "$UPDATE_CACHE" 2>/dev/null || echo 0) ))
        (( cache_age < UPDATE_CACHE_TTL_SECS )) && return 0
    fi
    if [[ -f "$UPDATE_REFRESH_LOCK" ]]; then
        lock_age=$(( NOW - $(stat -c %Y "$UPDATE_REFRESH_LOCK" 2>/dev/null || stat -f %m "$UPDATE_REFRESH_LOCK" 2>/dev/null || echo 0) ))
        (( lock_age < UPDATE_REFRESH_LOCK_TTL_SECS )) && return 0
    fi
    [[ -f "$UPDATE_CHECK_SCRIPT" ]] || return 0
    # On a fresh install ~/.claude/tokenwar does not exist yet. `: > "$lock"`
    # then fails in the shell BEFORE its own 2>/dev/null takes effect, printing
    # a redirection error straight into the status bar.
    mkdir -p "$(dirname "$UPDATE_REFRESH_LOCK")" 2>/dev/null || return 0
    : > "$UPDATE_REFRESH_LOCK" 2>/dev/null || true
    ( nohup bash "$UPDATE_CHECK_SCRIPT" --quiet --force >/dev/null 2>&1; rm -f "$UPDATE_REFRESH_LOCK" ) >/dev/null 2>&1 &
    disown 2>/dev/null || true
}

maybe_refresh_updates

cache_or_run plugin_list_json "$PLUGIN_CACHE" "$CACHE_TTL_SECS" "$LOOKUP_TIMEOUT_SECS" "$CLAUDE_BIN" plugin list --json
# The CLI can time out or answer with an empty list (a 1 s budget is tight on
# Windows). Without this fallback every installed plugin reads as missing.
if [[ -z "${plugin_list_json//[[:space:]]/}" || "${plugin_list_json//[[:space:]]/}" == "[]" ]]; then
    plugin_list_json=$(tw_plugin_list_from_disk)
fi
plugin_list_json="${plugin_list_json:-[]}"

# Native-node paths for the three files the state node reads, in ONE cygpath
# spawn (tw_node_path would fork + spawn cygpath per file).
CONFIG_DIR="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
P_UPD="$UPDATE_CACHE"
P_SET="${CONFIG_DIR}/settings.json"
P_SETL="${CONFIG_DIR}/settings.local.json"
if tw_is_windows && command -v cygpath >/dev/null 2>&1; then
    { read -r _p1 && read -r _p2 && read -r _p3 && P_UPD="$_p1" P_SET="$_p2" P_SETL="$_p3"; } \
        < <(cygpath -m "$P_UPD" "$P_SET" "$P_SETL" 2>/dev/null) || true
fi

# One node process for everything the bar reads from JSON: update-available
# flags (upgrade-check cache), per-plugin "version|enabled" (plugin list, with
# enabledPlugins OR-merged from settings.json AND settings.local.json — CC's
# `plugin list` only reads settings.json but merges both at runtime, so a wipe
# of settings.json's enabledPlugins shouldn't paint a loaded plugin red), and
# whether the rtk PreToolUse hook is wired in either settings file.
# Prints: ctx|mem|rtk|cave|pxpipe|graphify updates (6), then version|enabled for
# each queried slug (ctx, mem, caveman, ponytail), then rtk-hook-wired.
state_line=$(
    UPD_CACHE="$P_UPD" STATE_AVAIL="$UPDATE_STATE_AVAILABLE" \
    K_UPD="$KEY_CTX $KEY_MEM $KEY_RTK $KEY_CAVE $KEY_PXPIPE $KEY_GRAPHIFY" \
    SETTINGS="$P_SET" SETTINGS_LOCAL="$P_SETL" \
    PLUGIN_QUERY="$SLUG_CTX $SLUG_MEM $SLUG_CAVE $SLUG_PONY" PLUGIN_LIST_JSON="$plugin_list_json" \
    node --input-type=module -e '
        import { readFileSync } from "fs";
        const E = process.env;
        const rd = (f) => { try { return JSON.parse(readFileSync(f, "utf8")); } catch { return null; } };
        const tools = ((rd(E.UPD_CACHE) || {}).tools) || {};
        const out = E.K_UPD.split(" ").map(k => (tools[k] && tools[k].state === E.STATE_AVAIL) ? "true" : "false");
        let arr = [];
        try { arr = JSON.parse(E.PLUGIN_LIST_JSON || "[]"); } catch {}
        const cfgs = [rd(E.SETTINGS), rd(E.SETTINGS_LOCAL)];
        const enabled = {};
        for (const c of cfgs) {
            try { Object.assign(enabled, (c && c.enabledPlugins) || {}); } catch {}
        }
        const HASH_RE = /^[0-9a-f]{12,}$/;
        for (const slug of E.PLUGIN_QUERY.split(" ")) {
            const e = arr.find(p => p.id === slug);
            if (!e) { out.push("-", "false"); continue; }
            const v = String(e.version || "?");
            const short = HASH_RE.test(v) ? v.slice(0, '"$VERSION_HASH_TRIM_LEN"') : v;
            out.push(short, (e.enabled || enabled[slug]) ? "true" : "false");
        }
        const wiredIn = (cfg) => {
            try {
                const pre = (cfg && cfg.hooks && cfg.hooks.PreToolUse) || [];
                return pre.some(h => (h.matcher || "") === "Bash"
                    && (h.hooks || []).some(x => {
                        const command = x.command || "";
                        return command.includes("rtk hook") || command.includes("rtk-rewrite.sh");
                    }));
            } catch { return false; }
        };
        out.push(cfgs.some(wiredIn) ? "true" : "false");
        console.log(out.join("|"));
    ' 2>/dev/null || echo "false|false|false|false|false|false|-|false|-|false|-|false|-|false|false"
)
IFS='|' read -r ctx_upd mem_upd rtk_upd cave_upd pxpipe_upd graphify_upd \
    ctx_ver ctx_enabled mem_ver mem_enabled cave_ver cave_enabled _pony_ver pony_enabled \
    rtk_hook_wired <<<"$state_line"

# badge <outvar> <label> <value> <active> [update] — sets outvar (no fork).
badge() {
    local label="$2" value="$3" active="$4" update="${5:-false}"
    local color="$COL_RED"
    [[ "$active" == "true" ]] && color="$COL_GREEN"
    local marker=""
    [[ "$update" == "true" ]] && marker=" ${COL_YELLOW}${UPDATE_MARKER}${color}"
    printf -v "$1" "%s[%s %s%s]%s" "$color" "$label" "$value" "$marker" "$COL_RESET"
}

# rtk: CLI present AND hook wired in settings.json OR settings.local.json
rtk_saved="-"
rtk_active="false"
rtk_out=""
if [[ "$rtk_hook_wired" == "true" ]] && command -v "$RTK_BIN" >/dev/null 2>&1; then
    cache_or_run rtk_out "$RTK_GAIN_CACHE" "$CACHE_TTL_SECS" "$LOOKUP_TIMEOUT_SECS" "$RTK_BIN" gain
    rtk_saved=""
    while IFS= read -r _line; do
        if [[ "$_line" == *"Tokens saved:"* ]]; then
            read -r -a _f <<<"$_line"
            rtk_saved="${_f[2]:-}"
            break
        fi
    done <<<"$rtk_out"
    rtk_saved="${rtk_saved:--}"
    rtk_active="true"
fi

# pxpipe: CLI presence/version. The proxy is started on demand by the user or
# provider wrapper, so the badge reports availability rather than daemon state.
pxpipe_ver="-" ver_raw=""
pxpipe_active="false"
if command -v "$PXPIPE_BIN" >/dev/null 2>&1; then
    cache_or_run ver_raw "$PXPIPE_VER_CACHE" "$CACHE_TTL_SECS" "$LOOKUP_TIMEOUT_SECS" "$PXPIPE_BIN" --version
    first_version pxpipe_ver "$ver_raw"
    pxpipe_ver="${pxpipe_ver//$'\r'/}"
    pxpipe_ver="${pxpipe_ver:--}"
    pxpipe_active="true"
fi

# graphify: CLI presence/version. Like pxpipe the badge reports availability —
# the graph itself is per-repo (graphify-out/) and is not a host-level daemon.
graphify_ver="-"
graphify_active="false"
if command -v "$GRAPHIFY_BIN" >/dev/null 2>&1; then
    cache_or_run ver_raw "$GRAPHIFY_VER_CACHE" "$CACHE_TTL_SECS" "$LOOKUP_TIMEOUT_SECS" "$GRAPHIFY_BIN" --version
    first_version graphify_ver "$ver_raw"
    # graphify is a Python CLI: on Windows its stdout ends lines with \r\n.
    graphify_ver="${graphify_ver//$'\r'/}"
    graphify_ver="${graphify_ver:--}"
    graphify_active="true"
fi

# ponytail: real runtime state from the plugin. Green with the active intensity
# iff the plugin is enabled AND the flag reports a live mode (full renders as a
# plain "on"); red "off" when the plugin is disabled or toggled off.
ponytail_active="false"
ponytail_val="$PONYTAIL_OFF_VALUE"
if [[ "$pony_enabled" == "true" && -f "$PONYTAIL_FLAG" ]]; then
    pony_mode=""
    IFS= read -r pony_mode < "$PONYTAIL_FLAG" || true
    pony_mode="${pony_mode//[[:space:]]/}"
    if [[ -n "$pony_mode" ]]; then
        ponytail_active="true"
        if [[ "$pony_mode" == "$PONYTAIL_FULL_MODE" ]]; then
            ponytail_val="$PONYTAIL_ON_VALUE"
        else
            ponytail_val="$pony_mode"
        fi
    fi
fi

# Aggregate call-to-action: when ≥1 tool has an update, append a single hint
# pointing at the upgrade command. Clean bar (no suffix) when all up-to-date.
update_count=0
for u in "$ctx_upd" "$mem_upd" "$rtk_upd" "$cave_upd" "$pxpipe_upd" "$graphify_upd"; do
    [[ "$u" == "true" ]] && update_count=$((update_count + 1))
done
summary=""
if (( update_count > 0 )); then
    word="$UPDATE_WORD_PLURAL"
    (( update_count == 1 )) && word="$UPDATE_WORD_SINGULAR"
    printf -v summary "  %s%s %d %s · %s%s" \
        "$COL_YELLOW" "$UPDATE_MARKER" "$update_count" "$word" "$UPDATE_CTA_CMD" "$COL_RESET"
fi

badge b_ctx  ctx               "$ctx_ver"      "$ctx_enabled"   "$ctx_upd"
badge b_mem  mem               "$mem_ver"      "$mem_enabled"   "$mem_upd"
badge b_rtk  rtk               "$rtk_saved"    "$rtk_active"    "$rtk_upd"
badge b_cave caveman           "$cave_ver"     "$cave_enabled"  "$cave_upd"
badge b_pony "$PONYTAIL_LABEL" "$ponytail_val" "$ponytail_active" "false"
badge b_pxp  pxpipe            "$pxpipe_ver"   "$pxpipe_active" "$pxpipe_upd"
badge b_gfy  graphify          "$graphify_ver" "$graphify_active" "$graphify_upd"

# shellcheck disable=SC2154 # b_* are set by badge() via printf -v
printf "%s %s %s %s %s %s %s%s" \
    "$b_ctx" "$b_mem" "$b_rtk" "$b_cave" "$b_pony" "$b_pxp" "$b_gfy" "$summary"
