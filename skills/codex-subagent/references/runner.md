# Runner 参考

## Runner location

优先使用当前已加载的 `SKILL.md` 所在目录的 `scripts\invoke-codex.cmd`。同目录的 `scripts\resolve-runner.ps1` 实现这一顺序，并在需要时仅查找当前宿主的安装路径（绝不跨宿主混用）。AGY 未提供已加载路径时，先检查工作区的 `.agents/plugins/codex-subagent/skills/codex-subagent/SKILL.md`（及 `.agent/plugins/...`），再回退到用户级插件目录。仍找不到 runner 时，报告所有已检查的路径。

| 宿主 | 同宿主 Skill 目录 |
| --- | --- |
| Antigravity (`agy`) | `<workspace>\.agents\plugins\codex-subagent\skills\codex-subagent` → `$HOME\.gemini\config\plugins\codex-subagent\skills\codex-subagent` |
| Codex (`codex`) | `$env:CODEX_HOME\skills\codex-subagent`（未设置 `CODEX_HOME` 时为 `$HOME\.codex\skills\codex-subagent`） |
| DeepSeek Harness (`dsh`) | `$HOME\.dsh\skills\codex-subagent` |

Windows 可直接运行 `invoke-codex.cmd`。需要 PowerShell 原生参数绑定时，可调用同目录的 `invoke-codex.ps1`。

## 本地配置合并顺序（`local.config.json`）

`invoke-codex.ps1` 按以下由低到高优先级合并本地配置文件（后者覆盖前者）：

1. `$HOME\.config\codex-subagent\config.json`（用户级共享配置；`install.ps1 -Link` 模式下写入此处，避免污染 Git 仓库）
2. `<pluginRoot>\local.config.json`（插件根覆盖，如 AGY 插件根）
3. `<skillDir>\local.config.json`（Skill 目录覆盖；常规复制安装写入此处）

支持的键：`codexBin`、`defaultModel`、`defaultReasoningEffort`、`readOnlyEffort`、`writeEffort`、`defaultProfile`、`defaultProxy`、`liteMode`（`"true"`）、`disabledMcpServers`（字符串数组或逗号分隔）、`ephemeralDefault`（`"true"` / `"false"`）。

## 参数

| 参数 | 默认值与行为 |
| --- | --- |
| `-WorkDir <path>` | 当前目录。必须是已存在的目录（否则退出码 2）。非 Git 目录自动附加 `--skip-git-repo-check`。 |
| `-Mode <mode>` | `read-only`（默认）或 `workspace-write`。固定注入 `approval_policy="never"`，严禁 `danger-full-access`。 |
| `-Prompt <text>` | 简短提示词，经 UTF-8 stdin 传给 CLI。传 `-` 时从管道读取。 |
| `-PromptFile <path>` | 从 UTF-8 无 BOM 文件读取提示词。多行、中文、非 ASCII 或含引号/反斜杠时**必须**使用。 |
| `-Stdin` | 显式从管道读取提示词。 |
| `-Model <name>` | 优先级：参数 > `CODEX_SUBAGENT_MODEL` > `local.config.json` (`defaultModel`) > CLI `config.toml`。拒绝前导 `-` 与非法字符。 |
| `-ReasoningEffort <level>` | 允许值：`minimal`、`low`、`medium`、`high`、`xhigh`、`ultra`、`persistent`、`max`。优先级：参数 > `CODEX_SUBAGENT_EFFORT` > `readOnlyEffort`/`writeEffort`（按 `-Mode` 分流） > `defaultReasoningEffort` > CLI `config.toml`。 |
| `-Profile <name>` | 新建会话传 `-p <name>` 加载 `$CODEX_HOME/<name>.config.toml`。优先级：参数 > `CODEX_SUBAGENT_PROFILE` > `defaultProfile`。`codex exec resume` 不支持 `-p`，续跑传入时会输出警告并忽略。 |
| `-SessionId <id>` | 续跑明确指定的 Codex 线程（`codex exec resume ... -- <id> -`）。拒绝前导 `-` 与空白字符，防止 flag 注入。 |
| `-ResumeLast` | 让 CLI 在工作目录下选择最近一次会话。用于手动续跑；自动化续跑优先传显式 `-SessionId`。 |
| `-Json` | 输出 CLI 的 JSONL 事件流（`thread.started` 包含 `thread_id`）。传 `-Json` 时默认持久化会话以便后续续跑。 |
| `-OutputFile <path>` | 让 CLI 将最后一条回复写入指定文件（`-o`）。 |
| `-AddDir <path[]>` | 新建 `workspace-write` 会话时附加额外可写目录（目录不存在时退出码 2）。`read-only` 与 `resume` 模式不支持，传入时会向 stderr 输出警告并忽略。 |
| `-Ephemeral` / `-Persist` | 控制是否向 CLI 传 `--ephemeral`（不落盘 rollout 文件）。两者互斥。未显式指定时：一次性无 `-Json` 的 `read-only` 调用默认 `ephemeral=true`；`-Json`、续跑与 `workspace-write` 默认持久化。`-DryRun` 会回显实际 `ephemeral` 布尔值。 |
| `-LiteMode` / `-FullMcp` | `-LiteMode`（或 `local.config.json` 中 `"liteMode": "true"`）会向无头子进程注入 `--disable apps`、`-c mcp_servers.node_repl.enabled=false`、`-c plugins."unified-computer-use@openai-bundled".enabled=false`，避免加载大量桌面端 MCP 工具导致高 Token 开销。传 `-FullMcp` 可临时恢复全部 MCP。 |
| `-DisableMcp <name[]>` | 按名称精准禁用指定 MCP server（注入 `-c mcp_servers.<name>.enabled=false`），同样受 `-FullMcp` 覆盖。 |
| `-StrictConfig` | 可选透传 `--strict-config`（默认关闭，以免存量 `config.toml` 中的废弃键导致阻断）。 |
| `-CodexHome <path>` | 可选覆盖子进程的 `CODEX_HOME` 环境变量；省略时继承当前环境 `$env:CODEX_HOME`（或默认 `~/.codex`）。 |
| `-CodexBin <path>` | 显式指定 `codex.exe` / `codex.cmd`。四级探测：`-CodexBin` > `CODEX_SUBAGENT_BIN`/`CODEX_BIN` > `local.config.json` > `PATH` 与常见安装目录。优先原生 `codex.exe` 并自动读取 `codex-package.json` 的 `pathDir`（兼容 `codex-path` 与旧版 `path`）将内置 `rg.exe` 加入 `PATH`。 |
| `-Proxy <url>` | 代理优先级（Option A）：`-Proxy` > 宿主已有代理环境变量（`HTTPS_PROXY`/`HTTP_PROXY`/`ALL_PROXY`） > `local.config.json` (`defaultProxy`) > 可连接的 Windows 系统代理。 |
| `-NoProxy` | 禁用代理并**主动从子进程环境清除**继承的 `HTTP_PROXY`、`HTTPS_PROXY`、`ALL_PROXY`。 |
| `-TimeoutSec <int>` | 默认 600 秒（最小 1）。超时强杀进程树并以退出码 124 退出。 |
| `-DryRun` | 输出解析后的二进制、`vendorPathDir`、`codexHome`、`ephemeral`、`liteMode`、参数与代理 JSON，不启动 CLI。 |

> **永久安全边界**：runner 不会把 `--trust`、`--ignore-user-config`、`--ignore-rules` 或 `danger-full-access` 暴露为运行时参数；无头子进程固定 `approval_policy="never"`（有意跳过交互式确认，而非遗漏 `guardian_approval`）。

## Resume

用首次 `-Json` 输出中 `thread.started` 的 `thread_id`。使用原会话的工作目录（runner 通过子进程 `WorkingDirectory` 设置 cwd；`codex exec resume` 不接受 `-C`、`-AddDir` 与 `-Profile`），新建本轮 UTF-8 提示文件。注意仅在首次调用未启用 `--ephemeral` 时才能续跑。以下例子继续只读审查；只有本轮明确要求改文件时才改为 `-Mode workspace-write`。

```powershell
$runner = '<按本 Skill 定位的 invoke-codex.cmd 的绝对路径>'
$workDir = '<原工作目录的绝对路径>'
$threadId = '<原线程的 thread_id>'
$promptFile = Join-Path $env:TEMP ("codex-prompt-" + [guid]::NewGuid().ToString('N') + '.txt')
try {
    $task = '在当前会话继续复核上次标出的错误处理问题，给出文件和行号。'
    [System.IO.File]::WriteAllText($promptFile, $task, [System.Text.UTF8Encoding]::new($false))
    & $runner -WorkDir $workDir -Mode read-only -SessionId $threadId -PromptFile $promptFile -Json
    $exitCode = $LASTEXITCODE
} finally {
    Remove-Item -LiteralPath $promptFile -Force -ErrorAction SilentlyContinue
}
```

## Diagnostics

- **runner 或 CLI 找不到。** 先运行 `scripts\doctor.ps1` 或检查[当前宿主路径](#runner-location)。若设置了 `$env:CODEX_HOME`，确认 Codex 技能与子 Agent 已安装到 `$env:CODEX_HOME` 而非旧的 `~/.codex`。runner 可用时执行 `& $runner -WorkDir $workDir -DryRun -NoProxy`。CLI 找不到时退出码为 127，可检查 PATH、`CODEX_SUBAGENT_BIN` 或三层配置中的 `codexBin`。原生 `codex.exe` 无需切换宿主 Node.js 版本。
- **参数或目录无效。** 退出码 2 时查看 stderr 诊断：确认 `-WorkDir`/`-AddDir` 为已存在目录、`-PromptFile` 存在、`-SessionId`/`-Model`/`-ReasoningEffort`/`-Profile` 无非法字符或前导 `-`；若使用 `.cmd` shim 触发元字符拦截，请改配原生 `codex.exe`。
- **Token 过高 / 速度过慢 / 磁盘增长。** 运行 `scripts\doctor.ps1` 查看 `config.toml` 的 MCP/插件数量、全局 `model_reasoning_effort` 与 rollout 占用。可传 `-LiteMode`、`-Profile` 或在 `local.config.json` 配置 `readOnlyEffort` / `writeEffort` / `liteMode` 优化。
- **登录、网络或超时失败。** CLI 报未登录时执行 `codex login status` 并由用户执行 `codex login`。网络异常时检查代理优先级（Option A）或显式指定 `-Proxy` / `-NoProxy`。退出码 124 表示超时，检查已有输出与工作区状态后再决定是否续跑。
- **宿主阻止启动或联网。** 报告该宿主的具体权限错误，不得尝试绕过沙箱。
