$ErrorActionPreference = 'Stop'
$strictUtf8 = ($env:CODEX_STUB_STRICT_UTF8 -eq '1')
$utf8NoBom = [System.Text.UTF8Encoding]::new($false, $strictUtf8)
try {
    [Console]::OutputEncoding = $utf8NoBom
} catch {}

$rawArgs = [Environment]::GetEnvironmentVariable('CODEX_STUB_RAW_ARGS')
if ($rawArgs -match '(?:^|\s)--version(?:\s|$)') {
    [Console]::Out.WriteLine('codex-cli 0.172.0-stub')
    exit 0
}
if ($rawArgs -match '(?:^|\s)login\s+status(?:\s|$)') {
    [Console]::Out.WriteLine('Logged in using Stub')
    exit 0
}

$reader = [System.IO.StreamReader]::new([Console]::OpenStandardInput(), $utf8NoBom, $false)
try {
    $promptText = $reader.ReadToEnd()
} finally {
    $reader.Dispose()
}

if ($promptText.TrimEnd("`r", "`n") -ceq 'fixture failure request') {
    [Console]::Error.WriteLine('fixture failure')
    exit 17
}

[Console]::Out.WriteLine('{"type":"thread.started","thread_id":"fixture-thread"}')
$message = [ordered]@{
    type = 'item.completed'
    item = [ordered]@{
        type       = 'agent_message'
        text       = $promptText
        workDir    = [Environment]::CurrentDirectory
        rawArgs    = $rawArgs
        httpProxy  = [Environment]::GetEnvironmentVariable('HTTP_PROXY')
        httpsProxy = [Environment]::GetEnvironmentVariable('HTTPS_PROXY')
        allProxy   = [Environment]::GetEnvironmentVariable('ALL_PROXY')
        codexHome  = [Environment]::GetEnvironmentVariable('CODEX_HOME')
    }
}
[Console]::Out.WriteLine(($message | ConvertTo-Json -Depth 4 -Compress))
