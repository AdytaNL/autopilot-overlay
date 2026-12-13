<#
.SYNOPSIS
    Installer for AutopilotOverlay.
    Runs in SYSTEM context as an Intune Win32 app during Autopilot device preparation.

.NOTES
    Detection : HKLM\SOFTWARE\AutopilotOverlay - Version (string) equals $MarkerVersion
#>

# -----------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------
$MarkerVersion      = '1.0'
$MarkerPath         = 'HKLM:\SOFTWARE\AutopilotOverlay'
$DestinationFolder  = 'C:\ProgramData\AutopilotOverlay'
$TaskNameCleanup    = 'AutopilotOverlayCleanup'
$TaskNameWatchdog   = 'AutopilotOverlayWatchdog'
# Delay after startup before the watchdog runs, so the network can come up (ISO 8601, BootTrigger.Delay)
$WatchdogStartDelay = 'PT2M'
$ActiveSetupKeyName = '{AutopilotOverlay}'
$ActiveSetupPath    = "HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\$ActiveSetupKeyName"
$DefaultHivePath    = 'C:\Users\Default\NTUSER.DAT'
$TempHiveMount      = 'HKLM\TempDefaultUser'

$FilesToCopy = @(
    'AutopilotOverlay.ps1'
    'AutopilotOverlayLauncher.vbs'
    'overlay.ini'
    'OverlayState.ps1'
    'AutopilotOverlayWatchdog.ps1'
)

# Files in an existing folder that are kept: the state of an earlier run. Only real files (no links)
# owned by SYSTEM or Administrators; everything else in the folder is removed, the scripts as well.
$KeepFilePattern  = '^(state\.json|state\.corrupt-[0-9-]+\.json|installed\.flag|completed\.flag)$'
$TrustedOwnerSids = @('S-1-5-18', 'S-1-5-32-544')

$DestinationLauncher = Join-Path $DestinationFolder 'AutopilotOverlayLauncher.vbs'
$CleanupScript       = Join-Path $DestinationFolder 'AutopilotOverlayCleanup.ps1'
$WatchdogScript      = Join-Path $DestinationFolder 'AutopilotOverlayWatchdog.ps1'
$InstalledFlagPath   = Join-Path $DestinationFolder 'installed.flag'
$StateFilePath       = Join-Path $DestinationFolder 'state.json'

# -----------------------------------------------------------------------
# Logging (writes to the Intune Management Extension log folder)
# -----------------------------------------------------------------------
$FixedLogName = 'AutopilotOverlayInstall'

function Test-IsSystemContext {
    try {
        $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
        return $identity.IsSystem
    } catch {
        return $false
    }
}

$IsSystem = Test-IsSystemContext

function Test-IsInteractiveSession {
    try {
        return (
            -not $IsSystem -and
            [Environment]::UserInteractive -and
            -not [Console]::IsOutputRedirected
        )
    } catch {
        return $false
    }
}

$IsInteractiveSession = Test-IsInteractiveSession

$ScriptName = if ($PSCommandPath) {
    [System.IO.Path]::GetFileNameWithoutExtension($PSCommandPath)
} elseif ($MyInvocation.ScriptName) {
    [System.IO.Path]::GetFileNameWithoutExtension($MyInvocation.ScriptName)
} else {
    'UnknownScript'
}

$GuidLikePattern          = '^(?:[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[0-9a-fA-F]{32})(?:_.+)?$'
$AllZeroGuidPrefixPattern = '^00000000-0000-0000-0000-000000000000_.+$'
$NumericIdPattern         = '^\d+$'

$IsGeneratedName = ($ScriptName -match $GuidLikePattern) -or
                   ($ScriptName -match $AllZeroGuidPrefixPattern) -or
                   ($ScriptName -match $NumericIdPattern)

$BadNames = @('detect','remediate','detection','remediation','install','uninstall','script')
if ($IsGeneratedName -or $ScriptName -eq 'UnknownScript' -or $ScriptName.ToLowerInvariant() -in $BadNames) {
    $ScriptName = $FixedLogName
}

if ($IsSystem -or [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $LogDir = Join-Path $env:ProgramData 'Microsoft\IntuneManagementExtension\Logs'
} else {
    $LogDir = Join-Path $env:LOCALAPPDATA 'Microsoft\IntuneManagementExtension\Logs'
}

if (-not (Test-Path -LiteralPath $LogDir)) {
    New-Item -Path $LogDir -ItemType Directory -Force | Out-Null
}

$LogFile = Join-Path $LogDir "$ScriptName.log"

function Write-Log {
    param(
        [Parameter(Mandatory)][ValidateSet('INFO','WARNING','ERROR')][string]$Level,
        [Parameter(Mandatory)][string]$Message
    )
    $Timestamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $Context = if ($IsSystem) { 'SYSTEM' } else { $env:USERNAME }
    $Line = "$Timestamp [$Level] [$Context] $Message"
    $Line | Out-File -FilePath $LogFile -Append -Encoding utf8
    if ($IsInteractiveSession) {
        switch ($Level) {
            'INFO'    { Write-Host $Line }
            'WARNING' { Write-Host $Line -ForegroundColor Yellow }
            'ERROR'   { Write-Host $Line -ForegroundColor Red }
        }
    }
}
function Log-Info    { param([string]$Message) Write-Log -Level 'INFO'    -Message $Message }
function Log-Warning { param([string]$Message) Write-Log -Level 'WARNING' -Message $Message }
function Log-Error   { param([string]$Message) Write-Log -Level 'ERROR'   -Message $Message }

# -----------------------------------------------------------------------
# 64-bit enforcement
# -----------------------------------------------------------------------
function Ensure-64Bit {
    if ($env:PROCESSOR_ARCHITEW6432) {
        Log-Info "Detected 32-bit PowerShell on 64-bit OS - restarting in 64-bit host."
        $argList = @('-NoProfile', '-NonInteractive', '-NoLogo', '-ExecutionPolicy', 'Bypass', '-File', $PSCommandPath)
        try {
            # Direct call: waits for this process only, not for anything it starts.
            & "$env:WINDIR\SysNative\WindowsPowerShell\v1.0\PowerShell.exe" @argList
            exit $LASTEXITCODE
        } catch {
            Log-Error "Failed to restart in 64-bit PowerShell: $($_.Exception.Message)"
            exit 1
        }
    }
}

# -----------------------------------------------------------------------
# Helper functions
# -----------------------------------------------------------------------
# Inheritance off; SYSTEM and Administrators full control, Users read and execute;
# owner Administrators. SIDs, because the account names differ per Windows language.
# Same pattern as Set-InstallDirAcl in trigger-whfb.
function Set-InstallDirAcl {
    param([string]$Path)
    $acl     = New-Object System.Security.AccessControl.DirectorySecurity
    $inherit = [System.Security.AccessControl.InheritanceFlags]'ContainerInherit, ObjectInherit'
    $acl.SetAccessRuleProtection($true, $false)
    foreach ($rule in @(@('S-1-5-18', 'FullControl'), @('S-1-5-32-544', 'FullControl'), @('S-1-5-32-545', 'ReadAndExecute'))) {
        $sid = New-Object System.Security.Principal.SecurityIdentifier($rule[0])
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, $rule[1], $inherit, 'None', 'Allow')))
    }
    $acl.SetOwner((New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')))
    Set-Acl -LiteralPath $Path -AclObject $acl -ErrorAction Stop
}

# Removes a file or folder without following links: a junction or symbolic link is removed itself,
# never what it points to (Remove-Item -Recurse in Windows PowerShell 5.1 can follow a link).
function Remove-ItemNoFollow {
    param([System.IO.FileSystemInfo]$Item)
    if ($Item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
        $Item.Delete()
        return
    }
    if ($Item -is [System.IO.DirectoryInfo]) {
        foreach ($child in $Item.GetFileSystemInfos()) { Remove-ItemNoFollow -Item $child }
    } else {
        $Item.Attributes = [System.IO.FileAttributes]::Normal
    }
    $Item.Delete()
}

function Clear-InstallDir {
    param([string]$Path)
    foreach ($item in (Get-Item -LiteralPath $Path -Force).GetFileSystemInfos()) {
        $keep = $false
        if ($item -is [System.IO.FileInfo] -and -not ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -and $item.Name -match $KeepFilePattern) {
            $owner = (Get-Acl -LiteralPath $item.FullName).GetOwner([System.Security.Principal.SecurityIdentifier]).Value
            $keep  = $owner -in $TrustedOwnerSids
        }
        if ($keep) {
            Log-Info "Kept from an earlier run: $($item.Name)"
            continue
        }
        Remove-ItemNoFollow -Item $item
        Log-Info "Removed from the existing folder: $($item.Name)"
    }
}

# -----------------------------------------------------------------------
# Start
# -----------------------------------------------------------------------
Ensure-64Bit

Log-Info "Installer started (version $MarkerVersion)"

if (-not $IsSystem) {
    Log-Info "Running in user context - installation is done by SYSTEM, exiting."
    exit 0
}

# -----------------------------------------------------------------------
# Folder: create, or clean an existing one; then the protected permissions
# -----------------------------------------------------------------------
try {
    $existing = Get-Item -LiteralPath $DestinationFolder -Force -ErrorAction SilentlyContinue
    if ($existing -and ($existing.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
        $existing.Delete()
        Log-Warning "$DestinationFolder was a link - link removed"
        $existing = $null
    }
    if (-not $existing) {
        New-Item -ItemType Directory -Path $DestinationFolder -Force -ErrorAction Stop | Out-Null
        Log-Info "Folder created: $DestinationFolder"
    } else {
        Log-Info "Folder already exists: $DestinationFolder"
    }
    # Permissions first, so nobody else can add files while the folder is cleaned
    Set-InstallDirAcl -Path $DestinationFolder
    Log-Info "Protected permissions set on $DestinationFolder (SYSTEM and Administrators full control, Users read)"
    Clear-InstallDir -Path $DestinationFolder
} catch {
    Log-Error "Error preparing the overlay folder: $($_.Exception.Message)"
    exit 1
}

# -----------------------------------------------------------------------
# Default user hive - keep the Start menu from opening at the first sign-in
# -----------------------------------------------------------------------
$null = reg.exe load $TempHiveMount $DefaultHivePath 2>&1
if ($LASTEXITCODE -ne 0) {
    Log-Warning "reg load of the default user hive failed (exit code $LASTEXITCODE) - StartShownOnUpgrade not set"
} else {
    $null = reg.exe add "$TempHiveMount\Software\Microsoft\Windows\CurrentVersion\Explorer\Advanced" /v StartShownOnUpgrade /t REG_DWORD /d 1 /f 2>&1
    if ($LASTEXITCODE -eq 0) {
        Log-Info "StartShownOnUpgrade set in default user hive"
    } else {
        Log-Warning "Setting StartShownOnUpgrade failed (exit code $LASTEXITCODE)"
    }
    $null = reg.exe unload $TempHiveMount 2>&1
    if ($LASTEXITCODE -ne 0) {
        Log-Warning "reg unload $TempHiveMount failed (exit code $LASTEXITCODE) - the default user hive stays loaded until the restart"
    }
}

# -----------------------------------------------------------------------
# Copy files
# -----------------------------------------------------------------------
foreach ($fileName in $FilesToCopy) {
    $src = Join-Path $PSScriptRoot $fileName
    $dst = Join-Path $DestinationFolder $fileName
    if (-not (Test-Path -LiteralPath $src)) {
        if ($fileName -eq 'overlay.ini') {
            Log-Warning "overlay.ini not found in source folder - overlay runs without organization-specific checks"
            continue
        }
        Log-Error "Required file not found in source folder: $fileName"
        exit 1
    }
    try {
        Copy-Item -LiteralPath $src -Destination $dst -Force -ErrorAction Stop
        Log-Info "Copied: $fileName"
    } catch {
        Log-Error "Error copying $fileName`: $($_.Exception.Message)"
        exit 1
    }
}

# -----------------------------------------------------------------------
# Create Active Setup entry
# -----------------------------------------------------------------------
try {
    New-Item -Path $ActiveSetupPath -Force -ErrorAction Stop | Out-Null
    Set-ItemProperty -LiteralPath $ActiveSetupPath -Name '(Default)'   -Value 'AutopilotOverlay' -Type String -ErrorAction Stop
    Set-ItemProperty -LiteralPath $ActiveSetupPath -Name 'StubPath'    -Value "wscript.exe `"$DestinationLauncher`"" -Type String -ErrorAction Stop
    Set-ItemProperty -LiteralPath $ActiveSetupPath -Name 'Version'     -Value '1' -Type String -ErrorAction Stop
    Set-ItemProperty -LiteralPath $ActiveSetupPath -Name 'IsInstalled' -Value 1 -Type DWord -ErrorAction Stop
    Log-Info "Active Setup entry created: $ActiveSetupKeyName"
} catch {
    Log-Error "Error creating Active Setup entry: $($_.Exception.Message)"
    exit 1
}

# -----------------------------------------------------------------------
# Create cleanup script (state.json first, completed.flag as fallback)
# -----------------------------------------------------------------------
try {
    $CleanupContent = @'
# AutopilotOverlayCleanup.ps1 - generated by Install-AutopilotOverlay.ps1
# Runs as SYSTEM at every startup until the cleanup has been done.

$LogFile           = 'C:\ProgramData\Microsoft\IntuneManagementExtension\Logs\AutopilotOverlayCleanup.log'
$DestinationFolder = 'C:\ProgramData\AutopilotOverlay'
$StateFilePath     = Join-Path $DestinationFolder 'state.json'
$CompletedFlagPath = Join-Path $DestinationFolder 'completed.flag'
$IniFilePath       = Join-Path $DestinationFolder 'overlay.ini'
$ActiveSetupPath   = 'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{AutopilotOverlay}'
$TaskNameCleanup   = 'AutopilotOverlayCleanup'
$TaskNameWatchdog  = 'AutopilotOverlayWatchdog'
# Kept while a webhook is open: the watchdog needs them, and this script runs again
$WatchdogFiles     = @('AutopilotOverlayWatchdog.ps1', 'OverlayState.ps1', 'overlay.ini', 'AutopilotOverlayCleanup.ps1')
# Webhook section in overlay.ini -> field in state.json that records a successful call
$WebhookFields     = [ordered]@{ Webhook = 'webhookSentUtc'; StagingWebhook = 'stagingClearedUtc' }

function Write-CleanupLog {
    param([string]$Message, [string]$Level = 'INFO')
    $ts = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    "$ts [$Level] [SYSTEM] $Message" | Out-File -FilePath $LogFile -Append -Encoding utf8
}

function Remove-OverlayFiles {
    param([string[]]$Keep)
    Get-ChildItem -LiteralPath $DestinationFolder -Force -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -notmatch '^state' -and $_.Name -notin (@('installed.flag', 'completed.flag') + $Keep) } |
        Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
}

Write-CleanupLog "Cleanup started"

# Determine the cleanup trigger - state.json first, completed.flag as fallback
$cleanupReason = $null
$state         = $null

if (Test-Path -LiteralPath $StateFilePath) {
    try {
        $raw   = Get-Content -LiteralPath $StateFilePath -Raw -ErrorAction Stop
        $state = $raw | ConvertFrom-Json -ErrorAction Stop

        if (-not [string]::IsNullOrWhiteSpace($state.completedUtc)) {
            $cleanupReason = 'NormalCompletion'
            Write-CleanupLog "Cleanup based on state completedUtc ($($state.completedUtc))"
        } elseif (-not [string]::IsNullOrWhiteSpace($state.recoveredUtc)) {
            $cleanupReason = 'RecoveryCompletion'
            Write-CleanupLog "Cleanup based on state recoveredUtc ($($state.recoveredUtc))"
        }
    } catch {
        Write-CleanupLog "state.json could not be read: $($_.Exception.Message)" 'WARNING'
    }
}

if ($null -eq $cleanupReason -and (Test-Path -LiteralPath $CompletedFlagPath)) {
    $cleanupReason = 'FlagCompletion'
    Write-CleanupLog "Cleanup based on completed.flag"
}

if ($null -eq $cleanupReason) {
    Write-CleanupLog "No cleanup trigger found - no action"
    exit 0
}

# Remove Active Setup - the overlay must not start again
if (Test-Path -LiteralPath $ActiveSetupPath) {
    Remove-Item -LiteralPath $ActiveSetupPath -Recurse -Force -ErrorAction SilentlyContinue
    Write-CleanupLog "Active Setup key {AutopilotOverlay} removed"
} else {
    Write-CleanupLog "Active Setup key not present - no action"
}

# Open webhooks: same rule as the watchdog - a URL in overlay.ini and an empty field in state.json.
# When the watchdog gave up (watchdogGaveUpUtc), nothing counts as open any more.
$openWebhooks = @()
if ($state -and -not [string]::IsNullOrWhiteSpace($state.watchdogGaveUpUtc)) {
    Write-CleanupLog "The watchdog gave up at $($state.watchdogGaveUpUtc) - open webhooks are no longer waited for" 'WARNING'
} elseif ($state -and (Test-Path -LiteralPath $IniFilePath)) {
    $urls    = @{}
    $section = ''
    foreach ($line in Get-Content -LiteralPath $IniFilePath -Encoding UTF8 -ErrorAction SilentlyContinue) {
        $line = $line.Trim()
        if ($line -match '^\[(.+)\]$') { $section = $Matches[1] }
        elseif ($line -match '^([^=;#]+)=(.*)$' -and $Matches[1].Trim() -eq 'Url') { $urls[$section] = $Matches[2].Trim() }
    }
    foreach ($name in $WebhookFields.Keys) {
        $url = $urls[$name]
        if (-not [string]::IsNullOrWhiteSpace($url) -and $url -ne 'PASTE_WEBHOOK_URL_HERE' -and
            [string]::IsNullOrWhiteSpace($state.($WebhookFields[$name]))) {
            $openWebhooks += $name
        }
    }
}

if ($openWebhooks.Count -gt 0) {
    Remove-OverlayFiles -Keep $WatchdogFiles
    Write-CleanupLog "Webhook still open: $($openWebhooks -join ', ') - the watchdog task, its files and this task stay; the cleanup runs again at the next startup"
    exit 0
}

# Remove watchdog task
Unregister-ScheduledTask -TaskName $TaskNameWatchdog -Confirm:$false -ErrorAction SilentlyContinue
Write-CleanupLog "Watchdog task removed (if present)"

# Remove files - keep the state files for later investigation and for trigger-whfb
Start-Sleep -Seconds 2
Remove-OverlayFiles -Keep @()
Write-CleanupLog "Overlay folder cleaned ($cleanupReason)"

# Remove the cleanup task last
Unregister-ScheduledTask -TaskName $TaskNameCleanup -Confirm:$false -ErrorAction SilentlyContinue
Write-CleanupLog "Cleanup finished ($cleanupReason)"
'@
    Set-Content -LiteralPath $CleanupScript -Value $CleanupContent -Encoding UTF8 -ErrorAction Stop
    Log-Info "Cleanup script created: $CleanupScript"
} catch {
    Log-Error "Error creating cleanup script: $($_.Exception.Message)"
    exit 1
}

# -----------------------------------------------------------------------
# Register cleanup task
# -----------------------------------------------------------------------
try {
    $ActionCleanup = New-ScheduledTaskAction `
        -Execute  'powershell.exe' `
        -Argument "-ExecutionPolicy Bypass -NonInteractive -WindowStyle Hidden -File `"$CleanupScript`""

    $TriggerCleanup  = New-ScheduledTaskTrigger -AtStartup
    $SettingsCleanup = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
    $PrincipalCleanup = New-ScheduledTaskPrincipal `
        -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

    Register-ScheduledTask `
        -TaskName $TaskNameCleanup -Action $ActionCleanup `
        -Trigger $TriggerCleanup -Settings $SettingsCleanup `
        -Principal $PrincipalCleanup -Force -ErrorAction Stop | Out-Null

    Log-Info "Scheduled task '$TaskNameCleanup' registered"
} catch {
    Log-Error "Error registering cleanup task: $($_.Exception.Message)"
    exit 1
}

# -----------------------------------------------------------------------
# Register watchdog task - with a delay after startup (BootTrigger.Delay), and the script itself
# waits a few minutes more for the network before it calls a webhook
# -----------------------------------------------------------------------
try {
    $ActionWatchdog = New-ScheduledTaskAction `
        -Execute  'powershell.exe' `
        -Argument "-ExecutionPolicy Bypass -NonInteractive -WindowStyle Hidden -File `"$WatchdogScript`""

    $TriggerWatchdog       = New-ScheduledTaskTrigger -AtStartup
    $TriggerWatchdog.Delay = $WatchdogStartDelay
    $SettingsWatchdog = New-ScheduledTaskSettingsSet `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
        -ExecutionTimeLimit (New-TimeSpan -Minutes 10)
    $PrincipalWatchdog = New-ScheduledTaskPrincipal `
        -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest

    Register-ScheduledTask `
        -TaskName $TaskNameWatchdog -Action $ActionWatchdog `
        -Trigger $TriggerWatchdog -Settings $SettingsWatchdog `
        -Principal $PrincipalWatchdog -Force -ErrorAction Stop | Out-Null

    Log-Info "Scheduled task '$TaskNameWatchdog' registered (delay $WatchdogStartDelay after startup)"
} catch {
    Log-Error "Error registering watchdog task: $($_.Exception.Message)"
    exit 1
}

# -----------------------------------------------------------------------
# Create installed.flag (the watchdog only acts once it exists)
# -----------------------------------------------------------------------
try {
    New-Item -ItemType File -Path $InstalledFlagPath -Force -ErrorAction Stop | Out-Null
    Log-Info "installed.flag created"
} catch {
    Log-Error "Could not create installed.flag: $($_.Exception.Message)"
    exit 1
}

# -----------------------------------------------------------------------
# state.json - created on a new device, kept from an earlier run. Write-StateFile and
# Set-StateFileUserWrite (OverlayState.ps1) give Users write permission on the file only.
# -----------------------------------------------------------------------
. (Join-Path $DestinationFolder 'OverlayState.ps1')
if (Test-Path -LiteralPath $StateFilePath) {
    Log-Info "state.json kept from an earlier run"
    try {
        Set-StateFileUserWrite
    } catch {
        Log-Error "Could not set write permission for Users on state.json: $($_.Exception.Message)"
        exit 1
    }
} else {
    $initialState = Get-OverlayStateDefault
    $initialState.installedUtc = Format-UtcNow
    if (-not (Write-StateFile -State ([pscustomobject]$initialState))) {
        Log-Error "Could not write state.json"
        exit 1
    }
    Log-Info "state.json initialised with installedUtc $($initialState.installedUtc)"
}

# -----------------------------------------------------------------------
# Version marker - Intune detects the app on Version (string)
# -----------------------------------------------------------------------
try {
    New-Item -Path $MarkerPath -Force -ErrorAction Stop | Out-Null
    Set-ItemProperty -Path $MarkerPath -Name 'Installed' -Value 1              -Type DWord  -ErrorAction Stop
    Set-ItemProperty -Path $MarkerPath -Name 'Version'   -Value $MarkerVersion -Type String -ErrorAction Stop
    Log-Info "Marker set at $MarkerPath (Version $MarkerVersion)"
} catch {
    Log-Error "Marker could not be set: $($_.Exception.Message)"
    exit 1
}

Log-Info "Installation finished"
exit 0
