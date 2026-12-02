---
name: codex-subagent
description: >-
  Launch an independent local Codex CLI (codex exec) session on Windows when
  the user asks to delegate to it or clearly needs a separate-process review.
  Also use to resume a session started by this runner or diagnose the runner itself.
  Leave routine coding, refactoring, debugging, and review with the current assistant.
---

# Codex Subagent

通过本 Skill 随附的 runner 启动独立的本机 Codex CLI 进程。CLI 复用当前生效 `CODEX_HOME`（未设置时为 `~/.codex`）的登录状态与默认配置。收到明确的委派、独立进程复核、runner 续跑或 runner 排障请求时使用本流程。排查 runner 时，直接走[本地诊断](references/runner.md#diagnostics)。

## 硬性安全与运行护栏

- **禁止绕过封装**：始终通过同宿主 `scripts/invoke-codex.cmd` 调用；严禁传入或尝试 `danger-full-access` / `--dangerously-bypass-approvals-and-sandbox`。
- **禁止修改宿主 Node**：严禁执行 `nvm use` 或切换宿主机全局 Node.js 版本。
- **强制 UTF-8 无 BOM 临时文件**：多行、中文、非 ASCII 或含引号/反斜杠的提示词，**必须**写入 UTF-8 无 BOM 临时文件并通过 `-PromptFile` 传入，并在 `finally` 中删除临时文件。
- **禁止倾倒原始 JSONL**：不得把原始大体积 JSONL 事件流直接贴回给调用方；只返回结构化精简摘要。

## 委派流程

1. **确定工作目录与权限。** 将目标工作区的绝对路径传给 `-WorkDir`。审查、分析、调研和规划默认使用 `-Mode read-only`。仅在本轮明确要求修改目标工作区文件时使用 `-Mode workspace-write`。脚本只接受这两种模式，并为独立 CLI 固定 `approval_policy="never"`。
2. **选择宿主入口。** Antigravity 可用原生子 Agent 时，通过 `invoke_subagent` 调用 `TypeName: "codex-subagent"`，传入任务、工作目录、权限和已有线程 ID。原生适配器收到任务后直接运行脚本。Antigravity 缺少原生入口时，以及 Codex 和 DeepSeek Harness 的常规调用，都直接运行脚本。
3. **定位当前 Skill 的 runner。** 从已加载的 `SKILL.md` 定位同目录的 `scripts/resolve-runner.ps1`，传入 Skill 文件绝对路径和宿主名 `agy`、`codex` 或 `dsh`（Codex 宿主自动识别 `$env:CODEX_HOME`）。它优先返回这份 Skill 的 `scripts/invoke-codex.cmd`，随后只查当前宿主的安装目录。宿主未提供 Skill 路径或找不到 resolver 时，按[同宿主路径表](references/runner.md#runner-location)定位 runner。沿用 runner 的二进制配置，只有用户指定路径或排障时才传 `-CodexBin`。
4. **按需控制成本并核对结果。** 给子进程传入具体任务、范围和验收标准。需要续跑时传 `-Json` 从 `thread.started` 提取 `thread_id`；一次性只读排查默认启用 `--ephemeral`（不落盘 rollout）；若本机配置了大量桌面端 MCP 或全局 `effort="max"`，可按需传 `-LiteMode` / `-Profile` / `-ReasoningEffort` 降低延迟与 Token 消耗。执行完毕核对退出码并用[显式线程 ID 续跑](references/runner.md#resume)。

## 只读审查示例

```powershell
$skillPath = '<实际加载的 SKILL.md 的绝对路径>'
$resolver = Join-Path (Split-Path -Parent $skillPath) 'scripts\resolve-runner.ps1'
$runner = & $resolver -SkillPath $skillPath -HostName '<agy|codex|dsh>'
$workDir = (Get-Location).ProviderPath
$promptFile = Join-Path $env:TEMP ("codex-prompt-" + [guid]::NewGuid().ToString('N') + '.txt')
try {
    $task = '在当前会话审查目标工作区的 Git diff。按严重级别报告发现和文件行号。'
    [System.IO.File]::WriteAllText($promptFile, $task, [System.Text.UTF8Encoding]::new($false))
    & $runner -WorkDir $workDir -Mode read-only -PromptFile $promptFile -Json
    $exitCode = $LASTEXITCODE
} finally {
    Remove-Item -LiteralPath $promptFile -Force -ErrorAction SilentlyContinue
}
```

向调用方汇报退出码、运行模式、可用的 `thread_id`、关键发现或改动、已运行的测试和阻塞。引用相关文件与行号，出错时摘录可操作的诊断。完整参数、配置层级、退出码和排障见 [runner 参考](references/runner.md)。
