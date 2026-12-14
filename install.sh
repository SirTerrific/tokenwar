#!/usr/bin/env bash
# tokenwar one-shot installer.
#
#   curl -fsSL https://raw.githubusercontent.com/SirTerrific/tokenwar/main/install.sh | bash
#   curl -fsSL .../install.sh | bash -s -- --with-plugins   # + the 4 plugins
#   curl -fsSL .../install.sh | bash -s -- --all            # + plugins + RTK + pxpipe + graphify + OpenWiki
#
# Does:
#   1. git clone https://github.com/SirTerrific/tokenwar ~/.claude/skills/tokenwar
#   2. chmod +x scripts/*.sh
#   3. patch ~/.claude/settings.json to wire the statusLine
#   4. wire the tokenwar/codex/gemini/kimi/opencode/copilot shell functions
#   5. opt-in installs (none by default — no surprise mutation):
#      --with-plugins  marketplace add + install + enable the 4 Claude Code
#                      plugins (context-mode, claude-mem, caveman, ponytail),
#                      with anti-clobber re-enable.
#      --with-rtk      install the latest RTK binary (scripts/rtk-update.sh:
#                      prebuilt, no toolchain, Windows too), then wire its hook.
#      --with-pxpipe  install the latest pxpipe proxy npm package.
#      --with-graphify install the graphify CLI (PyPI `graphifyy`) and register
#                      its assistant skill via `graphify install`.
#      --with-openwiki install the latest OpenWiki CLI. Repository initialization
#                      remains explicit because it writes docs and invokes an LLM.
#      --with-copilot  point the installed tools at GitHub Copilot CLI's own
#                      extension points (hook / skills / MCP) via copilot.sh.
#      --all           plugins + RTK + pxpipe + graphify + OpenWiki + Copilot wiring. After
#                      plugins/RTK, RTK's hook is wired via `rtk init -g`.
#      Without any flag, plugin/RTK setup is left to /tokenwar activate.
#
# Idempotent: re-running pulls the latest tokenwar and only patches settings.json
# if the statusLine is not already pointing at the tokenwar script.

set -euo pipefail

REPO_URL="${TOKENWAR_REPO_URL:-https://github.com/SirTerrific/tokenwar}"
INSTALL_DIR="${TOKENWAR_DIR:-$HOME/.claude/skills/tokenwar}"
SETTINGS_JSON="$HOME/.claude/settings.json"
# How the statusLine and the rc functions spell the install dir. The default keeps
# the portable ~ / $HOME form; a custom TOKENWAR_DIR is written out in full so
# every command points at the checkout that was actually cloned.
if [[ "$INSTALL_DIR" == "$HOME/.claude/skills/tokenwar" ]]; then
    # shellcheck disable=SC2088  # literal ~ on purpose: written to the user's shell config
    TW_STATUS_DIR='~/.claude/skills/tokenwar'
    TW_RC_DIR='$HOME/.claude/skills/tokenwar'
    STATUSLINE_CMD='bash ~/.claude/skills/tokenwar/scripts/tokenwar-statusline.sh'
else
    TW_STATUS_DIR="$INSTALL_DIR"
    TW_RC_DIR="$INSTALL_DIR"
    STATUSLINE_CMD="bash '$INSTALL_DIR/scripts/tokenwar-statusline.sh'"
fi

readonly CLAUDE_BIN="claude"
# The 4 Claude Code plugins of the stack, paired with the upstream marketplace
# repo each is published from. RTK is intentionally absent — it is a Rust binary
# + settings hook, not a plugin.
readonly PLUGIN_MARKETPLACES=(
    "mksglu/context-mode"
    "thedotmack/claude-mem"
    "JuliusBrussee/caveman"
    "DietrichGebert/ponytail"
)
readonly PLUGIN_SLUGS=(
    "context-mode@context-mode"
    "claude-mem@thedotmack"
    "caveman@caveman"
    "ponytail@ponytail"
)

# RTK binary install (--with-rtk) goes through scripts/rtk-update.sh, the same
# script `tokenwar upgrade` uses: rtk's official installer on Linux/macOS, the
# sha256-checked release zip on Windows (rtk's installer refuses Windows). Both
# install the latest release into ~/.local/bin.
readonly RTK_BIN="rtk"
# opencode has no Claude-Code-style hook system, so RTK ships a dedicated
# opencode plugin (`rtk init -g --opencode` writes ~/.config/opencode/plugins/rtk.ts).
# Without it, RTK never rewrites bash inside opencode and saves zero tokens there.
readonly OPENCODE_BIN="opencode"
readonly RTK_UPDATE_SCRIPT_REL="scripts/rtk-update.sh"
readonly RTK_LOCAL_BIN="$HOME/.local/bin"
readonly NPM_BIN="npm"
readonly PXPIPE_BIN="pxpipe"
# Every component installs at its latest published version: a pin goes stale
# silently (pxpipe sat at 0.10.0 while 0.14.0 shipped). `tokenwar upgrade` keeps
# them current afterwards.
readonly PXPIPE_NPM_SPEC="pxpipe-proxy@latest"
readonly USER_LOCAL_BIN="$HOME/.local/bin"

# graphify (--with-graphify): the repo/doc structure lane. Published on PyPI as
# `graphifyy` — the plain `graphify` name there is an unaffiliated package, per
# upstream's README — while the installed command stays `graphify`. Installed
# through an isolated-env manager when one exists (uv tool, then pipx): a plain
# `pip install` into a shared environment is what produces the upstream
# "ModuleNotFoundError: No module named 'graphify'" report, because the skill
# resolves its interpreter at runtime and can land on a different env.
readonly UV_BIN="uv"
readonly PIPX_BIN="pipx"
readonly PIP_BIN="pip"
readonly GRAPHIFY_BIN="graphify"
readonly GRAPHIFY_PYPI_PACKAGE="graphifyy"

# OpenWiki is shared project memory. Installation is safe; generating a wiki
# remains a deliberate per-repository action because it invokes an LLM.
readonly OPENWIKI_BIN="openwiki"
readonly OPENWIKI_NPM_SPEC="openwiki@latest"

# Copilot wiring (--with-copilot). The tools are published for Claude Code and
# do not reach Copilot for free; copilot.sh points each at Copilot's own
# extension point. It is idempotent and no-ops when the CLI is absent.
readonly COPILOT_BIN="copilot"
readonly COPILOT_WIRE_SCRIPT_REL="scripts/copilot.sh"
# Shell-integration block markers — used to idempotently inject/remove the
# `tokenwar`, `codex`, `gemini`, `kimi`, and `opencode` wrapper functions in the
# user's shell rc.
readonly TW_RC_BEGIN="# >>> tokenwar shell integration >>>"
readonly TW_RC_END="# <<< tokenwar shell integration <<<"

# context-mode routing block in the user's global CLAUDE.md (--with-plugins).
# HTML comments, so the markers do not render; same strip-and-append contract as
# the shell-integration block above.
readonly CLAUDE_MD="$HOME/.claude/CLAUDE.md"
readonly TW_MD_BEGIN="<!-- >>> tokenwar context-mode routing >>> -->"
readonly TW_MD_END="<!-- <<< tokenwar context-mode routing <<< -->"
readonly WRAPPED_PROVIDER_CLIS=(
    "codex"
    "gemini"
    "kimi"
    "opencode"
    "copilot"
)

# Deliberately duplicated from scripts/lib/osdetect.sh: this script is piped
# straight from curl into bash, so it runs before the repo it clones exists and
# cannot source anything out of it. Keep the two in sync — note that $OSTYPE is
# "cygwin" under Git Bash too, so it is not a usable signal on its own.
tw_is_windows() {
    [[ "${OS:-}" == "Windows_NT" ]] && return 0
    case "$(uname -s 2>/dev/null)" in
        MINGW*|MSYS*|CYGWIN*) return 0 ;;
    esac
    return 1
}

# A path the native Windows node can open. MSYS usually rewrites POSIX paths as
# it spawns a native process, but MSYS_NO_PATHCONV=1 turns that off and the
# failure is silent — node would just see no settings.json and write a fresh one
# over the user's config. Mirrors tw_node_path in osdetect.sh.
tw_node_path() {
    if tw_is_windows && command -v cygpath >/dev/null 2>&1; then
        cygpath -m "$1" 2>/dev/null || printf '%s' "$1"
        return
    fi
    printf '%s' "$1"
}

# Windows path to a bash.exe that Claude Code — itself a native Windows process
# — can spawn for the statusLine. Mirrors tw_bash_path in osdetect.sh.
tw_win_bash_path() {
    local candidate probe self
    if [[ -n "${EXEPATH:-}" ]]; then
        candidate="${EXEPATH%\\}\\bash.exe"
        probe="$(cygpath -u "$candidate" 2>/dev/null || printf '')"
        if [[ -n "$probe" && -x "$probe" ]]; then printf '%s' "$candidate"; return 0; fi
    fi
    for candidate in "C:\\Program Files\\Git\\bin\\bash.exe" "C:\\Program Files (x86)\\Git\\bin\\bash.exe"; do
        probe="$(cygpath -u "$candidate" 2>/dev/null || printf '')"
        if [[ -n "$probe" && -x "$probe" ]]; then printf '%s' "$candidate"; return 0; fi
    done
    self="$(command -v bash 2>/dev/null || printf '')"
    if [[ -n "$self" ]]; then
        cygpath -w "$self" 2>/dev/null || printf '%s' "$self"
        return 0
    fi
    return 1
}

color()  { printf '\033[%sm%s\033[0m' "$1" "$2"; }
green()  { color 32 "$1"; }
yellow() { color 33 "$1"; }
red()    { color 31 "$1"; }
say()    { printf '%s %s\n' "$(green '==>')" "$*"; }
warn()   { printf '%s %s\n' "$(yellow '!!')" "$*" >&2; }
die()    { printf '%s %s\n' "$(red 'ERR')" "$*" >&2; exit 1; }

# A requested tool that did not install. Same output as warn, but remembered so
# the end of the run can say so and exit non-zero: a green "installed" with a
# failed tool inside fooled agents that only look at the exit code.
INSTALL_FAILURES=""
fail() { warn "$@"; INSTALL_FAILURES="${INSTALL_FAILURES}  - $1"$'\n'; }
# Requested step that was skipped on purpose (missing prerequisite). Exit stays 0.
INSTALL_SKIPPED=""
skip() { warn "$@"; INSTALL_SKIPPED="${INSTALL_SKIPPED}  - $1"$'\n'; }

# npm install -g, keeping npm's output. A distro Node has a root-owned global
# prefix, so the usual failure for a normal user is EACCES: say how to fix it
# instead of blaming the Node version. Sets NPM_HINT on failure.
NPM_HINT=""
npm_global_install() {
    local out
    NPM_HINT=""
    if out="$("$NPM_BIN" install -g "$1" 2>&1)"; then return 0; fi
    case "$out" in
        *EACCES*|*"permission denied"*)
            NPM_HINT="npm cannot write to its global prefix ($("$NPM_BIN" config get prefix 2>/dev/null)). Use a user prefix: npm config set prefix ~/.npm-global, add ~/.npm-global/bin to PATH, then re-run." ;;
    esac
    return 1
}

WITH_PLUGINS=false
WITH_RTK=false
WITH_PXPIPE=false
WITH_GRAPHIFY=false
WITH_OPENWIKI=false
WITH_COPILOT=false
for arg in "$@"; do
    case "$arg" in
        --with-plugins)  WITH_PLUGINS=true ;;
        --with-rtk)      WITH_RTK=true ;;
        --with-pxpipe)   WITH_PXPIPE=true ;;
        --with-graphify) WITH_GRAPHIFY=true ;;
        --with-openwiki) WITH_OPENWIKI=true ;;
        --with-copilot)  WITH_COPILOT=true ;;
        --all)           WITH_PLUGINS=true; WITH_RTK=true; WITH_PXPIPE=true; WITH_GRAPHIFY=true; WITH_OPENWIKI=true; WITH_COPILOT=true ;;
        -h|--help)
            printf 'Usage: install.sh [--with-plugins] [--with-rtk] [--with-pxpipe] [--with-graphify] [--with-openwiki] [--with-copilot] [--all]\n'
            printf '  --with-plugins   install+enable the 4 Claude Code plugins (incl. ponytail)\n'
            printf '  --with-rtk       install the RTK binary (official prebuilt installer) + wire its hook\n'
            printf '  --with-pxpipe    install pxpipe proxy (%s)\n' "$PXPIPE_NPM_SPEC"
            printf '  --with-graphify  install the graphify CLI (PyPI %s) + register its skill\n' "$GRAPHIFY_PYPI_PACKAGE"
            printf '  --with-openwiki install OpenWiki (%s); per-repo initialization stays explicit\n' "$OPENWIKI_NPM_SPEC"
            printf '  --with-copilot   wire the installed tools into GitHub Copilot CLI\n'
            printf '  --all            all of the above\n'
            exit 0 ;;
        *) die "unknown argument: $arg (supported: --with-plugins, --with-rtk, --with-pxpipe, --with-graphify, --with-openwiki, --with-copilot, --all)" ;;
    esac
done

command -v git >/dev/null  || die "git is required"
command -v node >/dev/null || die "node is required (used to patch settings.json)"

# 1. clone or update
if [[ -d "$INSTALL_DIR/.git" ]]; then
    say "Updating existing tokenwar checkout at $INSTALL_DIR"
    git -C "$INSTALL_DIR" pull --ff-only
elif [[ -e "$INSTALL_DIR" ]]; then
    # Directory (or file) exists but is NOT a git checkout — e.g. an older
    # manual copy. `git clone` refuses a non-empty target, so move the old
    # one aside (never silently delete the user's data) and clone fresh.
    backup="${INSTALL_DIR}.bak-$(date +%Y%m%d-%H%M%S)"
    warn "$INSTALL_DIR exists but is not a git checkout — backing it up to $backup"
    mv "$INSTALL_DIR" "$backup" || die "could not move $INSTALL_DIR aside"
    say "Cloning tokenwar into $INSTALL_DIR"
    mkdir -p "$(dirname "$INSTALL_DIR")"
    git clone "$REPO_URL" "$INSTALL_DIR"
else
    say "Cloning tokenwar into $INSTALL_DIR"
    mkdir -p "$(dirname "$INSTALL_DIR")"
    git clone "$REPO_URL" "$INSTALL_DIR"
fi

# 2. chmod scripts
say "Marking scripts executable"
chmod +x "$INSTALL_DIR"/scripts/*.sh

# 3. patch settings.json (statusLine)
#
# Claude Code spawns this command itself, outside any Git Bash session, so on
# Windows a bare `bash` may not resolve and `~` is not expanded by the caller.
# Name the interpreter by its full Windows path and let bash do the expansion.
# -c rather than -lc: the statusLine renders constantly, and everything it needs
# (node, claude, rtk in ~/.local/bin) is already on the Windows PATH.
if tw_is_windows; then
    win_bash="$(tw_win_bash_path || printf '')"
    if [[ -n "$win_bash" ]]; then
        STATUSLINE_CMD="\"${win_bash}\" -c '${TW_STATUS_DIR}/scripts/tokenwar-statusline.sh'"
    else
        warn "could not locate a Windows bash.exe — leaving the POSIX statusLine command; install Git for Windows and re-run"
    fi
fi

say "Wiring statusLine in $SETTINGS_JSON"
mkdir -p "$(dirname "$SETTINGS_JSON")"
[[ -f "$SETTINGS_JSON" ]] || echo '{}' > "$SETTINGS_JSON"

SETTINGS_JSON="$(tw_node_path "$SETTINGS_JSON")" STATUSLINE_CMD="$STATUSLINE_CMD" node --input-type=module -e '
import { readFileSync, writeFileSync, copyFileSync } from "fs";
const path = process.env.SETTINGS_JSON;
const desired = process.env.STATUSLINE_CMD;
let cfg = {};
try { cfg = JSON.parse(readFileSync(path, "utf8")); } catch (e) {
    // Never rewrite a file we could not parse: that would drop every hook,
    // permission and env key the user has. Leave it for them to fix.
    console.error(`    ${path} is not valid JSON (${e.message}) — statusLine not wired, file left untouched`);
    process.exit(1);
}
const already = cfg.statusLine && cfg.statusLine.type === "command" && cfg.statusLine.command === desired;
if (already) {
    console.log("    statusLine already wired — leaving settings.json alone");
    process.exit(0);
}
const stamp = new Date().toISOString().replace(/[:.]/g, "-");
copyFileSync(path, `${path}.bak-${stamp}`);
cfg.statusLine = { type: "command", command: desired };
writeFileSync(path, JSON.stringify(cfg, null, 2) + "\n");
console.log(`    patched (backup at ${path}.bak-${stamp})`);
' || warn "statusLine skipped — fix $SETTINGS_JSON and re-run install.sh"

# tw_strip_block <file> <begin> <end> — print <file> without the block between the
# two marker lines. Callers check first that a BEGIN marker has its END.
tw_strip_block() {
    TW_BEGIN="$2" TW_END="$3" awk '
        $0 == ENVIRON["TW_BEGIN"] { skip = 1 }
        skip != 1 { print }
        $0 == ENVIRON["TW_END"]   { skip = 0 }
    ' "$1"
}

# 4. wire shell integration (tokenwar + provider functions) into shell rc.
#
# Claude Code shows the native statusLine; Codex, Gemini, Kimi, opencode, and
# GitHub Copilot CLI do not expose a status-bar API, so we wrap their launch with
# a banner + reminder. The `tokenwar` function makes `tokenwar status` work in
# any shell.
# Idempotent: an existing tokenwar block is replaced, never duplicated.
wire_shell_rc() {
    local rc_file="$1"
    [[ -f "$rc_file" ]] || return 0

    # Strip any previous tokenwar block (between markers) to a temp copy.
    # A BEGIN marker with no END would make awk drop the rest of the file.
    if grep -qxF "$TW_RC_BEGIN" "$rc_file" && ! grep -qxF "$TW_RC_END" "$rc_file"; then
        warn "$rc_file: tokenwar block has no END marker - not touching it"; return 1
    fi
    local tmp
    tmp="$(mktemp "${rc_file}.tokenwar.XXXXXX")" || { warn "mktemp failed for $rc_file"; return 1; }
    tw_strip_block "$rc_file" "$TW_RC_BEGIN" "$TW_RC_END" > "$tmp" || { warn "could not rewrite $rc_file"; rm -f "$tmp"; return 1; }

    # Append a fresh block. ~/.local/bin is where --with-rtk and --with-pxpipe
    # drop their binaries; on many systems (notably macOS) it is not on PATH by
    # default, so the block exports it — otherwise rtk/pxpipe install "succeeds"
    # but every later `command -v rtk` returns nothing and the hooks/scrips break.
    {
        printf '%s\n' "$TW_RC_BEGIN"
        printf '%s\n' 'case ":$PATH:" in *":'"$USER_LOCAL_BIN"':"*) : ;; *) export PATH="'"$USER_LOCAL_BIN"':$PATH" ;; esac'
        printf '%s\n' "tokenwar() { command bash \"${TW_RC_DIR}/scripts/tokenwar.sh\" \"\$@\"; }"
        # Claude Code behind pxpipe (pxpipe-claude.sh starts the proxy, or falls
        # back to plain claude). Shell-only: the desktop app never reads this.
        printf '%s\n' "claude() { command bash \"${TW_RC_DIR}/scripts/pxpipe-claude.sh\" \"\$@\"; }"
        local provider_cli
        for provider_cli in "${WRAPPED_PROVIDER_CLIS[@]}"; do
            printf '%s\n' "${provider_cli}() { command bash \"${TW_RC_DIR}/scripts/tokenwar-launch.sh\" ${provider_cli} \"\$@\"; command ${provider_cli} \"\$@\"; }"
        done
        printf '%s\n' "$TW_RC_END"
    } >> "$tmp"

    # cat > keeps a symlinked dotfile a symlink and keeps its mode (mv would not).
    if ! cat "$tmp" > "$rc_file"; then
        warn "could not write $rc_file"; rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
    say "Wired tokenwar/claude/codex/gemini/kimi/opencode/copilot shell functions in $rc_file"
}

# --with-plugins: tell Claude when to use context-mode's sandbox.
#
# context-mode only saves tokens when Claude routes a large output through
# ctx_execute — and left alone it rarely does: on the reference machine its
# sandbox ran in 17 of 177 sessions. RTK owns the single Bash hook (check.sh R1),
# so Bash output never reaches context-mode on its own. These lines name the
# cases worth the sandbox and keep Bash for short or state-changing commands,
# which RTK still compresses. Written only when the plugins are installed: a
# global instruction for a tool the user does not have would be noise.
# Idempotent: an existing tokenwar block is replaced, never duplicated.
wire_claude_md() {
    mkdir -p "$(dirname "$CLAUDE_MD")" && touch "$CLAUDE_MD" \
        || { warn "could not create $CLAUDE_MD"; return 1; }
    # A BEGIN marker with no END would make awk drop the rest of the file.
    if grep -qxF "$TW_MD_BEGIN" "$CLAUDE_MD" && ! grep -qxF "$TW_MD_END" "$CLAUDE_MD"; then
        warn "$CLAUDE_MD: tokenwar block has no END marker - not touching it"; return 1
    fi
    local tmp
    tmp="$(mktemp "${CLAUDE_MD}.tokenwar.XXXXXX")" || { warn "mktemp failed for $CLAUDE_MD"; return 1; }
    tw_strip_block "$CLAUDE_MD" "$TW_MD_BEGIN" "$TW_MD_END" > "$tmp" || { warn "could not rewrite $CLAUDE_MD"; rm -f "$tmp"; return 1; }
    {
        printf '%s\n' "$TW_MD_BEGIN"
        printf '%s\n' '# context-mode — large output goes to the sandbox'
        printf '%s\n' 'Use `ctx_execute`, `ctx_execute_file` or `ctx_batch_execute` instead of Bash or Read whenever the output will be large or must be filtered, counted or summarized: logs, test or build output, `git log` or diffs across many files, JSON and API responses, large files, recursive searches. Print only the derived answer.'
        printf '%s\n' 'Keep Bash for short output and for commands that change state (git commit/push, mkdir, mv). RTK still compresses every Bash call; the two do not conflict.'
        printf '%s\n' "$TW_MD_END"
    } >> "$tmp"
    if ! cat "$tmp" > "$CLAUDE_MD"; then
        warn "could not write $CLAUDE_MD"; rm -f "$tmp"; return 1
    fi
    rm -f "$tmp"
    say "Wired context-mode routing into $CLAUDE_MD"
}

# Print the ids of every currently-enabled plugin, one per line (from
# `claude plugin list --json`). Empty on any failure.
list_enabled_ids() {
    "$CLAUDE_BIN" plugin list --json 2>/dev/null | node --input-type=module -e '
        let s = "";
        process.stdin.on("data", d => s += d).on("end", () => {
            let arr = [];
            try { arr = JSON.parse(s || "[]"); } catch {}
            for (const p of arr) if (p && p.enabled) console.log(p.id);
        });
    ' 2>/dev/null || true
}

# Install scope (user|local|project|managed) of one plugin id, empty if unknown.
# Duplicated from scripts/lib/plugins.sh (this script is piped from curl).
plugin_scope() {
    "$CLAUDE_BIN" plugin list --json 2>/dev/null | PLUGIN_QUERY="$1" node --input-type=module -e '
        let s = "";
        process.stdin.on("data", d => s += d).on("end", () => {
            let arr = []; try { arr = JSON.parse(s || "[]"); } catch {}
            const e = arr.find(p => p && p.id === process.env.PLUGIN_QUERY);
            if (e && e.scope) console.log(e.scope);
        });
    ' 2>/dev/null || true
}

# Enable one plugin at the scope it is installed at (a bare enable targets user scope).
enable_plugin() {
    local scope
    scope="$(plugin_scope "$1")"
    if [[ -n "$scope" ]]; then
        "$CLAUDE_BIN" plugin enable "$1" --scope "$scope" >/dev/null 2>&1 || true
    else
        "$CLAUDE_BIN" plugin enable "$1" >/dev/null 2>&1 || true
    fi
}

# --with-plugins: register marketplaces, then install + enable the 4 plugins.
# Anti-clobber (gotcha 2026-05-18): the first `claude plugin enable` materialises
# enabledPlugins in settings.json and can flip implicitly-enabled plugins to
# disabled — so we snapshot the enabled set first and re-enable any that drop.
install_plugins() {
    if ! command -v "$CLAUDE_BIN" >/dev/null 2>&1; then
        skip "claude CLI not found — skipping --with-plugins. Install Claude Code, then re-run with --with-plugins (or use /tokenwar activate)."
        return 0
    fi
    say "Installing the stack's 4 Claude Code plugins (--with-plugins)"

    local mp
    for mp in "${PLUGIN_MARKETPLACES[@]}"; do
        "$CLAUDE_BIN" plugin marketplace add "$mp" >/dev/null 2>&1 \
            || warn "marketplace add $mp failed (may already be registered)"
    done

    local before_enabled
    before_enabled="$(list_enabled_ids)"

    local slug
    for slug in "${PLUGIN_SLUGS[@]}"; do
        "$CLAUDE_BIN" plugin install "$slug" >/dev/null 2>&1 || warn "install $slug failed"
        enable_plugin "$slug"
    done

    local now_enabled id
    now_enabled="$(list_enabled_ids)"
    while IFS= read -r id; do
        [[ -z "$id" ]] && continue
        if ! grep -qxF "$id" <<<"$now_enabled"; then
            warn "re-enabling $id (clobbered by plugin enable)"
            enable_plugin "$id"
        fi
    done <<<"$before_enabled"

    say "Plugins installed + enabled. Restart Claude Code to load them."
}

# Wire RTK's hook. `rtk init -g --auto-patch --hook-only` is non-interactive
# (the bare `rtk init -g` is interactive and blocks waiting for input, which
# the previous `>/dev/null 2>&1` made invisible — the install silently exited
# without writing the hook). --hook-only skips the RTK.md file; --auto-patch
# patches ~/.claude/settings.json without prompting. No-op when the binary
# isn't installed.
#
# RTK's Claude Code hook only rewrites bash INSIDE Claude Code — opencode uses a
# separate plugin runtime and never sees it. So when opencode is present we also
# install RTK's native opencode plugin, otherwise RTK saves zero tokens there.
wire_rtk_hook() {
    if command -v "$RTK_BIN" >/dev/null 2>&1; then
        say "Wiring RTK hook (rtk init -g --auto-patch --hook-only)"
        "$RTK_BIN" init -g --auto-patch --hook-only >/dev/null 2>&1 || warn "rtk init -g --auto-patch --hook-only failed — run it manually"
        if command -v "$OPENCODE_BIN" >/dev/null 2>&1; then
            say "Installing RTK opencode plugin (rtk init -g --opencode)"
            "$RTK_BIN" init -g --opencode >/dev/null 2>&1 \
                || warn "rtk init -g --opencode failed — run it manually (restart opencode after)"
        fi
    else
        warn "rtk binary not found — install it with --with-rtk (or run \`rtk init -g\` after installing the RTK CLI)."
    fi
}

# --with-rtk: install the latest RTK binary, then wire its hook. RTK ships
# prebuilt binaries for every major platform, so there is no toolchain to set
# up — no cargo, no compiling.
install_rtk() {
    if command -v "$RTK_BIN" >/dev/null 2>&1; then
        say "RTK already installed ($("$RTK_BIN" --version 2>/dev/null || echo present)) — skipping install"
        return 0
    fi
    local update_script="${INSTALL_DIR}/${RTK_UPDATE_SCRIPT_REL}"
    if [[ ! -f "$update_script" ]]; then
        warn "RTK installer script not found at $update_script — see https://github.com/rtk-ai/rtk"
        return 0
    fi

    bash "$update_script" || warn "rtk install failed — see https://github.com/rtk-ai/rtk"
    # rtk drops the binary in ~/.local/bin; make it visible to this process.
    case ":$PATH:" in *":$RTK_LOCAL_BIN:"*) : ;; *) PATH="$RTK_LOCAL_BIN:$PATH" ;; esac

    command -v "$RTK_BIN" >/dev/null 2>&1 \
        && say "RTK installed ($("$RTK_BIN" --version 2>/dev/null || echo ok))." \
        || warn "RTK install failed — see https://github.com/rtk-ai/rtk for manual steps."
}

# --with-pxpipe: install pxpipe via its published npm package. pxpipe is a
# provider proxy that turns selected prompt/context text into PNG payloads and
# records proxy-side savings in ~/.pxpipe/events.jsonl.
install_pxpipe() {
    if command -v "$PXPIPE_BIN" >/dev/null 2>&1; then
        say "pxpipe already installed ($("$PXPIPE_BIN" --version 2>/dev/null || echo present)) — skipping install"
        return 0
    fi
    if ! command -v "$NPM_BIN" >/dev/null 2>&1; then
        fail "npm not found — cannot install pxpipe. Install Node.js 22+ (https://nodejs.org), then re-run. See https://github.com/teamchong/pxpipe"
        return 0
    fi

    say "Installing pxpipe via npm ($PXPIPE_NPM_SPEC)"
    npm_global_install "$PXPIPE_NPM_SPEC" || {
        fail "pxpipe install failed — ${NPM_HINT:-see https://github.com/teamchong/pxpipe}"
        return 0
    }

    if ! command -v "$PXPIPE_BIN" >/dev/null 2>&1; then
        local npm_prefix npm_pxpipe link_target
        npm_prefix="$("$NPM_BIN" config get prefix 2>/dev/null || echo "")"
        # npm's global bin directory is <prefix>/bin on POSIX but <prefix> itself
        # on Windows, where the shims (pxpipe, pxpipe.cmd, pxpipe.ps1) sit at the
        # top level. Probing <prefix>/bin there finds nothing and silently skips
        # the whole fallback.
        if tw_is_windows && [[ -n "$npm_prefix" ]]; then
            npm_prefix="$(cygpath -u "$npm_prefix" 2>/dev/null || printf '%s' "$npm_prefix")"
            npm_pxpipe="${npm_prefix}/${PXPIPE_BIN}"
        else
            npm_pxpipe="${npm_prefix}/bin/${PXPIPE_BIN}"
        fi
        link_target="${USER_LOCAL_BIN}/${PXPIPE_BIN}"
        if [[ -n "$npm_prefix" && -x "$npm_pxpipe" ]]; then
            mkdir -p "$USER_LOCAL_BIN" || {
                warn "could not create $USER_LOCAL_BIN"
                return 0
            }
            # When npm's prefix resolves to USER_LOCAL_BIN (e.g. both are
            # ~/.local), source and target are the SAME file and `ln -sfn src dst`
            # would create a self-referential symlink (dst -> dst), breaking
            # `command -v`. In that case the binary is already where we want it —
            # nothing to link.
            # NB: canonicalize via the PARENT dir — `cd` onto a file path fails,
            # so `cd "$file" && pwd -P` yields "" for both sides and would skip
            # the link even when the paths differ. Resolve dirname, keep basename.
            local src_canon dst_canon
            src_canon="$(cd "$(dirname "$npm_pxpipe")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename "$npm_pxpipe")")"
            dst_canon="$(cd "$(dirname "$link_target")" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$(basename "$link_target")")"
            if [[ -n "$src_canon" && "$src_canon" == "$dst_canon" ]]; then
                : # same file — skip the symlink
            elif tw_is_windows; then
                # MSYS turns `ln -s` into a silent file COPY unless the user has
                # Developer Mode on or MSYS=winsymlinks:nativestrict, so a link
                # here is a half-truth. npm's prefix is on PATH by default on
                # Windows anyway; copy the shim only if it somehow is not.
                cp -f "$npm_pxpipe" "$link_target" \
                    || warn "could not copy pxpipe into $USER_LOCAL_BIN"
            else
                ln -sfn "$npm_pxpipe" "$link_target" \
                    || warn "could not link pxpipe into $USER_LOCAL_BIN"
            fi
        fi
    fi

    command -v "$PXPIPE_BIN" >/dev/null 2>&1 \
        && say "pxpipe installed ($("$PXPIPE_BIN" --version 2>/dev/null || echo ok))." \
        || warn "pxpipe install finished, but pxpipe is not on PATH. Add npm's global bin directory or $USER_LOCAL_BIN to PATH."
}

# --with-graphify: install the graphify CLI, then register its assistant skill.
# Both halves are required — the CLI alone builds graphs no agent knows to query.
install_graphify() {
    if command -v "$GRAPHIFY_BIN" >/dev/null 2>&1; then
        say "graphify already installed ($("$GRAPHIFY_BIN" --version 2>/dev/null || echo present)) — skipping install"
    elif command -v "$UV_BIN" >/dev/null 2>&1; then
        say "Installing graphify via uv tool ($GRAPHIFY_PYPI_PACKAGE)"
        "$UV_BIN" tool install "$GRAPHIFY_PYPI_PACKAGE" >/dev/null 2>&1 \
            || fail "uv tool install $GRAPHIFY_PYPI_PACKAGE failed — see https://github.com/Graphify-Labs/graphify"
    elif command -v "$PIPX_BIN" >/dev/null 2>&1; then
        say "Installing graphify via pipx ($GRAPHIFY_PYPI_PACKAGE)"
        "$PIPX_BIN" install "$GRAPHIFY_PYPI_PACKAGE" >/dev/null 2>&1 \
            || fail "pipx install $GRAPHIFY_PYPI_PACKAGE failed — see https://github.com/Graphify-Labs/graphify"
    elif command -v "$PIP_BIN" >/dev/null 2>&1; then
        warn "no uv/pipx found — falling back to pip. Upstream recommends an isolated env (uv tool / pipx)."
        "$PIP_BIN" install "$GRAPHIFY_PYPI_PACKAGE" >/dev/null 2>&1 \
            || fail "pip install $GRAPHIFY_PYPI_PACKAGE failed (recent distros refuse system-wide pip: install pipx or uv and re-run) — see https://github.com/Graphify-Labs/graphify"
    else
        fail "no uv/pipx/pip found — cannot install graphify. Install pipx (apt install pipx, brew install pipx) or uv, then re-run. See https://github.com/Graphify-Labs/graphify"
        return 0
    fi

    # Both managers drop the command in ~/.local/bin, which the shell block above
    # exports but this process may not have picked up yet.
    case ":$PATH:" in *":$USER_LOCAL_BIN:"*) : ;; *) PATH="$USER_LOCAL_BIN:$PATH" ;; esac

    if command -v "$GRAPHIFY_BIN" >/dev/null 2>&1; then
        say "Registering the graphify skill (graphify install)"
        "$GRAPHIFY_BIN" install >/dev/null 2>&1 \
            || warn "graphify install failed — run it manually to register the skill"
        say "graphify installed ($("$GRAPHIFY_BIN" --version 2>/dev/null || echo ok))."
    else
        warn "graphify install finished, but graphify is not on PATH. Add $USER_LOCAL_BIN to PATH (or run \`uv tool update-shell\`)."
    fi
}

# --with-openwiki: install the shared project-memory CLI. Never initialize a
# repository here: `openwiki --init` writes generated docs and invokes an LLM.
install_openwiki() {
    if command -v "$OPENWIKI_BIN" >/dev/null 2>&1; then
        say "OpenWiki already installed ($("$OPENWIKI_BIN" --version 2>/dev/null || echo present)) — skipping install"
        return 0
    fi
    if ! command -v "$NPM_BIN" >/dev/null 2>&1; then
        fail "npm not found — cannot install OpenWiki. Node.js 22+ is required; see https://github.com/langchain-ai/openwiki"
        return 0
    fi

    say "Installing shared project memory via npm ($OPENWIKI_NPM_SPEC)"
    npm_global_install "$OPENWIKI_NPM_SPEC" || {
        fail "OpenWiki install failed — ${NPM_HINT:-run \`npm install -g $OPENWIKI_NPM_SPEC\` to see why (OpenWiki needs Node.js 22+); see https://github.com/langchain-ai/openwiki}"
        return 0
    }
    case ":$PATH:" in *":$USER_LOCAL_BIN:"*) : ;; *) PATH="$USER_LOCAL_BIN:$PATH" ;; esac
    command -v "$OPENWIKI_BIN" >/dev/null 2>&1 \
        && say "OpenWiki installed ($("$OPENWIKI_BIN" --version 2>/dev/null || echo ok)). Initialize it deliberately inside a repository with: openwiki --init" \
        || warn "OpenWiki installed, but is not on PATH. Add npm's global bin directory to PATH."
}

# --with-copilot: point the installed tools at Copilot CLI's extension points.
# Delegates to scripts/copilot.sh so the wiring has ONE implementation, shared
# with `tokenwar copilot wire` — no second copy to drift.
wire_copilot_stack() {
    if ! command -v "$COPILOT_BIN" >/dev/null 2>&1; then
        skip "GitHub Copilot CLI not found — skipping --with-copilot (npm install -g @github/copilot, then re-run \`tokenwar copilot wire\`)."
        return 0
    fi
    local wire_script="${INSTALL_DIR}/${COPILOT_WIRE_SCRIPT_REL}"
    if [[ ! -f "$wire_script" ]]; then
        warn "copilot wiring script not found at $wire_script"
        return 0
    fi
    say "Wiring the stack into GitHub Copilot CLI"
    bash "$wire_script" wire --yes || warn "Copilot wiring reported failures — see \`tokenwar copilot\`"
}

say "Wiring shell integration"
wired_any=false
for rc in "$HOME/.bashrc" "$HOME/.zshrc"; do
    if [[ -f "$rc" ]]; then
        wire_shell_rc "$rc" && wired_any=true
    fi
done
# No rc file at all: create ~/.bashrc so the integration lands somewhere.
# Never truncate one that exists — wire_shell_rc may have refused to touch it
# (block with no END marker), and `: >` would then wipe the user's file.
if ! $wired_any && [[ ! -e "$HOME/.bashrc" && ! -e "$HOME/.zshrc" ]]; then
    : > "$HOME/.bashrc"
    wire_shell_rc "$HOME/.bashrc" || warn "could not create shell integration in ~/.bashrc"
fi

# 5. plugins + rtk + pxpipe + graphify + OpenWiki (opt-in)
if $WITH_PLUGINS; then
    install_plugins; wire_claude_md || true
    bash "$INSTALL_DIR/scripts/claude-mem-python.sh" || warn "claude-mem: no working Python for Chroma vector search"
fi
if $WITH_RTK; then install_rtk; fi
if $WITH_PXPIPE; then install_pxpipe; fi
if $WITH_GRAPHIFY; then install_graphify; fi
if $WITH_OPENWIKI; then install_openwiki; fi
if $WITH_PLUGINS || $WITH_RTK; then wire_rtk_hook; fi
# Copilot wiring runs LAST: it reflects whatever the steps above installed, so a
# tool added in this same run is picked up rather than reported as missing.
if $WITH_COPILOT; then wire_copilot_stack; fi

if $WITH_PLUGINS && $WITH_RTK && $WITH_PXPIPE && $WITH_GRAPHIFY && $WITH_OPENWIKI; then
    next_steps="The complete stack and shared project-memory layer are installed. Restart Claude Code. Inside each long-lived repository, run \`graphify .\` once and \`openwiki --init\` once; then keep them current with \`graphify update .\` after code changes and \`openwiki --update\` after merges."
elif $WITH_PLUGINS && $WITH_RTK && $WITH_PXPIPE; then
    next_steps="Plugins + RTK + pxpipe installed. Add --with-graphify for structural navigation and --with-openwiki for shared project memory."
elif $WITH_PLUGINS && $WITH_RTK; then
    next_steps="Plugins + RTK installed and RTK's hook wired. pxpipe not installed — add --with-pxpipe if you want proxy-side prompt-to-PNG savings. Restart Claude Code to load the plugins."
elif $WITH_PLUGINS; then
    next_steps="Plugins installed (restart Claude Code). RTK not installed — add --with-rtk, or install the RTK CLI and run \`rtk init -g\`. pxpipe not installed — add --with-pxpipe."
elif $WITH_RTK; then
    next_steps="RTK installed + hook wired. Install the plugins with --with-plugins (or /tokenwar activate). pxpipe not installed — add --with-pxpipe."
elif $WITH_PXPIPE; then
    next_steps="pxpipe installed. Start it when you want proxy-side prompt-to-PNG savings; install the Claude plugins/RTK with --all for the full stack."
else
    next_steps="Activate the core tools via the tokenwar skill:
  /tokenwar activate
Or re-run with --all. OpenWiki is strongly recommended for active team repositories: its LLM generation costs tokens once, then its committed wiki saves repeated exploration for every developer and agent."
fi

if ! command -v "$OPENWIKI_BIN" >/dev/null 2>&1; then
    next_steps+="
  Recommended project memory is not active: re-run with --with-openwiki, then use openwiki --init in the repository."
fi

cat <<EOF

$(green 'tokenwar installed.')

Sanity check now:
  bash $INSTALL_DIR/scripts/status.sh
  bash $INSTALL_DIR/scripts/check.sh
  bash $INSTALL_DIR/scripts/gain.sh

Statusline appears after restarting Claude Code.

Shell integration wired (reload your shell or 'source ~/.bashrc'):
  tokenwar status      # works in any shell — Codex, Gemini, Kimi, opencode, Copilot, plain terminal
  codex / gemini / kimi / opencode / copilot
                       # now print the tokenwar banner on launch

$next_steps

To uninstall:
  bash $INSTALL_DIR/uninstall.sh
EOF

if [[ -n "$INSTALL_SKIPPED" ]]; then
    warn "Skipped (prerequisite missing; re-run once it is installed):"
    printf '%s' "$INSTALL_SKIPPED" >&2
fi
if [[ -n "$INSTALL_FAILURES" ]]; then
    warn "tokenwar itself is installed, but these requested tools are NOT:"
    printf '%s' "$INSTALL_FAILURES" >&2
    exit 1
fi
