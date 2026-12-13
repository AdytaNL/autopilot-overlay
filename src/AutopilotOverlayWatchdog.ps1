<#
.SYNOPSIS
    Watchdog for AutopilotOverlay. Runs as SYSTEM at every startup (2 minutes after boot).
    - Overlay not completed within the recovery window: writes recoveredUtc, so the overlay
      does not start again.
    - Completed or recovered: sends every webhook that is still open ([Webhook] without
      webhookSentUtc, [StagingWebhook] without stagingClearedUtc).
    Removes its own task only when no webhook is open any more (sent, or no URL configured),
    or when it gives up: a webhook still open [Watchdog] MaxDays after the installation
    (a URL that stays broken). It then writes watchdogGaveUpUtc, so the cleanup removes everything.

.NOTES
    Execution context : SYSTEM (AtStartup scheduled task with a delay)
    Requires          : OverlayState.ps1 in the same folder as this script
#>

# -----------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------
$OverlayRoot         = 'C:\ProgramData\AutopilotOverlay'
$InstalledFlagPath   = Join-Path $OverlayRoot 'installed.flag'
$IniFilePath         = Join-Path $OverlayRoot 'overlay.ini'
$RecoveryWindowHours = 2
$WatchdogTaskName    = 'AutopilotOverlayWatchdog'
# At startup the network may not be up yet: wait at most this long for the webhook host to resolve
$NetworkWaitSeconds  = 180
$NetworkPollSeconds  = 10
# Used when overlay.ini has no valid [Watchdog] MaxDays: give up after this many days
$DefaultWatchdogMaxDays = 7

# Fixed recovery reason codes
$ReasonNotCompletedWithinWindow = 'OverlayNotCompletedWithinWindow'

# -----------------------------------------------------------------------
# Logging (writes to the Intune Management Extension log folder)
# -----------------------------------------------------------------------
$FixedLogName = 'AutopilotOverlayWatchdog'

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

Log-Info "Script started"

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
Ensure-64Bit

# -----------------------------------------------------------------------
# Load the OverlayState helpers
# -----------------------------------------------------------------------
$StateHelperPath = Join-Path $PSScriptRoot 'OverlayState.ps1'
if (-not (Test-Path -LiteralPath $StateHelperPath)) {
    Log-Error "OverlayState.ps1 not found at $StateHelperPath - watchdog cannot run"
    exit 1
}
. $StateHelperPath

# -----------------------------------------------------------------------
# Helper functions
# -----------------------------------------------------------------------
function Read-OverlayIni {
    if (-not (Test-Path -LiteralPath $IniFilePath)) {
        Log-Warning "overlay.ini not found at $IniFilePath"
        return $null
    }
    $result = @{}
    $section = ''
    foreach ($line in Get-Content -LiteralPath $IniFilePath -Encoding UTF8 -ErrorAction SilentlyContinue) {
        $line = $line.Trim()
        if ($line -match '^\[(.+)\]$') {
            # A section that appears twice is merged; a later key wins
            $section = $Matches[1]
            if (-not $result.ContainsKey($section)) { $result[$section] = @{} }
        } elseif ($line -match '^([^=;#]+)=(.*)$' -and $section) {
            $result[$section][$Matches[1].Trim()] = $Matches[2].Trim()
        }
    }
    return $result
}

function Get-WebhookUrl {
    # The URL of a webhook section, or $null when it is empty or still the placeholder
    param([hashtable]$Ini, [string]$Section)
    $url = if ($Ini -and $Ini[$Section]) { $Ini[$Section]['Url'] } else { $null }
    if ([string]::IsNullOrWhiteSpace($url) -or $url -eq 'PASTE_WEBHOOK_URL_HERE') { return $null }
    return $url
}

function Get-InstalledTime {
    # installedUtc as UTC time, or $null when it is empty, unreadable or in the future
    param([object]$InstalledUtc)
    $parsed = $null
    if ($InstalledUtc -is [datetime]) {
        $parsed = $InstalledUtc.ToUniversalTime()
    } else {
        $tmp    = [datetime]::MinValue
        $styles = [System.Globalization.DateTimeStyles]'AssumeUniversal, AdjustToUniversal'
        if ([datetime]::TryParseExact([string]$InstalledUtc, "yyyy-MM-dd'T'HH:mm:ss'Z'", [cultureinfo]::InvariantCulture, $styles, [ref]$tmp)) {
            $parsed = $tmp
        }
    }
    if ($null -eq $parsed) {
        Log-Warning "installedUtc '$InstalledUtc' is empty or unreadable - treated as now"
        return $null
    }
    if ($parsed -gt [datetime]::UtcNow) {
        Log-Warning "installedUtc $InstalledUtc is in the future (clock was off) - treated as now"
        return $null
    }
    return $parsed
}

function Get-WatchdogMaxDays {
    param([hashtable]$Ini)
    $value = if ($Ini -and $Ini['Watchdog']) { $Ini['Watchdog']['MaxDays'] } else { $null }
    $days = 0
    if ([int]::TryParse([string]$value, [ref]$days) -and $days -gt 0) { return $days }
    if (-not [string]::IsNullOrWhiteSpace($value)) { Log-Warning "[Watchdog] MaxDays '$value' is not a positive whole number - using $DefaultWatchdogMaxDays" }
    return $DefaultWatchdogMaxDays
}

function Get-InstallAgeDays {
    # Days since installedUtc, or since installed.flag was created; $null when neither is known
    param([object]$InstalledUtc)
    $time = if ([string]::IsNullOrWhiteSpace($InstalledUtc)) { $null } else { Get-InstalledTime -InstalledUtc $InstalledUtc }
    if ($null -eq $time -and (Test-Path -LiteralPath $InstalledFlagPath)) {
        try { $time = (Get-Item -LiteralPath $InstalledFlagPath -ErrorAction Stop).CreationTimeUtc } catch { }
    }
    if ($null -eq $time) { return $null }
    return ([datetime]::UtcNow - $time).TotalDays
}

function Stop-WatchdogGivingUp {
    # The upper limit is reached: log it clearly, record it for the cleanup and remove the task
    param([string]$What, [double]$AgeDays)
    Log-Error "Giving up: $What still open $([math]::Round($AgeDays, 1)) days after the installation (limit [Watchdog] MaxDays = $MaxDays) - check the webhook URL in overlay.ini; the watchdog removes itself and the cleanup removes the overlay"
    try {
        $null = Update-OverlayState -Updates @{ watchdogGaveUpUtc = Format-UtcNow }
    } catch {
        Log-Warning "Writing watchdogGaveUpUtc to state.json failed: $($_.Exception.Message)"
    }
    Remove-WatchdogTask
    exit 0
}

function Get-EntraDeviceId {
    # DeviceId from dsregcmd /status; more attempts when the join may still be in progress
    param([int]$Attempts = 1)
    for ($i = 1; $i -le $Attempts; $i++) {
        try {
            foreach ($line in (& dsregcmd.exe /status 2>$null)) {
                if ($line -match '^\s*DeviceId\s*:\s*([0-9a-fA-F-]{36})\s*$') { return $Matches[1].ToLowerInvariant() }
            }
        } catch {
            Log-Warning "Getting EntraDeviceId via dsregcmd failed (attempt $i of $Attempts): $($_.Exception.Message)"
        }
        if ($i -lt $Attempts) { Start-Sleep -Seconds 5 }
    }
    Log-Warning "EntraDeviceId not found - webhook sent without DeviceId"
    return $null
}

function Wait-ForNetwork {
    # Waits until the webhook host resolves in DNS, at most $NetworkWaitSeconds
    param([string]$Url)
    try {
        $hostName = ([uri]$Url).Host
    } catch {
        Log-Warning "Webhook URL is not a valid URL - calling it anyway"
        return $true
    }
    $waited = 0
    while ($true) {
        try {
            $null = Resolve-DnsName -Name $hostName -ErrorAction Stop
            Log-Info "Network available: $hostName resolves (after $waited seconds)"
            return $true
        } catch { }
        if ($waited -ge $NetworkWaitSeconds) {
            Log-Warning "No network: $hostName does not resolve after $NetworkWaitSeconds seconds"
            return $false
        }
        Start-Sleep -Seconds $NetworkPollSeconds
        $waited += $NetworkPollSeconds
    }
}

function Invoke-OverlayRecoveryWebhook {
    # [Webhook]: same body as the overlay sends
    param([string]$Url)
    $body = @{
        DeviceName    = $env:COMPUTERNAME
        EntraDeviceId = Get-EntraDeviceId
    } | ConvertTo-Json -Compress
    try {
        $null = Invoke-RestMethod -Uri $Url -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 15 -ErrorAction Stop
        Log-Info "Webhook sent by the watchdog - $body"
        return $true
    } catch {
        Log-Warning "Webhook failed: $($_.Exception.Message)"
        return $false
    }
}

function Invoke-StagingRecoveryWebhook {
    # Clears the Intune device category Staging (runbook Set-DeviceStaging, Action = Clear)
    param([string]$Url)
    $body = @{
        Action        = 'Clear'
        DeviceName    = $env:COMPUTERNAME
        EntraDeviceId = Get-EntraDeviceId
    } | ConvertTo-Json -Compress
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $null = Invoke-RestMethod -Uri $Url -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 15 -ErrorAction Stop
            Log-Info "Staging webhook sent by the watchdog (Clear) - $body"
            return $true
        } catch {
            Log-Warning "Staging webhook failed (attempt $attempt of 3): $($_.Exception.Message)"
            if ($attempt -lt 3) { Start-Sleep -Seconds 20 }
        }
    }
    return $false
}

function Remove-WatchdogTask {
    try {
        Unregister-ScheduledTask -TaskName $WatchdogTaskName -Confirm:$false -ErrorAction Stop
        Log-Info "Watchdog scheduled task removed"
    } catch {
        Log-Warning "Removing watchdog task failed (possibly already removed): $($_.Exception.Message)"
    }
}

# -----------------------------------------------------------------------
# Main flow
# -----------------------------------------------------------------------
$ini     = Read-OverlayIni
$MaxDays = Get-WatchdogMaxDays -Ini $ini

try {
    $state = Get-OverlayState
} catch {
    $age = Get-InstallAgeDays -InstalledUtc $null
    if ($null -ne $age -and $age -ge $MaxDays) { Stop-WatchdogGivingUp -What 'state.json (unreadable)' -AgeDays $age }
    Log-Error "state.json could not be read - the watchdog tries again at the next startup"
    exit 0
}

if (-not [string]::IsNullOrWhiteSpace($state.completedUtc)) {
    Log-Info "Overlay completed normally at $($state.completedUtc) - checking for open webhooks"
} elseif (-not [string]::IsNullOrWhiteSpace($state.recoveredUtc)) {
    Log-Info "Recovery already done at $($state.recoveredUtc) - checking for open webhooks"
} else {
    if (-not (Test-Path -LiteralPath $InstalledFlagPath)) {
        Log-Info "installed.flag not present - overlay not deployed yet, watchdog waits"
        exit 0
    }
    $installedTime = Get-InstalledTime -InstalledUtc $state.installedUtc
    if ($null -eq $installedTime) {
        try { $null = Update-OverlayState -Updates @{ installedUtc = Format-UtcNow } } catch { exit 0 }
        Log-Info "installedUtc set to now - the recovery window of $RecoveryWindowHours hours starts at this startup; watchdog waits"
        exit 0
    }
    $elapsed = ([datetime]::UtcNow - $installedTime).TotalHours
    Log-Info "Overlay installed at $($state.installedUtc) - elapsed: $([math]::Round($elapsed, 1)) hours - window: $RecoveryWindowHours hours"
    if ($elapsed -lt $RecoveryWindowHours) {
        Log-Info "Recovery window not elapsed yet - watchdog waits"
        exit 0
    }

    # Recovery: recoveredUtc first, so the overlay does not start again, also when a webhook fails below
    Log-Warning "Recovery window elapsed without overlay completion - performing recovery ($ReasonNotCompletedWithinWindow)"
    try {
        $state = Update-OverlayState -Updates @{
            recoveredUtc   = Format-UtcNow
            recoveryReason = $ReasonNotCompletedWithinWindow
            lastError      = $null
        }
    } catch {
        Log-Error "Recovery state not written - the watchdog tries again at the next startup"
        exit 0
    }
    Log-Info "Recovery state written - the overlay does not start again"
}

# Open webhooks: a URL is configured and the matching timestamp is still empty
$webhookUrl = Get-WebhookUrl -Ini $ini -Section 'Webhook'
$stagingUrl = Get-WebhookUrl -Ini $ini -Section 'StagingWebhook'
$open2nd     = $webhookUrl -and [string]::IsNullOrWhiteSpace($state.webhookSentUtc)
$openStaging = $stagingUrl -and [string]::IsNullOrWhiteSpace($state.stagingClearedUtc)

if (-not $open2nd -and -not $openStaging) {
    Log-Info "No open webhooks (sent before, or no URL configured) - watchdog removes itself"
    Remove-WatchdogTask
    exit 0
}

$openNames = "$(if ($open2nd) { '[Webhook] ' })$(if ($openStaging) { '[StagingWebhook]' })".Trim()
$age = Get-InstallAgeDays -InstalledUtc $state.installedUtc
if ($null -ne $age -and $age -ge $MaxDays) { Stop-WatchdogGivingUp -What $openNames -AgeDays $age }

$firstUrl = if ($open2nd) { $webhookUrl } else { $stagingUrl }
if (-not (Wait-ForNetwork -Url $firstUrl)) {
    Log-Warning "Open webhooks not sent - the watchdog stays and tries again at the next startup"
    exit 0
}

# A failed state write after a successful call leaves the webhook open: it is sent again next time
if ($open2nd -and (Invoke-OverlayRecoveryWebhook -Url $webhookUrl)) {
    try {
        $null = Update-OverlayState -Updates @{ webhookSentUtc = Format-UtcNow; webhookSource = 'watchdog' }
        $open2nd = $false
    } catch { Log-Warning "webhookSentUtc not written - [Webhook] is sent again at the next startup" }
}
if ($openStaging -and (Invoke-StagingRecoveryWebhook -Url $stagingUrl)) {
    try {
        $null = Update-OverlayState -Updates @{ stagingClearedUtc = Format-UtcNow }
        $openStaging = $false
    } catch { Log-Warning "stagingClearedUtc not written - [StagingWebhook] is sent again at the next startup" }
}

if ($open2nd -or $openStaging) {
    Log-Warning "Still open: $(if ($open2nd) { '[Webhook] ' })$(if ($openStaging) { '[StagingWebhook]' }) - the watchdog stays and tries again at the next startup (gives up after $MaxDays days)"
    exit 0
}

Log-Info "All webhooks sent - watchdog removes itself"
Remove-WatchdogTask
exit 0
