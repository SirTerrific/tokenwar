#!/usr/bin/env bash
# tokenwar providers — single-source registry for all AI coding providers.
#
# Each provider is indexed 0..N-1. Call provider_* functions with the index.
# To iterate: for i in $(seq 0 $((PROVIDER_COUNT - 1))); do ... done
#
# Telemetry sources (native, never fabricated):
#   Claude — RTK (rtk gain), context-mode (ctx_stats MCP), claude-mem (claude-mem.db)
#   Codex  — ~/.codex/state_5.sqlite → threads.tokens_used (real per-session counts)
#   Gemini — no local token store; CLI detection only, telemetry N/A
#   Kimi   — ~/.kimi-code stores sessions/config, but no documented token store
#   opencode — ~/.local/share/opencode/opencode.db → session token cols (real)
#   Copilot — ~/.copilot/session-store.db → assistant_usage_events (real, with
#             per-model rows and the AI-credit cost GitHub actually bills)
#
# The three SQLite-backed sources are read through tw_sqlite_rows, which runs
# the same SQL under python3 or node:sqlite — see the engine note there.


TW_PROVIDERS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=osdetect.sh
source "${TW_PROVIDERS_DIR}/osdetect.sh"

# These constants form the registry's public API — they are read by the scripts
# that source this file (gain.sh, status.sh, check.sh, check-updates.sh,
# tokenwar-statusline.sh), not within this file, hence the SC2034 suppressions.
# shellcheck disable=SC2034
readonly PROVIDER_COUNT=6
# shellcheck disable=SC2034
readonly PROVIDER_IDX_CODEX=1
# shellcheck disable=SC2034
readonly PROVIDER_IDX_GEMINI=2
# shellcheck disable=SC2034
readonly PROVIDER_IDX_KIMI=3
# shellcheck disable=SC2034
readonly PROVIDER_IDX_OPENCODE=4
# shellcheck disable=SC2034
readonly PROVIDER_IDX_COPILOT=5

# Store locations. The env overrides stay authoritative (tests and relocated
# installs rely on them); tw_data_dir/tw_config_dir only supply the default, and
# on Windows they also consider the %APPDATA%/%LOCALAPPDATA% locations.
readonly CODEX_HOME="${CODEX_HOME:-$(tw_data_dir codex)}"
readonly CODEX_STATE_DB="${CODEX_HOME}/state_5.sqlite"
readonly KIMI_CODE_HOME="${KIMI_CODE_HOME:-$(tw_config_dir kimi)}"
readonly OPENCODE_DATA_HOME="${OPENCODE_DATA_HOME:-$(tw_data_dir opencode)}"
readonly OPENCODE_STATE_DB="${OPENCODE_DATA_HOME}/opencode.db"
# COPILOT_HOME is Copilot CLI's own override for its config + state dir.
readonly COPILOT_HOME="${COPILOT_HOME:-${HOME}/.copilot}"
readonly COPILOT_STATE_DB="${COPILOT_HOME}/session-store.db"
# 1 AI credit = 1e9 nano-AIU — the unit `assistant_usage_events.total_nano_aiu`
# stores, and what the CLI prints as "AI Credits" in its exit summary.
readonly COPILOT_NANO_AIU_PER_CREDIT=1000000000
# CHARS_PER_TOKEN is defined in gain.sh (primary consumer)

# ── SQLite access ─────────────────────────────────────────────────────
#
# Codex and opencode both keep their token counts in SQLite. python3 was the
# only reader, which makes both sources unreadable on a stock Windows box:
# Windows ships a python3 "app execution alias" that merely opens the Microsoft
# Store, so `command -v python3` succeeds while every actual run fails. node is
# already a hard dependency of tokenwar (every script parses JSON with it) and
# node:sqlite has been available since Node 22, so it is the natural fallback.
#
# Engines are probed once — by RUNNING them, never by `command -v` alone.
#
# tw_sqlite_probe sets TW_SQLITE_ENGINE and prints nothing: call it in the MAIN
# shell (gain.sh does, once, up front). tw_sqlite_engine prints the engine, but
# callers run it as $(tw_sqlite_engine) — a subshell whose assignment is thrown
# away — so without a main-shell probe every call would re-run the probe.
TW_SQLITE_ENGINE=""
tw_sqlite_engine() {
    tw_sqlite_probe
    printf '%s' "$TW_SQLITE_ENGINE"
}
tw_sqlite_probe() {
    if [[ -z "$TW_SQLITE_ENGINE" ]]; then
        if command -v python3 >/dev/null 2>&1 && python3 -c 'import sqlite3' >/dev/null 2>&1; then
            TW_SQLITE_ENGINE="python3"
        elif command -v node >/dev/null 2>&1 && node -e 'require("node:sqlite")' >/dev/null 2>&1; then
            TW_SQLITE_ENGINE="node"
        else
            TW_SQLITE_ENGINE="none"
        fi
    fi
}

# tw_sqlite_rows <db> <sql> — run a read-only query; echo one line per row with
# fields space-separated and NULL as empty. Silent (empty output) on any failure.
tw_sqlite_rows() {
    tw_sqlite_rows_each "$2" "$1"
}

# tw_sqlite_rows_each <sql> <db>... — the same query against every DB, in ONE
# engine process (one process per DB is seconds of spawn time on Windows). A DB
# that cannot be read — missing table, older schema, corrupt — contributes no
# rows rather than silencing the others.
tw_sqlite_rows_each() {
    local sql="$1" dbs="" db
    shift
    # Both engines are native Windows binaries and cannot open an MSYS path.
    for db in "$@"; do dbs+="$(tw_node_path "$db")"$'\n'; done
    [[ -n "$dbs" ]] || return 0
    case "$(tw_sqlite_engine)" in
        python3)
            TW_DBS="$dbs" TW_SQL="$sql" python3 -c '
import os, sqlite3
for p in filter(None, os.environ["TW_DBS"].split("\n")):
    try:
        # Read-only, so a report never mutates the user store. Normalise to
        # file:///<abs> so a Windows drive letter is a path segment, not a scheme.
        p = p.replace("\\", "/")
        if not p.startswith("/"):
            p = "/" + p
        db = sqlite3.connect("file://" + p + "?mode=ro", uri=True)
        for row in db.execute(os.environ["TW_SQL"]).fetchall():
            print(" ".join("" if v is None else str(v) for v in row))
        db.close()
    except Exception:
        pass
' 2>/dev/null || printf ''
            ;;
        node)
            TW_DBS="$dbs" TW_SQL="$sql" node -e '
const { DatabaseSync } = require("node:sqlite");
for (const p of process.env.TW_DBS.split("\n").filter(Boolean)) {
    try {
        const db = new DatabaseSync(p, { readOnly: true });
        for (const row of db.prepare(process.env.TW_SQL).all()) {
            console.log(Object.values(row).map(v => v === null ? "" : String(v)).join(" "));
        }
        db.close();
    } catch {}
}
' 2>/dev/null || printf ''
            ;;
        *) printf '' ;;
    esac
}

# tw_no_sqlite_note — why a SQLite-backed provider is unreadable, for the N/A row.
tw_no_sqlite_note() {
    printf 'no SQLite reader (need a working python3 or node >= 22)'
}

# tw_human_bytes <n> — 5242880 -> 5.0 MB, 2048 -> 2.0 KB, 42 -> 42 B.
tw_human_bytes() {
    awk -v b="$1" 'BEGIN {
        if (b >= 1048576)   printf "%.1f MB", b / 1048576;
        else if (b >= 1024) printf "%.1f KB", b / 1024;
        else                printf "%d B", b;
    }'
}

# tw_human_tokens <n> — 1234567 -> 1.2M, 30000 -> 30.0K, 42 -> 42.
tw_human_tokens() {
    awk -v t="$1" 'BEGIN {
        if (t >= 1000000)   printf "%.1fM", t / 1000000;
        else if (t >= 1000) printf "%.1fK", t / 1000;
        else                printf "%d", t;
    }'
}

# ── provider metadata ────────────────────────────────────────────────

provider_id() {
    case "$1" in
        0) echo "claude" ;;
        1) echo "codex"  ;;
        2) echo "gemini" ;;
        3) echo "kimi"   ;;
        4) echo "opencode" ;;
        5) echo "copilot" ;;
    esac
}

provider_name() {
    case "$1" in
        0) echo "Claude Code" ;;
        1) echo "Codex"       ;;
        2) echo "Gemini CLI"  ;;
        3) echo "Kimi Code CLI" ;;
        4) echo "opencode"    ;;
        # Short form on purpose: the provider tables are %-14s columns and the
        # official "GitHub Copilot CLI" overflows them. The full product name
        # lives in provider_label, which is printed unaligned.
        5) echo "Copilot CLI" ;;
    esac
}

provider_cli() {
    case "$1" in
        0) echo "claude" ;;
        1) echo "codex"  ;;
        2) echo "gemini" ;;
        3) echo "kimi"   ;;
        4) echo "opencode" ;;
        5) echo "copilot" ;;
    esac
}

provider_input_usd_per_mtok() {
    case "$1" in
        0) echo "4.00"  ;;  # Claude Opus 5.5 input (anthropic.com/pricing, checked 2026-10-04)
        1) echo "1.25"  ;;  # Codex (gpt-5-codex) input — VERIFY at openai.com/pricing
        2) echo "1.25"  ;;  # Gemini 2.5 Pro input — VERIFY at ai.google.dev/pricing
        3) echo "0.30"  ;;  # Kimi K2/Kimi Code input — VERIFY at platform.kimi.ai/pricing
        4) echo "3.00"  ;;  # opencode is model-agnostic (BYO provider) — representative input rate, VERIFY per your model
        # Copilot is NOT billed per token: it is a seat subscription plus AI
        # credits (premium requests on the legacy plan), and GitHub publishes no
        # per-token list price. This is a GPT-5-class input rate, so Copilot's $
        # column is an API-equivalent valuation, never an invoice. The unit that
        # IS billed — AI credits, read from total_nano_aiu — is surfaced in the
        # telemetry note. VERIFY against your plan and model.
        5) echo "1.25"  ;;
    esac
}

provider_label() {
    case "$1" in
        0) echo "Claude Opus 5.5"      ;;
        1) echo "Codex (gpt-5-codex)"  ;;
        2) echo "Gemini 2.5 Pro"        ;;
        3) echo "Kimi Code"             ;;
        4) echo "opencode (BYO model)"  ;;
        5) echo "GitHub Copilot CLI (seat + AI credits)" ;;
    esac
}

provider_config_dir() {
    case "$1" in
        0) tw_config_dir claude ;;
        1) tw_config_dir codex ;;
        2) tw_config_dir gemini ;;
        3) echo "$KIMI_CODE_HOME" ;;
        4) tw_config_dir opencode ;;
        5) echo "$COPILOT_HOME" ;;
    esac
}

provider_is_installed() {
    local cli
    cli=$(provider_cli "$1")
    command -v "$cli" >/dev/null 2>&1
}

# Trailing punctuation is stripped because CLIs disagree on how a version line
# ends: Copilot prints "GitHub Copilot CLI 1.0.83." (full stop, then a second
# line about updates), which would otherwise be compared as the literal
# "1.0.83." and never match a registry version.
provider_version() {
    local cli
    cli=$(provider_cli "$1")
    if ! command -v "$cli" >/dev/null 2>&1; then echo "-"; return; fi
    # A provider CLI reached through an npm .cmd shim can answer with CRLF; the
    # version is the last field, so the \r would ride along into every compare.
    "$cli" --version 2>/dev/null | tw_strip_cr | head -1 | sed 's/^[^0-9]*//' | awk '{print $1}' | sed 's/[.,;:]*$//' || true
}

# ── telemetry: total tokens saved per provider ────────────────────────
#
# Returns: human_readable|note|numeric_tokens
# Codex reads its own SQLite (real tokens_used per session).
# Gemini has no local token store → honest N/A.
# Claude telemetry is handled externally (RTK + context-mode + claude-mem
# are surfaced as tools, not as a single provider line).

provider_telemetry_total() {
    case "$1" in
        0) echo "N/A|Claude aggregated from tools (see per-tool rows)|0" ;;
        1) codex_telemetry_total ;;
        2) gemini_telemetry_total ;;
        3) kimi_telemetry_total ;;
        4) opencode_telemetry_total ;;
        5) copilot_telemetry_total ;;
    esac
}

provider_telemetry_monthly() {
    case "$1" in
        0) echo "" ;;  # Claude monthly from RTK — handled separately
        1) codex_telemetry_monthly ;;
        2) gemini_telemetry_monthly ;;
        3) kimi_telemetry_monthly ;;
        4) opencode_telemetry_monthly ;;
        5) copilot_telemetry_monthly ;;
    esac
}

# ── Codex native telemetry (SQLite) ───────────────────────────────────

# COALESCE keeps the first field non-NULL: rows are space-joined, so a leading
# NULL (empty table) would otherwise be eaten by `read` and shift COUNT into it.
readonly CODEX_SQL_TOTAL="SELECT COALESCE(SUM(tokens_used), 0), COUNT(*) FROM threads WHERE tokens_used > 0"
# SQL expression for the local calendar month (YYYY-MM) of a timestamp column.
# Stores disagree on the type: ISO text (with or without Z, both UTC), epoch
# seconds or epoch milliseconds. Every form is normalised to UTC and then
# shifted to local time, so a session at 23:30 on Sep 30 in UTC-4 stays in
# September instead of being filed under October.
tw_sql_local_month() {
    local c="$1"
    printf "strftime('%%Y-%%m', CASE WHEN typeof(%s) IN ('integer','real') THEN datetime(CASE WHEN %s > 100000000000 THEN %s / 1000 ELSE %s END, 'unixepoch') ELSE %s END, 'localtime')" "$c" "$c" "$c" "$c" "$c"
}

# shellcheck disable=SC2155  # tw_sql_local_month only echoes; it cannot fail
readonly CODEX_SQL_MONTHLY="SELECT $(tw_sql_local_month created_at) AS m,
           SUM(tokens_used), COUNT(*)
    FROM threads WHERE tokens_used > 0 AND created_at > 0
    GROUP BY m ORDER BY m"

codex_telemetry_total() {
    if [[ ! -f "$CODEX_STATE_DB" ]]; then
        echo "N/A|Codex state DB not found ($CODEX_STATE_DB)|0"; return
    fi
    if [[ "$(tw_sqlite_engine)" == "none" ]]; then
        echo "N/A|$(tw_no_sqlite_note) to read Codex DB|0"; return
    fi
    local tokens sessions
    read -r tokens sessions <<<"$(tw_sqlite_rows "$CODEX_STATE_DB" "$CODEX_SQL_TOTAL")"
    # Unreadable DB yields no rows; an empty one yields 0. Both are honest N/A.
    if [[ -z "${tokens:-}" || "$tokens" == "0" ]]; then
        echo "N/A|no Codex sessions with tokens|0"; return
    fi
    echo "$(tw_human_tokens "$tokens")|${sessions} Codex sessions (real tokens_used)|${tokens}"
}

codex_telemetry_monthly() {
    [[ -f "$CODEX_STATE_DB" ]] || { echo ""; return; }
    [[ "$(tw_sqlite_engine)" != "none" ]] || { echo ""; return; }
    tw_sqlite_rows "$CODEX_STATE_DB" "$CODEX_SQL_MONTHLY"
}

# ── Gemini telemetry — no local token store ───────────────────────────

gemini_telemetry_total() {
    if ! command -v gemini >/dev/null 2>&1; then
        echo "N/A|Gemini CLI not installed|0"; return
    fi
    # Gemini has no local token-count store (no SQLite, no history.jsonl with
    # token fields). It stores sessions server-side. Honest N/A until Google
    # exposes token counts via CLI or API.
    echo "N/A|no local token telemetry (Gemini stores sessions server-side)|0"
}

gemini_telemetry_monthly() {
    echo ""  # No monthly data available
}

# ── Kimi telemetry — no documented local token-count store ───────────

kimi_telemetry_total() {
    if ! command -v kimi >/dev/null 2>&1; then
        echo "N/A|Kimi Code CLI not installed|0"; return
    fi
    echo "N/A|no documented local token telemetry (${KIMI_CODE_HOME})|0"
}

kimi_telemetry_monthly() {
    echo ""  # No monthly data available
}

# ── opencode native telemetry (SQLite) ───────────────────────────────
# opencode records real per-session token usage in its Drizzle SQLite DB
# (session.tokens_input/output/reasoning, time_created in epoch ms).

# A NULL column would make the whole row NULL, and SUM would skip the row.
readonly OPENCODE_SQL_TOKENS="COALESCE(tokens_input,0)+COALESCE(tokens_output,0)+COALESCE(tokens_reasoning,0)"
readonly OPENCODE_SQL_TOTAL="SELECT COALESCE(SUM(${OPENCODE_SQL_TOKENS}), 0), COUNT(*)
    FROM session WHERE ${OPENCODE_SQL_TOKENS} > 0"
# shellcheck disable=SC2155  # tw_sql_local_month only echoes; it cannot fail
readonly OPENCODE_SQL_MONTHLY="SELECT $(tw_sql_local_month time_created) AS m,
           SUM(${OPENCODE_SQL_TOKENS}), COUNT(*)
    FROM session WHERE ${OPENCODE_SQL_TOKENS} > 0 AND time_created > 0
    GROUP BY m ORDER BY m"

opencode_telemetry_total() {
    if [[ ! -f "$OPENCODE_STATE_DB" ]]; then
        echo "N/A|opencode DB not found ($OPENCODE_STATE_DB)|0"; return
    fi
    if [[ "$(tw_sqlite_engine)" == "none" ]]; then
        echo "N/A|$(tw_no_sqlite_note) to read opencode DB|0"; return
    fi
    local tokens sessions
    read -r tokens sessions <<<"$(tw_sqlite_rows "$OPENCODE_STATE_DB" "$OPENCODE_SQL_TOTAL")"
    # Unreadable DB yields no rows; an empty one yields 0. Both are honest N/A.
    if [[ -z "${tokens:-}" || "$tokens" == "0" ]]; then
        echo "N/A|no opencode sessions with tokens|0"; return
    fi
    echo "$(tw_human_tokens "$tokens")|${sessions} opencode sessions (real token cols)|${tokens}"
}

opencode_telemetry_monthly() {
    [[ -f "$OPENCODE_STATE_DB" ]] || { echo ""; return; }
    [[ "$(tw_sqlite_engine)" != "none" ]] || { echo ""; return; }
    tw_sqlite_rows "$OPENCODE_STATE_DB" "$OPENCODE_SQL_MONTHLY"
}

# ── Copilot CLI native telemetry (SQLite) ─────────────────────────────
# Copilot CLI records one row per assistant call in `assistant_usage_events`,
# with the token breakdown AND `total_nano_aiu` — the AI-credit cost GitHub
# actually bills. Tokens go in the numeric field so the provider table stays
# comparable across CLIs; the credits go in the note, because that is the unit
# on the invoice and reporting only tokens would misstate what Copilot costs.

readonly COPILOT_SQL_TOKENS="COALESCE(input_tokens,0)+COALESCE(output_tokens,0)+COALESCE(reasoning_tokens,0)"
readonly COPILOT_SQL_TOTAL="SELECT COALESCE(SUM(${COPILOT_SQL_TOKENS}), 0), COUNT(DISTINCT session_id),
           COALESCE(SUM(COALESCE(total_nano_aiu,0)), 0)
    FROM assistant_usage_events"
# shellcheck disable=SC2155  # tw_sql_local_month only echoes; it cannot fail
readonly COPILOT_SQL_MONTHLY="SELECT $(tw_sql_local_month created_at) AS m, SUM(${COPILOT_SQL_TOKENS}), COUNT(DISTINCT session_id)
    FROM assistant_usage_events WHERE created_at IS NOT NULL
    GROUP BY m HAVING m IS NOT NULL AND SUM(${COPILOT_SQL_TOKENS}) > 0 ORDER BY m"

copilot_telemetry_total() {
    if [[ ! -f "$COPILOT_STATE_DB" ]]; then
        echo "N/A|Copilot session store not found ($COPILOT_STATE_DB)|0"; return
    fi
    if [[ "$(tw_sqlite_engine)" == "none" ]]; then
        echo "N/A|$(tw_no_sqlite_note) to read the Copilot DB|0"; return
    fi
    local tokens sessions nano credits
    read -r tokens sessions nano <<<"$(tw_sqlite_rows "$COPILOT_STATE_DB" "$COPILOT_SQL_TOTAL")"
    if [[ -z "${tokens:-}" || "$tokens" == "0" ]]; then
        echo "N/A|no Copilot sessions with token usage|0"; return
    fi
    credits="$(awk -v n="${nano:-0}" -v d="$COPILOT_NANO_AIU_PER_CREDIT" 'BEGIN { printf "%.2f", n / d }')"
    echo "$(tw_human_tokens "$tokens")|${sessions} Copilot sessions (real assistant_usage_events) - ${credits} AI credits billed|${tokens}"
}

copilot_telemetry_monthly() {
    [[ -f "$COPILOT_STATE_DB" ]] || { echo ""; return; }
    [[ "$(tw_sqlite_engine)" != "none" ]] || { echo ""; return; }
    tw_sqlite_rows "$COPILOT_STATE_DB" "$COPILOT_SQL_MONTHLY"
}
