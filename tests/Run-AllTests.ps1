# Runs every test in this PowerShell (run it in Windows PowerShell 5.1 and in PowerShell 7).
# t4 shows a small test window off-screen and takes about two minutes.
# Each test runs in its own process, because the tests define mocks in the global scope.
param([string]$WorkDir = (Join-Path ([IO.Path]::GetTempPath()) 'autopilot-overlay-tests'))
$exe = (Get-Process -Id $PID).Path
foreach ($t in 't1-parse-ini-xaml', 't2-checks-state', 't3-watchdog-cleanup-uninstall', 't5-installer-parts', 't6-log-concurrency', 't4-overlay-flow') {
    & $exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $PSScriptRoot "$t.ps1") -WorkDir $WorkDir |
        Where-Object { $_ -match '^(FAIL|RESULT|INFO)' }
}
