[CmdletBinding()]
param(
    [string[]]$Target = @('auto'),
    [string]$HomeDir = $HOME,
    [string]$CodexHome,
    [string]$CodexBin,
    [string]$Model,
    [string]$ReasoningEffort,
    [string]$ReadOnlyEffort,
    [string]$WriteEffort,
    [string]$Profile,
    [string]$Proxy,
    [switch]$LiteMode,
    [switch]$Link,
    [switch]$Uninstall,
    [switch]$SkipDoctor
)

$ErrorActionPreference = 'Stop'

$repoRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
$skillSrc = Join-Path (Join-Path $repoRoot 'skills') 'codex-subagent'
$tomlTemplate = Join-Path (Join-Path (Join-Path $repoRoot 'codex') 'agents') 'codex-subagent.toml'

$helperPath = Join-Path (Join-Path $skillSrc 'scripts') 'codex-home.ps1'
if (-not (Test-Path -LiteralPath $helperPath -PathType Leaf)) {
    [Console]::Error.WriteLine("[codex-subagent] Missing shared helper: $helperPath")
    exit 2
}
. $helperPath

$utf8NoBom = Set-ConsoleUtf8Safe

function Remove-ReparsePointsInside([string]$DirPath) {
    if (-not (Test-Path -LiteralPath $DirPath -PathType Container)) { return }
    $children = @(Get-ChildItem -LiteralPath $DirPath -Force -ErrorAction SilentlyContinue)
    foreach ($child in $children) {
        if ($child.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            if ($child.PSIsContainer) {
                [System.IO.Directory]::Delete($child.FullName, $false)
            } else {
                [System.IO.File]::Delete($child.FullName)
            }
        } elseif ($child.PSIsContainer) {
            Remove-ReparsePointsInside -DirPath $child.FullName
        }
    }
}

function Remove-PathSafely([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return }
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        if ($item.PSIsContainer) {
            [System.IO.Directory]::Delete($item.FullName, $false)
        } else {
            [System.IO.File]::Delete($item.FullName)
        }
        return
    }

    if ($item.PSIsContainer) {
        # Never follow nested junctions into the source repository during delete (especially important on PS 5.1)
        Remove-ReparsePointsInside -DirPath $item.FullName
    }

    # Retry briefly to tolerate transient Windows file-watcher / AV locks (e.g., AGY LS watching plugins/)
    $maxAttempts = 6
    for ($attempt = 1; $attempt -le $maxAttempts; $attempt++) {
        try {
            Remove-Item -LiteralPath $Path -Recurse -Force -ErrorAction Stop
            if (-not (Test-Path -LiteralPath $Path)) { return }
        } catch {
            if ($attempt -eq $maxAttempts) {
                throw
            }
            Start-Sleep -Milliseconds (150 * $attempt)
        }
    }
}

function Ensure-Directory([string]$DirPath) {
    if (-not (Test-Path -LiteralPath $DirPath)) {
        New-Item -ItemType Directory -Path $DirPath -Force | Out-Null
    }
}

function Copy-DirectoryClean([string]$Source, [string]$Destination) {
    if ((Test-Path -LiteralPath $Destination) -and ((Get-Item -LiteralPath $Destination -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        Remove-PathSafely -Path $Destination
    }
    Ensure-Directory -DirPath $Destination

    $srcItems = @(Get-ChildItem -LiteralPath $Source -Force)
    $expectedNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)

    foreach ($it in $srcItems) {
        if ($it.Name -eq 'local.config.json') { continue }
        [void]$expectedNames.Add($it.Name)
        $dstPath = Join-Path $Destination $it.Name
        if ($it.PSIsContainer) {
            Copy-DirectoryClean -Source $it.FullName -Destination $dstPath
        } else {
            if ((Test-Path -LiteralPath $dstPath) -and ((Get-Item -LiteralPath $dstPath -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                Remove-PathSafely -Path $dstPath
            }
            Copy-Item -LiteralPath $it.FullName -Destination $dstPath -Force
        }
    }

    # Mirror cleanup: remove stale files/directories from earlier versions while preserving local.config.json
    $dstItems = @(Get-ChildItem -LiteralPath $Destination -Force -ErrorAction SilentlyContinue)
    foreach ($existing in $dstItems) {
        if ($existing.Name -eq 'local.config.json') { continue }
        if (-not $expectedNames.Contains($existing.Name)) {
            Remove-PathSafely -Path $existing.FullName
        }
    }
}

function Read-JsonAsHashtable([string]$Path) {
    $ht = [ordered]@{}
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf)) { return $ht }
    try {
        $obj = [System.IO.File]::ReadAllText($Path, $utf8NoBom) | ConvertFrom-Json
        if ($null -ne $obj) {
            foreach ($p in $obj.PSObject.Properties) {
                if ($null -eq $p.Value) { continue }
                if ($p.Value -is [System.Collections.IEnumerable] -and -not ($p.Value -is [string])) {
                    $arr = @($p.Value | ForEach-Object { [string]$_ } | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
                    if ($arr.Count -gt 0) { $ht[$p.Name] = $arr }
                } elseif (-not [string]::IsNullOrWhiteSpace([string]$p.Value)) {
                    $ht[$p.Name] = [string]$p.Value
                }
            }
        }
    } catch {
        Write-Warning "[codex-subagent] Failed to parse existing config ${Path}: $($_.Exception.Message)"
    }
    return $ht
}

function Write-LocalConfigIfNeeded([string]$ConfigFilePath, [System.Collections.IDictionary]$Existing) {
    $cfg = [ordered]@{}
    if ($Existing) {
        foreach ($k in $Existing.Keys) {
            $cfg[$k] = $Existing[$k]
        }
    }
    $changed = $false
    if (-not [string]::IsNullOrWhiteSpace($CodexBin)) {
        $cfg['codexBin'] = (Resolve-Path -LiteralPath $CodexBin).Path
        $changed = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($Model)) {
        $cfg['defaultModel'] = $Model
        $changed = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($ReasoningEffort)) {
        $cfg['defaultReasoningEffort'] = $ReasoningEffort
        $changed = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($ReadOnlyEffort)) {
        $cfg['readOnlyEffort'] = $ReadOnlyEffort
        $changed = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($WriteEffort)) {
        $cfg['writeEffort'] = $WriteEffort
        $changed = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($Profile)) {
        $cfg['defaultProfile'] = $Profile
        $changed = $true
    }
    if (-not [string]::IsNullOrWhiteSpace($Proxy)) {
        $cfg['defaultProxy'] = $Proxy
        $changed = $true
    }
    if ($LiteMode.IsPresent) {
        $cfg['liteMode'] = 'true'
        $changed = $true
    }

    if ($cfg.Count -eq 0) { return }
    if (-not $changed -and (Test-Path -LiteralPath $ConfigFilePath -PathType Leaf)) {
        return
    }

    Ensure-Directory -DirPath (Split-Path -Parent $ConfigFilePath)
    $json = ($cfg | ConvertTo-Json -Depth 4) + "`n"
    [System.IO.File]::WriteAllText($ConfigFilePath, $json, $utf8NoBom)
    Write-Host "  [config] Saved local overrides -> $ConfigFilePath" -ForegroundColor DarkGray
}

function Resolve-TargetHosts([string[]]$RawTargets, [string]$ResolvedHome, [System.Collections.IDictionary]$CodexHomeInfo) {
    $flat = [System.Collections.Generic.List[string]]::new()
    foreach ($entry in $RawTargets) {
        if ([string]::IsNullOrWhiteSpace($entry)) { continue }
        foreach ($part in ($entry -split ',')) {
            $norm = $part.Trim().ToLowerInvariant()
            if ($norm) { $flat.Add($norm) }
        }
    }

    $valid = @('auto', 'agy', 'codex', 'dsh', 'all')
    foreach ($t in $flat) {
        if ($valid -notcontains $t) {
            throw "Invalid -Target '$t'. Allowed values: auto, agy, codex, dsh, all."
        }
    }

    if ($flat.Contains('all')) {
        return @('agy', 'codex', 'dsh')
    }

    if ($flat.Count -eq 0 -or $flat.Contains('auto')) {
        # Detect active host from runtime environment variables first
        $envHosts = [System.Collections.Generic.List[string]]::new()
        if ($env:ANTIGRAVITY_LS_ADDRESS -or $env:ANTIGRAVITY_CSRF_TOKEN) { $envHosts.Add('agy') }
        if ($env:CODEX_THREAD_ID -or $env:CODEX_SANDBOX) { $envHosts.Add('codex') }
        if ($env:DSH_PERMISSION_MODE -or $env:DSH_PROFILE -or $env:DSH_SESSION_ID) { $envHosts.Add('dsh') }

        if ($envHosts.Count -eq 1) {
            Write-Host "[codex-subagent] Auto-detected active host: $($envHosts[0])" -ForegroundColor Cyan
            return @($envHosts[0])
        }

        # Fallback: inspect existing host config roots under $ResolvedHome (and active CODEX_HOME)
        $dirHosts = [System.Collections.Generic.List[string]]::new()
        if (Test-Path -LiteralPath (Join-Path $ResolvedHome '.gemini')) { $dirHosts.Add('agy') }
        if ((Test-Path -LiteralPath $CodexHomeInfo.Path) -or (Test-Path -LiteralPath $CodexHomeInfo.DefaultPath)) { $dirHosts.Add('codex') }
        if (Test-Path -LiteralPath (Join-Path $ResolvedHome '.dsh')) { $dirHosts.Add('dsh') }

        if ($dirHosts.Count -eq 1) {
            Write-Host "[codex-subagent] Auto-detected single installed host: $($dirHosts[0])" -ForegroundColor Cyan
            return @($dirHosts[0])
        }

        if ($dirHosts.Count -gt 1) {
            [Console]::Error.WriteLine("[codex-subagent] Multiple hosts detected ($($dirHosts -join ', ')). Re-run with -Target agy, -Target codex, -Target dsh, or -Target all.")
            exit 2
        }

        [Console]::Error.WriteLine("[codex-subagent] Could not auto-detect target host under $ResolvedHome. Specify -Target agy, -Target codex, -Target dsh, or -Target all.")
        exit 2
    }

    $dedup = [System.Collections.Generic.List[string]]::new()
    foreach ($t in $flat) {
        if (-not $dedup.Contains($t)) { $dedup.Add($t) }
    }
    return @($dedup)
}

function Get-ConfigWritePath([string]$SkillDirPath, [string]$ResolvedHome) {
    if ($Link.IsPresent) {
        # Never write local.config.json through a junction into the Git source repository
        return (Join-Path (Join-Path (Join-Path $ResolvedHome '.config') 'codex-subagent') 'config.json')
    }
    return (Join-Path $SkillDirPath 'local.config.json')
}

function Install-Agy([string]$ResolvedHome) {
    $pluginsRoot = Join-Path (Join-Path (Join-Path $ResolvedHome '.gemini') 'config') 'plugins'
    $destPlugin = Join-Path $pluginsRoot 'codex-subagent'
    $destSkill = Join-Path (Join-Path $destPlugin 'skills') 'codex-subagent'
    $cfgPath = Get-ConfigWritePath -SkillDirPath $destSkill -ResolvedHome $ResolvedHome
    $existingCfg = Read-JsonAsHashtable -Path $cfgPath

    Ensure-Directory -DirPath $pluginsRoot

    if ($Link) {
        # Never junction the entire repo root (keeps .git/ and tests/ out of AGY and avoids dirtying Git).
        if ((Test-Path -LiteralPath $destPlugin) -and ((Get-Item -LiteralPath $destPlugin -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            Remove-PathSafely -Path $destPlugin
        }
        Ensure-Directory -DirPath $destPlugin
        Copy-Item -LiteralPath (Join-Path $repoRoot 'plugin.json') -Destination (Join-Path $destPlugin 'plugin.json') -Force
        Copy-Item -LiteralPath (Join-Path $repoRoot 'README.md') -Destination (Join-Path $destPlugin 'README.md') -Force
        foreach ($sub in @('agents', 'rules', 'skills', 'assets')) {
            $srcSub = Join-Path $repoRoot $sub
            $dstSub = Join-Path $destPlugin $sub
            if (Test-Path -LiteralPath $srcSub -PathType Container) {
                Remove-PathSafely -Path $dstSub
                New-Item -ItemType Junction -Path $dstSub -Target $srcSub | Out-Null
            }
        }
        Write-Host "[AGY] Linked runtime subdirs -> $destPlugin (scoped junctions, repo .git/tests excluded)" -ForegroundColor Green
    } else {
        if ((Test-Path -LiteralPath $destPlugin) -and ((Get-Item -LiteralPath $destPlugin -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            Remove-PathSafely -Path $destPlugin
        }
        Ensure-Directory -DirPath $destPlugin
        Copy-Item -LiteralPath (Join-Path $repoRoot 'plugin.json') -Destination (Join-Path $destPlugin 'plugin.json') -Force
        Copy-Item -LiteralPath (Join-Path $repoRoot 'README.md') -Destination (Join-Path $destPlugin 'README.md') -Force
        Copy-DirectoryClean -Source (Join-Path $repoRoot 'agents') -Destination (Join-Path $destPlugin 'agents')
        Copy-DirectoryClean -Source (Join-Path $repoRoot 'rules') -Destination (Join-Path $destPlugin 'rules')
        Copy-DirectoryClean -Source (Join-Path $repoRoot 'skills') -Destination (Join-Path $destPlugin 'skills')
        $assetsSrc = Join-Path $repoRoot 'assets'
        if (Test-Path -LiteralPath $assetsSrc -PathType Container) {
            Copy-DirectoryClean -Source $assetsSrc -Destination (Join-Path $destPlugin 'assets')
        }
        Write-Host "[AGY] Installed plugin -> $destPlugin" -ForegroundColor Green
    }

    Write-LocalConfigIfNeeded -ConfigFilePath $cfgPath -Existing $existingCfg
}

function Uninstall-Agy([string]$ResolvedHome) {
    $destPlugin = Join-Path (Join-Path (Join-Path (Join-Path $ResolvedHome '.gemini') 'config') 'plugins') 'codex-subagent'
    if (Test-Path -LiteralPath $destPlugin) {
        Remove-PathSafely -Path $destPlugin
        Write-Host "[AGY] Removed plugin: $destPlugin" -ForegroundColor Yellow
    } else {
        Write-Host "[AGY] Not installed: $destPlugin" -ForegroundColor DarkGray
    }
}

function Install-Codex([string]$ResolvedHome, [System.Collections.IDictionary]$CodexHomeInfo) {
    $codexRoot = $CodexHomeInfo.Path
    $skillsRoot = Join-Path $codexRoot 'skills'
    $agentsRoot = Join-Path $codexRoot 'agents'
    $destSkill = Join-Path $skillsRoot 'codex-subagent'
    $destToml = Join-Path $agentsRoot 'codex-subagent.toml'
    $cfgPath = Get-ConfigWritePath -SkillDirPath $destSkill -ResolvedHome $ResolvedHome
    $existingCfg = Read-JsonAsHashtable -Path $cfgPath

    Ensure-Directory -DirPath $skillsRoot
    Ensure-Directory -DirPath $agentsRoot

    if ($Link) {
        Remove-PathSafely -Path $destSkill
        New-Item -ItemType Junction -Path $destSkill -Target $skillSrc | Out-Null
        Write-Host "[Codex] Linked skill -> $destSkill (junction to $skillSrc) [CODEX_HOME=$($CodexHomeInfo.Source)]" -ForegroundColor Green
    } else {
        Copy-DirectoryClean -Source $skillSrc -Destination $destSkill
        Write-Host "[Codex] Installed skill -> $destSkill [CODEX_HOME=$($CodexHomeInfo.Source)]" -ForegroundColor Green
    }

    Write-LocalConfigIfNeeded -ConfigFilePath $cfgPath -Existing $existingCfg

    $runnerCmdPath = Join-Path (Join-Path $destSkill 'scripts') 'invoke-codex.cmd'
    if ($runnerCmdPath.Contains("'''")) {
        throw "Unsupported runner path containing triple single quotes for TOML literal rendering: $runnerCmdPath"
    }
    $tomlRaw = [System.IO.File]::ReadAllText($tomlTemplate, $utf8NoBom)
    $tomlRendered = $tomlRaw.Replace('{{RUNNER_CMD_PATH}}', $runnerCmdPath)
    [System.IO.File]::WriteAllText($destToml, $tomlRendered, $utf8NoBom)
    Write-Host "[Codex] Installed native subagent -> $destToml" -ForegroundColor Green

    if ($CodexHomeInfo.HasDualDirDrift) {
        $staleSkill = Join-Path (Join-Path $CodexHomeInfo.DefaultPath 'skills') 'codex-subagent'
        $staleToml = Join-Path (Join-Path $CodexHomeInfo.DefaultPath 'agents') 'codex-subagent.toml'
        if ((Test-Path -LiteralPath $staleSkill) -or (Test-Path -LiteralPath $staleToml)) {
            Write-Warning "[Codex] Active CODEX_HOME is '$codexRoot' ($($CodexHomeInfo.Source)), while legacy copies also exist under '$($CodexHomeInfo.DefaultPath)'. Remove legacy copies if unused to avoid confusion."
        }
    }
}

function Uninstall-Codex([System.Collections.IDictionary]$CodexHomeInfo) {
    $codexRoot = $CodexHomeInfo.Path
    $destSkill = Join-Path (Join-Path $codexRoot 'skills') 'codex-subagent'
    $destToml = Join-Path (Join-Path $codexRoot 'agents') 'codex-subagent.toml'
    $removed = $false
    if (Test-Path -LiteralPath $destSkill) {
        Remove-PathSafely -Path $destSkill
        Write-Host "[Codex] Removed skill: $destSkill" -ForegroundColor Yellow
        $removed = $true
    }
    if (Test-Path -LiteralPath $destToml) {
        Remove-PathSafely -Path $destToml
        Write-Host "[Codex] Removed subagent: $destToml" -ForegroundColor Yellow
        $removed = $true
    }
    if (-not $removed) {
        Write-Host "[Codex] Not installed under $codexRoot." -ForegroundColor DarkGray
    }
}

function Install-Dsh([string]$ResolvedHome) {
    $skillsRoot = Join-Path (Join-Path $ResolvedHome '.dsh') 'skills'
    $destSkill = Join-Path $skillsRoot 'codex-subagent'
    $cfgPath = Get-ConfigWritePath -SkillDirPath $destSkill -ResolvedHome $ResolvedHome
    $existingCfg = Read-JsonAsHashtable -Path $cfgPath

    Ensure-Directory -DirPath $skillsRoot

    if ($Link) {
        Remove-PathSafely -Path $destSkill
        New-Item -ItemType Junction -Path $destSkill -Target $skillSrc | Out-Null
        Write-Host "[DSH] Linked skill -> $destSkill (junction to $skillSrc)" -ForegroundColor Green
    } else {
        Copy-DirectoryClean -Source $skillSrc -Destination $destSkill
        Write-Host "[DSH] Installed skill -> $destSkill" -ForegroundColor Green
    }

    Write-LocalConfigIfNeeded -ConfigFilePath $cfgPath -Existing $existingCfg
}

function Uninstall-Dsh([string]$ResolvedHome) {
    $destSkill = Join-Path (Join-Path (Join-Path $ResolvedHome '.dsh') 'skills') 'codex-subagent'
    if (Test-Path -LiteralPath $destSkill) {
        Remove-PathSafely -Path $destSkill
        Write-Host "[DSH] Removed skill: $destSkill" -ForegroundColor Yellow
    } else {
        Write-Host "[DSH] Not installed: $destSkill" -ForegroundColor DarkGray
    }
}

if (-not [string]::IsNullOrWhiteSpace($CodexBin)) {
    if (-not (Test-Path -LiteralPath $CodexBin)) {
        [Console]::Error.WriteLine("[codex-subagent] -CodexBin path does not exist: $CodexBin")
        exit 2
    }
    if (Test-Path -LiteralPath $CodexBin -PathType Leaf) {
        $binExt = [System.IO.Path]::GetExtension($CodexBin).ToLowerInvariant()
        if ($binExt -notin @('.exe', '.cmd', '.bat')) {
            [Console]::Error.WriteLine("[codex-subagent] -CodexBin must be a directory or an .exe/.cmd/.bat executable: $CodexBin")
            exit 2
        }
    }
}

$resolvedHome = if (Test-Path -LiteralPath $HomeDir) { (Resolve-Path -LiteralPath $HomeDir).Path } else { $HomeDir }
$codexHomeInfo = Resolve-CodexHomeInfo -CodexHome $CodexHome -HomeDir $resolvedHome
$targets = Resolve-TargetHosts -RawTargets $Target -ResolvedHome $resolvedHome -CodexHomeInfo $codexHomeInfo

foreach ($t in $targets) {
    if ($Uninstall) {
        switch ($t) {
            'agy'   { Uninstall-Agy -ResolvedHome $resolvedHome }
            'codex' { Uninstall-Codex -CodexHomeInfo $codexHomeInfo }
            'dsh'   { Uninstall-Dsh -ResolvedHome $resolvedHome }
        }
    } else {
        switch ($t) {
            'agy'   { Install-Agy -ResolvedHome $resolvedHome }
            'codex' { Install-Codex -ResolvedHome $resolvedHome -CodexHomeInfo $codexHomeInfo }
            'dsh'   { Install-Dsh -ResolvedHome $resolvedHome }
        }
    }
}

if (-not $Uninstall -and -not $SkipDoctor) {
    Write-Host ""
    $doctorScript = Join-Path $PSScriptRoot 'doctor.ps1'
    if (Test-Path -LiteralPath $doctorScript -PathType Leaf) {
        $docParams = @{ HomeDir = $resolvedHome }
        if (-not [string]::IsNullOrWhiteSpace($CodexHome)) {
            $docParams['CodexHome'] = $CodexHome
        }
        if (-not [string]::IsNullOrWhiteSpace($CodexBin)) {
            $docParams['CodexBin'] = $CodexBin
        }
        & $doctorScript @docParams
        $docExit = $LASTEXITCODE
        if ($null -ne $docExit -and $docExit -ne 0) {
            exit $docExit
        }
    }
}
