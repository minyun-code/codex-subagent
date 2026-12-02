# Shared runtime helpers for codex-subagent (PowerShell 5.1 & PowerShell 7+ compatible)

function Set-ConsoleUtf8Safe {
    $utf8NoBom = [System.Text.UTF8Encoding]::new($false)
    try {
        [Console]::InputEncoding = $utf8NoBom
    } catch {}
    try {
        [Console]::OutputEncoding = $utf8NoBom
    } catch {}
    return $utf8NoBom
}

function Get-NormalizedPathString {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
    try {
        $full = [System.IO.Path]::GetFullPath($Path)
        if ($full.Length -gt 3) {
            $full = $full.TrimEnd('\', '/')
        }
        return $full
    } catch {
        return $Path.TrimEnd('\', '/')
    }
}

function Test-SamePath {
    param(
        [string]$PathA,
        [string]$PathB
    )
    if ([string]::IsNullOrWhiteSpace($PathA) -or [string]::IsNullOrWhiteSpace($PathB)) {
        return $false
    }
    $normA = Get-NormalizedPathString -Path $PathA
    $normB = Get-NormalizedPathString -Path $PathB
    return [string]::Equals($normA, $normB, [System.StringComparison]::OrdinalIgnoreCase)
}

function Resolve-CodexHomeInfo {
    param(
        [string]$CodexHome,
        [string]$HomeDir = $HOME
    )

    $effectiveHome = if ([string]::IsNullOrWhiteSpace($HomeDir)) { $HOME } else { $HomeDir }
    $normEffectiveHome = Get-NormalizedPathString -Path $effectiveHome
    $normCurrentHome = Get-NormalizedPathString -Path $HOME
    $isHomeOverridden = -not [string]::Equals($normEffectiveHome, $normCurrentHome, [System.StringComparison]::OrdinalIgnoreCase)

    $defaultPath = Get-NormalizedPathString -Path (Join-Path $normEffectiveHome '.codex')
    $envCodexHome = [Environment]::GetEnvironmentVariable('CODEX_HOME')
    $normEnvPath = if (-not [string]::IsNullOrWhiteSpace($envCodexHome)) { Get-NormalizedPathString -Path $envCodexHome } else { $null }

    $resolvedPath = $null
    $source = 'default'

    if (-not [string]::IsNullOrWhiteSpace($CodexHome)) {
        $resolvedPath = Get-NormalizedPathString -Path $CodexHome
        $source = 'param'
    } elseif ($isHomeOverridden) {
        # Explicit sandbox/alternate -HomeDir stays isolated from the host shell's CODEX_HOME.
        $resolvedPath = $defaultPath
        $source = 'home-override'
    } elseif (-not [string]::IsNullOrWhiteSpace($normEnvPath)) {
        $resolvedPath = $normEnvPath
        $source = 'env:CODEX_HOME'
    } else {
        $resolvedPath = $defaultPath
        $source = 'default'
    }

    $isCustom = -not (Test-SamePath -PathA $resolvedPath -PathB $defaultPath)
    $hasDualDirDrift = $false
    if ($isCustom -and (Test-Path -LiteralPath $defaultPath -PathType Container)) {
        $hasDualDirDrift = $true
    }

    return [ordered]@{
        Path             = $resolvedPath
        Source           = $source
        DefaultPath      = $defaultPath
        EnvPath          = $normEnvPath
        IsHomeOverridden = $isHomeOverridden
        IsCustom         = $isCustom
        HasDualDirDrift  = $hasDualDirDrift
    }
}

function Get-CodexPackagePathDir {
    param([string]$CodexExePath)

    if ([string]::IsNullOrWhiteSpace($CodexExePath)) { return $null }
    $binDir = Split-Path -Parent $CodexExePath
    if (-not $binDir) { return $null }
    $pkgRoot = Split-Path -Parent $binDir
    if (-not $pkgRoot -or -not (Test-Path -LiteralPath $pkgRoot -PathType Container)) { return $null }

    $candidates = [System.Collections.Generic.List[string]]::new()
    $manifestPath = Join-Path $pkgRoot 'codex-package.json'
    if (Test-Path -LiteralPath $manifestPath -PathType Leaf) {
        try {
            $utf8 = [System.Text.UTF8Encoding]::new($false)
            $manifest = [System.IO.File]::ReadAllText($manifestPath, $utf8) | ConvertFrom-Json
            if ($manifest -and -not [string]::IsNullOrWhiteSpace([string]$manifest.pathDir)) {
                $candidates.Add((Join-Path $pkgRoot ([string]$manifest.pathDir)))
            }
        } catch {}
    }

    $candidates.Add((Join-Path $pkgRoot 'codex-path'))
    $candidates.Add((Join-Path $pkgRoot 'path'))

    foreach ($dir in $candidates) {
        if (-not [string]::IsNullOrWhiteSpace($dir) -and (Test-Path -LiteralPath $dir -PathType Container)) {
            return (Resolve-Path -LiteralPath $dir).Path
        }
    }
    return $null
}

function Find-FileBounded {
    param(
        [string]$RootDir,
        [string]$FileName,
        [int]$MaxDepth = 6
    )
    if ([string]::IsNullOrWhiteSpace($RootDir) -or -not (Test-Path -LiteralPath $RootDir -PathType Container)) {
        return $null
    }

    $queue = [System.Collections.Queue]::new()
    $queue.Enqueue(@{ Path = $RootDir; Depth = 0 })

    while ($queue.Count -gt 0) {
        $entry = $queue.Dequeue()
        $curPath = $entry.Path
        $curDepth = $entry.Depth

        $directFile = Join-Path $curPath $FileName
        if (Test-Path -LiteralPath $directFile -PathType Leaf) {
            return (Resolve-Path -LiteralPath $directFile).Path
        }

        if ($curDepth -ge $MaxDepth) { continue }
        try {
            $subDirs = Get-ChildItem -LiteralPath $curPath -Directory -ErrorAction SilentlyContinue
            foreach ($sub in $subDirs) {
                $queue.Enqueue(@{ Path = $sub.FullName; Depth = ($curDepth + 1) })
            }
        } catch {}
    }

    return $null
}
