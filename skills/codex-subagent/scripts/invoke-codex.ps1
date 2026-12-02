[CmdletBinding()]
param(
    [string]$Prompt,
    [string]$PromptFile,
    [switch]$Stdin,
    [string]$WorkDir = (Get-Location).Path,
    [ValidateSet('read-only', 'workspace-write')]
    [string]$Mode = 'read-only',
    [string]$Model,
    [ValidateSet('', 'minimal', 'low', 'medium', 'high', 'xhigh', 'ultra', 'persistent', 'max')]
    [string]$ReasoningEffort = '',
    [string]$Profile,
    [string]$SessionId,
    [switch]$ResumeLast,
    [switch]$Json,
    [string]$OutputFile,
    [string[]]$AddDir,
    [switch]$Ephemeral,
    [switch]$Persist,
    [switch]$LiteMode,
    [switch]$FullMcp,
    [string[]]$DisableMcp,
    [switch]$StrictConfig,
    [string]$CodexHome,
    [string]$Proxy,
    [switch]$NoProxy,
    [string]$CodexBin,
    [int]$TimeoutSec = 600,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

$helperPath = Join-Path $PSScriptRoot 'codex-home.ps1'
if (-not (Test-Path -LiteralPath $helperPath -PathType Leaf)) {
    [Console]::Error.WriteLine("[codex-subagent] Missing shared helper: $helperPath")
    exit 2
}
. $helperPath

$utf8NoBom = Set-ConsoleUtf8Safe

$AllowedReasoningEfforts = @('minimal', 'low', 'medium', 'high', 'xhigh', 'ultra', 'persistent', 'max')

function Quote-WinArg([string]$Arg) {
    if ($null -eq $Arg -or $Arg.Length -eq 0) { return '""' }
    if ($Arg -notmatch '[\s"]') { return $Arg }
    $sb = [System.Text.StringBuilder]::new('"')
    $bs = 0
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq '\') {
            $bs++
        } elseif ($ch -eq '"') {
            [void]$sb.Append('\', $bs * 2 + 1)
            [void]$sb.Append('"')
            $bs = 0
        } else {
            if ($bs -gt 0) { [void]$sb.Append('\', $bs); $bs = 0 }
            [void]$sb.Append($ch)
        }
    }
    if ($bs -gt 0) { [void]$sb.Append('\', $bs * 2) }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Stop-ProcessTree([System.Diagnostics.Process]$Process) {
    if ($null -eq $Process) { return }
    try {
        $Process.Kill($true)
        return
    } catch {}
    try {
        if (-not $Process.HasExited) {
            & taskkill.exe /PID $Process.Id /T /F 2>$null | Out-Null
        }
    } catch {}
    try {
        if (-not $Process.HasExited) { $Process.Kill() }
    } catch {}
}

function Test-TcpPort([string]$HostName, [int]$Port, [int]$TimeoutMs = 300) {
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $ar = $client.BeginConnect($HostName, $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) { return $false }
        $client.EndConnect($ar)
        return $true
    } catch {
        return $false
    } finally {
        $client.Dispose()
    }
}

function Resolve-SystemProxyUrl {
    try {
        $reg = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
        if ($reg.ProxyEnable -eq 1 -and -not [string]::IsNullOrWhiteSpace($reg.ProxyServer)) {
            $raw = [string]$reg.ProxyServer
            if ($raw -match '(?:^|;)https=([^;]+)') {
                $raw = $Matches[1]
            } elseif ($raw -match '(?:^|;)http=([^;]+)') {
                $raw = $Matches[1]
            }
            $url = if ($raw -match '^[a-zA-Z]+://') { $raw } else { "http://$raw" }
            $uri = [Uri]$url
            if (Test-TcpPort -HostName $uri.Host -Port $uri.Port) {
                return $url
            }
        }
    } catch {}
    return $null
}

function Test-InsideGitRepo([string]$DirPath) {
    $cur = $DirPath
    while ($cur) {
        if (Test-Path -LiteralPath (Join-Path $cur '.git')) { return $true }
        $parent = Split-Path -Parent $cur
        if (-not $parent -or $parent -eq $cur) { break }
        $cur = $parent
    }
    return $false
}

function Get-LocalConfig {
    $result = @{}
    $candidates = [System.Collections.Generic.List[string]]::new()

    $userCfgDir = Join-Path (Join-Path $HOME '.config') 'codex-subagent'
    $candidates.Add((Join-Path $userCfgDir 'config.json'))

    $skillDir = Split-Path -Parent $PSScriptRoot
    $skillsParent = Split-Path -Parent $skillDir
    if ($skillsParent -and (Split-Path -Leaf $skillsParent) -eq 'skills') {
        $pluginRoot = Split-Path -Parent $skillsParent
        if ($pluginRoot) {
            $candidates.Add((Join-Path $pluginRoot 'local.config.json'))
        }
    }
    $candidates.Add((Join-Path $skillDir 'local.config.json'))

    foreach ($cfgPath in $candidates) {
        if (-not (Test-Path -LiteralPath $cfgPath -PathType Leaf)) { continue }
        try {
            $raw = [System.IO.File]::ReadAllText($cfgPath, $utf8NoBom)
            $obj = $raw | ConvertFrom-Json
            if ($null -eq $obj) { continue }
            foreach ($prop in $obj.PSObject.Properties) {
                if ($null -eq $prop.Value) { continue }
                if ($prop.Value -is [System.Collections.IEnumerable] -and -not ($prop.Value -is [string])) {
                    $arr = @($prop.Value | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                    if ($arr.Count -gt 0) {
                        $result[$prop.Name] = $arr
                    }
                } elseif (-not [string]::IsNullOrWhiteSpace([string]$prop.Value)) {
                    $result[$prop.Name] = [string]$prop.Value
                }
            }
        } catch {
            [Console]::Error.WriteLine("[codex-subagent] Warning: failed to parse config ${cfgPath}: $($_.Exception.Message)")
        }
    }
    return $result
}

function Resolve-NonGuiCodexExe([string]$ExePath) {
    if ([string]::IsNullOrWhiteSpace($ExePath) -or -not (Test-Path -LiteralPath $ExePath -PathType Leaf)) {
        return $null
    }
    $dir = Split-Path -Parent $ExePath
    $embeddedCli = Join-Path (Join-Path $dir 'resources') 'codex.exe'
    if (Test-Path -LiteralPath $embeddedCli -PathType Leaf) {
        return (Resolve-Path -LiteralPath $embeddedCli).Path
    }
    if (Test-Path -LiteralPath (Join-Path (Join-Path $dir 'resources') 'app.asar') -PathType Leaf) {
        # Skip Electron Desktop GUI Codex.exe when no bundled CLI exists alongside it
        return $null
    }
    return (Resolve-Path -LiteralPath $ExePath).Path
}

function Find-NativeCodexExe([string]$SearchRoot) {
    if ([string]::IsNullOrWhiteSpace($SearchRoot) -or -not (Test-Path -LiteralPath $SearchRoot -PathType Container)) {
        return $null
    }

    $isArm64 = ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') -or ($env:PROCESSOR_ARCHITEW6432 -eq 'ARM64')
    $archTargets = if ($isArm64) {
        @(
            @{ Pkg = 'codex-win32-arm64'; Triple = 'aarch64-pc-windows-msvc' },
            @{ Pkg = 'codex-win32-x64'; Triple = 'x86_64-pc-windows-msvc' }
        )
    } else {
        @(
            @{ Pkg = 'codex-win32-x64'; Triple = 'x86_64-pc-windows-msvc' },
            @{ Pkg = 'codex-win32-arm64'; Triple = 'aarch64-pc-windows-msvc' }
        )
    }

    foreach ($t in $archTargets) {
        $preferredRel = Join-Path (Join-Path (Join-Path (Join-Path '@openai' $t.Pkg) 'vendor') $t.Triple) (Join-Path 'bin' 'codex.exe')
        $direct = Join-Path $SearchRoot $preferredRel
        if (Test-Path -LiteralPath $direct -PathType Leaf) {
            return (Resolve-Path -LiteralPath $direct).Path
        }
    }

    $openaiDir = Join-Path $SearchRoot '@openai'
    if (Test-Path -LiteralPath $openaiDir -PathType Container) {
        $found = Find-FileBounded -RootDir $openaiDir -FileName 'codex.exe' -MaxDepth 6
        $cli = Resolve-NonGuiCodexExe -ExePath $found
        if ($cli) { return $cli }
    }

    $foundAny = Find-FileBounded -RootDir $SearchRoot -FileName 'codex.exe' -MaxDepth 6
    $cliAny = Resolve-NonGuiCodexExe -ExePath $foundAny
    if ($cliAny) { return $cliAny }
    return $null
}

function Resolve-CodexCandidate([string]$CandidatePath) {
    if ([string]::IsNullOrWhiteSpace($CandidatePath)) { return $null }
    if (-not (Test-Path -LiteralPath $CandidatePath)) { return $null }

    $resolved = (Resolve-Path -LiteralPath $CandidatePath).Path
    $selfCmd = Join-Path $PSScriptRoot 'invoke-codex.cmd'
    if ([string]::Equals($resolved, $selfCmd, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $null
    }

    if (Test-Path -LiteralPath $resolved -PathType Container) {
        $native = Find-NativeCodexExe -SearchRoot $resolved
        if ($native) { return @{ Kind = 'exe'; Path = $native } }
        $cmdInDir = Join-Path $resolved 'codex.cmd'
        if (Test-Path -LiteralPath $cmdInDir -PathType Leaf) { return @{ Kind = 'cmd'; Path = $cmdInDir } }
        return $null
    }

    $ext = [System.IO.Path]::GetExtension($resolved).ToLowerInvariant()
    if ($ext -eq '.exe') {
        return @{ Kind = 'exe'; Path = $resolved }
    }

    # For npm .cmd/.ps1 shims, prefer native codex.exe in nearby node_modules to stay isolated from host Node versions
    $dir = Split-Path -Parent $resolved
    $probeRoots = [System.Collections.Generic.List[string]]::new()
    if ($dir) {
        $probeRoots.Add((Join-Path $dir 'node_modules'))
        $parent = Split-Path -Parent $dir
        if ($parent) {
            $probeRoots.Add($parent)
            $probeRoots.Add((Join-Path $parent 'node_modules'))
        }
    }
    foreach ($root in $probeRoots) {
        $native = Find-NativeCodexExe -SearchRoot $root
        if ($native) { return @{ Kind = 'exe'; Path = $native } }
    }

    if ($ext -eq '.cmd' -or $ext -eq '.bat') {
        return @{ Kind = 'cmd'; Path = $resolved }
    }

    return $null
}

function Resolve-CodexBinary {
    param(
        [string]$ExplicitBin,
        [hashtable]$LocalConfig,
        [string]$CodexHomePath
    )

    # Tier 1: Explicit parameter
    if (-not [string]::IsNullOrWhiteSpace($ExplicitBin)) {
        $hit = Resolve-CodexCandidate -CandidatePath $ExplicitBin
        if ($hit) {
            $hit['Source'] = 'param'
            return $hit
        }
        [Console]::Error.WriteLine("[codex-subagent] Specified -CodexBin not found or invalid: $ExplicitBin")
        exit 127
    }

    # Tier 2: Environment variables
    foreach ($envName in @('CODEX_SUBAGENT_BIN', 'CODEX_BIN')) {
        $envVal = [Environment]::GetEnvironmentVariable($envName)
        if (-not [string]::IsNullOrWhiteSpace($envVal)) {
            $hit = Resolve-CodexCandidate -CandidatePath $envVal
            if ($hit) {
                $hit['Source'] = "env:$envName"
                return $hit
            }
        }
    }

    # Tier 3: Local config (written during install or by user)
    if ($LocalConfig -and $LocalConfig.ContainsKey('codexBin')) {
        $hit = Resolve-CodexCandidate -CandidatePath ([string]$LocalConfig['codexBin'])
        if ($hit) {
            $hit['Source'] = 'local-config'
            return $hit
        }
    }

    # Tier 4: Auto-discovery (PATH -> standard Windows install paths)
    foreach ($cmdName in @('codex.exe', 'codex.cmd', 'codex')) {
        $cmds = @(Get-Command -Name $cmdName -CommandType Application -All -ErrorAction SilentlyContinue)
        foreach ($cmd in $cmds) {
            if ($cmd -and $cmd.Source) {
                $hit = Resolve-CodexCandidate -CandidatePath $cmd.Source
                if ($hit) {
                    $hit['Source'] = 'auto:path'
                    return $hit
                }
            }
        }
    }

    $commonRoots = [System.Collections.Generic.List[string]]::new()
    if ($env:APPDATA) {
        $commonRoots.Add((Join-Path (Join-Path $env:APPDATA 'npm') 'node_modules'))
    }
    if ($env:LOCALAPPDATA) {
        $commonRoots.Add((Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'codex'))
        $commonRoots.Add((Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'OpenAI Codex'))
    }
    if (-not [string]::IsNullOrWhiteSpace($CodexHomePath)) {
        $commonRoots.Add((Join-Path $CodexHomePath 'bin'))
    }
    $commonRoots.Add((Join-Path (Join-Path $HOME '.codex') 'bin'))
    if ($env:ProgramFiles) {
        $commonRoots.Add((Join-Path (Join-Path $env:ProgramFiles 'OpenAI') 'Codex'))
    }

    foreach ($root in $commonRoots) {
        $native = Find-NativeCodexExe -SearchRoot $root
        if ($native) {
            return @{ Kind = 'exe'; Path = $native; Source = 'auto:common-dir' }
        }
    }

    return $null
}

if ($TimeoutSec -lt 1) {
    [Console]::Error.WriteLine("[codex-subagent] -TimeoutSec must be at least 1 (got: $TimeoutSec).")
    exit 2
}

if ($Ephemeral.IsPresent -and $Persist.IsPresent) {
    [Console]::Error.WriteLine("[codex-subagent] -Ephemeral and -Persist cannot be used together.")
    exit 2
}

$localConfig = Get-LocalConfig
$codexHomeInfo = Resolve-CodexHomeInfo -CodexHome $CodexHome -HomeDir $HOME

# Resolve prompt content (PromptFile > Prompt > explicit -Stdin / -Prompt -)
# Note: Never blindly call [Console]::In.ReadToEnd() when IsInputRedirected is true,
# because non-interactive AI agent terminals keep stdin pipes open indefinitely.
$taskText = $null
if ($PromptFile) {
    if (-not (Test-Path -LiteralPath $PromptFile -PathType Leaf)) {
        [Console]::Error.WriteLine("[codex-subagent] PromptFile not found: $PromptFile")
        exit 2
    }
    $taskText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $PromptFile).Path, $utf8NoBom)
} elseif ($Stdin.IsPresent -or $Prompt -eq '-') {
    $taskText = [Console]::In.ReadToEnd()
} elseif ($PSBoundParameters.ContainsKey('Prompt') -and -not [string]::IsNullOrWhiteSpace($Prompt)) {
    $taskText = $Prompt
} elseif ($DryRun) {
    $taskText = '[dry-run]'
}

if ([string]::IsNullOrWhiteSpace($taskText)) {
    [Console]::Error.WriteLine("[codex-subagent] Missing prompt. Provide -Prompt, -PromptFile, or pass -Stdin (or -Prompt -) with piped input.")
    exit 2
}

if (-not (Test-Path -LiteralPath $WorkDir -PathType Container)) {
    [Console]::Error.WriteLine("[codex-subagent] WorkDir not found or is not a directory: $WorkDir")
    exit 2
}
$resolvedWorkDir = (Resolve-Path -LiteralPath $WorkDir).Path

$codexTarget = Resolve-CodexBinary -ExplicitBin $CodexBin -LocalConfig $localConfig -CodexHomePath $codexHomeInfo.Path
if (-not $codexTarget) {
    [Console]::Error.WriteLine("[codex-subagent] Codex CLI binary not found. Install @openai/codex, set CODEX_SUBAGENT_BIN, or pass -CodexBin.")
    exit 127
}

# Resolve effective model (param > env > local.config.json > inherit config.toml)
$effectiveModel = $Model
if ([string]::IsNullOrWhiteSpace($effectiveModel)) {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_SUBAGENT_MODEL)) {
        $effectiveModel = $env:CODEX_SUBAGENT_MODEL
    } elseif ($localConfig.ContainsKey('defaultModel')) {
        $effectiveModel = [string]$localConfig['defaultModel']
    }
}
if (-not [string]::IsNullOrWhiteSpace($effectiveModel)) {
    if ($effectiveModel -notmatch '^[A-Za-z0-9][A-Za-z0-9._:/-]{0,127}$') {
        [Console]::Error.WriteLine("[codex-subagent] Invalid model identifier: $effectiveModel")
        exit 2
    }
}

# Resolve effective reasoning effort (param > env > mode-tiered local.config > defaultReasoningEffort > inherit config.toml)
$effectiveEffort = $ReasoningEffort
if ([string]::IsNullOrWhiteSpace($effectiveEffort)) {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_SUBAGENT_EFFORT)) {
        $effectiveEffort = $env:CODEX_SUBAGENT_EFFORT
    } elseif ($Mode -eq 'read-only' -and $localConfig.ContainsKey('readOnlyEffort')) {
        $effectiveEffort = [string]$localConfig['readOnlyEffort']
    } elseif ($Mode -eq 'workspace-write' -and $localConfig.ContainsKey('writeEffort')) {
        $effectiveEffort = [string]$localConfig['writeEffort']
    } elseif ($localConfig.ContainsKey('defaultReasoningEffort')) {
        $effectiveEffort = [string]$localConfig['defaultReasoningEffort']
    }
}
if (-not [string]::IsNullOrWhiteSpace($effectiveEffort)) {
    $effectiveEffort = $effectiveEffort.Trim().ToLowerInvariant()
    if ($AllowedReasoningEfforts -notcontains $effectiveEffort) {
        [Console]::Error.WriteLine("[codex-subagent] Invalid reasoning effort '$effectiveEffort'. Allowed: $($AllowedReasoningEfforts -join ', ').")
        exit 2
    }
}

# Resolve effective profile (param > env > local.config.json > none)
$effectiveProfile = $Profile
if ([string]::IsNullOrWhiteSpace($effectiveProfile)) {
    if (-not [string]::IsNullOrWhiteSpace($env:CODEX_SUBAGENT_PROFILE)) {
        $effectiveProfile = $env:CODEX_SUBAGENT_PROFILE
    } elseif ($localConfig.ContainsKey('defaultProfile')) {
        $effectiveProfile = [string]$localConfig['defaultProfile']
    }
}
if (-not [string]::IsNullOrWhiteSpace($effectiveProfile)) {
    if ($effectiveProfile -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$') {
        [Console]::Error.WriteLine("[codex-subagent] Invalid profile name: $effectiveProfile")
        exit 2
    }
}

# Validate SessionId against flag injection (must not start with '-' or contain whitespace/control chars)
if (-not [string]::IsNullOrWhiteSpace($SessionId)) {
    if ($SessionId -notmatch '^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$') {
        [Console]::Error.WriteLine("[codex-subagent] Invalid -SessionId '$SessionId'. Must be an identifier that does not start with '-' or contain whitespace.")
        exit 2
    }
}

# Resolve MCP/Desktop bloat controls (-FullMcp overrides -LiteMode and disabledMcpServers)
$effectiveLiteMode = $false
$effectiveDisabledMcps = [System.Collections.Generic.List[string]]::new()
if (-not $FullMcp.IsPresent) {
    if ($LiteMode.IsPresent) {
        $effectiveLiteMode = $true
    } elseif ($localConfig.ContainsKey('liteMode') -and ([string]$localConfig['liteMode']).Trim().ToLowerInvariant() -eq 'true') {
        $effectiveLiteMode = $true
    }

    $rawDisableList = [System.Collections.Generic.List[string]]::new()
    if ($localConfig.ContainsKey('disabledMcpServers')) {
        $cfgVal = $localConfig['disabledMcpServers']
        if ($cfgVal -is [System.Collections.IEnumerable] -and -not ($cfgVal -is [string])) {
            foreach ($item in $cfgVal) { $rawDisableList.Add([string]$item) }
        } else {
            foreach ($part in ([string]$cfgVal -split ',')) { $rawDisableList.Add($part) }
        }
    }
    if ($DisableMcp) {
        foreach ($entry in $DisableMcp) {
            if ([string]::IsNullOrWhiteSpace($entry)) { continue }
            foreach ($part in ($entry -split ',')) { $rawDisableList.Add($part) }
        }
    }
    foreach ($name in $rawDisableList) {
        $trimmed = $name.Trim()
        if ([string]::IsNullOrWhiteSpace($trimmed)) { continue }
        if ($trimmed -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$') {
            [Console]::Error.WriteLine("[codex-subagent] Invalid MCP server name in -DisableMcp / disabledMcpServers: $trimmed")
            exit 2
        }
        if (-not $effectiveDisabledMcps.Contains($trimmed)) {
            $effectiveDisabledMcps.Add($trimmed)
        }
    }
}

$isResume = (-not [string]::IsNullOrWhiteSpace($SessionId)) -or $ResumeLast.IsPresent
$inGitRepo = Test-InsideGitRepo -DirPath $resolvedWorkDir

# Resolve ephemeral policy: one-shot non-JSON read-only runs default to --ephemeral to prevent rollout bloat;
# -Json, resume, workspace-write, and -Persist retain session files unless -Ephemeral is explicitly passed.
$useEphemeral = $false
if ($Ephemeral.IsPresent) {
    $useEphemeral = $true
} elseif ($Persist.IsPresent) {
    $useEphemeral = $false
} elseif ($isResume -or $Json.IsPresent) {
    $useEphemeral = $false
} elseif ($localConfig.ContainsKey('ephemeralDefault')) {
    $useEphemeral = ([string]$localConfig['ephemeralDefault']).Trim().ToLowerInvariant() -eq 'true'
} elseif ($Mode -eq 'read-only') {
    $useEphemeral = $true
}

$codexArgs = [System.Collections.Generic.List[string]]::new()
$codexArgs.Add('exec')

if ($isResume) {
    $codexArgs.Add('resume')
    $codexArgs.Add('-c')
    $codexArgs.Add('approval_policy="never"')
    $codexArgs.Add('-c')
    $codexArgs.Add("sandbox_mode=`"$Mode`"")
    if (-not [string]::IsNullOrWhiteSpace($effectiveEffort)) {
        $codexArgs.Add('-c')
        $codexArgs.Add("model_reasoning_effort=`"$effectiveEffort`"")
    }
    if ($effectiveLiteMode) {
        $codexArgs.Add('--disable')
        $codexArgs.Add('apps')
        $codexArgs.Add('-c')
        $codexArgs.Add('mcp_servers.node_repl.enabled=false')
        $codexArgs.Add('-c')
        $codexArgs.Add('plugins."unified-computer-use@openai-bundled".enabled=false')
    }
    foreach ($mcpName in $effectiveDisabledMcps) {
        if ($effectiveLiteMode -and $mcpName -eq 'node_repl') { continue }
        $codexArgs.Add('-c')
        $codexArgs.Add("mcp_servers.$mcpName.enabled=false")
    }
    if ($StrictConfig.IsPresent) { $codexArgs.Add('--strict-config') }
    if ($useEphemeral) { $codexArgs.Add('--ephemeral') }
    if (-not $inGitRepo) { $codexArgs.Add('--skip-git-repo-check') }
    if (-not [string]::IsNullOrWhiteSpace($effectiveModel)) { $codexArgs.Add('-m'); $codexArgs.Add($effectiveModel) }
    if (-not [string]::IsNullOrWhiteSpace($effectiveProfile)) {
        [Console]::Error.WriteLine("[codex-subagent] Warning: -Profile '$effectiveProfile' is not supported by 'codex exec resume' and will be ignored.")
    }
    if ($AddDir -and $AddDir.Count -gt 0) {
        [Console]::Error.WriteLine("[codex-subagent] Warning: -AddDir is not supported by 'codex exec resume' and will be ignored.")
    }
    if ($Json) { $codexArgs.Add('--json') }
    if ($OutputFile) { $codexArgs.Add('-o'); $codexArgs.Add($OutputFile) }
    if ($ResumeLast -and [string]::IsNullOrWhiteSpace($SessionId)) {
        $codexArgs.Add('--last')
        $codexArgs.Add('-')
    } else {
        $codexArgs.Add('--')
        $codexArgs.Add($SessionId)
        $codexArgs.Add('-')
    }
} else {
    $codexArgs.Add('-C')
    $codexArgs.Add($resolvedWorkDir)
    $codexArgs.Add('-s')
    $codexArgs.Add($Mode)
    $codexArgs.Add('-c')
    $codexArgs.Add('approval_policy="never"')
    if (-not [string]::IsNullOrWhiteSpace($effectiveEffort)) {
        $codexArgs.Add('-c')
        $codexArgs.Add("model_reasoning_effort=`"$effectiveEffort`"")
    }
    if ($effectiveLiteMode) {
        $codexArgs.Add('--disable')
        $codexArgs.Add('apps')
        $codexArgs.Add('-c')
        $codexArgs.Add('mcp_servers.node_repl.enabled=false')
        $codexArgs.Add('-c')
        $codexArgs.Add('plugins."unified-computer-use@openai-bundled".enabled=false')
    }
    foreach ($mcpName in $effectiveDisabledMcps) {
        if ($effectiveLiteMode -and $mcpName -eq 'node_repl') { continue }
        $codexArgs.Add('-c')
        $codexArgs.Add("mcp_servers.$mcpName.enabled=false")
    }
    if ($StrictConfig.IsPresent) { $codexArgs.Add('--strict-config') }
    if ($useEphemeral) { $codexArgs.Add('--ephemeral') }
    if (-not [string]::IsNullOrWhiteSpace($effectiveProfile)) {
        $codexArgs.Add('-p')
        $codexArgs.Add($effectiveProfile)
    }
    $codexArgs.Add('--color')
    $codexArgs.Add('never')
    if (-not $inGitRepo) { $codexArgs.Add('--skip-git-repo-check') }
    if (-not [string]::IsNullOrWhiteSpace($effectiveModel)) { $codexArgs.Add('-m'); $codexArgs.Add($effectiveModel) }
    if ($Json) { $codexArgs.Add('--json') }
    if ($OutputFile) { $codexArgs.Add('-o'); $codexArgs.Add($OutputFile) }
    if ($AddDir -and $AddDir.Count -gt 0) {
        if ($Mode -ne 'workspace-write') {
            [Console]::Error.WriteLine("[codex-subagent] Warning: -AddDir is ignored in read-only mode.")
        } else {
            foreach ($dir in $AddDir) {
                if ([string]::IsNullOrWhiteSpace($dir)) { continue }
                if (-not (Test-Path -LiteralPath $dir -PathType Container)) {
                    [Console]::Error.WriteLine("[codex-subagent] -AddDir path not found or is not a directory: $dir")
                    exit 2
                }
                $codexArgs.Add('--add-dir')
                $codexArgs.Add((Resolve-Path -LiteralPath $dir).Path)
            }
        }
    }
    $codexArgs.Add('-')
}

# Guard .cmd/.bat fallback against cmd.exe metacharacter expansion
if ($codexTarget.Kind -eq 'cmd') {
    foreach ($argItem in $codexArgs) {
        if ($argItem -match '[%\^&|<>\r\n]') {
            [Console]::Error.WriteLine("[codex-subagent] Unsafe cmd.exe metacharacter detected in argument '$argItem' while using .cmd shim. Configure native codex.exe via -CodexBin or local.config.json.")
            exit 2
        }
    }
}

# Resolve effective proxy (Option A: param > existing env > local.config.json > Windows System Proxy)
$effectiveProxy = $null
$reportedProxy = $null
$proxySource = 'none'
if ($NoProxy.IsPresent) {
    $proxySource = 'disabled'
} else {
    if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
        $effectiveProxy = if ($Proxy -match '^[a-zA-Z]+://') { $Proxy } else { "http://$Proxy" }
        $reportedProxy = $effectiveProxy
        $proxySource = 'param'
    } elseif (-not [string]::IsNullOrWhiteSpace($env:HTTPS_PROXY) -or -not [string]::IsNullOrWhiteSpace($env:HTTP_PROXY) -or -not [string]::IsNullOrWhiteSpace($env:ALL_PROXY)) {
        $proxySource = 'env'
        $reportedProxy = if (-not [string]::IsNullOrWhiteSpace($env:HTTPS_PROXY)) { $env:HTTPS_PROXY } elseif (-not [string]::IsNullOrWhiteSpace($env:HTTP_PROXY)) { $env:HTTP_PROXY } else { $env:ALL_PROXY }
    } elseif ($localConfig.ContainsKey('defaultProxy')) {
        $cfgProxy = [string]$localConfig['defaultProxy']
        $effectiveProxy = if ($cfgProxy -match '^[a-zA-Z]+://') { $cfgProxy } else { "http://$cfgProxy" }
        $reportedProxy = $effectiveProxy
        $proxySource = 'local-config'
    } else {
        $effectiveProxy = Resolve-SystemProxyUrl
        $reportedProxy = $effectiveProxy
        if ($effectiveProxy) { $proxySource = 'windows-system-proxy' }
    }
}

$vendorPathDir = if ($codexTarget.Kind -eq 'exe') {
    Get-CodexPackagePathDir -CodexExePath $codexTarget.Path
} else {
    $null
}

if ($DryRun) {
    $payload = [ordered]@{
        dryRun          = $true
        binary          = $codexTarget.Path
        binaryKind      = $codexTarget.Kind
        binarySource    = $codexTarget.Source
        vendorPathDir   = $vendorPathDir
        codexHome       = $codexHomeInfo.Path
        codexHomeSource = $codexHomeInfo.Source
        workDir         = $resolvedWorkDir
        inGitRepo       = $inGitRepo
        mode            = $Mode
        model           = if ([string]::IsNullOrWhiteSpace($effectiveModel)) { $null } else { $effectiveModel }
        reasoningEffort = if ([string]::IsNullOrWhiteSpace($effectiveEffort)) { $null } else { $effectiveEffort }
        profile         = if ([string]::IsNullOrWhiteSpace($effectiveProfile)) { $null } else { $effectiveProfile }
        ephemeral       = $useEphemeral
        liteMode        = $effectiveLiteMode
        disabledMcps    = @($effectiveDisabledMcps)
        strictConfig    = [bool]$StrictConfig.IsPresent
        proxy           = $reportedProxy
        proxySource     = $proxySource
        proxyCleared    = [bool]$NoProxy.IsPresent
        localConfigProxy = if ($localConfig.ContainsKey('defaultProxy')) { [string]$localConfig['defaultProxy'] } else { $null }
        timeoutSec      = $TimeoutSec
        args            = @($codexArgs)
    }
    [Console]::Out.WriteLine(($payload | ConvertTo-Json -Depth 5))
    exit 0
}

$psi = [System.Diagnostics.ProcessStartInfo]::new()
if ($codexTarget.Kind -eq 'exe') {
    $psi.FileName = $codexTarget.Path
    $psi.Arguments = ($codexArgs | ForEach-Object { Quote-WinArg $_ }) -join ' '
} else {
    $psi.FileName = $env:ComSpec
    $cmdLine = '"' + $codexTarget.Path + '" ' + (($codexArgs | ForEach-Object { Quote-WinArg $_ }) -join ' ')
    $psi.Arguments = "/d /s /c `"$cmdLine`""
}
$psi.WorkingDirectory = $resolvedWorkDir
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.StandardOutputEncoding = $utf8NoBom
$psi.StandardErrorEncoding = $utf8NoBom

# Prepend Codex vendor helper path (codex-package.json pathDir / codex-path / path, e.g. bundled rg.exe)
if (-not [string]::IsNullOrWhiteSpace($vendorPathDir)) {
    $psi.EnvironmentVariables['PATH'] = "$vendorPathDir;$($psi.EnvironmentVariables['PATH'])"
}

if (-not [string]::IsNullOrWhiteSpace($CodexHome)) {
    $psi.EnvironmentVariables['CODEX_HOME'] = $codexHomeInfo.Path
}

if ($NoProxy.IsPresent) {
    foreach ($proxyVar in @('HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY')) {
        if ($psi.EnvironmentVariables.ContainsKey($proxyVar)) {
            $psi.EnvironmentVariables.Remove($proxyVar)
        }
    }
} elseif ($effectiveProxy) {
    $psi.EnvironmentVariables['HTTP_PROXY'] = $effectiveProxy
    $psi.EnvironmentVariables['HTTPS_PROXY'] = $effectiveProxy
    $psi.EnvironmentVariables['ALL_PROXY'] = $effectiveProxy
    if ([string]::IsNullOrWhiteSpace($psi.EnvironmentVariables['NO_PROXY'])) {
        $psi.EnvironmentVariables['NO_PROXY'] = 'localhost,127.0.0.1,::1'
    }
}

$proc = [System.Diagnostics.Process]::new()
$proc.StartInfo = $psi
[void]$proc.Start()

$bytes = $utf8NoBom.GetBytes($taskText)
$proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
$proc.StandardInput.BaseStream.Flush()
$proc.StandardInput.Close()

$outTask = $proc.StandardOutput.ReadLineAsync()
$errTask = $proc.StandardError.ReadLineAsync()
$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)

while ($null -ne $outTask -or $null -ne $errTask) {
    if ([DateTime]::UtcNow -gt $deadline -and -not $proc.HasExited) {
        Stop-ProcessTree -Process $proc
        [Console]::Error.WriteLine("[codex-subagent] Timeout after ${TimeoutSec}s; process terminated.")
        exit 124
    }
    $didWork = $false
    if ($null -ne $outTask -and $outTask.IsCompleted) {
        $line = $outTask.GetAwaiter().GetResult()
        if ($null -eq $line) { $outTask = $null }
        else { [Console]::Out.WriteLine($line); $outTask = $proc.StandardOutput.ReadLineAsync() }
        $didWork = $true
    }
    if ($null -ne $errTask -and $errTask.IsCompleted) {
        $line = $errTask.GetAwaiter().GetResult()
        if ($null -eq $line) { $errTask = $null }
        else { [Console]::Error.WriteLine($line); $errTask = $proc.StandardError.ReadLineAsync() }
        $didWork = $true
    }
    if (-not $didWork) { Start-Sleep -Milliseconds 30 }
}

$proc.WaitForExit()
exit $proc.ExitCode
