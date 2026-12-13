# t3: watchdog, generated cleanup and uninstall, as copies with patched paths in the work folder.
# Mocks: Invoke-RestMethod, dsregcmd, Resolve-DnsName, Start-Sleep, Unregister-ScheduledTask.
# No real webhook, scheduled task, registry key or C:\ProgramData path is touched.
param([string]$WorkDir)
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$work = New-TestWorkDir -WorkDir $WorkDir -Name 't3'
$env:LOCALAPPDATA = Join-Path $work 'lad'
$fake = Join-Path $work 'AutopilotOverlay'
$fakeActiveSetup = Join-Path $work 'fake-activesetup-key'
$Hook2nd  = 'https://hook.example/2nd'
$HookStag = 'https://hook.example/staging'

function Reset-Fake {
    param([hashtable]$State, [string]$IniText, [switch]$NoIni, [switch]$NoInstalledFlag, [string]$RawState)
    if (Test-Path -LiteralPath $fake) { Remove-Item -LiteralPath $fake -Recurse -Force }
    New-Item -ItemType Directory -Path $fake -Force | Out-Null
    foreach ($f in 'AutopilotOverlay.ps1', 'AutopilotOverlayLauncher.vbs', 'OverlayState.ps1', 'AutopilotOverlayWatchdog.ps1') {
        if ($f -like '*.vbs') { Copy-Item -LiteralPath (Join-Path $SrcDir $f) -Destination $fake; continue }
        $mnc = if ($f -eq 'AutopilotOverlay.ps1') { @() } else { @('C:\ProgramData\AutopilotOverlay') }
        $p = if ($f -eq 'AutopilotOverlay.ps1') { @{} } else { @{ 'C:\ProgramData\AutopilotOverlay' = $fake } }
        Copy-Patched -File $f -Destination (Join-Path $fake $f) -Patches $p -MustNotContain $mnc
    }
    if (-not $NoIni) {
        if (-not $IniText) { $IniText = "[Webhook]`r`nUrl=$Hook2nd`r`n[StagingWebhook]`r`nUrl=$HookStag`r`n" }
        [IO.File]::WriteAllText((Join-Path $fake 'overlay.ini'), $IniText)
    }
    if (-not $NoInstalledFlag) { New-Item -ItemType File -Path (Join-Path $fake 'installed.flag') | Out-Null }
    if ($RawState) {
        [IO.File]::WriteAllText((Join-Path $fake 'state.json'), $RawState)
    } else {
        $base = [ordered]@{ installedUtc = $null; completedUtc = $null; recoveredUtc = $null; webhookSentUtc = $null; webhookSource = $null; recoveryReason = $null; lastError = $null; stagingClearedUtc = $null }
        foreach ($k in $State.Keys) { $base[$k] = $State[$k] }
        [IO.File]::WriteAllText((Join-Path $fake 'state.json'), ($base | ConvertTo-Json))
    }
    $cleanupPatches = [ordered]@{
        'C:\ProgramData\Microsoft\IntuneManagementExtension\Logs' = (Join-Path $work 'lad')
        'C:\ProgramData\AutopilotOverlay' = $fake
        'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{AutopilotOverlay}' = $fakeActiveSetup
    }
    Copy-Patched -Text (Get-GeneratedCleanup) -File 'cleanup' -Destination (Join-Path $fake 'AutopilotOverlayCleanup.ps1') -Patches $cleanupPatches -MustNotContain @('C:\ProgramData\AutopilotOverlay', 'HKLM:')
    Set-Content -LiteralPath $fakeActiveSetup -Value 'stands in for the HKLM Active Setup key'
    $global:Calls.Clear()
}

# ---------------- Mocks (global, so the child scripts see them) ----------------
$global:Calls = [System.Collections.Generic.List[string]]::new()
$global:NetworkUp = $true          # DNS resolves
$global:NetworkUpAfterPolls = 0    # DNS fails this many times first
$global:HookFails = $false         # DNS fine, but the webhook returns an error
function global:Invoke-RestMethod { param($Uri, $Method, $Body, $ContentType, $TimeoutSec, $ErrorAction)
    $global:Calls.Add("POST $Uri timeout=$TimeoutSec $Body")
    if (-not $global:NetworkUp -or $global:HookFails) { throw 'The remote server returned an error: (500)' }
    return 'Accepted' }
function global:dsregcmd { '                DeviceId : 0f0f0f0f-1111-2222-3333-444444444444' }
function global:dsregcmd.exe { '                DeviceId : 0f0f0f0f-1111-2222-3333-444444444444' }
function global:Resolve-DnsName { param($Name, $ErrorAction)
    $global:Calls.Add("DNS $Name")
    if (-not $global:NetworkUp) { throw 'DNS name does not exist' }
    if ($global:NetworkUpAfterPolls -gt 0) { $global:NetworkUpAfterPolls--; throw 'DNS name does not exist' } }
$global:TasksPresent = $true      # Get-ScheduledTask finds the tasks
$global:FailUnregister = ''        # this task cannot be unregistered
function global:Get-ScheduledTask { param($TaskName, $ErrorAction) if ($global:TasksPresent) { [pscustomobject]@{ TaskName = $TaskName } } }
function global:Unregister-ScheduledTask { param($TaskName, $Confirm, $ErrorAction)
    if ($TaskName -eq $global:FailUnregister) { throw "Access is denied (simulated for $TaskName)" }
    $global:Calls.Add("UNREGISTER $TaskName") }
function global:Start-Sleep { param($Seconds, $Milliseconds) $global:Calls.Add("SLEEP $Seconds") }

function Invoke-Watchdog {
    & (Join-Path $fake 'AutopilotOverlayWatchdog.ps1') *> $null
    return (Get-Content -LiteralPath (Join-Path $fake 'state.json') -Raw | ConvertFrom-Json)
}
function Invoke-Cleanup { & (Join-Path $fake 'AutopilotOverlayCleanup.ps1') *> $null }
function Get-Posts { @($global:Calls | Where-Object { $_ -like 'POST *' }) }
function Test-Unregistered { param($Task) @($global:Calls | Where-Object { $_ -eq "UNREGISTER $Task" }).Count -gt 0 }
function Get-WatchdogLog { Get-Content -LiteralPath (Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs\AutopilotOverlayWatchdog.log') -Raw }

$now = [datetime]::UtcNow
$h3 = $now.AddHours(-3).ToString('yyyy-MM-ddTHH:mm:ssZ'); $h1 = $now.AddHours(-1).ToString('yyyy-MM-ddTHH:mm:ssZ')

# ---------------- Watchdog ----------------
Reset-Fake @{ installedUtc = $h1 }; $st = Invoke-Watchdog
Assert-Test 'WD installed 1h ago: waits, no calls, task stays' ((Get-Posts).Count -eq 0 -and -not (Test-Unregistered 'AutopilotOverlayWatchdog') -and -not $st.recoveredUtc)

Reset-Fake @{ installedUtc = $h3; completedUtc = $h1; webhookSentUtc = $h1; webhookSource = 'overlay'; stagingClearedUtc = $h1 }; $st = Invoke-Watchdog
Assert-Test 'WD completed, webhooks done: no calls, removes itself' ((Get-Posts).Count -eq 0 -and (Test-Unregistered 'AutopilotOverlayWatchdog'))

Reset-Fake @{ installedUtc = $h3; completedUtc = $h1; webhookSentUtc = $h1; webhookSource = 'overlay' }; $st = Invoke-Watchdog
$p = @(Get-Posts)
Assert-Test 'WD completed, staging not cleared: sends Clear' ($p.Count -eq 1 -and $p[0] -like "POST $HookStag timeout=15 *`"Action`":`"Clear`"*") ($p -join ' | ')
Assert-Test 'WD Clear body has the EntraDeviceId (same Get-EntraDeviceId as the overlay)' ($p[0] -like '*"EntraDeviceId":"0f0f0f0f-1111-2222-3333-444444444444"*') ($p -join ' | ')
Assert-Test 'WD completed, staging not cleared: stagingClearedUtc written, task removed' ($st.stagingClearedUtc -and (Test-Unregistered 'AutopilotOverlayWatchdog'))

Reset-Fake @{ installedUtc = $h3; completedUtc = $h1; stagingClearedUtc = $h1 }; $st = Invoke-Watchdog
$p = @(Get-Posts)
Assert-Test 'WD completed, 2ndRing webhook open: sends it (source watchdog)' ($p.Count -eq 1 -and $p[0] -like "POST $Hook2nd timeout=15 *" -and $st.webhookSource -eq 'watchdog') ($p -join ' | ')

Reset-Fake @{ installedUtc = $h3 }; $st = Invoke-Watchdog
$p = @(Get-Posts)
Assert-Test 'WD 3h, network: recovery + both webhooks with timeout 15' ($st.recoveredUtc -and $p.Count -eq 2 -and @($p | Where-Object { $_ -like '*timeout=15*' }).Count -eq 2) ($p -join ' | ')
Assert-Test 'WD 3h, network: state complete and task removed' ($st.webhookSentUtc -and $st.stagingClearedUtc -and $st.recoveryReason -eq 'OverlayNotCompletedWithinWindow' -and (Test-Unregistered 'AutopilotOverlayWatchdog'))

$global:NetworkUp = $false
Reset-Fake @{ installedUtc = $h3 }; $st = Invoke-Watchdog
$sleeps = @($global:Calls | Where-Object { $_ -like 'SLEEP *' } | ForEach-Object { [int]($_ -split ' ')[1] })
Assert-Test 'WD no network: recoveredUtc written anyway (overlay stays away)' ([bool]$st.recoveredUtc)
Assert-Test 'WD no network: waits 180 s in 10 s steps, no POST' (($sleeps | Measure-Object -Sum).Sum -eq 180 -and (Get-Posts).Count -eq 0) "sleeps=$($sleeps -join ',')"
Assert-Test 'WD no network: task stays, log says so' (-not (Test-Unregistered 'AutopilotOverlayWatchdog') -and (Get-WatchdogLog) -match 'tries again at the next startup')
$global:NetworkUp = $true; $global:Calls.Clear()
$st2 = Invoke-Watchdog
Assert-Test 'WD next startup with network: both webhooks sent, task removed' ((Get-Posts).Count -eq 2 -and $st2.webhookSentUtc -and $st2.stagingClearedUtc -and (Test-Unregistered 'AutopilotOverlayWatchdog'))
Assert-Test 'WD next startup: recoveredUtc unchanged' ($st2.recoveredUtc -eq $st.recoveredUtc -or [string]$st2.recoveredUtc -eq [string]$st.recoveredUtc)

$global:NetworkUpAfterPolls = 3
Reset-Fake @{ installedUtc = $h3 }; $st = Invoke-Watchdog
Assert-Test 'WD network after 30 s: webhooks sent, task removed' ((Get-Posts).Count -eq 2 -and (Test-Unregistered 'AutopilotOverlayWatchdog'))
$global:NetworkUpAfterPolls = 0

$global:HookFails = $true
Reset-Fake @{ installedUtc = $h3 }; $st = Invoke-Watchdog
Assert-Test 'WD webhook error: 1 + 3 attempts, task stays' ((Get-Posts).Count -eq 4 -and -not (Test-Unregistered 'AutopilotOverlayWatchdog') -and -not $st.webhookSentUtc) ((Get-Posts) -join ' | ')
$global:HookFails = $false

Reset-Fake @{ installedUtc = $h3 } -IniText "[Webhook]`r`nUrl=PASTE_WEBHOOK_URL_HERE`r`n[StagingWebhook]`r`nUrl=`r`n"; $st = Invoke-Watchdog
Assert-Test 'WD no URLs: recovery, no calls, task removed' ($st.recoveredUtc -and (Get-Posts).Count -eq 0 -and (Test-Unregistered 'AutopilotOverlayWatchdog'))

Reset-Fake @{ installedUtc = $h3 } -NoIni; $st = Invoke-Watchdog
Assert-Test 'WD no overlay.ini: recovery, task removed' ($st.recoveredUtc -and (Test-Unregistered 'AutopilotOverlayWatchdog'))

foreach ($case in @(@('local format', '12-12-2026 10:00'), @('garbage', 'garbage'), @('future (clock)', $now.AddHours(5).ToString('yyyy-MM-ddTHH:mm:ssZ')), @('empty', ''))) {
    Reset-Fake @{ installedUtc = $case[1] } -IniText "[Webhook]`r`nUrl=$Hook2nd`r`n"
    $before = [datetime]::UtcNow.AddSeconds(-2)
    $st = Invoke-Watchdog
    $written = if ($st.installedUtc -is [datetime]) { $st.installedUtc.ToUniversalTime() } else { [datetime]::ParseExact($st.installedUtc, "yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture, [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal') }
    Assert-Test "WD installedUtc $($case[0]): treated as now, no recovery, logged" ($written -ge $before -and -not $st.recoveredUtc -and (Get-Posts).Count -eq 0 -and (Get-WatchdogLog) -match 'treated as now') "installedUtc=$($st.installedUtc)"
}

Reset-Fake @{ installedUtc = $h3 } -NoInstalledFlag; $st = Invoke-Watchdog
Assert-Test 'WD no installed.flag: waits' (-not $st.recoveredUtc -and -not (Test-Unregistered 'AutopilotOverlayWatchdog'))

# ---------------- Cleanup ----------------
function Get-Remaining { (Get-ChildItem -LiteralPath $fake -Name | Sort-Object) -join ',' }

# ---------------- Watchdog: upper limit ([Watchdog] MaxDays) and read errors ----------------
$d8 = $now.AddDays(-8).ToString('yyyy-MM-ddTHH:mm:ssZ')
$global:HookFails = $true
Reset-Fake @{ installedUtc = $d8; completedUtc = $h1; webhookSentUtc = $h1 }; $st = Invoke-Watchdog
Assert-Test 'WD URL broken, 8 days (default 7): gives up without a call, logs it' ((Get-Posts).Count -eq 0 -and (Get-WatchdogLog) -match '\[ERROR\].*Giving up: \[StagingWebhook\] still open 8 days after the installation \(limit \[Watchdog\] MaxDays = 7\)') (Get-WatchdogLog)
Assert-Test 'WD gives up: watchdogGaveUpUtc written, task removed' ($st.watchdogGaveUpUtc -and (Test-Unregistered 'AutopilotOverlayWatchdog'))
$global:Calls.Clear(); Invoke-Cleanup
Assert-Test 'WD gave up: next cleanup removes everything' ((Get-Remaining) -eq 'installed.flag,state.json' -and (Test-Unregistered 'AutopilotOverlayCleanup') -and (Get-Content -LiteralPath (Join-Path $env:LOCALAPPDATA 'AutopilotOverlayCleanup.log') -Raw) -match 'The watchdog gave up') (Get-Remaining)

Reset-Fake @{ installedUtc = $d8; completedUtc = $h1; webhookSentUtc = $h1 } -IniText "[StagingWebhook]`r`nUrl=$HookStag`r`n[Watchdog]`r`nMaxDays=30`r`n"; $st = Invoke-Watchdog
Assert-Test 'WD MaxDays=30 in overlay.ini, 8 days: still tries (3 attempts), task stays' ((Get-Posts).Count -eq 3 -and -not $st.watchdogGaveUpUtc -and -not (Test-Unregistered 'AutopilotOverlayWatchdog') -and (Get-WatchdogLog) -match 'gives up after 30 days')

Reset-Fake @{ installedUtc = $d8; completedUtc = $h1; webhookSentUtc = $h1 } -IniText "[StagingWebhook]`r`nUrl=$HookStag`r`n[Watchdog]`r`nMaxDays=abc`r`n"; $st = Invoke-Watchdog
Assert-Test 'WD MaxDays=abc: warning, default 7 used, gives up' ($st.watchdogGaveUpUtc -and (Get-WatchdogLog) -match "MaxDays 'abc' is not a positive whole number - using 7") (Get-WatchdogLog)

Reset-Fake @{ installedUtc = $d8; webhookSentUtc = $h1; stagingClearedUtc = $h1; completedUtc = $h1 }; Remove-Item -LiteralPath (Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs\AutopilotOverlayWatchdog.log'); $st = Invoke-Watchdog
Assert-Test 'WD 8 days but nothing open: normal removal, no give-up' (-not $st.watchdogGaveUpUtc -and (Test-Unregistered 'AutopilotOverlayWatchdog') -and (Get-WatchdogLog) -notmatch 'Giving up')
$global:HookFails = $false

function Invoke-WatchdogLocked {
    $lock = [IO.File]::Open((Join-Path $fake 'state.json'), 'Open', 'ReadWrite', 'None')
    $global:LASTEXITCODE = 99
    try { & (Join-Path $fake 'AutopilotOverlayWatchdog.ps1') *> $null; $script:WdExit = $LASTEXITCODE } finally { $lock.Dispose() }
}
Reset-Fake @{ installedUtc = $h3 }; Invoke-WatchdogLocked
Assert-Test 'WD state.json locked: exit 0, logged, no call, task stays' ($script:WdExit -eq 0 -and (Get-WatchdogLog) -match 'state.json could not be read - the watchdog tries again' -and (Get-Posts).Count -eq 0 -and -not (Test-Unregistered 'AutopilotOverlayWatchdog')) "exit $($script:WdExit)"
Reset-Fake @{ installedUtc = $h3 }; (Get-Item -LiteralPath (Join-Path $fake 'installed.flag')).CreationTimeUtc = $now.AddDays(-8); Invoke-WatchdogLocked
Assert-Test 'WD state.json locked, installed.flag 8 days old: gives up, task removed' ($script:WdExit -eq 0 -and (Get-WatchdogLog) -match 'Giving up: state.json \(unreadable\)' -and (Test-Unregistered 'AutopilotOverlayWatchdog')) "exit $($script:WdExit)"

Reset-Fake @{ installedUtc = $h1 }; Invoke-Cleanup
Assert-Test 'CL not completed: nothing removed' ((Get-Remaining) -like '*AutopilotOverlay.ps1*' -and (Test-Path -LiteralPath $fakeActiveSetup) -and $global:Calls.Count -eq 0)

Reset-Fake @{ installedUtc = $h3; completedUtc = $h1; webhookSentUtc = $h1; stagingClearedUtc = $h1 }; Invoke-Cleanup
Assert-Test 'CL completed, webhooks done: only state and flags left' ((Get-Remaining) -eq 'installed.flag,state.json') (Get-Remaining)
Assert-Test 'CL completed: Active Setup, watchdog and cleanup task removed' (-not (Test-Path -LiteralPath $fakeActiveSetup) -and (Test-Unregistered 'AutopilotOverlayWatchdog') -and (Test-Unregistered 'AutopilotOverlayCleanup'))

Reset-Fake @{ installedUtc = $h3; completedUtc = $h1; webhookSentUtc = $h1 }; Invoke-Cleanup
Assert-Test 'CL staging open: watchdog files kept, overlay files removed' ((Get-Remaining) -eq 'AutopilotOverlayCleanup.ps1,AutopilotOverlayWatchdog.ps1,installed.flag,overlay.ini,OverlayState.ps1,state.json') (Get-Remaining)
Assert-Test 'CL staging open: Active Setup removed, no task removed' (-not (Test-Path -LiteralPath $fakeActiveSetup) -and $global:Calls.Count -eq 0) ($global:Calls -join ' | ')
Assert-Test 'CL staging open: watchdog then clears it, next cleanup completes' ($(
    $null = Invoke-Watchdog; $wdGone = Test-Unregistered 'AutopilotOverlayWatchdog'; $global:Calls.Clear(); Invoke-Cleanup
    $wdGone -and (Get-Remaining) -eq 'installed.flag,state.json' -and (Test-Unregistered 'AutopilotOverlayCleanup')))

Reset-Fake @{ installedUtc = $h3; recoveredUtc = $h1; webhookSentUtc = $h1; stagingClearedUtc = $h1 }; Invoke-Cleanup
Assert-Test 'CL recovered, webhooks done: full cleanup' ((Get-Remaining) -eq 'installed.flag,state.json' -and (Test-Unregistered 'AutopilotOverlayCleanup'))

Reset-Fake @{ installedUtc = $h3; completedUtc = $h1 } -IniText "[Webhook]`r`nUrl=PASTE_WEBHOOK_URL_HERE`r`n"; Invoke-Cleanup
Assert-Test 'CL completed, no URLs: full cleanup' ((Get-Remaining) -eq 'installed.flag,state.json') (Get-Remaining)

Reset-Fake @{ installedUtc = $h1; webhookSentUtc = $h1; stagingClearedUtc = $h1 }; New-Item -ItemType File -Path (Join-Path $fake 'completed.flag') | Out-Null; Invoke-Cleanup
Assert-Test 'CL only completed.flag, webhooks done: cleanup, flag kept' ((Get-Remaining) -eq 'completed.flag,installed.flag,state.json') (Get-Remaining)
Reset-Fake @{ installedUtc = $h1 }; New-Item -ItemType File -Path (Join-Path $fake 'completed.flag') | Out-Null; Invoke-Cleanup
Assert-Test 'CL only completed.flag, webhooks open: watchdog and its files stay' ((Get-Remaining) -eq 'AutopilotOverlayCleanup.ps1,AutopilotOverlayWatchdog.ps1,completed.flag,installed.flag,overlay.ini,OverlayState.ps1,state.json' -and $global:Calls.Count -eq 0) (Get-Remaining)

Reset-Fake -RawState 'not json'; Invoke-Cleanup
Assert-Test 'CL corrupt state, no flag: nothing removed' ((Get-Remaining) -like '*AutopilotOverlay.ps1*' -and $global:Calls.Count -eq 0)

Reset-Fake @{ installedUtc = $h3; completedUtc = $h1 }
$lock = [IO.File]::Open((Join-Path $fake 'state.json'), 'Open', 'ReadWrite', 'None')
try { Invoke-Cleanup } finally { $lock.Dispose() }
Assert-Test 'CL state.json locked: no crash, nothing removed' ((Get-Remaining) -like '*AutopilotOverlay.ps1*' -and (Test-Path -LiteralPath $fakeActiveSetup) -and $global:Calls.Count -eq 0)

# ---------------- Uninstall ----------------
$fakeMarker = Join-Path $work 'fake-marker-key'
Reset-Fake @{ installedUtc = $h3; completedUtc = $h1 }
New-Item -ItemType File -Path (Join-Path $fake 'completed.flag') | Out-Null
New-Item -ItemType Directory -Path $fakeMarker -Force | Out-Null
$unPatches = [ordered]@{
    "'C:\ProgramData\AutopilotOverlay'" = "'$fake'"
    'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{AutopilotOverlay}' = $fakeActiveSetup
    "'HKLM:\SOFTWARE\AutopilotOverlay'" = "'$fakeMarker'"
}
$unScript = Join-Path $work 'Uninstall-AutopilotOverlay.ps1'
Copy-Patched -File 'Uninstall-AutopilotOverlay.ps1' -Destination $unScript -Patches $unPatches -MustNotContain @('C:\ProgramData\AutopilotOverlay', 'HKLM:')
function Invoke-Uninstall {
    $log = Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs\Uninstall-AutopilotOverlay.log'
    if (Test-Path -LiteralPath $log) { Remove-Item -LiteralPath $log -Force }
    & $unScript *> $null
    $script:UnExit = $LASTEXITCODE
    $script:UnLog  = Get-Content -LiteralPath $log -Raw -ErrorAction SilentlyContinue
}
function Reset-Uninstall {
    Reset-Fake @{ installedUtc = $h3; completedUtc = $h1 }
    New-Item -ItemType File -Path (Join-Path $fake 'completed.flag') | Out-Null
    New-Item -ItemType Directory -Path $fakeMarker -Force | Out-Null
    $global:TasksPresent = $true; $global:FailUnregister = ''
}

Invoke-Uninstall
Assert-Test 'UN exit code 0' ($script:UnExit -eq 0) $script:UnLog
Assert-Test 'UN keeps state.json and completed.flag only' ((Get-Remaining) -eq 'completed.flag,state.json') (Get-Remaining)
Assert-Test 'UN removes marker key, Active Setup key and both tasks' (-not (Test-Path -LiteralPath $fakeMarker) -and -not (Test-Path -LiteralPath $fakeActiveSetup) -and (Test-Unregistered 'AutopilotOverlayWatchdog') -and (Test-Unregistered 'AutopilotOverlayCleanup'))
Assert-Test 'UN marker removed last' ($script:UnLog -match '(?s)Active Setup entry removed.*emptied except.*Marker key .* removed - uninstall finished') $script:UnLog

# Again on a device where everything is already gone: nothing to do, exit 0
$global:TasksPresent = $false; $global:Calls.Clear()
Invoke-Uninstall
Assert-Test 'UN second run: exit 0, tasks not present, nothing unregistered' ($script:UnExit -eq 0 -and $script:UnLog -match "Scheduled task 'AutopilotOverlayWatchdog' not present" -and $global:Calls.Count -eq 0) $script:UnLog

# A file in the folder cannot be removed: exit 1, marker kept
Reset-Uninstall
$lock = [IO.File]::Open((Join-Path $fake 'AutopilotOverlay.ps1'), 'Open', 'ReadWrite', 'None')
try { Invoke-Uninstall } finally { $lock.Dispose() }
Assert-Test 'UN locked file: exit 1, marker kept, error logged' ($script:UnExit -eq 1 -and (Test-Path -LiteralPath $fakeMarker) -and $script:UnLog -match '\[ERROR\][^\r\n]*Emptying' -and $script:UnLog -match 'Uninstall incomplete - marker key' -and $script:UnLog -notmatch 'uninstall finished') $script:UnLog

# A scheduled task cannot be removed: exit 1, marker kept, the rest is still removed
Reset-Uninstall
$global:FailUnregister = 'AutopilotOverlayWatchdog'
Invoke-Uninstall
Assert-Test 'UN task fails: exit 1, marker kept, other task and files removed' ($script:UnExit -eq 1 -and (Test-Path -LiteralPath $fakeMarker) -and (Test-Unregistered 'AutopilotOverlayCleanup') -and (Get-Remaining) -eq 'completed.flag,state.json' -and $script:UnLog -match "\[ERROR\][^\r\n]*Removing scheduled task 'AutopilotOverlayWatchdog' failed") $script:UnLog

# The Active Setup key cannot be removed: exit 1, marker kept
Reset-Uninstall
$lock = [IO.File]::Open($fakeActiveSetup, 'Open', 'ReadWrite', 'None')
try { Invoke-Uninstall } finally { $lock.Dispose() }
Assert-Test 'UN Active Setup fails: exit 1, marker kept' ($script:UnExit -eq 1 -and (Test-Path -LiteralPath $fakeMarker) -and $script:UnLog -match '\[ERROR\][^\r\n]*Removing the Active Setup entry failed') $script:UnLog
$global:TasksPresent = $true; $global:FailUnregister = ''

# A junction in the folder: the junction itself is removed, never what it points to
Reset-Uninstall
$canary = Join-Path $work 'un-canary'
if (Test-Path -LiteralPath $canary) { Remove-Item -LiteralPath $canary -Recurse -Force }
New-Item -ItemType Directory -Path (Join-Path $canary 'sub') -Force | Out-Null
Set-Content -LiteralPath (Join-Path $canary 'canary.txt') -Value 'must survive'
Set-Content -LiteralPath (Join-Path $canary 'sub\deep.txt') -Value 'must survive'
New-Item -ItemType Directory -Path (Join-Path $fake 'sub') | Out-Null
$null = cmd.exe /c mklink /J "$fake\junction" "$canary" 2>&1
$null = cmd.exe /c mklink /J "$fake\sub\deeplink" "$canary" 2>&1
Assert-Test 'UN setup: junctions created' ((Get-Item -LiteralPath "$fake\junction" -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
Invoke-Uninstall
Assert-Test 'UN junction: exit 0, only state.json and completed.flag left' ($script:UnExit -eq 0 -and (Get-Remaining) -eq 'completed.flag,state.json') "$(Get-Remaining) | $script:UnLog"
Assert-Test 'UN junction: the target of the junctions is untouched' ((Get-Content -LiteralPath (Join-Path $canary 'canary.txt')) -eq 'must survive' -and (Get-Content -LiteralPath (Join-Path $canary 'sub\deep.txt')) -eq 'must survive')
Remove-Item -LiteralPath $canary -Recurse -Force

# Windows PowerShell 5.1 builds differ in whether Remove-Item -Recurse follows a link, so also check the source:
# the uninstall removes nothing in the folder with Remove-Item -Recurse (registry keys are not links)
$unAst = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $SrcDir 'Uninstall-AutopilotOverlay.ps1'), [ref]$null, [ref]$null)
$recurse = @($unAst.FindAll({ $args[0] -is [System.Management.Automation.Language.CommandAst] -and $args[0].GetCommandName() -eq 'Remove-Item' -and $args[0].Extent.Text -match '-Recurse' -and $args[0].Extent.Text -notmatch '\$(ActiveSetupPath|MarkerPath)\b' }, $true))
Assert-Test 'UN source: no Remove-Item -Recurse on the folder' ($recurse.Count -eq 0) (($recurse | ForEach-Object { $_.Extent.Text }) -join ' | ')

# The uninstall uses the same Remove-ItemNoFollow as the installer
Assert-Test 'UN Remove-ItemNoFollow equals the installer copy' ((Get-SrcFunction -File 'Uninstall-AutopilotOverlay.ps1' -Name 'Remove-ItemNoFollow') -eq (Get-SrcFunction -File 'Install-AutopilotOverlay.ps1' -Name 'Remove-ItemNoFollow'))

Write-TestSummary 't3-watchdog-cleanup-uninstall'
