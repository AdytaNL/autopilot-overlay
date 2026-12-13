<#
.SYNOPSIS
    Removes the AutopilotOverlay scheduled tasks, Active Setup entry, files and, last, the marker.
    When something cannot be removed, keeps the marker and exits with 1.
    Runs in SYSTEM context as the Intune Win32 app uninstall command.
    Keeps state.json and completed.flag: trigger-whfb reads them to know that the overlay
    has finished (completedUtc / recoveredUtc, completed.flag as fallback).
#>

# -----------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------
$DestinationFolder = 'C:\ProgramData\AutopilotOverlay'
$KeepFiles         = @('state.json', 'completed.flag')
$ActiveSetupPath   = 'HKLM:\SOFTWARE\Microsoft\Active Setup\Installed Components\{AutopilotOverlay}'
$MarkerPath        = 'HKLM:\SOFTWARE\AutopilotOverlay'

# -----------------------------------------------------------------------
# Logging (writes to the Intune Management Extension log folder)
# -----------------------------------------------------------------------
$FixedLogName = 'AutopilotOverlayUninstall'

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
# Same function as in Install-AutopilotOverlay.ps1 (a test checks that both copies are equal)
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

Ensure-64Bit

# -----------------------------------------------------------------------

Log-Info "Uninstaller started"

# The marker key goes last and only when everything else is gone: as long as it stays, Intune
# still detects the app, so a failed uninstall is not reported as done.
$ok = $true

foreach ($taskName in 'AutopilotOverlayCleanup', 'AutopilotOverlayWatchdog') {
    try {
        if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
            Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction Stop
            Log-Info "Scheduled task '$taskName' removed"
        } else {
            Log-Info "Scheduled task '$taskName' not present"
        }
    } catch {
        Log-Error "Removing scheduled task '$taskName' failed: $($_.Exception.Message)"
        $ok = $false
    }
}

try {
    if (Test-Path -LiteralPath $ActiveSetupPath) {
        Remove-Item -LiteralPath $ActiveSetupPath -Recurse -Force -ErrorAction Stop
        Log-Info "Active Setup entry removed"
    }
} catch {
    Log-Error "Removing the Active Setup entry failed: $($_.Exception.Message)"
    $ok = $false
}

# Everything except state.json and completed.flag: trigger-whfb reads those
try {
    if (Test-Path -LiteralPath $DestinationFolder) {
        foreach ($item in (Get-Item -LiteralPath $DestinationFolder -Force -ErrorAction Stop).GetFileSystemInfos()) {
            if ($item.Name -notin $KeepFiles) { Remove-ItemNoFollow -Item $item }
        }
    }
    Log-Info "Folder $DestinationFolder emptied except $($KeepFiles -join ' and ')"
} catch {
    Log-Error "Emptying $DestinationFolder failed: $($_.Exception.Message)"
    $ok = $false
}

if (-not $ok) {
    Log-Error "Uninstall incomplete - marker key $MarkerPath kept, so Intune still detects the app"
    exit 1
}

# The whole marker key (Installed, Version): Intune detects the app on it
try {
    if (Test-Path -LiteralPath $MarkerPath) {
        Remove-Item -LiteralPath $MarkerPath -Recurse -Force -ErrorAction Stop
    }
    Log-Info "Marker key $MarkerPath removed - uninstall finished"
} catch {
    Log-Error "Removing the marker key $MarkerPath failed: $($_.Exception.Message)"
    exit 1
}
exit 0
