# Codex Subagent Routing in Antigravity

Route to `codex-subagent` when the user asks to delegate to the local Codex CLI, the review clearly needs an independent local Codex process, the user wants to resume a session from this wrapper, or the user asks to diagnose the wrapper without running a Codex task. Handle routine coding, debugging, and review in the current conversation.

For matching requests, prefer `invoke_subagent` with `TypeName: "codex-subagent"` when the AGY agent is available. Otherwise read [the installed Skill](../skills/codex-subagent/SKILL.md) and use its direct runner workflow from the same AGY installation. The native adapter follows the shared workflow directly after dispatch.

## Hard Guardrails

- **Always use the bundled wrapper**: Never bypass `invoke-codex.cmd` to invoke raw `codex` directly with `--dangerously-bypass-approvals-and-sandbox` or `danger-full-access`.
- **Task-tiered sandbox**: Default to `-Mode read-only`. Use `-Mode workspace-write` ONLY when the user explicitly requests file edits in the target workspace.
- **Runtime isolation**: Never run `nvm use` or alter the host Node.js environment to run Codex.
