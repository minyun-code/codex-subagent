@echo off
setlocal
set "CODEX_STUB_RAW_ARGS=%*"
"%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe" -NoProfile -ExecutionPolicy Bypass -File "%~dp0codex-stub.ps1"
exit /b %errorlevel%
