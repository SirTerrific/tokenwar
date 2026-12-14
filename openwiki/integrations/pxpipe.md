---
type: integration
title: pxpipe integration (terminal and desktop)
description: How TokenWar routes Claude Code through pxpipe — the terminal `claude` wrapper (pxpipe warp) and the desktop proxy (pxpipe-desktop.mjs + settings.json + Startup shortcut).
tags: [pxpipe, proxy, windows, desktop, claude-code]
sources:
  - id: openwiki-source-5745bdc3f982182a15424be8
    resource: repo://docs/windows.md
  - id: openwiki-source-6029420e652f310e6603f7e9
    resource: repo://scripts/pxpipe-claude.sh
  - id: openwiki-source-d72cf6b9f5aa93f42ef6c25e
    resource: repo://scripts/pxpipe-desktop.mjs
  - id: openwiki-source-d1cc8f4e3d97c7f80cc54992
    resource: repo://scripts/pxpipe-desktop.sh
  - id: openwiki-source-224bcd209acea0149bdf73d3
    resource: repo://tests/pxpipe-claude.bats
  - id: openwiki-source-c6ad78c4f811fe2c4e420c25
    resource: repo://tests/pxpipe-desktop.bats
  - id: openwiki-source-4ccef873414d626ff66115e6
    resource: repo://uninstall.sh
generated: { by: "claude-code", at: "2026-12-14T02:07:17.654Z" }
verified:
  - by: openwiki/0.9.0
    at: 2026-12-14T02:07:17.654Z
---

# pxpipe integration (terminal and desktop)

[pxpipe](https://github.com/teamchong/pxpipe) is a local proxy (`127.0.0.1:47821`) that rewrites the bulky parts of a `/v1/messages` request (system prompt, tool docs, history) into PNG image blocks before it reaches Anthropic. It only saves tokens on requests that **actually pass through it**. TokenWar has two entry points, one for each kind of Claude client:

| Client | Mechanism | Script | Command |
|---|---|---|---|
| Terminal `claude` | `pxpipe warp -- claude` | `scripts/pxpipe-claude.sh` | automatic via the `claude()` shell function |
| Claude desktop app (and Claude Code it spawns) | HTTPS proxy on `127.0.0.1:47822` + `settings.json` env | `scripts/pxpipe-desktop.sh` + `scripts/pxpipe-desktop.mjs` | `tokenwar pxpipe desktop on\|off\|status` |

Neither path sets `ANTHROPIC_BASE_URL`: the desktop app pins it to `https://api.anthropic.com`, so a base-URL proxy never sees its traffic.

## Terminal: `pxpipe-claude.sh`

`install.sh` (with `--with-pxpipe`) writes a `claude()` shell function into the tokenwar block of `~/.bashrc` that calls `scripts/pxpipe-claude.sh`. The script:

1. **Runs the real `claude` directly when already warped.** On Windows `pxpipe warp` can only spawn a `.exe`, and `claude` is an npm `.cmd` shim, so warp falls back to `bash -ic "claude ..."`; that shell sources `~/.bashrc`, whose `claude()` function would call the wrapper again (warp inside warp, forever). The wrapper exports `TW_PXPIPE_WARPED=1` before `pxpipe warp`; the child inherits it and execs plain `claude`.
2. **Skips the proxy for commands that never call the model** — `-v`, `--version`, `-h`, `--help`, `update`, `doctor`, `config`, `mcp`, `plugin(s)`, `install`, `setup-token`, `migrate-installer`, `auth` exec plain `claude` (so `claude auth login` never goes through warp).
3. **Falls back to plain `claude`** when `TOKENWAR_PXPIPE=off` or `pxpipe` is not on `PATH`.
4. **Starts the proxy if needed**: if `http://127.0.0.1:47821/` does not answer 200, it launches `pxpipe` detached (`nohup`, logging to `~/.pxpipe/proxy.log`) so later sessions reuse it, and polls for up to `TW_PXPIPE_WAIT_SECS` (default 15) seconds. If it never comes up, it runs plain `claude` — the wrapper never blocks a launch.
5. **Execs `pxpipe warp -- claude "$@"`.** `warp` gives the child `HTTPS_PROXY` + `NODE_EXTRA_CA_CERTS`, so no base URL is needed and pxpipe's CA is trusted only by that process tree — nothing is installed in the Windows certificate store.

## Desktop: `pxpipe-desktop.sh` + `pxpipe-desktop.mjs`

Approach adapted from [DivyeshPatro/pxpipe-windows](https://github.com/DivyeshPatro/pxpipe-windows). The desktop app ignores `ANTHROPIC_BASE_URL` but the Claude Code it spawns honours `HTTPS_PROXY` + `NODE_EXTRA_CA_CERTS` from the `env` block of `~/.claude/settings.json`.

### The proxy (`pxpipe-desktop.mjs`)

A long-lived Node HTTPS (CONNECT) proxy on `127.0.0.1:47822` (`TW_PXPIPE_CONNECT_PORT` overrides), built from pxpipe's own `dist/warp` modules (`ca.js`, `connect.js`, `route.js`) found under `npm root -g`/`pxpipe-proxy` (`TW_PXPIPE_ROOT` overrides):

- loads or creates pxpipe's CA in `~/.pxpipe` (`--ca-path` prints its path and exits);
- decrypts only `api.anthropic.com` and diverts `/v1/messages*` to `http://127.0.0.1:47821`; every other host is tunnelled untouched;
- supervises the pxpipe proxy itself: starts it when down, re-checks every 30 s, restarts it 5 s after it exits;
- exits quietly on `EADDRINUSE` (another instance already serves the port).

### The wiring (`tokenwar pxpipe desktop …`)

| Subcommand | Effect |
|---|---|
| `on` | Requires `pxpipe` (0.14+, for its CA). Starts the proxy hidden if it is not up (log `~/.pxpipe/desktop.log`, waits up to `TW_PXPIPE_WAIT_SECS`, default 20 s). **Only if it came up**, adds a Startup-folder shortcut `tokenwar-pxpipe-desktop.lnk` (hidden mintty running `pxpipe-desktop.sh run`), a per-user scheduled task `tokenwar-pxpipe-watchdog` (no admin, every 5 min) that restarts the watchdog if its whole process tree was killed, and writes `HTTPS_PROXY`, `NO_PROXY=localhost,127.0.0.1,::1` and `NODE_EXTRA_CA_CERTS` into `settings.json`, plus `CLAUDE_CODE_TETHER_LIVE=0` unless the user already set it (first run backs it up to `settings.json.tokenwar-pxpipe.bak`). Without that key, Claude Code sends Message Thread continues: pxpipe sees only the new delta, cannot image the history, and its dashboard leaves those rows out of savings — `pxpipe warp` sets the same value for the terminal. Values the user already had for those four keys are saved once to `settings.json.tokenwar-pxpipe.prev`. If `settings.json` is not valid JSON, the write fails, the file is left untouched, and `on` reports the failure instead of claiming success. Then quit the desktop app from the tray and reopen it. |
| `off` | Removes only the keys it owns (`HTTPS_PROXY` only while it still points at this proxy — a foreign proxy is left alone), restores the values saved in the `.prev` file, and removes the Startup shortcut and the scheduled task. If `settings.json` cannot be updated, `off` warns and exits non-zero rather than saying it removed the settings. `uninstall.sh` runs `pxpipe-desktop.sh off` before deleting the install directory, so `HTTPS_PROXY` never stays pointing at a proxy whose script no longer exists. The running proxy becomes unused and stops at logoff. |
| `status` | Reports settings wiring, desktop proxy, pxpipe proxy, watchdog, autostart and the scheduled-task backstop; warns loudly when settings are wired to a proxy that is down or the watchdog is missing. |
| `run` | A watchdog that never stops on its own: it restarts the proxy if it dies, waits while another proxy holds the port and takes over if that one dies. One watchdog at a time (`~/.pxpipe/watchdog.pid`), gated by an exclusive file create of `watchdog.pid.lock` (noclobber, atomic even under Docker Desktop/WSL2, where `mkdir` is not); a dead owner's lock is taken over, a stale lock left as a directory by a pre-0.3.0 build is removed with `rm -rf`, and a lock that still cannot be taken is logged and exits 1 instead of closing silently. Every proxy exit is logged (exit code, signal, crash stack); `desktop.log` is trimmed to its last 2000 lines once past 1 MB. |

Autostart uses a Startup shortcut rather than `schtasks /SC ONLOGON`, which needs admin rights. The scheduled task is a backstop created with a per-user interactive logon, so it needs no admin either; the Windows watchdog is started detached from the caller's stdio, so `on` no longer hangs when its output is piped. Off Windows, `on` warns that there is no autostart; run `tokenwar pxpipe desktop run` under your own supervisor.

> **If the proxy is not running, nothing works.** While `settings.json` carries `HTTPS_PROXY=http://127.0.0.1:47822`, every outbound HTTPS request from Claude Code goes through that port — API calls, remote MCP servers and connectors alike (only `localhost`, `127.0.0.1` and `::1` are excluded, through `NO_PROXY`). With nothing listening, Claude stops answering and connectors time out. The Startup shortcut `tokenwar-pxpipe-desktop.lnk` restarts the proxy after a reboot or logoff, and the `tokenwar-pxpipe-watchdog` scheduled task brings it back within 5 minutes if the whole watchdog tree is killed; removing both while wired leaves `settings.json` pointing at a proxy that never starts again.
>
> Fix: `tokenwar pxpipe desktop status` (warns when wired to a down proxy), then `on` to restart the proxy and restore the wiring and shortcut, or `off` to unwire and restore previous values.

**Caveats** (from pxpipe-windows): the desktop app may rewrite `settings.json`; `status` shows the wiring was dropped and `on` restores it.

## Which models are imaged

pxpipe only images models listed in `PXPIPE_MODELS` (default: Fable 5 and Opus 5.5). To include Sonnet 5.5, export it **before the proxy starts** (e.g. in `~/.bashrc`):

```bash
export PXPIPE_MODELS="claude-fable-5,claude-opus-5-5,claude-sonnet-5-5,gemini"
```

The dashboard's model chips are in-memory only. Other models are passed through as `unsupported_model`.

## Savings

`tokenwar gain` reports pxpipe's own figure from `pxpipe stats --json` (falling back to `~/.pxpipe/events.jsonl`); see [Savings accounting](../concepts/savings-accounting.md).

## Tests

- `tests/pxpipe-claude.bats` — warp when up; start-then-warp; fallback when the proxy will not start or pxpipe is missing; `TOKENWAR_PXPIPE=off`; non-model commands (including `auth`) skip the proxy; a child already marked `TW_PXPIPE_WARPED` runs the real `claude` without a second warp.
- `tests/pxpipe-desktop.bats` — `on` keeps other settings and never wires to a proxy that did not start; Startup shortcut add/remove; `off` removes only its keys and spares a foreign proxy; user values are restored on `off`; invalid JSON is reported, not hidden; `status` flags a down proxy; dispatch from `tokenwar pxpipe desktop`.

Related: [Windows platform notes](../platform/windows.md) · [Install and uninstall](../workflows/install-and-uninstall.md)
