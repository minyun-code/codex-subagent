[CmdletBinding()]
param(
    [string]$SkillPath,
    [Parameter(Mandatory)]
    [ValidateSet('agy', 'codex', 'dsh')]
    [string]$HostName,
    [string]$HomeDir = $HOME,
    [string]$CodexHome,
    [string]$WorkspaceDir
)

$ErrorActionPreference = 'Stop'

$helperPath = Join-Path $PSScriptRoot 'codex-home.ps1'
if (Test-Path -LiteralPath $helperPath -PathType Leaf) {
    . $helperPath
}

$checked = [System.Collections.Generic.List[string]]::new()

# 1. Prefer the runner bundled alongside the actually loaded SKILL.md
if (-not [string]::IsNullOrWhiteSpace($SkillPath)) {
    $loadedSkill = Get-Item -LiteralPath $SkillPath -ErrorAction SilentlyContinue
    if ($loadedSkill -is [System.IO.FileInfo] -and $loadedSkill.Name -eq 'SKILL.md') {
        $runner = Join-Path $loadedSkill.DirectoryName 'scripts\invoke-codex.cmd'
        $checked.Add($runner)
        if (Test-Path -LiteralPath $runner -PathType Leaf) {
            return (Get-Item -LiteralPath $runner).FullName
        }
    }
}

# 2. Same-host installation fallback (never falls back across different hosts)
$candidates = [System.Collections.Generic.List[string]]::new()

switch ($HostName) {
    'agy' {
        $wsRoot = $null
        if (-not [string]::IsNullOrWhiteSpace($WorkspaceDir)) {
            $wsRoot = $WorkspaceDir
        } elseif (-not (Test-SamePath -PathA $HomeDir -PathB $HOME)) {
            $wsRoot = $null
        } else {
            try { $wsRoot = (Get-Location).ProviderPath } catch { $wsRoot = $null }
        }

        if (-not [string]::IsNullOrWhiteSpace($wsRoot)) {
            foreach ($wsSub in @('.agents\plugins\codex-subagent\skills\codex-subagent', '.agent\plugins\codex-subagent\skills\codex-subagent')) {
                $candidates.Add((Join-Path (Join-Path $wsRoot $wsSub) 'scripts\invoke-codex.cmd'))
            }
        }
        $candidates.Add((Join-Path (Join-Path $HomeDir '.gemini\config\plugins\codex-subagent\skills\codex-subagent') 'scripts\invoke-codex.cmd'))
    }
    'codex' {
        $codexHomeInfo = Resolve-CodexHomeInfo -CodexHome $CodexHome -HomeDir $HomeDir
        $candidates.Add((Join-Path (Join-Path $codexHomeInfo.Path 'skills\codex-subagent') 'scripts\invoke-codex.cmd'))
    }
    'dsh' {
        $candidates.Add((Join-Path (Join-Path $HomeDir '.dsh\skills\codex-subagent') 'scripts\invoke-codex.cmd'))
    }
}

foreach ($candidate in $candidates) {
    $checked.Add($candidate)
    if (Test-Path -LiteralPath $candidate -PathType Leaf) {
        return (Get-Item -LiteralPath $candidate).FullName
    }
}

throw "The codex-subagent runner for $HostName was not found. Checked: $($checked -join '; '). Check the Skill installation for this host."
