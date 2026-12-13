# t4: the real overlay (WPF), as a patched copy: window off-screen (-3000,-3000), not topmost,
# no focus stealing, no secondary screens, no IME/MDM sync, check round every 3 s, and MinimumSeconds
# may go below 120. Mocks: the webhooks (inside the runspace), dsregcmd and shutdown. The HKCU
# Active Setup key is replaced by a file in the work folder. Nothing restarts, no registry is touched.
param([string]$WorkDir, [string[]]$Scenario = @('green', 'red', 'hang', 'equal-red', 'equal-green', 'notwritable', 'shutdownfail', 'braces', 'fatal-keyappears', 'fatal-nokey', 'locked'))
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$work = New-TestWorkDir -WorkDir $WorkDir -Name 't4'
$env:LOCALAPPDATA = Join-Path $work 'lad'
$logPath = Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs\AutopilotOverlay.log'
$exists  = Join-Path $work 'exists.txt'; Set-Content -LiteralPath $exists -Value 'x'

$global:ShutdownCalls = [System.Collections.Generic.List[string]]::new()
$global:ShutdownExit  = 0
function global:Invoke-ShutdownMock { $global:ShutdownCalls.Add("$((Get-Date).ToString('HH:mm:ss.fff')) $($args -join ' ')"); $global:LASTEXITCODE = $global:ShutdownExit }

function Start-Scenario {
    param([string]$Name, [string]$Ini, [int]$Hang2nd = 0, [int]$HangStaging = 0, [switch]$BreakXaml, [int]$KeyWait = 60, [switch]$NoKey)
    $fake = Join-Path $work "$Name\AutopilotOverlay"
    New-Item -ItemType Directory -Path $fake -Force | Out-Null
    $script:Fake   = $fake
    $script:Key    = Join-Path $work "$Name\fake-hkcu-activesetup-key"
    $script:Ticks  = Join-Path $work "$Name\ticks.txt"
    $script:Calls  = Join-Path $work "$Name\webhook-calls.txt"
    $mock = Join-Path $work "$Name\runspace-mocks.ps1"
    @"
function Invoke-RestMethod { param(`$Uri, `$Method, `$Body, `$ContentType, `$TimeoutSec, `$ErrorAction)
    `$hang = if (`$Uri -like '*staging*') { $HangStaging } else { $Hang2nd }
    Add-Content -LiteralPath '$($script:Calls)' -Value ("START " + (Get-Date).ToString('HH:mm:ss.fff') + " `$Uri timeout=`$TimeoutSec")
    Start-Sleep -Seconds `$hang
    Add-Content -LiteralPath '$($script:Calls)' -Value ("END   " + (Get-Date).ToString('HH:mm:ss.fff') + " `$Uri")
    return 'Accepted' }
function dsregcmd.exe { '                DeviceId : 0f0f0f0f-1111-2222-3333-444444444444' }
"@ | Set-Content -LiteralPath $mock
    $patches = [ordered]@{
        'HKCU:\SOFTWARE\Microsoft\Active Setup\Installed Components\{AutopilotOverlay}' = $script:Key
        'Topmost="True"'                              = 'Topmost="False"'
        '$Window.Topmost       = $true'               = '$Window.Topmost = $false; $Window.ShowActivated = $false; $Window.Title = "OVERLAY TEST"'
        '$Window.Left   = $primaryScreen.Bounds.Left' = '$Window.Left = -3000'
        '$Window.Top    = $primaryScreen.Bounds.Top'  = '$Window.Top = -3000'
        '$Window.Width  = $primaryScreen.Bounds.Width'  = '$Window.Width = 400'
        '$Window.Height = $primaryScreen.Bounds.Height' = '$Window.Height = 300'
        "function Force-WindowFocus {`r`n    param([System.Windows.Window]`$Win)" = "function Force-WindowFocus {`r`n    param([System.Windows.Window]`$Win); return"
        'function Assert-OverlayTopMost {'            = 'function Assert-OverlayTopMost { return;'
        'function Show-SecondaryScreenOverlays {'     = 'function Show-SecondaryScreenOverlays { return;'
        'function Sync-SecondaryScreenOverlays {'     = 'function Sync-SecondaryScreenOverlays { return;'
        "`$syncIme.open('intunemanagementextension://synccompliance')" = "Log-Info 'TEST: IME sync suppressed'"
        '[Windows.Management.MdmSessionManager]::TryCreateSession()' = '$null'
        'if ($MinimumSeconds -lt 120)'                = 'if ($MinimumSeconds -lt 1)'
        '[TimeSpan]::FromSeconds(30)'                 = '[TimeSpan]::FromSeconds(3)'
        '$null = & shutdown.exe'                      = '$null = & Invoke-ShutdownMock'
        "`$ps.AddScript('if (Test-Path"               = "`$ps.AddScript('. ''$mock''; if (Test-Path"
        "`$Timer.Add_Tick({`r`n"                      = "`$Timer.Add_Tick({`r`n    Add-Content -LiteralPath '$($script:Ticks)' -Value ('T ' + (Get-Date).ToString('HH:mm:ss.fff'))`r`n"
        "`$ForegroundTimer.Add_Tick({`r`n"            = "`$ForegroundTimer.Add_Tick({`r`n    Add-Content -LiteralPath '$($script:Ticks)' -Value ('F ' + (Get-Date).ToString('HH:mm:ss.fff'))`r`n"
    }
    if ($BreakXaml) { $patches['<Grid>'] = '<Grid><Broken' }
    if ($KeyWait -ne 60) { $patches['$ActiveSetupWaitSeconds = 60'] = "`$ActiveSetupWaitSeconds = $KeyWait" }
    Copy-Patched -File 'AutopilotOverlay.ps1' -Destination (Join-Path $fake 'AutopilotOverlay.ps1') -Patches $patches -MustNotContain @('HKCU:\SOFTWARE\Microsoft\Active Setup', '& shutdown', 'Topmost="True"')
    Copy-Patched -File 'OverlayState.ps1' -Destination (Join-Path $fake 'OverlayState.ps1') -Patches @{ 'C:\ProgramData\AutopilotOverlay' = $fake }
    [IO.File]::WriteAllText((Join-Path $fake 'state.json'), '{"installedUtc":"2026-01-01T10:00:00Z","completedUtc":null,"recoveredUtc":null,"webhookSentUtc":null,"webhookSource":null,"recoveryReason":null,"lastError":null,"stagingClearedUtc":null}')
    New-Item -ItemType File -Path (Join-Path $fake 'installed.flag') | Out-Null
    if ($Ini) { [IO.File]::WriteAllText((Join-Path $fake 'overlay.ini'), $Ini, [Text.UTF8Encoding]::new($false)) }
    if (-not $NoKey) { Set-Content -LiteralPath $script:Key -Value 'stands in for the HKCU Active Setup key' }
    if (Test-Path -LiteralPath $logPath) { Remove-Item -LiteralPath $logPath }
    $global:ShutdownCalls.Clear()
}
function Invoke-Overlay {
    param([switch]$LockState)
    $lock = if ($LockState) { [IO.File]::Open((Join-Path $script:Fake 'state.json'), 'Open', 'ReadWrite', 'None') }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    try { & (Join-Path $script:Fake 'AutopilotOverlay.ps1') *> $null } finally { if ($lock) { $lock.Dispose() } }
    $script:Elapsed = $sw.Elapsed.TotalSeconds
    $script:State = Get-Content -LiteralPath (Join-Path $script:Fake 'state.json') -Raw | ConvertFrom-Json
    $script:Log   = if (Test-Path -LiteralPath $logPath) { Get-Content -LiteralPath $logPath -Raw } else { '' }
    $script:CallLines = if (Test-Path -LiteralPath $script:Calls) { @(Get-Content -LiteralPath $script:Calls) } else { @() }
    $script:TickLines = if (Test-Path -LiteralPath $script:Ticks) { @(Get-Content -LiteralPath $script:Ticks) } else { @() }
    Write-Host "  [$($script:Fake | Split-Path -Parent | Split-Path -Leaf)] $([int]$script:Elapsed) s, calls: $($script:CallLines -join ' / '); shutdown: $($global:ShutdownCalls -join ' / ')"
}
function ConvertTo-Time { param([string]$Line) [datetime]::ParseExact([regex]::Match($Line, '\d\d:\d\d:\d\d\.\d{3}').Value, 'HH:mm:ss.fff', $null) }
function Get-TicksBetween { param([string]$Kind, [datetime]$From, [datetime]$To)
    @($script:TickLines | Where-Object { $_ -like "$Kind *" } | Where-Object { $t = ConvertTo-Time $_; $t -gt $From -and $t -lt $To }).Count }
$hooks = "[Webhook]`r`nUrl=https://hook.example/2nd`r`n[StagingWebhook]`r`nUrl=https://hook.example/staging`r`n"
$green = "[Checks]`r`nA=file:$exists`r`n"
$red   = "[Checks]`r`nA=file:C:\does\not\exist`r`nB=registry:HKLM\SOFTWARE\<YourCompany>\Scripts\<AppName>`r`n"
"Apartment: $([Threading.Thread]::CurrentThread.ApartmentState)"

foreach ($sc in $Scenario) {
    switch ($sc) {
        'green' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=60`r`nMinimumSeconds=8`r`n" + $hooks + "[Text]`r`nRestartMessage=Klaar, `"herstart`" nu`r`n" + $green)
            Invoke-Overlay
            Assert-Test 'green: webhooks called early with timeout 15' ($script:CallLines.Count -eq 4 -and @($script:CallLines | Where-Object { $_ -like 'START*timeout=15' }).Count -eq 2 -and $script:Log -match 'All checks green - timer reset to 8 sec')
            Assert-Test 'green: completedUtc, webhookSentUtc (overlay), stagingClearedUtc' ($script:State.completedUtc -and $script:State.webhookSource -eq 'overlay' -and $script:State.stagingClearedUtc)
            Assert-Test 'green: shutdown /r /t 10 /c with quotes replaced' ($global:ShutdownCalls.Count -eq 1 -and $global:ShutdownCalls[0] -like "* /r /t 10 /c Klaar, 'herstart' nu") ($global:ShutdownCalls -join ' | ')
            Assert-Test 'green: no completed.flag written' (-not (Test-Path -LiteralPath (Join-Path $script:Fake 'completed.flag')))
            Assert-Test 'green: own Active Setup key removed at the first check round' (-not (Test-Path -LiteralPath $script:Key) -and $script:Log -match 'HKCU Active Setup entry removed')
            Assert-Test 'green: finished after ~11 s' ($script:Elapsed -lt 25) "$([int]$script:Elapsed) s"
            $before = $script:CallLines.Count
            Invoke-Overlay
            Assert-Test 'green: second start exits at once (completedUtc), no calls' ($script:Elapsed -lt 10 -and $script:CallLines.Count -eq $before -and $global:ShutdownCalls.Count -eq 1 -and $script:Log -match 'overlay already completed')
        }
        'red' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=15`r`nMinimumSeconds=8`r`n" + $hooks + $red)
            Invoke-Overlay
            Assert-Test 'red: fallback webhooks at MinimumSeconds' ($script:CallLines.Count -eq 4 -and $script:Log -match 'MinimumSeconds reached \(fallback')
            Assert-Test 'red: placeholders logged as waiting' ($script:Log -match 'Still waiting for \(2\)')
            Assert-Test 'red: completed and restarted after the countdown' ($script:State.completedUtc -and $global:ShutdownCalls.Count -eq 1 -and $script:Elapsed -ge 14)
        }
        'hang' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=20`r`nMinimumSeconds=15`r`n" + $hooks + $red) -Hang2nd 20
            Invoke-Overlay
            $start = ConvertTo-Time ($script:CallLines | Where-Object { $_ -like 'START*2nd*' } | Select-Object -First 1)
            $end   = ConvertTo-Time ($script:CallLines | Where-Object { $_ -like 'END*2nd*' } | Select-Object -First 1)
            $tTicks = Get-TicksBetween 'T' $start $end
            $fTicks = Get-TicksBetween 'F' $start $end
            Write-Host "  hang: webhook $($start.ToString('HH:mm:ss.fff'))-$($end.ToString('HH:mm:ss.fff')), countdown ticks during it: $tTicks, foreground ticks: $fTicks"
            Assert-Test 'hang: webhook hung ~20 s' (($end - $start).TotalSeconds -ge 19.5)
            Assert-Test 'hang: countdown timer kept ticking during the hanging webhook' ($tTicks -ge 17) "$tTicks ticks"
            Assert-Test 'hang: foreground timer kept ticking during the hanging webhook' ($fTicks -ge 17) "$fTicks ticks"
            Assert-Test 'hang: check rounds kept running' (([regex]::Matches($script:Log, 'Running periodic checks')).Count -ge 6)
            Assert-Test 'hang: at 00:00 waits for the webhooks, then restarts' ($script:Log -match 'waiting for the webhooks to finish' -and $global:ShutdownCalls.Count -eq 1 -and (ConvertTo-Time $global:ShutdownCalls[0]) -gt $end)
            Assert-Test 'hang: webhookSentUtc written after the hang' ($script:State.webhookSentUtc -and $script:State.stagingClearedUtc -and $script:State.completedUtc)
        }
        'equal-red' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=8`r`nMinimumSeconds=8`r`n" + $hooks + $red)
            Invoke-Overlay
            $firstCall = ConvertTo-Time ($script:CallLines | Select-Object -First 1)
            $ticksBefore = Get-TicksBetween 'T' ([datetime]::MinValue) $firstCall
            Assert-Test 'TotalSeconds = MinimumSeconds, red: no webhooks at the start, only at 00:00' ($ticksBefore -ge 8 -and $script:Log -match 'Countdown expired \(TotalSeconds equals MinimumSeconds') "$ticksBefore ticks before the first call"
            Assert-Test 'TotalSeconds = MinimumSeconds, red: completed after the webhooks' ($script:State.completedUtc -and $global:ShutdownCalls.Count -eq 1)
        }
        'equal-green' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=8`r`nMinimumSeconds=8`r`n" + $hooks + $green)
            Invoke-Overlay
            $firstCall = ConvertTo-Time ($script:CallLines | Select-Object -First 1)
            $ticksBefore = Get-TicksBetween 'T' ([datetime]::MinValue) $firstCall
            Assert-Test 'TotalSeconds = MinimumSeconds, green: webhooks at the first check round, not at the start' ($ticksBefore -ge 2 -and $script:Log -match 'All checks green - calling') "$ticksBefore ticks before the first call"
        }
        'notwritable' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=8`r`nMinimumSeconds=8`r`n" + $green)
            (Get-Item -LiteralPath (Join-Path $script:Fake 'state.json')).IsReadOnly = $true
            Invoke-Overlay
            (Get-Item -LiteralPath (Join-Path $script:Fake 'state.json')).IsReadOnly = $false
            Assert-Test 'completedUtc not writable: no restart, error logged, window closed' ($global:ShutdownCalls.Count -eq 0 -and -not $script:State.completedUtc -and $script:Log -match 'completedUtc is not in state.json - overlay closed without a restart' -and $script:Log -match 'Script finished')
        }
        'shutdownfail' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=8`r`nMinimumSeconds=8`r`n" + $green)
            $global:ShutdownExit = 1190
            Invoke-Overlay
            $global:ShutdownExit = 0
            Assert-Test 'shutdown exit code 1190: logged, closed normally' ($global:ShutdownCalls.Count -eq 1 -and $script:Log -match 'shutdown.exe failed with exit code 1190' -and $script:Log -match 'Script finished')
        }
        'braces' {
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=8`r`nMinimumSeconds=8`r`n[Text]`r`nTitle={Broken`r`nSubtitle={Binding}`r`nPowerNotice=A & B <c>`r`n" + $green)
            Invoke-Overlay
            Assert-Test 'braces in titles: no fatal error, normal completion' ($script:Log -notmatch 'Fatal error' -and $script:State.completedUtc -and $global:ShutdownCalls.Count -eq 1)
        }
        'fatal-keyappears' {
            Start-Scenario $sc -Ini $green -BreakXaml -NoKey
            $job = Start-Job -ScriptBlock { param($k) Start-Sleep -Seconds 3; Set-Content -LiteralPath $k -Value 'written later by Explorer' } -ArgumentList $script:Key
            Invoke-Overlay
            $null = Wait-Job $job -Timeout 30; Remove-Job $job -Force
            Assert-Test 'fatal error: logged, lastError in state' ($script:Log -match 'Fatal error in overlay: Overlay window could not be created' -and $script:State.lastError)
            Assert-Test 'fatal error: waits for the Active Setup key and removes it' (-not (Test-Path -LiteralPath $script:Key) -and $script:Log -match 'HKCU Active Setup entry removed' -and $script:Elapsed -ge 3)
            Assert-Test 'fatal error: no restart, no completedUtc' ($global:ShutdownCalls.Count -eq 0 -and -not $script:State.completedUtc)
        }
        'locked' {
            # state.json cannot be read during the whole run (another process holds it)
            Start-Scenario $sc -Ini ("[Countdown]`r`nTotalSeconds=8`r`nMinimumSeconds=8`r`n" + $hooks + $green)
            Invoke-Overlay -LockState
            Assert-Test 'state.json locked: start check logs it, overlay runs on its timer' ($script:Log -match 'Reading state.json failed at start check' -and $script:CallLines.Count -eq 4 -and $script:Elapsed -ge 7)
            Assert-Test 'state.json locked: controlled stop (fatal error), no restart, no crash' ($script:Log -match 'Fatal error in overlay: completedUtc is not in state.json' -and $global:ShutdownCalls.Count -eq 0 -and $script:Log -match 'Script finished')
            Assert-Test 'state.json locked: Active Setup key removed, so the next sign-in tries again' (-not (Test-Path -LiteralPath $script:Key))
        }
        'fatal-nokey' {
            Start-Scenario $sc -Ini $green -BreakXaml -NoKey -KeyWait 6
            Invoke-Overlay
            Assert-Test 'fatal error, key never appears: waits the maximum, then logs it' ($script:Elapsed -ge 6 -and $script:Log -match 'did not appear within 6 seconds')
        }
    }
}
Write-TestSummary 't4-overlay-flow'
