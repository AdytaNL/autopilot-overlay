# t2: the checks of AutopilotOverlay.ps1 with mocks (no real registry reads), and OverlayState.ps1
# against a state.json in the work folder.
param([string]$WorkDir)
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$work = New-TestWorkDir -WorkDir $WorkDir -Name 't2'

$script:Logs = [System.Collections.Generic.List[string]]::new()
function Log-Info    { param($Message) $script:Logs.Add("I $Message") }
function Log-Warning { param($Message) $script:Logs.Add("W $Message") }
function Log-Error   { param($Message) $script:Logs.Add("E $Message") }
foreach ($f in Get-SrcFunction -File 'AutopilotOverlay.ps1' -Name 'Test-RegistryCheck', 'Test-FileCheck', 'Test-ServiceCheck', 'Test-VpnCheck', 'Test-AppxCheck', 'Test-AllChecks') {
    . ([scriptblock]::Create($f))
}

# ---------------- Mocks ----------------
$script:FakeReg = @{
    'HKLM:\SOFTWARE\Acme\Scripts'    = @{ Office365 = 1; StrOne = '1'; Six = 6; Zero = 0 }
    'HKLM:\SOFTWARE\TriggerWHfB'     = @{ Installed = 1; Version = '1.3' }
    'HKCU:\SOFTWARE\Acme\UserScripts' = @{ Done = 1 }
    'HKLM:\SOFTWARE\Microsoft\Policies\PassportForWork\11111111-2222-3333-4444-555555555555\Device\Policies' = @{ DisablePostLogonProvisioning = 1 }
}
$script:RegCalls = [System.Collections.Generic.List[string]]::new()
function Get-ItemProperty {
    param([string]$LiteralPath, [string]$Path, $Name, $ErrorAction)
    $script:RegCalls.Add($(if ($LiteralPath) { "LiteralPath=$LiteralPath" } else { "Path=$Path" }))
    if ($script:FakeReg.ContainsKey($LiteralPath) -and $script:FakeReg[$LiteralPath].ContainsKey($Name)) {
        return [pscustomobject]@{ $Name = $script:FakeReg[$LiteralPath][$Name] }
    }
    return $null
}
function Get-Service { param($Name, $ErrorAction) if ($Name -in 'SenseSvc') { [pscustomobject]@{ Name = $Name } } }
function Get-VpnConnection { param($Name, [switch]$AllUserConnection, $ErrorAction) if ($AllUserConnection -and $Name -eq 'Corp VPN') { [pscustomobject]@{ Name = $Name } } }
function Get-AppxPackage { param($Name, $ErrorAction) if ($Name -eq 'Microsoft.AzureVpn') { [pscustomobject]@{ Name = $Name } } }
function Test-Path { param($LiteralPath, $Path) $LiteralPath -eq 'C:\Program Files\Google\Chrome\Application\chrome.exe' }

$cases = [ordered]@{
    'reg default=1 DWORD'                 = @('registry:HKLM\SOFTWARE\Acme\Scripts\Office365', $true)
    'reg TriggerWHfB marker Installed|1'  = @('registry:HKLM\SOFTWARE\TriggerWHfB\Installed|1', $true)
    'reg REG_SZ "1" vs default'           = @('registry:HKLM\SOFTWARE\Acme\Scripts\StrOne', $true)
    'reg |6'                              = @('registry:HKLM\SOFTWARE\Acme\Scripts\Six|6', $true)
    'reg value 0 |0'                      = @('registry:HKLM\SOFTWARE\Acme\Scripts\Zero|0', $true)
    'reg |abc vs int'                     = @('registry:HKLM\SOFTWARE\Acme\Scripts\Six|abc', $false)
    'reg HKLM:\ form'                     = @('registry:HKLM:\SOFTWARE\Acme\Scripts\Office365', $true)
    'reg HKEY_LOCAL_MACHINE\ form'        = @('registry:HKEY_LOCAL_MACHINE\SOFTWARE\Acme\Scripts\Office365', $true)
    'reg hklm\ lower case'                = @('registry:hklm\SOFTWARE\Acme\Scripts\Office365', $true)
    'reg HKCU\ form'                      = @('registry:HKCU\SOFTWARE\Acme\UserScripts\Done', $true)
    'reg HKCU:\ form'                     = @('registry:HKCU:\SOFTWARE\Acme\UserScripts\Done', $true)
    'reg HKEY_CURRENT_USER\ form'         = @('registry:HKEY_CURRENT_USER\SOFTWARE\Acme\UserScripts\Done', $true)
    'reg unknown hive HKCR'               = @('registry:HKCR\SOFTWARE\Acme\Scripts\Office365', $false)
    'reg no value name'                   = @('registry:HKLM\SOFTWARE', $false)
    'reg wildcard chars in path'          = @('registry:HKLM\SOFTWARE\Acme\Scr[i]pts\Office365', $false)
    'reg placeholder'                     = @('registry:HKLM\SOFTWARE\<YourCompany>\Scripts\<AppName>', $false)
    'reg WHfB resolved'                   = @('registry:HKLM\SOFTWARE\Microsoft\Policies\PassportForWork\11111111-2222-3333-4444-555555555555\Device\Policies\DisablePostLogonProvisioning|1', $true)
    'file exists'                         = @('file:C:\Program Files\Google\Chrome\Application\chrome.exe', $true)
    'service one of'                      = @('service:<ServiceName1>, SenseSvc', $true)
    'service placeholder'                 = @('service:<ServiceName1>,<ServiceName2>', $false)
    'vpn all-user'                        = @('vpn:Corp VPN', $true)
    'appx'                                = @('appx:Microsoft.AzureVpn', $true)
    'type upper-case'                     = @('REGISTRY:HKLM\SOFTWARE\Acme\Scripts\Office365', $true)
    'unknown type = waiting'              = @('msi:{1234}', $false)
    'no colon = waiting'                  = @('Office365', $false)
    'empty definition = waiting'          = @('', $false)
    'colon at end = waiting'              = @('registry:', $false)
}
foreach ($k in $cases.Keys) {
    $Checks = @{ $k = $cases[$k][0] }
    $script:Logs.Clear()
    $r = Test-AllChecks
    Assert-Test "check $k -> $($cases[$k][1])" ($r -eq $cases[$k][1]) "got $r; log: $($script:Logs -join ' | ')"
}
$Checks = @{ U = 'msi:{1234}' }; $script:Logs.Clear(); $null = Test-AllChecks
Assert-Test 'unknown type: clear log line' (@($script:Logs | Where-Object { $_ -like "W Unknown check type 'msi' for 'U' - counts as waiting*" }).Count -eq 1) ($script:Logs -join ' | ')
$Checks = @{ B = 'nonsense' }; $script:Logs.Clear(); $null = Test-AllChecks
Assert-Test 'invalid definition: clear log line' (@($script:Logs | Where-Object { $_ -like "W Invalid check definition 'B=nonsense'*counts as waiting" }).Count -eq 1) ($script:Logs -join ' | ')
Assert-Test 'invalid check listed under Still waiting' (@($script:Logs | Where-Object { $_ -eq 'I Still waiting for (1): B' }).Count -eq 1) ($script:Logs -join ' | ')
$Checks = @{ A = 'registry:HKLM\SOFTWARE\Acme\Scripts\Office365'; B = 'msi:{1}' }
Assert-Test 'one valid green + one unknown = not all green' ((Test-AllChecks) -eq $false)
$script:RegCalls.Clear(); $Checks = @{ A = 'registry:HKLM\SOFTWARE\Acme\Scripts\Office365' }; $null = Test-AllChecks
Assert-Test 'registry check reads with -LiteralPath' ($script:RegCalls[0] -eq 'LiteralPath=HKLM:\SOFTWARE\Acme\Scripts') ($script:RegCalls -join ', ')
$Checks = @{}
Assert-Test 'no checks = green' ((Test-AllChecks) -eq $true)

# ---------------- OverlayState ----------------
Remove-Item function:Test-Path, function:Get-ItemProperty
. (Join-Path $SrcDir 'OverlayState.ps1')
$OverlayRoot = $work; $StateFilePath = Join-Path $work 'state.json'; $InstalledFlagPath = Join-Path $work 'installed.flag'
$usersSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
function Test-UsersWrite {
    @((Get-Acl -LiteralPath $StateFilePath).GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Where-Object {
        $_.IdentityReference -eq $usersSid -and ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Write) -eq [System.Security.AccessControl.FileSystemRights]::Write
    }).Count -gt 0
}

$s = Get-OverlayState
Assert-Test 'missing state.json created' (Test-Path -LiteralPath $StateFilePath)
Assert-Test 'Write-StateFile gives Users write on a new state.json' (Test-UsersWrite)
$null = Update-OverlayState -Updates @{ completedUtc = '2026-01-01T10:00:00Z' }
$null = Update-OverlayState -Updates @{ completedUtc = '2030-01-01T10:00:00Z'; bogus = 1; webhookSource = 'evil' }
# PowerShell 7 turns the ISO date into a DateTime, so compare on the year only
$v = Read-StateValue -Name 'completedUtc'
Assert-Test 'completedUtc not overwritten' ($v -match '2026' -and $v -notmatch '2030') $v
Assert-Test 'Read-StateValue reads from disk' (-not [string]::IsNullOrWhiteSpace((Read-StateValue -Name 'completedUtc')))

[IO.File]::WriteAllText($StateFilePath, '{"installedUtc":"2026-01-01T10:00:00Z","completedUtc":"","recoveredUtc":"  "}')
$null = Update-OverlayState -Updates @{ completedUtc = '2026-01-02T00:00:00Z'; recoveredUtc = '2026-01-03T00:00:00Z' }
Assert-Test 'empty-string completedUtc counts as not set (IsNullOrWhiteSpace)' (-not [string]::IsNullOrWhiteSpace((Read-StateValue -Name 'completedUtc')))
Assert-Test 'whitespace recoveredUtc counts as not set (IsNullOrWhiteSpace)' (-not [string]::IsNullOrWhiteSpace((Read-StateValue -Name 'recoveredUtc')))

Set-Content -LiteralPath $StateFilePath -Value ''
New-Item -ItemType File -Path $InstalledFlagPath -Force | Out-Null
$s = Get-OverlayState
Assert-Test 'empty file: rebuilt, lastError set' ($s.lastError -eq 'state.json was empty when read')
Assert-Test 'empty file: renamed to state.corrupt-*' (@(Get-ChildItem -LiteralPath $work -Filter 'state.corrupt-*.json').Count -ge 1)
Assert-Test 'rebuilt state.json has Users write again' (Test-UsersWrite)

(Get-Item -LiteralPath $StateFilePath).IsReadOnly = $true
$ok = Write-StateFile -State ([pscustomobject]@{ completedUtc = 'x' })
Assert-Test 'Write-StateFile returns false when the file cannot be written' ($ok -eq $false)
(Get-Item -LiteralPath $StateFilePath).IsReadOnly = $false

$corruptBefore = @(Get-ChildItem -LiteralPath $work -Filter 'state.corrupt-*.json').Count
# A read error (locked file) throws instead of ending the script; the file is left as it is
$lock = [IO.File]::Open($StateFilePath, 'Open', 'ReadWrite', 'None')
$threw = $false; try { $null = Get-OverlayState } catch { $threw = $true; $msg = "$_" }
$uThrew = $false; try { $null = Update-OverlayState -Updates @{ lastError = 'x' } } catch { $uThrew = $true }
$lock.Dispose()
Assert-Test 'locked state.json: Get-OverlayState throws, script keeps running' ($threw -and $msg -like 'Could not read state.json*') $msg
Assert-Test 'locked state.json: Update-OverlayState throws, nothing written' ($uThrew -and (Read-StateValue -Name 'lastError') -ne 'x')
Assert-Test 'locked state.json: not renamed to state.corrupt-*' (@(Get-ChildItem -LiteralPath $work -Filter 'state.corrupt-*.json').Count -eq $corruptBefore)
$null = Update-OverlayState -Updates @{ watchdogGaveUpUtc = '2026-01-05T00:00:00Z' }
Assert-Test 'watchdogGaveUpUtc is a known field' ((Read-StateValue -Name 'watchdogGaveUpUtc') -match '2026')

Write-TestSummary 't2-checks-state'
