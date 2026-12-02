[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
$repoRoot = (Resolve-Path -LiteralPath (Split-Path -Parent $PSScriptRoot)).Path
$skillRoot = Join-Path $repoRoot 'skills\codex-subagent'
$runnerPs1 = Join-Path $skillRoot 'scripts\invoke-codex.ps1'
$resolverPs1 = Join-Path $skillRoot 'scripts\resolve-runner.ps1'
$installPs1 = Join-Path (Join-Path $repoRoot 'scripts') 'install.ps1'
$doctorPs1 = Join-Path (Join-Path $repoRoot 'scripts') 'doctor.ps1'
$psExe = Join-Path $PSHOME $(if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell.exe' } else { 'pwsh.exe' })

$passed = 0
function Assert-True([bool]$Condition, [string]$Message) {
    if (-not $Condition) {
        throw "ASSERTION FAILED: $Message"
    }
    $script:passed++
    Write-Host "  [PASS] $Message" -ForegroundColor Green
}

function Invoke-TestCommand([scriptblock]$Command) {
    # Windows PowerShell reports redirected native stderr as non-terminating errors.
    $ErrorActionPreference = 'Continue'
    $output = @(& $Command 2>&1)
    [pscustomobject]@{ ExitCode = $LASTEXITCODE; Output = $output }
}

Write-Host "=== codex-subagent smoke tests (PowerShell $($PSVersionTable.PSVersion)) ===" -ForegroundColor Cyan

# 1. PowerShell AST syntax check across all .ps1 files (+ non-empty sentinel)
$psFiles = @(Get-ChildItem -Path $repoRoot -Filter '*.ps1' -Recurse)
Assert-True ($psFiles.Count -gt 0) "Repository contains PowerShell scripts ($($psFiles.Count) found)"
foreach ($f in $psFiles) {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors)
    Assert-True ($errors.Count -eq 0) "Syntax valid: $($f.Name)"
}

# 2. Validate plugin.json manifest
$pluginManifest = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'plugin.json'), $utf8NoBom) | ConvertFrom-Json
Assert-True ($pluginManifest.name -eq 'codex-subagent') "plugin.json name is codex-subagent"
Assert-True ($pluginManifest.version -eq '1.1.0') "plugin.json version is 1.1.0"
Assert-True ($pluginManifest.repository -eq 'https://github.com/minyun-code/codex-subagent') "plugin.json repository matches minyun-code"

# 3. Validate Skill manifest, links, and restored security guardrails across adapters
$skillText = [System.IO.File]::ReadAllText((Join-Path $skillRoot 'SKILL.md'), $utf8NoBom)
Assert-True ($skillText -match '(?s)\A---\r?\n(?<header>.+?)\r?\n---\r?\n') 'SKILL.md has YAML frontmatter'
$header = $Matches.header
Assert-True ($header -match '(?m)^name: codex-subagent\s*$') 'Skill name matches its directory'
Assert-True ($header -match '(?m)^description:[ \t]*(?:[>|][-+]?\r?\n[ \t]+\S|[^\s>|])') 'Skill includes a description'
$skillLinks = @([regex]::Matches($skillText, '\]\((?<path>(?:\./)?(?:references|scripts)/[^#\s)]+)(?:#[^\s)]+)?\)') |
    ForEach-Object { $_.Groups['path'].Value } | Select-Object -Unique)
Assert-True ($skillLinks.Count -gt 0) 'Skill links to bundled resources'
Assert-True ($skillText -match 'danger-full-access' -and $skillText -match 'nvm use') 'SKILL.md explicitly states sandbox and Node guardrails'

$rulesText = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'rules\AGENTS.md'), $utf8NoBom)
Assert-True ($rulesText -match 'danger-full-access' -and $rulesText -match 'nvm use') 'rules/AGENTS.md explicitly states hard guardrails'

$agyAgentText = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'agents\codex-subagent.md'), $utf8NoBom)
Assert-True ($agyAgentText -match 'skills/codex-subagent/SKILL\.md' -and $agyAgentText -match 'danger-full-access') 'agents/codex-subagent.md aligns fallback path and guardrails'

$tomlTemplateText = [System.IO.File]::ReadAllText((Join-Path $repoRoot 'codex\agents\codex-subagent.toml'), $utf8NoBom)
Assert-True ($tomlTemplateText -notmatch '(?m)^\s*sandbox_mode\s*=\s*"read-only"') 'codex-subagent.toml allows authorized workspace-write subagent runs'
Assert-True ($tomlTemplateText -match 'danger-full-access' -and $tomlTemplateText -match 'nvm use' -and $tomlTemplateText -match '\{\{') 'codex-subagent.toml includes guardrails and unrendered placeholder check'

# 4. Isolated temp sandbox for fixture CLI, fake native 0.172.0 layout, and host installations
$tempRoot = (Resolve-Path -LiteralPath ([System.IO.Path]::GetTempPath())).Path.TrimEnd('\')
$sandboxName = 'codex-subagent-test-' + [guid]::NewGuid().ToString('N')
$sandbox = Join-Path $tempRoot $sandboxName
New-Item -ItemType Directory -Path $sandbox -Force | Out-Null

$previousConsoleEncoding = $null
$previousOutputEncoding = $OutputEncoding
$savedEnvironment = @{}
try {
    try {
        $previousConsoleEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = $utf8NoBom
    } catch {}
    $OutputEncoding = $utf8NoBom

    $fakeHome = Join-Path $sandbox 'home'
    $customCodexHome = Join-Path $sandbox 'custom-codex-home'
    $sampleText = [string][char]0x6D4B + [char]0x8BD5
    $nonGitDir = Join-Path $sandbox "nongit $sampleText"
    $extraWritableDir = Join-Path $sandbox 'extra-write'
    $fixtureDir = Join-Path $sandbox 'fixture'
    $fakeCodex = Join-Path $fixtureDir 'codex-stub.cmd'
    $dummyFile = Join-Path $sandbox 'not-a-dir.txt'
    New-Item -ItemType Directory -Path $fakeHome, $customCodexHome, $nonGitDir, $extraWritableDir, $fixtureDir | Out-Null
    [System.IO.File]::WriteAllText($dummyFile, 'file', $utf8NoBom)
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'fixtures\codex-stub.cmd'), (Join-Path $PSScriptRoot 'fixtures\codex-stub.ps1') -Destination $fixtureDir

    # Create a fake 0.172.0 native layout (codex-package.json + codex-path/rg.exe)
    $fakeNativePkgRoot = Join-Path $sandbox 'native-pkg\node_modules\@openai\codex-win32-x64\vendor\x86_64-pc-windows-msvc'
    $fakeNativeBinDir = Join-Path $fakeNativePkgRoot 'bin'
    $fakeNativePathDir = Join-Path $fakeNativePkgRoot 'codex-path'
    New-Item -ItemType Directory -Path $fakeNativeBinDir, $fakeNativePathDir -Force | Out-Null
    $fakeNativeExe = Join-Path $fakeNativeBinDir 'codex.exe'
    [System.IO.File]::WriteAllText($fakeNativeExe, 'stub-exe', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $fakeNativePathDir 'rg.exe'), 'stub-rg', $utf8NoBom)
    [System.IO.File]::WriteAllText((Join-Path $fakeNativePkgRoot 'codex-package.json'), '{"layoutVersion":1,"pathDir":"codex-path"}', $utf8NoBom)

    $envVarsToIsolate = @(
        'USERPROFILE', 'CODEX_HOME',
        'CODEX_SUBAGENT_MODEL', 'CODEX_SUBAGENT_EFFORT', 'CODEX_SUBAGENT_PROFILE',
        'CODEX_SUBAGENT_BIN', 'CODEX_BIN',
        'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY', 'http_proxy', 'https_proxy', 'all_proxy'
    )
    foreach ($variable in $envVarsToIsolate) {
        $savedEnvironment[$variable] = [Environment]::GetEnvironmentVariable($variable, 'Process')
        [Environment]::SetEnvironmentVariable($variable, $null, 'Process')
    }
    [Environment]::SetEnvironmentVariable('USERPROFILE', $fakeHome, 'Process')

    # 4a. Security & adversarial input rejection tests
    $rejectedMode = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Mode 'danger-full-access' -Prompt 'hi' -DryRun }
    Assert-True ($rejectedMode.ExitCode -ne 0) "Rejects danger-full-access mode"

    $missingPrompt = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir }
    Assert-True ($missingPrompt.ExitCode -eq 2) "Missing prompt exits fast with code 2"

    $badSessionFlag = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -SessionId '--worktree' -Prompt 'hi' -NoProxy -DryRun }
    Assert-True ($badSessionFlag.ExitCode -eq 2) "Rejects flag-like -SessionId injection with exit 2"

    $badModel = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Model '--evil' -Prompt 'hi' -NoProxy -DryRun }
    Assert-True ($badModel.ExitCode -eq 2) "Rejects flag-like -Model with exit 2"

    $badProfile = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Profile '../escape' -Prompt 'hi' -NoProxy -DryRun }
    Assert-True ($badProfile.ExitCode -eq 2) "Rejects invalid -Profile with exit 2"

    [Environment]::SetEnvironmentVariable('CODEX_SUBAGENT_EFFORT', 'low"`napproval_policy="never', 'Process')
    $badEnvEffort = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Prompt 'hi' -NoProxy -DryRun }
    [Environment]::SetEnvironmentVariable('CODEX_SUBAGENT_EFFORT', $null, 'Process')
    Assert-True ($badEnvEffort.ExitCode -eq 2) "Rejects TOML injection via CODEX_SUBAGENT_EFFORT with exit 2"

    $fileAsWorkDir = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $dummyFile -Prompt 'hi' -NoProxy -DryRun }
    Assert-True ($fileAsWorkDir.ExitCode -eq 2) "Rejects file path passed to -WorkDir with exit 2"

    $missingAddDir = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Mode workspace-write -AddDir (Join-Path $sandbox 'does-not-exist') -Prompt 'hi' -NoProxy -DryRun }
    Assert-True ($missingAddDir.ExitCode -eq 2) "Rejects non-existent -AddDir with exit 2"

    $ephemeralConflict = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Ephemeral -Prompt 'hi' -Persist -NoProxy -DryRun }
    Assert-True ($ephemeralConflict.ExitCode -eq 2) "Rejects mutually exclusive -Ephemeral and -Persist"

    $cmdMetaReject = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -OutputFile 'out&calc.txt' -Prompt 'hi' -NoProxy -DryRun }
    Assert-True ($cmdMetaReject.ExitCode -eq 2) "Rejects cmd.exe metacharacter in .cmd shim fallback with exit 2"

    # 4b. Explicit -Stdin reads piped input cleanly
    $stdinJson = ('hello from pipe' | & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Stdin -NoProxy -DryRun | Out-String)
    Assert-True ($LASTEXITCODE -eq 0 -and ($stdinJson | ConvertFrom-Json).dryRun -eq $true) "Explicit -Stdin reads piped input"

    # 4c. DryRun defaults, ephemeral policy, and 0.172.0 codex-path resolution
    $dryJson = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeNativeExe -WorkDir $nonGitDir -NoProxy -Prompt 'hello' -DryRun | Out-String)
    Assert-True ($LASTEXITCODE -eq 0) "DryRun succeeds with explicit native -CodexBin"
    $dry = $dryJson | ConvertFrom-Json
    Assert-True ($dry.binarySource -eq 'param') "Tier 1 binarySource is 'param'"
    Assert-True ($dry.vendorPathDir -eq $fakeNativePathDir) "Resolves 0.172.0 codex-package.json pathDir (codex-path)"
    Assert-True ($dry.inGitRepo -eq $false) "Detects non-git workspace"
    Assert-True ($dry.args -contains '--skip-git-repo-check') "Auto-adds --skip-git-repo-check outside git repo"
    Assert-True ($null -eq $dry.model) "Does not hardcode default model"
    Assert-True ($null -eq $dry.reasoningEffort) "Does not hardcode reasoning effort"
    Assert-True ($dry.mode -eq 'read-only' -and $dry.args -contains 'read-only') 'Fresh sessions default to read-only'
    Assert-True ($dry.args -contains 'approval_policy="never"') "Injects approval_policy=never"
    Assert-True ($dry.ephemeral -eq $true -and $dry.args -contains '--ephemeral') "One-shot non-JSON read-only defaults to --ephemeral"
    Assert-True ($dry.proxySource -eq 'disabled' -and $dry.proxyCleared -eq $true) "-NoProxy marks proxySource=disabled and proxyCleared=true"

    $persistDry = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Persist -NoProxy -Prompt 'hello' -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $persistDry.ephemeral -eq $false -and ($persistDry.args -notcontains '--ephemeral')) "-Persist disables default --ephemeral"

    $jsonDry = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Json -NoProxy -Prompt 'hello' -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $jsonDry.ephemeral -eq $false -and ($jsonDry.args -notcontains '--ephemeral')) "-Json preserves resumable session (ephemeral=false by default)"

    # 4d. LiteMode, FullMcp, Profile, StrictConfig, AddDir
    $liteDry = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Mode workspace-write -AddDir $extraWritableDir -LiteMode -DisableMcp 'context7' -Profile 'subagent' -StrictConfig -NoProxy -Prompt 'hi' -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $liteDry.liteMode -eq $true -and $liteDry.profile -eq 'subagent' -and $liteDry.strictConfig -eq $true) "DryRun exposes liteMode, profile, strictConfig"
    Assert-True ($liteDry.args -contains '--disable' -and $liteDry.args -contains 'apps' -and $liteDry.args -contains 'mcp_servers.node_repl.enabled=false' -and $liteDry.args -contains 'mcp_servers.context7.enabled=false') "-LiteMode and -DisableMcp inject expected overrides"
    Assert-True ($liteDry.args -contains '-p' -and $liteDry.args -contains 'subagent' -and $liteDry.args -contains '--strict-config' -and $liteDry.args -contains '--add-dir') "Passes -p, --strict-config, and --add-dir"

    $fullMcpDry = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -LiteMode -DisableMcp 'context7' -FullMcp -NoProxy -Prompt 'hi' -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $fullMcpDry.liteMode -eq $false -and ($fullMcpDry.args -notcontains 'apps') -and ($fullMcpDry.args -notcontains 'mcp_servers.context7.enabled=false')) "-FullMcp overrides -LiteMode and -DisableMcp"

    # 4e. DryRun resume mode with -- separator, session id, model override, and AddDir warning
    $resumeRes = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -SessionId 'thr_123' -Model 'o3' -AddDir $extraWritableDir -Json -NoProxy -Prompt 'continue' -DryRun }
    Assert-True ($resumeRes.ExitCode -eq 0) "DryRun resume succeeds"
    $resumeOutStr = ($resumeRes.Output | Where-Object { $_ -is [string] -and $_ -notmatch '^\[codex-subagent\] Warning:' }) -join "`n"
    $resumeWarnStr = ($resumeRes.Output | ForEach-Object { [string]$_ }) -join "`n"
    $res = $resumeOutStr | ConvertFrom-Json
    Assert-True ($res.args[0] -eq 'exec' -and $res.args[1] -eq 'resume') "Resume invokes 'codex exec resume'"
    Assert-True ($res.args -contains '--' -and $res.args -contains 'thr_123') "Resume uses '--' separator before SessionId"
    Assert-True ($res.model -eq 'o3') "Respects explicit -Model override"
    Assert-True ($res.args -contains '--json') 'Resume passes the JSONL option'
    Assert-True ($res.args -contains 'sandbox_mode="read-only"' -and $res.args -contains 'approval_policy="never"') 'Resume defaults to read-only with no approvals'
    Assert-True ($resumeWarnStr -match '-AddDir is not supported') "Resume warns clearly when -AddDir is passed"

    $resumeLastJson = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $runnerPs1 -CodexBin $fakeCodex -WorkDir $nonGitDir -Mode workspace-write -ResumeLast -NoProxy -Prompt 'continue' -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($LASTEXITCODE -eq 0 -and $resumeLastJson.args -contains '--last' -and $resumeLastJson.args -contains 'sandbox_mode="workspace-write"') 'ResumeLast honors an explicit workspace-write mode'

    # 5. Sandbox install.ps1 -Target all + custom -CodexHome + mirror cleanup + local.config persistence
    & $psExe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -Target all -HomeDir $fakeHome -CodexHome $customCodexHome -CodexBin $fakeCodex -ReadOnlyEffort low -WriteEffort high -Proxy 'http://127.0.0.1:18888' -SkipDoctor | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "install.ps1 -Target all -CodexHome succeeds in sandbox"

    $agyPlugin = Join-Path $fakeHome '.gemini\config\plugins\codex-subagent'
    $codexSkill = Join-Path $customCodexHome 'skills\codex-subagent'
    $codexToml = Join-Path $customCodexHome 'agents\codex-subagent.toml'
    $dshSkill = Join-Path $fakeHome '.dsh\skills\codex-subagent'

    Assert-True (Test-Path -LiteralPath (Join-Path $agyPlugin 'plugin.json')) "AGY plugin.json installed"
    Assert-True (Test-Path -LiteralPath (Join-Path $agyPlugin 'agents\codex-subagent.md')) "AGY agent installed"
    Assert-True (Test-Path -LiteralPath (Join-Path $agyPlugin 'skills\codex-subagent\local.config.json')) "AGY local.config.json written"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $agyPlugin 'tests'))) "AGY plugin excludes repo tests/"
    Assert-True (Test-Path -LiteralPath (Join-Path $codexSkill 'SKILL.md')) "Codex skill installed under custom -CodexHome"
    Assert-True (Test-Path -LiteralPath $codexToml) "Codex native agent TOML installed under custom -CodexHome"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $fakeHome '.codex\skills\codex-subagent'))) "Default ~/.codex untouched when -CodexHome is specified"
    Assert-True (Test-Path -LiteralPath (Join-Path $dshSkill 'SKILL.md')) "DSH skill installed"

    # Mirror cleanup: plant a stale obsolete file and re-run install.ps1; stale file must be removed while local.config.json stays
    $staleFile = Join-Path $codexSkill 'scripts\obsolete-legacy.ps1'
    [System.IO.File]::WriteAllText($staleFile, '# stale', $utf8NoBom)
    & $psExe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -Target all -HomeDir $fakeHome -CodexHome $customCodexHome -SkipDoctor | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "Re-running install.ps1 (upgrade) succeeds"
    Assert-True (-not (Test-Path -LiteralPath $staleFile)) "Upgrade mirror cleanup removes obsolete stale files"
    Assert-True (Test-Path -LiteralPath (Join-Path $codexSkill 'local.config.json')) "Upgrade preserves local.config.json"

    # Mode-tiered effort & Option A proxy precedence on installed runner
    $installedRunner = Join-Path $codexSkill 'scripts\invoke-codex.ps1'
    $tier3Ro = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $installedRunner -WorkDir $nonGitDir -NoProxy -Prompt 'test' -DryRun | Out-String) | ConvertFrom-Json
    $tier3Ww = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $installedRunner -WorkDir $nonGitDir -Mode workspace-write -NoProxy -Prompt 'test' -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($tier3Ro.binarySource -eq 'local-config' -and $tier3Ro.reasoningEffort -eq 'low' -and $tier3Ww.reasoningEffort -eq 'high') "Installed runner applies Tier 3 local.config.json and mode-tiered readOnlyEffort/writeEffort"

    [Environment]::SetEnvironmentVariable('HTTP_PROXY', 'http://127.0.0.1:19999', 'Process')
    $optAEnv = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $installedRunner -WorkDir $nonGitDir -Prompt 'test' -DryRun | Out-String) | ConvertFrom-Json
    $optAParam = (& $psExe -NoProfile -ExecutionPolicy Bypass -File $installedRunner -WorkDir $nonGitDir -Proxy 'http://127.0.0.1:17777' -Prompt 'test' -DryRun | Out-String) | ConvertFrom-Json
    Assert-True ($optAEnv.proxySource -eq 'env' -and $optAEnv.proxy -eq 'http://127.0.0.1:19999' -and $optAEnv.localConfigProxy -eq 'http://127.0.0.1:18888') "Option A proxy precedence: env beats local.config.json"
    Assert-True ($optAParam.proxySource -eq 'param' -and $optAParam.proxy -eq 'http://127.0.0.1:17777') "Option A proxy precedence: explicit -Proxy beats env"
    [Environment]::SetEnvironmentVariable('HTTP_PROXY', $null, 'Process')

    # Same-host resolver checks (including AGY workspace fallback and Codex -CodexHome)
    $hostSkills = [ordered]@{ agy = Join-Path $agyPlugin 'skills\codex-subagent'; codex = $codexSkill; dsh = $dshSkill }
    foreach ($hostName in $hostSkills.Keys) {
        $installedSkill = $hostSkills[$hostName]
        foreach ($relativePath in $skillLinks) {
            Assert-True (Test-Path -LiteralPath (Join-Path $installedSkill $relativePath) -PathType Leaf) "$hostName installs $relativePath"
        }
        $hostRunner = @(if ($hostName -eq 'codex') {
            & $resolverPs1 -HostName codex -HomeDir $fakeHome -CodexHome $customCodexHome
        } else {
            & $resolverPs1 -HostName $hostName -HomeDir $fakeHome
        })
        Assert-True ($hostRunner.Count -eq 1 -and $hostRunner[0] -eq (Join-Path $installedSkill 'scripts\invoke-codex.cmd')) "$hostName resolves its own runner when all hosts are installed"
    }

    $fakeWs = Join-Path $sandbox 'agy-workspace'
    $wsRunnerDir = Join-Path $fakeWs '.agents\plugins\codex-subagent\skills\codex-subagent\scripts'
    New-Item -ItemType Directory -Path $wsRunnerDir -Force | Out-Null
    $wsRunnerCmd = Join-Path $wsRunnerDir 'invoke-codex.cmd'
    [System.IO.File]::WriteAllText($wsRunnerCmd, '@echo off', $utf8NoBom)
    $resolvedWsRunner = @(& $resolverPs1 -HostName agy -HomeDir $fakeHome -WorkspaceDir $fakeWs)
    Assert-True ($resolvedWsRunner.Count -eq 1 -and $resolvedWsRunner[0] -eq $wsRunnerCmd) "AGY resolver prefers workspace .agents/plugins runner over user plugin"

    $loadedSkillRunner = @(& $resolverPs1 -SkillPath (Join-Path $dshSkill 'SKILL.md') -HostName codex -HomeDir $fakeHome -CodexHome $customCodexHome)
    Assert-True ($loadedSkillRunner.Count -eq 1 -and $loadedSkillRunner[0] -eq (Join-Path $dshSkill 'scripts\invoke-codex.cmd')) 'Runner beside the loaded SKILL.md takes precedence'

    $singleHostHome = Join-Path $sandbox 'single-host'
    $otherHostScripts = Join-Path $singleHostHome '.dsh\skills\codex-subagent\scripts'
    New-Item -ItemType Directory -Path $otherHostScripts -Force | Out-Null
    Copy-Item -LiteralPath $loadedSkillRunner[0] -Destination $otherHostScripts
    $missingHostRunner = Invoke-TestCommand { & $psExe -NoProfile -ExecutionPolicy Bypass -File $resolverPs1 -HostName codex -HomeDir $singleHostHome }
    Assert-True ($missingHostRunner.ExitCode -ne 0 -and ($missingHostRunner.Output -join ' ') -match 'invoke-codex\.cmd') 'A missing runner fails instead of using another host installation'

    # 6. End-to-end installed CMD runner test (localized PATH isolation so subsequent tests are unaffected)
    $prevPath = [Environment]::GetEnvironmentVariable('PATH', 'Process')
    try {
        [Environment]::SetEnvironmentVariable('PATH', "$PSHOME;$(Join-Path $env:SystemRoot 'System32')", 'Process')
        [Environment]::SetEnvironmentVariable('HTTP_PROXY', 'http://127.0.0.1:19999', 'Process')
        [Environment]::SetEnvironmentVariable('HTTPS_PROXY', 'http://127.0.0.1:19999', 'Process')
        $promptFile = Join-Path $sandbox "prompt $sampleText.txt"
        $promptText = "$sampleText`r`nQuotes: `"x`" and a backslash: \"
        [System.IO.File]::WriteAllText($promptFile, $promptText, $utf8NoBom)

        $promptRun = Invoke-TestCommand { & $loadedSkillRunner[0] -WorkDir $nonGitDir -CodexHome $customCodexHome -PromptFile $promptFile -Json -NoProxy }
        Assert-True ($promptRun.ExitCode -eq 0 -and $promptRun.Output.Count -eq 2) 'Installed CMD runner returns two JSONL events'
        $threadEvent = $promptRun.Output[0] | ConvertFrom-Json
        $messageEvent = $promptRun.Output[1] | ConvertFrom-Json
        Assert-True ($threadEvent.type -eq 'thread.started' -and $threadEvent.thread_id -eq 'fixture-thread') 'Installed CMD runner forwards the thread ID event'
        Assert-True ($messageEvent.type -eq 'item.completed' -and $messageEvent.item.text -ceq $promptText) 'Installed CMD runner preserves the UTF-8 prompt and JSONL text'
        Assert-True ($messageEvent.item.workDir -eq $nonGitDir) 'Installed CMD runner starts the CLI in the requested working directory'
        Assert-True ($messageEvent.item.rawArgs -match '\bexec\b' -and $messageEvent.item.rawArgs -match '--json') 'Stub confirms real argv forwarding through CMD runner'
        Assert-True ([string]::IsNullOrEmpty($messageEvent.item.httpProxy) -and [string]::IsNullOrEmpty($messageEvent.item.httpsProxy)) '-NoProxy actively clears inherited HTTP_PROXY/HTTPS_PROXY in child process'
        Assert-True ($messageEvent.item.codexHome -eq $customCodexHome) '-CodexHome propagates CODEX_HOME to child process'

        $stdinRun = Invoke-TestCommand { 'fixture failure request' | & $loadedSkillRunner[0] -WorkDir $nonGitDir -Stdin -NoProxy }
        Assert-True ($stdinRun.ExitCode -eq 17 -and ($stdinRun.Output -join ' ') -match 'fixture failure') 'Installed CMD runner pipes stdin and forwards CLI stderr and exit codes'
    } finally {
        [Environment]::SetEnvironmentVariable('PATH', $prevPath, 'Process')
        [Environment]::SetEnvironmentVariable('HTTP_PROXY', $null, 'Process')
        [Environment]::SetEnvironmentVariable('HTTPS_PROXY', $null, 'Process')
    }

    $tomlText = [System.IO.File]::ReadAllText($codexToml, $utf8NoBom)
    Assert-True (-not $tomlText.Contains('{{RUNNER_CMD_PATH}}')) "Codex TOML placeholder rendered"
    Assert-True ($tomlText.Contains('invoke-codex.cmd')) "Codex TOML points to installed invoke-codex.cmd"

    # 7. Doctor exit-code contract (unhealthy -> exit 1; healthy -> exit 0)
    $emptyHome = Join-Path $sandbox 'empty-home'
    New-Item -ItemType Directory -Path $emptyHome -Force | Out-Null
    $missingBin = Join-Path $sandbox 'missing-codex.exe'
    $unhealthyDoc = Invoke-TestCommand {
        & $psExe -NoProfile -ExecutionPolicy Bypass -File $doctorPs1 -HomeDir $emptyHome -CodexBin $missingBin -Json
    }
    Assert-True ($unhealthyDoc.ExitCode -eq 1) "doctor.ps1 returns exit code 1 when CLI is not found"
    $healthyDoc = Invoke-TestCommand {
        & $psExe -NoProfile -ExecutionPolicy Bypass -File $doctorPs1 -HomeDir $emptyHome -CodexBin $fakeCodex -Json
    }
    Assert-True ($healthyDoc.ExitCode -eq 0) "doctor.ps1 returns exit code 0 when CLI is valid"

    # 8. Uninstall copy-mode installations safely
    $sandboxPrefix = $sandbox + '\'
    foreach ($installedPath in @($agyPlugin, $codexSkill, $codexToml, $dshSkill)) {
        $installedItem = Get-Item -LiteralPath $installedPath -Force
        if (-not $installedItem.FullName.StartsWith($sandboxPrefix, [StringComparison]::OrdinalIgnoreCase) -or ($installedItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            throw 'Refusing to uninstall outside the test sandbox.'
        }
    }
    & $psExe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -Uninstall -Target all -HomeDir $fakeHome -CodexHome $customCodexHome -SkipDoctor | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "install.ps1 -Uninstall -Target all succeeds"
    Assert-True (-not (Test-Path -LiteralPath $agyPlugin)) "AGY plugin removed"
    Assert-True (-not (Test-Path -LiteralPath $codexSkill)) "Codex skill removed"
    Assert-True (-not (Test-Path -LiteralPath $codexToml)) "Codex agent TOML removed"
    Assert-True (-not (Test-Path -LiteralPath $dshSkill)) "DSH skill removed"

    # 9. Scoped -Link install & safe uninstall (no .git/tests exposed, config stays outside repo, repo files intact after uninstall)
    $linkHome = Join-Path $sandbox 'link-home'
    New-Item -ItemType Directory -Path $linkHome -Force | Out-Null
    & $psExe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -Target agy -Link -HomeDir $linkHome -CodexBin $fakeCodex -SkipDoctor | Out-Null
    Assert-True ($LASTEXITCODE -eq 0) "install.ps1 -Target agy -Link succeeds"
    $linkedAgyPlugin = Join-Path $linkHome '.gemini\config\plugins\codex-subagent'
    $linkedAgyItem = Get-Item -LiteralPath $linkedAgyPlugin -Force
    Assert-True (-not ($linkedAgyItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) "-Link creates real AGY plugin dir instead of repo-root junction"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $linkedAgyPlugin '.git')) -and -not (Test-Path -LiteralPath (Join-Path $linkedAgyPlugin 'tests'))) "-Link does not expose .git or tests/ to AGY"
    Assert-True (((Get-Item -LiteralPath (Join-Path $linkedAgyPlugin 'skills') -Force).Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) "-Link creates junction on runtime skills/ subdir"
    Assert-True (Test-Path -LiteralPath (Join-Path $linkHome '.config\codex-subagent\config.json')) "-Link persists local overrides outside repo in ~/.config/codex-subagent/config.json"
    Assert-True (-not (Test-Path -LiteralPath (Join-Path $skillRoot 'local.config.json'))) "-Link does not dirty Git repo with local.config.json"

    & $psExe -NoProfile -ExecutionPolicy Bypass -File $installPs1 -Uninstall -Target agy -HomeDir $linkHome -SkipDoctor | Out-Null
    Assert-True ($LASTEXITCODE -eq 0 -and -not (Test-Path -LiteralPath $linkedAgyPlugin)) "-Link uninstall removes AGY plugin dir cleanly"
    Assert-True (Test-Path -LiteralPath (Join-Path $skillRoot 'SKILL.md')) "-Link uninstall never touches source repo files"

    Write-Host "`nAll $passed smoke test assertions passed!" -ForegroundColor Green
} finally {
    try {
        if ($null -ne $previousConsoleEncoding) {
            [Console]::OutputEncoding = $previousConsoleEncoding
        }
    } catch {}
    $OutputEncoding = $previousOutputEncoding
    foreach ($variable in $savedEnvironment.Keys) {
        [Environment]::SetEnvironmentVariable($variable, $savedEnvironment[$variable], 'Process')
    }
    $sandboxItem = Get-Item -LiteralPath $sandbox -Force
    if ($sandboxItem.Parent.FullName.TrimEnd('\') -ne $tempRoot -or $sandboxItem.Name -ne $sandboxName -or ($sandboxItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        throw 'Refusing to remove an unexpected test sandbox.'
    }
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try {
            Remove-Item -LiteralPath $sandboxItem.FullName -Recurse -Force -ErrorAction Stop
            break
        } catch {
            if ($attempt -eq 5) {
                Write-Warning "[smoke-test] Failed to clean temp sandbox '$($sandboxItem.FullName)': $($_.Exception.Message)"
            } else {
                Start-Sleep -Milliseconds (120 * $attempt)
            }
        }
    }
}
