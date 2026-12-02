# codex-subagent

> [中文文档](./README.md) | Windows-First | Zero Hardcoding | Supports Antigravity (AGY), OpenAI Codex & DeepSeek Harness (DSH)

A standalone, portable wrapper that turns the local **OpenAI Codex CLI (`codex exec`)** into a sandboxed subagent and skill across **Antigravity (AGY)**, **OpenAI Codex**, and **DeepSeek Harness (DSH)** — with zero build steps and one-sentence AI installation.

## One-Sentence AI Installation

Paste either prompt into **AGY**, **Codex**, or **DSH**:

```text
Fetch and follow the instructions in https://raw.githubusercontent.com/minyun-code/codex-subagent/main/INSTALL.md to install codex-subagent for the current host.
```

Or clone-first (helpful behind restricted networks):

```text
Clone https://github.com/minyun-code/codex-subagent.git, read INSTALL.md, and install codex-subagent for the current host.
```

## Manual Installation (Windows PowerShell)

```powershell
git clone --depth 1 https://github.com/minyun-code/codex-subagent.git
cd codex-subagent

# Install for a specific host: agy | codex | dsh | all
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -Target agy

# Optional: persist a custom standalone codex.exe path (also supports -ReadOnlyEffort / -WriteEffort / -LiteMode / -Profile)
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -Target all -CodexBin "D:\path\to\codex.exe"

# Respects $env:CODEX_HOME automatically, or pass -CodexHome explicitly
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -Target codex -CodexHome "C:\path\to\codex-home"
```

Use `-Link` during local development to install via scoped NTFS Directory Junctions (no Administrator privileges required; AGY links only runtime subdirectories without exposing `.git/` or `tests/`, and local overrides are persisted under `~/.config/codex-subagent/config.json` outside the Git repo).

## Host Adapter Matrix

| Target Host | Native Package Type | Install Location | Notes |
| :--- | :--- | :--- | :--- |
| **Antigravity (AGY)** | Native Plugin | `~/.gemini/config/plugins/codex-subagent/` | Includes `plugin.json`, `agents/codex-subagent.md`, `skills/codex-subagent/` (with `references/runner.md` & `resolve-runner.ps1`), and `rules/AGENTS.md`; passes `agy plugin validate --strict` |
| **OpenAI Codex** | Skill + Native TOML Subagent | `$CODEX_HOME/skills/codex-subagent/`<br>`$CODEX_HOME/agents/codex-subagent.toml` | Automatically honors `$env:CODEX_HOME` (falling back to `~/.codex`); self-contained runner + rendered TOML subagent |
| **DeepSeek Harness (DSH)** | Zero-Build Skill | `~/.dsh/skills/codex-subagent/` | Pure `SKILL.md` + reference docs + scripts; zero build, never mutates `cordis.patch.yml` |

## Key Features

- **Zero hardcoding & 4-tier binary discovery**: `-CodexBin` → `CODEX_SUBAGENT_BIN` / `CODEX_BIN` → 3-tier `local.config.json` → `PATH` & common Windows locations. Prefers native `codex.exe` (x64/ARM64 + `codex-package.json` `codex-path\rg.exe`) without interfering with host Node.js / `nvm` versions.
- **Inherits user defaults with cost & disk controls**: Leaves model and reasoning effort unset by default so active `$CODEX_HOME/config.toml` applies cleanly; supports `-LiteMode` / `-DisableMcp` / `-Profile` to trim headless Desktop MCP overhead, `--ephemeral` by default on one-shot non-JSON read-only runs, and mode-tiered `readOnlyEffort` / `writeEffort` config overrides.
- **Task-tiered sandbox & input hardening**: Defaults to `-Mode read-only`, allows `-Mode workspace-write` only when explicitly requested, enforces `approval_policy="never"`, blocks `danger-full-access`, defends `-SessionId` with `--` + identifier validation, validates reasoning effort via `ValidateSet`, and rejects unsafe `cmd.exe` metacharacters in `.cmd` shim mode.
- **Windows resilience**: UTF-8 no-BOM stdin transport, PowerShell 5.1/7 redirected-I/O safety, explicit Option A proxy precedence (`-Proxy` > env > `local.config.json` > reachable Windows system proxy, with `-NoProxy` actively clearing inherited proxy env vars), process-tree timeout termination (exit code `124`), and automatic `--skip-git-repo-check` outside Git repos.
- **Dry-run, diagnostics & dual-engine testing**: Built-in `-DryRun`, CI-ready `scripts/doctor.ps1` (exit code `1` on errors, cross-host drift & runtime diagnostics), and offline `tests/smoke-test.ps1` verified on both PowerShell 5.1 and PowerShell 7+.

## Diagnostics, Testing & Uninstall

```powershell
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\doctor.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File .\tests\smoke-test.ps1
pwsh -NoProfile -ExecutionPolicy Bypass -File .\scripts\install.ps1 -Uninstall -Target agy
```

## License

[MIT License](./LICENSE)
