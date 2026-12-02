[CmdletBinding()]
param(
    [string]$HomeDir = $HOME,
    [string]$CodexHome,
    [string]$CodexBin,
    [switch]$Json,
    [switch]$AllowWarnings
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
$helperPath = Join-Path $repoRoot 'skills\codex-subagent\scripts\codex-home.ps1'
if (-not (Test-Path -LiteralPath $helperPath -PathType Leaf)) {
    [Console]::Error.WriteLine("[codex-subagent] Missing shared helper: $helperPath")
    exit 2
}
. $helperPath

$utf8NoBom = Set-ConsoleUtf8Safe
$psExe = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' })

function Invoke-NativeSafe {
    param([scriptblock]$Command)
    $prevEap = $ErrorActionPreference
    $prevNative = $null
    if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
        $prevNative = $PSNativeCommandUseErrorActionPreference
        $script:PSNativeCommandUseErrorActionPreference = $false
    }
    try {
        $ErrorActionPreference = 'Continue'
        $rawItems = @(& $Command 2>&1)
        $lines = foreach ($item in $rawItems) {
            if ($item -is [System.Management.Automation.ErrorRecord]) {
                $item.Exception.Message
            } else {
                [string]$item
            }
        }
        $out = ($lines -join "`n").Trim()
        return @{
            ExitCode = if ($null -eq $LASTEXITCODE) { 0 } else { [int]$LASTEXITCODE }
            Output   = $out
        }
    } catch {
        return @{
            ExitCode = 1
            Output   = $_.Exception.Message
        }
    } finally {
        $ErrorActionPreference = $prevEap
        if ($null -ne $prevNative) {
            $script:PSNativeCommandUseErrorActionPreference = $prevNative
        }
    }
}

function Test-SkillBundleComplete([string]$SkillDir) {
    $required = @(
        'SKILL.md',
        'references\runner.md',
        'scripts\codex-home.ps1',
        'scripts\resolve-runner.ps1',
        'scripts\invoke-codex.cmd',
        'scripts\invoke-codex.ps1'
    )
    $missing = [System.Collections.Generic.List[string]]::new()
    foreach ($rel in $required) {
        if (-not (Test-Path -LiteralPath (Join-Path $SkillDir $rel) -PathType Leaf)) {
            $missing.Add($rel)
        }
    }
    return @($missing)
}

function Invoke-RunnerDryRun([string]$RunnerPs1Path) {
    $argsList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $RunnerPs1Path, '-DryRun', '-WorkDir', $repoRoot)
    if (-not [string]::IsNullOrWhiteSpace($CodexBin)) {
        $argsList += @('-CodexBin', $CodexBin)
    }
    if (-not [string]::IsNullOrWhiteSpace($CodexHome)) {
        $argsList += @('-CodexHome', $CodexHome)
    }
    $res = Invoke-NativeSafe { & $psExe @argsList }
    if ($res.ExitCode -eq 0) {
        try {
            return @{ Ok = $true; Data = ($res.Output | ConvertFrom-Json); Error = $null }
        } catch {
            return @{ Ok = $false; Data = $null; Error = "Failed to parse DryRun JSON: $($res.Output)" }
        }
    }
    return @{ Ok = $false; Data = $null; Error = $res.Output }
}

function Inspect-CodexConfig([string]$CodexHomePath) {
    $cfgPath = Join-Path $CodexHomePath 'config.toml'
    $info = [ordered]@{
        exists                 = (Test-Path -LiteralPath $cfgPath -PathType Leaf)
        path                   = $cfgPath
        reasoningEffort        = $null
        mcpServerCount         = 0
        enabledPluginCount     = 0
        nodeReplMissingEnvVars = @()
        deprecatedMultiAgent   = $false
        multiAgentV2Enabled    = $false
    }
    if (-not $info.exists) { return $info }

    try {
        $text = [System.IO.File]::ReadAllText($cfgPath, $utf8NoBom)
        if ($text -match '(?m)^\s*model_reasoning_effort\s*=\s*"([^"]+)"') {
            $info.reasoningEffort = $Matches[1]
        }

        $mcpMatches = [regex]::Matches($text, '(?m)^\s*\[mcp_servers\.([A-Za-z0-9_.-]+)\]\s*$')
        $mcpNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        foreach ($m in $mcpMatches) {
            $name = $m.Groups[1].Value
            if ($name -notmatch '\.env$') { [void]$mcpNames.Add($name) }
        }
        $info.mcpServerCount = $mcpNames.Count

        $pluginMatches = [regex]::Matches($text, '(?ms)^\s*\[plugins\."[^"]+"\]\s*\r?\n\s*enabled\s*=\s*true\b')
        $info.enabledPluginCount = $pluginMatches.Count

        if ($text -match '(?ms)^\s*\[mcp_servers\.node_repl\](?<body>.*?)(?:^\s*\[|\z)') {
            $body = $Matches['body']
            if ($body -match 'env_vars\s*=\s*\[([^\]]*)\]') {
                $missingVars = [System.Collections.Generic.List[string]]::new()
                foreach ($vm in [regex]::Matches($Matches[1], '"([^"]+)"')) {
                    $vName = $vm.Groups[1].Value
                    if ([string]::IsNullOrWhiteSpace([Environment]::GetEnvironmentVariable($vName))) {
                        $missingVars.Add($vName)
                    }
                }
                $info.nodeReplMissingEnvVars = @($missingVars)
            }
        }

        if ($text -match '(?ms)^\s*\[features\](?<body>.*?)(?:^\s*\[|\z)') {
            $fBody = $Matches['body']
            if ($fBody -match '(?m)^\s*multi_agent\s*=\s*true\b') {
                $info.deprecatedMultiAgent = $true
            }
            if ($fBody -match '(?m)^\s*multi_agent_v2\s*=\s*true\b') {
                $info.multiAgentV2Enabled = $true
            }
        }
    } catch {}

    return $info
}

function Inspect-RolloutDisk([string]$CodexHomePath) {
    $fileCount = 0
    $totalBytes = [int64]0
    foreach ($sub in @('sessions', 'archived_sessions')) {
        $dir = Join-Path $CodexHomePath $sub
        if (-not (Test-Path -LiteralPath $dir -PathType Container)) { continue }
        $files = @(Get-ChildItem -LiteralPath $dir -Filter '*.jsonl' -File -Recurse -ErrorAction SilentlyContinue)
        foreach ($f in $files) {
            $fileCount++
            $totalBytes += $f.Length
        }
    }
    return [ordered]@{
        fileCount = $fileCount
        totalMB   = [Math]::Round(($totalBytes / 1MB), 1)
    }
}

$resolvedHome = if (Test-Path -LiteralPath $HomeDir) { (Resolve-Path -LiteralPath $HomeDir).Path } else { $HomeDir }
$codexHomeInfo = Resolve-CodexHomeInfo -CodexHome $CodexHome -HomeDir $resolvedHome

$agyPluginDir = Join-Path (Join-Path (Join-Path (Join-Path $resolvedHome '.gemini') 'config') 'plugins') 'codex-subagent'
$agySkillDir = Join-Path (Join-Path $agyPluginDir 'skills') 'codex-subagent'
$codexSkillDir = Join-Path (Join-Path $codexHomeInfo.Path 'skills') 'codex-subagent'
$codexTomlPath = Join-Path (Join-Path $codexHomeInfo.Path 'agents') 'codex-subagent.toml'
$dshSkillDir = Join-Path (Join-Path (Join-Path $resolvedHome '.dsh') 'skills') 'codex-subagent'
$repoRunnerPs1 = Join-Path $repoRoot 'skills\codex-subagent\scripts\invoke-codex.ps1'

$warnings = [System.Collections.Generic.List[string]]::new()
$errors = [System.Collections.Generic.List[string]]::new()

$agyInstalled = Test-Path -LiteralPath (Join-Path $agyPluginDir 'plugin.json') -PathType Leaf
$codexSkillInstalled = Test-Path -LiteralPath (Join-Path $codexSkillDir 'SKILL.md') -PathType Leaf
$codexAgentInstalled = Test-Path -LiteralPath $codexTomlPath -PathType Leaf
$dshInstalled = Test-Path -LiteralPath (Join-Path $dshSkillDir 'SKILL.md') -PathType Leaf

$agyMissing = if ($agyInstalled) { Test-SkillBundleComplete -SkillDir $agySkillDir } else { @() }
$codexMissing = if ($codexSkillInstalled) { Test-SkillBundleComplete -SkillDir $codexSkillDir } else { @() }
$dshMissing = if ($dshInstalled) { Test-SkillBundleComplete -SkillDir $dshSkillDir } else { @() }

if ($agyMissing.Count -gt 0) { $errors.Add("AGY skill bundle missing files: $($agyMissing -join ', ')") }
if ($codexMissing.Count -gt 0) { $errors.Add("Codex skill bundle missing files: $($codexMissing -join ', ')") }
if ($dshMissing.Count -gt 0) { $errors.Add("DSH skill bundle missing files: $($dshMissing -join ', ')") }

# Probe ALL installed host runners to detect cross-host configuration drift
$hostRunners = [ordered]@{}
$hostRunnerPaths = [ordered]@{
    agy   = Join-Path $agySkillDir 'scripts\invoke-codex.ps1'
    codex = Join-Path $codexSkillDir 'scripts\invoke-codex.ps1'
    dsh   = Join-Path $dshSkillDir 'scripts\invoke-codex.ps1'
}

$primaryDryRun = $null
$primaryDryRunError = $null

foreach ($h in $hostRunnerPaths.Keys) {
    $rp = $hostRunnerPaths[$h]
    if (-not (Test-Path -LiteralPath $rp -PathType Leaf)) { continue }
    $probe = Invoke-RunnerDryRun -RunnerPs1Path $rp
    $hostRunners[$h] = [ordered]@{
        ok              = $probe.Ok
        binary          = if ($probe.Ok) { $probe.Data.binary } else { $null }
        binarySource    = if ($probe.Ok) { $probe.Data.binarySource } else { $null }
        proxy           = if ($probe.Ok) { $probe.Data.proxy } else { $null }
        proxySource     = if ($probe.Ok) { $probe.Data.proxySource } else { $null }
        model           = if ($probe.Ok) { $probe.Data.model } else { $null }
        reasoningEffort = if ($probe.Ok) { $probe.Data.reasoningEffort } else { $null }
        error           = $probe.Error
    }
    if ($null -eq $primaryDryRun -and $probe.Ok) {
        $primaryDryRun = $probe.Data
    } elseif ($null -eq $primaryDryRunError -and -not $probe.Ok) {
        $primaryDryRunError = $probe.Error
    }
}

if ($null -eq $primaryDryRun -and (Test-Path -LiteralPath $repoRunnerPs1 -PathType Leaf)) {
    $repoProbe = Invoke-RunnerDryRun -RunnerPs1Path $repoRunnerPs1
    if ($repoProbe.Ok) {
        $primaryDryRun = $repoProbe.Data
    } elseif ([string]::IsNullOrWhiteSpace($primaryDryRunError)) {
        $primaryDryRunError = $repoProbe.Error
    }
}

# Cross-host drift check
$okHosts = @($hostRunners.Keys | Where-Object { $hostRunners[$_].ok })
if ($okHosts.Count -gt 1) {
    $uniqueBins = @($okHosts | ForEach-Object { [string]$hostRunners[$_].binary } | Select-Object -Unique)
    if ($uniqueBins.Count -gt 1) {
        $warnings.Add("Cross-host drift: installed hosts resolve different Codex binaries ($($uniqueBins -join ' vs ')).")
    }
    $uniqueProxies = @($okHosts | ForEach-Object { [string]$hostRunners[$_].proxy } | Select-Object -Unique)
    if ($uniqueProxies.Count -gt 1) {
        $warnings.Add("Cross-host drift: installed hosts resolve different proxy settings ($($uniqueProxies -join ' vs ')).")
    }
}

# Check CODEX_HOME dual-dir drift
if ($codexHomeInfo.HasDualDirDrift) {
    $staleSkill = Join-Path (Join-Path $codexHomeInfo.DefaultPath 'skills') 'codex-subagent'
    $staleToml = Join-Path (Join-Path $codexHomeInfo.DefaultPath 'agents') 'codex-subagent.toml'
    if ((Test-Path -LiteralPath $staleSkill) -or (Test-Path -LiteralPath $staleToml)) {
        $warnings.Add("CODEX_HOME drift: active CODEX_HOME is '$($codexHomeInfo.Path)' ($($codexHomeInfo.Source)), but legacy codex-subagent files also exist under '$($codexHomeInfo.DefaultPath)'.")
    }
}

# Check Option A proxy override conflict (env vs local.config.json)
if ($primaryDryRun -and $primaryDryRun.proxySource -eq 'env' -and -not [string]::IsNullOrWhiteSpace([string]$primaryDryRun.localConfigProxy)) {
    if (-not [string]::Equals([string]$primaryDryRun.proxy, [string]$primaryDryRun.localConfigProxy, [System.StringComparison]::OrdinalIgnoreCase)) {
        $warnings.Add("Proxy precedence notice (Option A): shell env proxy '$($primaryDryRun.proxy)' overrides local.config.json defaultProxy '$($primaryDryRun.localConfigProxy)'.")
    }
}

# Check bundled ripgrep (codex-path\rg.exe)
$rgPath = $null
$rgFound = $false
if ($primaryDryRun -and -not [string]::IsNullOrWhiteSpace([string]$primaryDryRun.vendorPathDir)) {
    $candidateRg = Join-Path ([string]$primaryDryRun.vendorPathDir) 'rg.exe'
    if (Test-Path -LiteralPath $candidateRg -PathType Leaf) {
        $rgPath = $candidateRg
        $rgFound = $true
    }
}
if ($primaryDryRun -and $primaryDryRun.binaryKind -eq 'exe' -and -not $rgFound) {
    $warnings.Add("Bundled rg.exe not found under vendor path dir ('$($primaryDryRun.vendorPathDir)'). Search tools may fall back to PATH.")
}

$codexVersion = $null
$authStatus = $null
if ($primaryDryRun -and $primaryDryRun.binary) {
    if ($primaryDryRun.binaryKind -eq 'exe') {
        $verRes = Invoke-NativeSafe { & $primaryDryRun.binary --version }
        $codexVersion = $verRes.Output
        $loginRes = Invoke-NativeSafe { & $primaryDryRun.binary login status }
        $authStatus = if ($loginRes.ExitCode -eq 0) { $loginRes.Output } else { "not-logged-in ($($loginRes.Output))" }
    } else {
        $verRes = Invoke-NativeSafe { & cmd.exe /d /s /c "`"$($primaryDryRun.binary)`" --version" }
        $codexVersion = $verRes.Output
        $loginRes = Invoke-NativeSafe { & cmd.exe /d /s /c "`"$($primaryDryRun.binary)`" login status" }
        $authStatus = if ($loginRes.ExitCode -eq 0) { $loginRes.Output } else { "not-logged-in ($($loginRes.Output))" }
    }
} else {
    $errors.Add("Codex CLI binary not found.")
}

$agyValidateStatus = 'skipped'
if ($agyInstalled -and (Get-Command agy -ErrorAction SilentlyContinue)) {
    $valRes = Invoke-NativeSafe { & agy plugin validate $agyPluginDir --strict }
    if ($valRes.ExitCode -eq 0) {
        $agyValidateStatus = 'ok'
    } else {
        $agyValidateStatus = "failed: $($valRes.Output)"
        $errors.Add("AGY plugin strict validation failed: $($valRes.Output)")
    }
}

# Read-only diagnostics on active CODEX_HOME config & rollout disk
$configInfo = Inspect-CodexConfig -CodexHomePath $codexHomeInfo.Path
$rolloutInfo = Inspect-RolloutDisk -CodexHomePath $codexHomeInfo.Path

if ($configInfo.exists) {
    if ($configInfo.enabledPluginCount -ge 5 -or $configInfo.mcpServerCount -ge 3) {
        $warnings.Add("Active config.toml enables $($configInfo.enabledPluginCount) plugins and $($configInfo.mcpServerCount) MCP servers; headless runs may incur high input token overhead (use -LiteMode or -Profile).")
    }
    if ($configInfo.nodeReplMissingEnvVars.Count -gt 0) {
        $warnings.Add("MCP 'node_repl' requires Desktop env vars missing in headless shell: $($configInfo.nodeReplMissingEnvVars -join ', '). Use -LiteMode or -DisableMcp node_repl when running headless.")
    }
    if ($configInfo.reasoningEffort -eq 'max') {
        $warnings.Add("Active config.toml sets model_reasoning_effort='max'. Consider configuring readOnlyEffort/writeEffort in local.config.json or passing -ReasoningEffort for faster subagent runs.")
    }
    if ($configInfo.deprecatedMultiAgent -and -not $configInfo.multiAgentV2Enabled) {
        $warnings.Add("Active config.toml enables deprecated feature 'multi_agent' (multi_agent_v2 is now stable in codex-cli 0.172+).")
    }
}
if ($rolloutInfo.totalMB -ge 200 -or $rolloutInfo.fileCount -ge 500) {
    $warnings.Add("Active CODEX_HOME has $($rolloutInfo.fileCount) rollout files ($($rolloutInfo.totalMB) MB). One-shot non-JSON read-only runs default to --ephemeral; consider archiving/pruning old rollouts manually.")
}

$overallHealthy = ($errors.Count -eq 0)
$report = [ordered]@{
    name       = 'codex-subagent'
    healthy    = $overallHealthy
    powershell = $PSVersionTable.PSVersion.ToString()
    homeDir    = $resolvedHome
    codexHome  = [ordered]@{
        path            = $codexHomeInfo.Path
        source          = $codexHomeInfo.Source
        defaultPath     = $codexHomeInfo.DefaultPath
        hasDualDirDrift = $codexHomeInfo.HasDualDirDrift
    }
    cli        = [ordered]@{
        found         = [bool]($null -ne $primaryDryRun -and $primaryDryRun.binary)
        binary        = if ($primaryDryRun) { $primaryDryRun.binary } else { $null }
        binaryKind    = if ($primaryDryRun) { $primaryDryRun.binaryKind } else { $null }
        binarySource  = if ($primaryDryRun) { $primaryDryRun.binarySource } else { $null }
        vendorPathDir = if ($primaryDryRun) { $primaryDryRun.vendorPathDir } else { $null }
        bundledRg     = $rgPath
        version       = $codexVersion
        authStatus    = $authStatus
        proxy         = if ($primaryDryRun) { $primaryDryRun.proxy } else { $null }
        proxySource   = if ($primaryDryRun) { $primaryDryRun.proxySource } else { $null }
        error         = $primaryDryRunError
    }
    diagnostics = [ordered]@{
        config   = $configInfo
        rollouts = $rolloutInfo
    }
    hosts      = [ordered]@{
        agy   = [ordered]@{
            installed    = $agyInstalled
            path         = $agyPluginDir
            validate     = $agyValidateStatus
            missingFiles = $agyMissing
            runner       = if ($hostRunners.Contains('agy')) { $hostRunners['agy'] } else { $null }
        }
        codex = [ordered]@{
            skillInstalled = $codexSkillInstalled
            agentInstalled = $codexAgentInstalled
            skillPath      = $codexSkillDir
            agentPath      = $codexTomlPath
            missingFiles   = $codexMissing
            runner         = if ($hostRunners.Contains('codex')) { $hostRunners['codex'] } else { $null }
        }
        dsh   = [ordered]@{
            skillInstalled = $dshInstalled
            skillPath      = $dshSkillDir
            missingFiles   = $dshMissing
            runner         = if ($hostRunners.Contains('dsh')) { $hostRunners['dsh'] } else { $null }
        }
    }
    warnings   = @($warnings)
    errors     = @($errors)
}

if ($Json) {
    [Console]::Out.WriteLine(($report | ConvertTo-Json -Depth 7))
    exit $(if ($overallHealthy) { 0 } else { 1 })
}

Write-Host "=== codex-subagent doctor ===" -ForegroundColor Cyan
Write-Host "PowerShell : $($report.powershell)"
Write-Host "CODEX_HOME : $($report.codexHome.path) [$($report.codexHome.source)]"
if ($report.cli.found) {
    Write-Host "Codex CLI  : OK ($($report.cli.version)) [$($report.cli.binarySource)]" -ForegroundColor Green
    Write-Host "  Path     : $($report.cli.binary)"
    Write-Host "  Rg       : $(if ($report.cli.bundledRg) { $report.cli.bundledRg } else { 'not found in vendor pathDir' })"
    Write-Host "  Auth     : $($report.cli.authStatus)"
    Write-Host "  Proxy    : $(if ($report.cli.proxy) { "$($report.cli.proxy) [$($report.cli.proxySource)]" } else { "direct [$($report.cli.proxySource)]" })"
} else {
    Write-Host "Codex CLI  : NOT FOUND" -ForegroundColor Red
    Write-Host "  Detail   : $($report.cli.error)" -ForegroundColor Yellow
    Write-Host "  Next     : Install @openai/codex, set CODEX_SUBAGENT_BIN, or re-run install.ps1 -CodexBin <path>" -ForegroundColor Yellow
}

Write-Host ""
Write-Host "Installed Hosts ($resolvedHome):" -ForegroundColor Cyan
Write-Host ("  AGY   : {0} (validate: {1})" -f $(if ($report.hosts.agy.installed) { 'INSTALLED' } else { 'not installed' }), $report.hosts.agy.validate)
Write-Host ("  Codex : skill={0}, agent.toml={1} (under {2})" -f $(if ($report.hosts.codex.skillInstalled) { 'INSTALLED' } else { 'missing' }), $(if ($report.hosts.codex.agentInstalled) { 'INSTALLED' } else { 'missing' }), $report.codexHome.path)
Write-Host ("  DSH   : skill={0}" -f $(if ($report.hosts.dsh.skillInstalled) { 'INSTALLED' } else { 'missing' }))

if ($configInfo.exists -or $rolloutInfo.fileCount -gt 0) {
    Write-Host ""
    Write-Host "Runtime Diagnostics (read-only):" -ForegroundColor Cyan
    if ($configInfo.exists) {
        Write-Host ("  config.toml : effort={0}, mcp_servers={1}, enabled_plugins={2}" -f $(if ($configInfo.reasoningEffort) { $configInfo.reasoningEffort } else { 'default' }), $configInfo.mcpServerCount, $configInfo.enabledPluginCount)
    }
    Write-Host ("  Rollouts    : {0} files ({1} MB)" -f $rolloutInfo.fileCount, $rolloutInfo.totalMB)
}

if ($warnings.Count -gt 0) {
    Write-Host ""
    Write-Host "Warnings ($($warnings.Count)):" -ForegroundColor Yellow
    foreach ($w in $warnings) {
        Write-Host "  [WARN] $w" -ForegroundColor Yellow
    }
}

if ($errors.Count -gt 0) {
    Write-Host ""
    Write-Host "Errors ($($errors.Count)):" -ForegroundColor Red
    foreach ($e in $errors) {
        Write-Host "  [FAIL] $e" -ForegroundColor Red
    }
}

exit $(if ($overallHealthy) { 0 } else { 1 })
