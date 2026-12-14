#!/usr/bin/env bash
# claude-mem-python.sh — keep claude-mem's vector search on a Python that starts.
#
# claude-mem launches Chroma as `uvx --python <CLAUDE_MEM_PYTHON_VERSION> ...
# chroma-mcp` (default 3.13). When uv's interpreter for that version is broken
# (seen on Windows: a uv-managed 3.13 behind a dead junction), every prewarm
# exits 2, Chroma stays down and observations pile up unsynced.
#
# This probes the configured version with uv. If it does not start, it tries
# 3.12 then 3.11 and writes the first one that works into
# ~/.claude-mem/settings.json. A working version is never changed.
#
# Skipped (exit 0) when claude-mem is not installed, uv is missing, or
# CLAUDE_MEM_PYTHON_VERSION is set in the environment (it overrides the file).
#
# Usage: claude-mem-python.sh
# Exit:  0 working, fixed or skipped; 1 no candidate Python starts.

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR
# shellcheck source=lib/osdetect.sh
source "${SCRIPT_DIR}/lib/osdetect.sh"

# Overridable so tests can stub uv.
readonly UV_BIN="${TW_UV_BIN:-uv}"
readonly MEM_DIR="${HOME}/.claude-mem"
readonly MEM_SETTINGS="${MEM_DIR}/settings.json"
readonly INSTALLED_PLUGINS="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}/plugins/installed_plugins.json"
readonly MEM_SLUG="claude-mem@thedotmack"
# claude-mem's own default when its settings name none.
readonly MEM_DEFAULT_PYTHON="3.13"
readonly FALLBACKS="3.12 3.11"

say()  { printf '==> %s\n' "$*"; }
warn() { printf '!! %s\n' "$*" >&2; }

# Same interpreter discovery uvx uses; downloads the version if uv may.
python_starts() {
    "$UV_BIN" run --no-project --quiet --python "$1" -- python -c "import sys" >/dev/null 2>&1
}

configured_version() {
    [[ -f "$MEM_SETTINGS" ]] || return 0
    node -e '
        try {
            const s = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8"));
            process.stdout.write(String(s.CLAUDE_MEM_PYTHON_VERSION || ""));
        } catch (e) {}
    ' "$(tw_node_path "$MEM_SETTINGS")"
}

write_version() {
    mkdir -p "$MEM_DIR"
    node -e '
        const fs = require("fs"), f = process.argv[1];
        let s = {};
        try { s = JSON.parse(fs.readFileSync(f, "utf8")); } catch (e) {}
        s.CLAUDE_MEM_PYTHON_VERSION = process.argv[2];
        fs.writeFileSync(f, JSON.stringify(s, null, 2) + "\n");
    ' "$(tw_node_path "$MEM_SETTINGS")" "$1"
}

[[ -f "$INSTALLED_PLUGINS" ]] && grep -q "\"${MEM_SLUG}\"" "$INSTALLED_PLUGINS" || exit 0
command -v "$UV_BIN" >/dev/null 2>&1 || exit 0
if [[ -n "${CLAUDE_MEM_PYTHON_VERSION:-}" ]]; then
    say "claude-mem Python pinned by environment (${CLAUDE_MEM_PYTHON_VERSION}) — not checked"
    exit 0
fi

current="$(configured_version)"
current="${current:-$MEM_DEFAULT_PYTHON}"
python_starts "$current" && exit 0

warn "claude-mem: Python ${current} does not start under uv — Chroma vector search would fail"
for v in $FALLBACKS; do
    [[ "$v" == "$current" ]] && continue
    if python_starts "$v"; then
        write_version "$v"
        say "claude-mem: CLAUDE_MEM_PYTHON_VERSION set to ${v} in ${MEM_SETTINGS} (restart: npx claude-mem restart)"
        exit 0
    fi
done
warn "claude-mem: no working Python among ${current} ${FALLBACKS} — fix uv (uv python install --reinstall ${current})"
exit 1
