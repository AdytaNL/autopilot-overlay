# t5: parts of the installer, without running the installer itself: folder permissions (B1),
# cleaning an existing folder, reg load/unload exit codes, the watchdog trigger delay and the marker.
# Nothing is registered, no hive is loaded and C:\ProgramData is not touched.
param([string]$WorkDir)
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$work = New-TestWorkDir -WorkDir $WorkDir -Name 't5'

$script:Logs = [System.Collections.Generic.List[string]]::new()
function Log-Info    { param($Message) $script:Logs.Add("I $Message") }
function Log-Warning { param($Message) $script:Logs.Add("W $Message") }
function Log-Error   { param($Message) $script:Logs.Add("E $Message") }
foreach ($f in Get-SrcFunction -File 'Install-AutopilotOverlay.ps1' -Name 'Set-InstallDirAcl', 'Remove-ItemNoFollow', 'Clear-InstallDir') {
    . ([scriptblock]::Create($f))
}
$installerText = Get-Content -LiteralPath (Join-Path $SrcDir 'Install-AutopilotOverlay.ps1') -Raw
. ([scriptblock]::Create((Get-SrcBlock -File 'Install-AutopilotOverlay.ps1' -Start '$KeepFilePattern' -End '$DestinationLauncher')))
$me = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value

# ---------------- B1: the descriptor ----------------
$script:Captured = $null
function Set-Acl { param($LiteralPath, $AclObject, $ErrorAction) $script:Captured = $AclObject }
$aclDir = Join-Path $work 'acl'
New-Item -ItemType Directory -Path $aclDir | Out-Null
Set-InstallDirAcl -Path $aclDir
$d = $script:Captured
$rules = @($d.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]))
$ci_oi = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
Assert-Test 'ACL: inheritance off (protected)' ($d.AreAccessRulesProtected)
Assert-Test 'ACL: owner Administrators (from the descriptor)' ($d.GetOwner([System.Security.Principal.SecurityIdentifier]).Value -eq 'S-1-5-32-544')
Assert-Test 'ACL: exactly 3 rules' ($rules.Count -eq 3)
foreach ($exp in @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @('S-1-5-32-545', 'ReadAndExecute, Synchronize'))) {
    $r = $rules | Where-Object { $_.IdentityReference.Value -eq $exp[0] }
    Assert-Test "ACL: $($exp[0]) $($exp[1]), inherited by folders and files" ($r -and $r.FileSystemRights.ToString() -eq $exp[1] -and $r.InheritanceFlags -eq $ci_oi -and $r.AccessControlType -eq 'Allow') "$($r.FileSystemRights) $($r.InheritanceFlags)"
}
Assert-Test 'ACL: Users cannot write in the folder' ((($rules | Where-Object { $_.IdentityReference.Value -eq 'S-1-5-32-545' }).FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::WriteData) -eq 0)
Assert-Test 'ACL: by SID, the same pattern as trigger-whfb' ($installerText -match "S-1-5-18', 'FullControl'\), @\('S-1-5-32-544', 'FullControl'\), @\('S-1-5-32-545', 'ReadAndExecute'")

# Apply the access part for real on a test folder and read it back (the owner part needs elevation)
Remove-Item function:Set-Acl
$dacl = New-Object System.Security.AccessControl.DirectorySecurity
$dacl.SetSecurityDescriptorSddlForm($d.GetSecurityDescriptorSddlForm('Access'), 'Access')
Set-Content -LiteralPath (Join-Path $aclDir 'child.txt') -Value 'x'
Set-Acl -LiteralPath $aclDir -AclObject $dacl
$back      = Get-Acl -LiteralPath $aclDir
$backRules = @($back.GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
$childRules = @((Get-Acl -LiteralPath (Join-Path $aclDir 'child.txt')).GetAccessRules($true, $true, [System.Security.Principal.SecurityIdentifier]))
Assert-Test 'ACL applied: read back protected, 3 rules, no inherited rules' ($back.AreAccessRulesProtected -and $backRules.Count -eq 3 -and @($backRules | Where-Object IsInherited).Count -eq 0) ($back.Sddl)
Assert-Test 'ACL applied: existing child now only has the 3 inherited rules' (@($childRules | Where-Object { -not $_.IsInherited }).Count -eq 0 -and $childRules.Count -eq 3) ((Get-Acl -LiteralPath (Join-Path $aclDir 'child.txt')).Sddl)
# Give the folder back to the tester (owner may change the permissions) and remove it
$null = icacls.exe $aclDir /grant "*${me}:(OI)(CI)F" /T /C
Remove-Item -LiteralPath $aclDir -Recurse -Force

# ---------------- B1: an existing folder with foreign files and links ----------------
function New-ExistingFolder {
    $dir = Join-Path $work 'existing'
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    $canary = Join-Path $work 'canary'
    if (-not (Test-Path -LiteralPath $canary)) { New-Item -ItemType Directory -Path $canary | Out-Null }
    Set-Content -LiteralPath (Join-Path $canary 'canary.txt') -Value 'must survive'
    New-Item -ItemType Directory -Path $dir, (Join-Path $dir 'sub') | Out-Null
    foreach ($n in 'evil.ps1', 'AutopilotOverlay.ps1', 'AutopilotOverlayCleanup.ps1', 'overlay.ini', 'state.json', 'installed.flag', 'completed.flag', 'state.corrupt-20260101-101010.json', 'state.json.bak', 'sub\x.txt') {
        Set-Content -LiteralPath (Join-Path $dir $n) -Value $n
    }
    Set-Content -LiteralPath (Join-Path $dir 'readonly.txt') -Value 'r'; (Get-Item -LiteralPath (Join-Path $dir 'readonly.txt')).IsReadOnly = $true
    Set-Content -LiteralPath (Join-Path $dir 'hidden.txt') -Value 'h'; (Get-Item -LiteralPath (Join-Path $dir 'hidden.txt')).Attributes = 'Hidden'
    $null = cmd.exe /c mklink /J "$dir\junction" "$canary" 2>&1
    $null = cmd.exe /c mklink /J "$dir\sub\deeplink" "$canary" 2>&1
    $null = cmd.exe /c mklink /J "$dir\state.json.dir" "$canary" 2>&1
    return $dir
}
$dir = New-ExistingFolder
Assert-Test 'setup: junctions created' ((Get-Item -LiteralPath "$dir\junction" -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)
$TrustedOwnerSids = @($me)   # the test files belong to the tester; on a device they belong to SYSTEM
$script:Logs.Clear()
Clear-InstallDir -Path $dir
$left = (Get-ChildItem -LiteralPath $dir -Force -Name | Sort-Object) -join ','
Assert-Test 'existing folder: only our state files left' ($left -eq 'completed.flag,installed.flag,state.corrupt-20260101-101010.json,state.json') $left
Assert-Test 'existing folder: link targets untouched (canary survives)' ((Get-Content -LiteralPath (Join-Path $work 'canary\canary.txt')) -eq 'must survive')
Assert-Test 'existing folder: every removal logged' (@($script:Logs | Where-Object { $_ -like 'I Removed from the existing folder:*' }).Count -eq 10) ($script:Logs -join ' | ')

$dir = New-ExistingFolder
$TrustedOwnerSids = @('S-1-5-18', 'S-1-5-32-544')   # the real value
Clear-InstallDir -Path $dir
$left = (Get-ChildItem -LiteralPath $dir -Force -Name) -join ','
Assert-Test 'existing folder: state files owned by a user are not trusted and removed' ($left -eq '') $left
Assert-Test 'existing folder (2): canary survives' ((Get-Content -LiteralPath (Join-Path $work 'canary\canary.txt')) -eq 'must survive')

# ---------------- Default user hive: exit codes of reg.exe ----------------
$hiveCode = Get-SrcBlock -File 'Install-AutopilotOverlay.ps1' -Start '$null = reg.exe load' -End '# Copy files'
$TempHiveMount = 'HKLM\TestOnly'; $DefaultHivePath = 'C:\does-not-matter\NTUSER.DAT'
function Invoke-HiveBlock {
    param([hashtable]$Codes)
    $script:RegCalls = [System.Collections.Generic.List[string]]::new()
    $script:RegCodes = $Codes
    function reg.exe { $script:RegCalls.Add($args[0]); $global:LASTEXITCODE = $script:RegCodes[$args[0]] }
    $script:Logs.Clear()
    . ([scriptblock]::Create($hiveCode))
}
Invoke-HiveBlock @{ load = 0; add = 0; unload = 0 }
Assert-Test 'reg: all OK -> load, add, unload; info logged' (($script:RegCalls -join ',') -eq 'load,add,unload' -and @($script:Logs | Where-Object { $_ -eq 'I StartShownOnUpgrade set in default user hive' }).Count -eq 1)
Invoke-HiveBlock @{ load = 1; add = 0; unload = 0 }
Assert-Test 'reg: load fails -> no add/unload, warning with exit code' (($script:RegCalls -join ',') -eq 'load' -and @($script:Logs | Where-Object { $_ -like 'W reg load of the default user hive failed (exit code 1)*' }).Count -eq 1) ($script:Logs -join ' | ')
Invoke-HiveBlock @{ load = 0; add = 0; unload = 1 }
Assert-Test 'reg: unload fails -> warning' (@($script:Logs | Where-Object { $_ -like 'W reg unload*failed (exit code 1)*' }).Count -eq 1) ($script:Logs -join ' | ')
Invoke-HiveBlock @{ load = 0; add = 5; unload = 0 }
Assert-Test 'reg: add fails -> warning, still unloaded' (($script:RegCalls -join ',') -eq 'load,add,unload' -and @($script:Logs | Where-Object { $_ -like 'W Setting StartShownOnUpgrade failed (exit code 5)' }).Count -eq 1)

# ---------------- Watchdog trigger delay (in memory, not registered) ----------------
if (Get-Command -Name New-ScheduledTaskTrigger -ErrorAction SilentlyContinue) {
    $t = New-ScheduledTaskTrigger -AtStartup
    $t.Delay = 'PT2M'
    Assert-Test 'watchdog trigger: AtStartup accepts Delay PT2M' ($t.Delay -eq 'PT2M' -and $t.CimClass.CimClassName -eq 'MSFT_TaskBootTrigger')
}
Assert-Test 'installer sets the delay on the watchdog trigger' ($installerText -match '\$TriggerWatchdog\.Delay = \$WatchdogStartDelay' -and $installerText -match "\`$WatchdogStartDelay = 'PT2M'")

# ---------------- Marker and version ----------------
Assert-Test "marker: version 1.0, Version as string, Installed as DWord, under HKLM\SOFTWARE\AutopilotOverlay" (
    $installerText -match "\`$MarkerVersion\s+= '1\.0'" -and
    $installerText -match "\`$MarkerPath\s+= 'HKLM:\\SOFTWARE\\AutopilotOverlay'" -and
    $installerText -match "-Name 'Version'\s+-Value \`$MarkerVersion -Type String" -and
    $installerText -match "-Name 'Installed' -Value 1\s+-Type DWord")
Assert-Test 'installer keeps an existing state.json (no reset of completedUtc)' ($installerText -match 'state.json kept from an earlier run')
Assert-Test 'overlay does not write completed.flag' ((Get-Content -LiteralPath (Join-Path $SrcDir 'AutopilotOverlay.ps1') -Raw) -notmatch 'New-Item[^\r\n]*FlagFile')

# ---------------- Active Setup entry and marker: a registry write that fails ----------------
# The Active Setup and marker blocks of the installer run in a child process with mocked registry
# writes; a value that cannot be written gives a non-terminating error, as the real cmdlet can.
$regHeader = @'
$ActiveSetupPath = 'HKLM:\SOFTWARE\__OverlayTest\ActiveSetup'; $ActiveSetupKeyName = '{AutopilotOverlay}'
$DestinationLauncher = 'C:\does-not-matter\AutopilotOverlayLauncher.vbs'
$MarkerPath = 'HKLM:\SOFTWARE\__OverlayTest\Marker'; $MarkerVersion = '1.0'
function Log-Info  { param($Message) Add-Content -LiteralPath $env:T_OUT -Value "I $Message" }
function Log-Error { param($Message) Add-Content -LiteralPath $env:T_OUT -Value "E $Message" }
function New-Item {
    [CmdletBinding()] param([string]$Path, [switch]$Force)
    if ($Path -notlike 'HKLM:\SOFTWARE\__OverlayTest\*') { throw "SAFETY: New-Item on $Path" }
    Add-Content -LiteralPath $env:T_OUT -Value "NEWKEY $Path"
}
function Set-ItemProperty {
    [CmdletBinding()] param([string]$Path, [string]$LiteralPath, [string]$Name, $Value, [string]$Type)
    $p = if ($LiteralPath) { $LiteralPath } else { $Path }
    if ($p -notlike 'HKLM:\SOFTWARE\__OverlayTest\*') { throw "SAFETY: Set-ItemProperty on $p" }
    if ($Name -eq $env:T_FAIL_SET) { Write-Error -Message "Requested registry access is not allowed (simulated for $Name)" -Category PermissionDenied; return }
    Add-Content -LiteralPath $env:T_OUT -Value "SET $p|$Name"
}
'@
$regScript = Join-Path $work 'registry-blocks.ps1'
$regText = $regHeader + "`r`n" +
    (Get-SrcBlock -File 'Install-AutopilotOverlay.ps1' -Start '# Create Active Setup entry' -End '# Create cleanup script') + "`r`n" +
    (Get-SrcBlock -File 'Install-AutopilotOverlay.ps1' -Start '# Version marker' -End 'Log-Info "Installation finished"') +
    "`r`nLog-Info 'Installation finished'`r`nexit 0`r`n"
[IO.File]::WriteAllText($regScript, $regText)
$hostExe = (Get-Process -Id $PID).Path
foreach ($case in @(@('', 0), @('StubPath', 1), @('IsInstalled', 1))) {
    $env:T_FAIL_SET = $case[0]
    $env:T_OUT = Join-Path $work "registry-calls-$($case[0]).txt"
    Set-Content -LiteralPath $env:T_OUT -Value ''
    & $hostExe -NoProfile -NonInteractive -ExecutionPolicy Bypass -File $regScript *> $null
    $code = $LASTEXITCODE
    $calls = Get-Content -LiteralPath $env:T_OUT -Raw
    $markerSet = $calls -match [regex]::Escape('HKLM:\SOFTWARE\__OverlayTest\Marker')
    if ($case[0]) {
        Assert-Test "Active Setup value $($case[0]) fails: exit 1, error logged, no marker" ($code -eq 1 -and $calls -match 'E Error creating Active Setup entry' -and -not $markerSet -and $calls -notmatch 'Installation finished') $calls
    } else {
        Assert-Test 'Active Setup and marker blocks: all values written, exit 0' ($code -eq 0 -and @($calls -split "`r?`n" | Where-Object { $_ -like 'SET *' }).Count -eq 6 -and $markerSet -and $calls -match 'Installation finished') $calls
    }
}
$env:T_FAIL_SET = ''

Remove-Item -LiteralPath (Join-Path $work 'existing') -Recurse -Force -ErrorAction SilentlyContinue
Write-TestSummary 't5-installer-parts'
