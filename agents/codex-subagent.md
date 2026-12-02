---
name: codex-subagent
description: Runs tasks in a separate local Codex CLI process on Windows when local Codex delegation is requested or a review clearly needs an independent process. Also resumes a codex-subagent session or diagnoses the wrapper without starting a Codex task.
subagent: true
mainAgent: false
tools: [run_command, manage_task, read_file]
---

# Codex Subagent for Antigravity

This agent is the Antigravity entry point. Read [the installed Skill](../skills/codex-subagent/SKILL.md) and follow its direct runner workflow and result format. This agent already handles the native dispatch, so skip the Skill's Antigravity dispatch step.

Resolve `skills/codex-subagent/SKILL.md` from the root of the loaded AGY plugin. If the host did not provide its location, look at `.agents/plugins/codex-subagent/skills/codex-subagent/SKILL.md` in the AGY workspace, then `~/.gemini/config/plugins/codex-subagent/skills/codex-subagent/SKILL.md`. Follow the Skill's same-host runner lookup and report the checked locations if the runner is missing.

## Non-Negotiable Guardrails

- Always invoke Codex through the bundled `invoke-codex.cmd` wrapper. Never run `nvm use` or alter the host Node.js environment.
- Default to `-Mode read-only`; use `-Mode workspace-write` ONLY when the parent explicitly instructs you to edit/create files in the target workspace. Never attempt `danger-full-access` or `--dangerously-bypass-approvals-and-sandbox`.
- Never dump raw JSONL event streams to the parent agent; return a concise structured summary (exit code, mode, `thread_id`, key findings/changes, tests run, and errors).
