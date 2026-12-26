# Changelog

Format: [Keep a Changelog](https://keepachangelog.com/). Dates are commit dates.

## [Unreleased]

## [v0.3.4] - 2026-12-26

### Fixed
- `tokenwar upgrade` now restarts the claude-mem worker after updating the plugin (`npx -y claude-mem@latest restart`). The background worker used to keep running the old version until a manual restart. A failed restart only warns, since the plugin itself is updated.

## [v0.3.3] - 2026-12-21

### Removed
- `scripts/claude-mem-python.sh` (added in v0.3.2) and its calls from `tokenwar upgrade` and `install.sh --with-plugins`. Since 17.5.0, claude-mem searches by meaning with an index in its own database, without Python, uv or Chroma, and no longer reads `CLAUDE_MEM_PYTHON_VERSION`. A value the script already wrote to `~/.claude-mem/settings.json` is harmless. The old Chroma index stays on disk until you run `npx claude-mem cleanup --chroma`.

## [v0.3.2] - 2026-12-14

### Fixed
- claude-mem's Chroma vector search runs `chroma-mcp` through `uvx --python <CLAUDE_MEM_PYTHON_VERSION>` (default 3.13). When uv's interpreter for that version is broken (seen on Windows: a uv-managed 3.13 behind a dead junction), every prewarm exits 2 and observations stop syncing. New `scripts/claude-mem-python.sh` checks that the configured version starts under uv; if not, it writes the first working one of 3.12 and 3.11 to `~/.claude-mem/settings.json` (other keys kept). A working version is never changed, and an environment override is left alone. Runs from `tokenwar upgrade` (even when everything is up to date) and from `install.sh --with-plugins`. Restart the worker afterwards: `npx claude-mem restart`.

## [v0.3.1] - 2026-12-13

### Fixed
- `rtk-update.sh` (Windows): when `unzip` is missing (Git for Windows does not always ship it; GitHub's Windows runner image dropped it), the release zip is now listed and extracted with Windows' own `System32\tar.exe` (bsdtar, Windows 10 1803+) instead of failing with "could not extract". The path-traversal check runs on either listing.
- `pxpipe-desktop on` now also sets `CLAUDE_CODE_TETHER_LIVE=0` in `settings.json` (unless the user already set it), the way `pxpipe warp` does. Without it, Claude Desktop sent Message Thread continues: pxpipe saw only the new delta, could not image the history, and the dashboard left those rows out of savings. `off` removes the key, or puts back the user's own value. Re-run `tokenwar pxpipe desktop on` and restart Claude Desktop.
- `pxpipe-claude.sh` (the `claude` wrapper) looped forever on Windows: `pxpipe warp` cannot spawn the npm `.cmd` shim, so it falls back to `bash -ic "claude ..."`, whose `~/.bashrc` function called the wrapper again. `TW_PXPIPE_WARPED=1` now marks the warped child, which runs the real `claude` directly. `claude auth ...` skips the proxy, like the other commands that never call the model.
- ShellCheck 0.12 clean: `cmd | grep -q` under `pipefail` (SC2337: grep exits early, the writer can die of SIGPIPE and fail the pipe) replaced by `[[ "$(cmd)" == ... ]]`, `[[ -n "$(cmd)" ]]` or `grep -q ... <<<"$(cmd)"` in `pxpipe-claude.sh`, `pxpipe-desktop.sh`, `rtk-update.sh`, `status.sh` and `upgrade.sh`; the statusline quotes its `timeout` command name (SC2209).
- `pxpipe-desktop run`: a stale lock left as a **directory** by a pre-0.3.0 watchdog (which locked with `mkdir`) blocked every new watchdog: `rm -f` could not remove it, and `run` then printed "watchdog already running" and exited 0, so the hidden launcher closed at once and no proxy started. The stale lock is now removed with `rm -rf`, and a lock that still cannot be taken is logged and exits 1.
- `install.sh`: a requested tool that fails to install (pxpipe, OpenWiki, graphify) is now listed at the end and makes the installer exit 1, instead of ending on a green "installed"; skipped prerequisites (no `claude` CLI) are listed too, exit stays 0. An `npm install -g` failing with EACCES (root-owned prefix on a distro Node) now says to set a user prefix instead of blaming the Node version; the graphify error points to pipx/uv. README and the agent prompt list the prerequisites.

## [v0.3.0] - 2026-12-01

### Fixed
- `pxpipe-desktop run`: the single-instance lock is now an exclusive file create instead of `mkdir`, which is not atomic under Docker Desktop/WSL2 (two watchdogs could both start). The two-watchdog test also kills its children on failure, so a failed test no longer hangs bats.
- `scan`: skill runs are detected on `assistant` lines only (user/attachment lines between replies no longer end a run, which counted ~14x too many invocations); `toggle.sh` no longer fails on bash 3.2 when the plugin scope is unknown; removed unused `tw_rtk_hook_wired`.
- Audit round 3: `install.ps1` no longer pipes `curl` into `bash` (a failed download aborts before PATH is touched); `pxpipe-desktop run` takes an atomic lock so two watchdogs cannot run at once; `toggle`/`install` pass the plugin's `--scope`; `bundle` shows why a tool failed instead of "not installed"; `check.sh`/`copilot.sh` no longer need bash 4 (`declare -A`, `mapfile`); `check.sh` honours `CLAUDE_CONFIG_DIR`; `copilot` picks the plugin version from `installPath`; the SQLite engine is probed once; `status.sh` lists plugins once; the statusline runs one `node` instead of four; opencode rows with a NULL token column are counted; the monthly table has a pxpipe column; CI smoke steps no longer hide crashes.
- `scan`: a `null` JSON line is a parse error, not a crash; a skill active over many lines counts once; vendored skill copies are skipped on Windows paths; sessions with no model show the "assumed" note; Codex reads the model from `turn_context`; a transcript too large to read is counted as a parse error.
- `scan` counts a Claude response once: Claude Code writes one JSONL line per content block, each repeating the same `message.id` and usage, so turns, tokens and cache figures were inflated about 2x. The last usage per id wins.
- `scan` prices each session at its own model instead of billing the whole aggregate at the dominant model's rates (Haiku subagents and Codex volume no longer get Opus prices).
- 1-hour cache writes are costed at 2x input (not 1.25x) in the prefix-block, invalidation, rewrite and recommendation estimates, matching `observedCost`.
- The statusline falls back to `installed_plugins.json` when `claude plugin list --json` times out or comes back empty, instead of showing installed plugins as missing.
- `pxpipe-desktop`: trimming `desktop.log` rewrites it in place, so a running proxy keeps logging (a regression test holds the file open across the trim).
- `install.sh` no longer empties an existing `~/.bashrc` whose tokenwar block has no END marker.
- `uninstall.sh` treats a block with no END marker as a warning and still unwires the pxpipe proxy and removes the install dir.
- `install.ps1` refuses to rewrite a `$PROFILE` whose tokenwar block has no END marker, instead of dropping every later line.
- `restore-settings.sh` merges one level deep (a local `hooks` no longer wipes rtk's `PreToolUse` hook; `permissions.allow` keeps both lists) and takes a timestamped backup only when it changes something.

## [v0.2.0] - 2026-11-28

### Added
- `pxpipe-desktop.sh`: per-user scheduled task `tokenwar-pxpipe-watchdog` (no admin) runs
  the watchdog every 5 min, so the proxy comes back even when its whole process tree is
  killed. `on` creates it, `off` removes it, `status` reports it.

### Changed
- `pxpipe-desktop.sh run` is a watchdog that never stops on its own: it waits while
  another proxy holds the port and takes over if it dies. One watchdog at a time
  (`~/.pxpipe/watchdog.pid`); `on` starts one even when a proxy already answers.
- Every proxy exit is logged (exit code, signal, crash stack); `desktop.log` is trimmed
  to its last 2000 lines past 1 MB. `status` flags a missing watchdog.

### Fixed
- `pxpipe-desktop.sh on` on Windows no longer hangs when its output is piped: the
  hidden watchdog no longer inherits the caller's stdin/stdout/stderr.
- `--version` failures of a provider CLI no longer abort `status`, `check-updates`, `gain`
  (no more `set -o pipefail` side effect from `lib/providers.sh`).
- `install.sh` no longer overwrites an unparseable `settings.json`; it warns and leaves it.
- `uninstall.sh` runs `pxpipe-desktop.sh off` before deleting the install dir, so
  `HTTPS_PROXY` does not stay pointing at a dead proxy.
- `pxpipe-desktop.sh` keeps the user's own proxy / CA settings and restores them on `off`;
  it fails loudly on invalid JSON instead of reporting success.
- `upgrade.sh` no longer prints "Upgrade complete" when the re-check fails.
- `install.sh` / `uninstall.sh` rc-file edits keep symlinks and file mode, and refuse to
  strip a block that has no END marker.
- `check-updates.sh` / `upgrade.sh` detect a dev-built rtk without gawk-only `match()`
  (new helper `tw_rtk_dev_path`).
- `rtk-update.sh` downloads the installer to a file and runs it only if the download succeeded.
- `bundle.sh` treats `toggle.sh` exit 3 (standalone tools) as "manual", not failure.
- `scan`: Claude JSONL usage no longer double-counted per content block; unknown models
  flag the assumed Claude price.
- `gain.sh`: provider rows are labelled as usage, not savings.
- Statusline, `status.sh`, `check.sh` read enabled plugins and the rtk hook the same way
  (`settings.json` + `settings.local.json`).
- `copilot.sh` detects stale skills with `cmp -s`.
- `TOKENWAR_DIR` is honoured by the statusline and rc functions.
- `check.sh`: R5 compares config dirs; R4 renamed "tools installed".

### Added
- `tests/bundle.bats`; more tests for install, uninstall, rtk-update, scan, copilot.
- `CHANGELOG.md`.

### Changed
- OpenWiki CI pin bumped to `openwiki@0.7.2`.

## 2026-10-04 – 2026-10-08
- pxpipe desktop autostart through a Startup shortcut; terminal `claude` via warp.
- Savings priced at current Claude rates; monthly value per tool.
- Always install and upgrade every component at its latest version; `upgrade` re-checks after applying.
- `gain`: context-mode sandbox volume reported, not counted as saved; claude-mem 13+ read from `claude-mem.db`.

## 2026-09
- Added `tokenwar scan` (structured log parser, cache-aware cost model, report history).
- Added graphify as 7th tool, GitHub Copilot CLI as provider, OpenWiki project memory.
- Statusline detects the RTK rewrite hook.

## 2026-08-29 – 2026-08-31
- Windows port: Git Bash engine, PowerShell / cmd entry points, Windows CI, LF enforcement.

## v0.1.0
- Initial release (upstream).
