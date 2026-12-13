# t6: the overlay log with simultaneous writers, as in the overlay: the UI thread and the webhook
# runspace. Uses the real Write-Log from AutopilotOverlay.ps1 with a log file in the work folder.
param([string]$WorkDir, [int]$Writers = 4, [int]$Lines = 250)
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$work = New-TestWorkDir -WorkDir $WorkDir -Name 't6'

function Invoke-Writers {
    # $Writers runspaces and this thread write $Lines lines each, all at the same time
    param([string]$LogFile, [string]$WriteLogDefinition)
    Set-Item -Path function:Write-Log -Value $WriteLogDefinition
    $IsSystem = $false; $IsInteractiveSession = $false
    $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
    $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry('Write-Log', $WriteLogDefinition)))
    foreach ($name in 'LogFile', 'IsSystem', 'IsInteractiveSession') {
        $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($name, (Get-Variable -Name $name -ValueOnly), '')))
    }
    $runs = foreach ($w in 1..$Writers) {
        $ps = [powershell]::Create($iss)
        $null = $ps.AddScript("foreach (`$i in 1..$Lines) { Write-Log -Level 'INFO' -Message ('R$w-' + `$i) }")
        @{ PowerShell = $ps; Handle = $ps.BeginInvoke() }
    }
    foreach ($i in 1..$Lines) { Write-Log -Level 'INFO' -Message "M0-$i" 2>$null }
    foreach ($r in $runs) { try { $r.PowerShell.EndInvoke($r.Handle) | Out-Null } catch { }; $r.PowerShell.Dispose() }
    return @(Get-Content -LiteralPath $LogFile | ForEach-Object { ($_ -split ' ')[-1] })
}

$def = (Get-SrcFunction -File 'AutopilotOverlay.ps1' -Name 'Write-Log') -replace '^function Write-Log\s*\{', '' -replace '\}\s*$', ''
$expected = @(foreach ($i in 1..$Lines) { "M0-$i" }) + @(foreach ($w in 1..$Writers) { foreach ($i in 1..$Lines) { "R$w-$i" } })

$LogFile = Join-Path $work 'with-mutex.log'
$got = Invoke-Writers -LogFile $LogFile -WriteLogDefinition $def
$missing = @($expected | Where-Object { $_ -notin $got })
Assert-Test "$($Writers + 1) simultaneous writers: all $($expected.Count) lines in the log" ($got.Count -eq $expected.Count -and $missing.Count -eq 0) "lines $($got.Count), missing $($missing.Count)"
Assert-Test 'no line written twice' (@($got | Sort-Object -Unique).Count -eq $got.Count)
Assert-Test 'Write-Log uses the named mutex' ($def -match "Mutex\(\`$false, 'Local\\AutopilotOverlayLog'\)" -and $def -match 'ReleaseMutex')

# For comparison (not a pass/fail): the same writers without the mutex
$plain = $def -replace '(?s)\$mutex = New-Object.*?\$mutex\.Dispose\(\)\s*\}', '$Line | Out-File -FilePath $LogFile -Append -Encoding utf8'
if ($plain -match 'WaitOne') { throw 'Comparison without the mutex could not be built' }
$LogFile = Join-Path $work 'without-mutex.log'
$gotPlain = Invoke-Writers -LogFile $LogFile -WriteLogDefinition $plain
Write-Host "INFO  without the mutex: $($expected.Count - $gotPlain.Count) of $($expected.Count) lines lost"

Write-TestSummary 't6-log-concurrency'
