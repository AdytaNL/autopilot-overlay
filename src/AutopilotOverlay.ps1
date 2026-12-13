<#
.SYNOPSIS
    AutopilotOverlay - fullscreen countdown at the first sign-in after Autopilot device preparation.
    Runs in USER context via Active Setup ({AutopilotOverlay}).
    Reads overlay.ini for the organization-specific checks, settings and texts.
#>

# -----------------------------------------------------------------------
# Variables
# -----------------------------------------------------------------------
# completed.flag is supported as an alternative completion marker (only read); the overlay writes completedUtc
$FlagFile   = Join-Path $PSScriptRoot 'completed.flag'
$IniFile    = Join-Path $PSScriptRoot 'overlay.ini'
$ActiveSetupHKCU = 'HKCU:\SOFTWARE\Microsoft\Active Setup\Installed Components\{AutopilotOverlay}'
# Upper bound for TotalSeconds when [Countdown] MaximumSeconds is missing (protects against typos)
$DefaultMaximumSeconds = 3600
# Maximum wait for the HKCU Active Setup key after a fatal error (Explorer writes it after the launcher)
$ActiveSetupWaitSeconds = 60
# shutdown /c accepts at most 512 characters
$RestartMessageMaxLength = 500

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms

Add-Type @"
using System;
using System.Runtime.InteropServices;

public class WinAPI {
    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("user32.dll")]
    public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [DllImport("user32.dll")]
    public static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("kernel32.dll")]
    public static extern uint SetThreadExecutionState(uint esFlags);

    public const uint ES_CONTINUOUS       = 0x80000000;
    public const uint ES_SYSTEM_REQUIRED  = 0x00000001;
    public const uint ES_DISPLAY_REQUIRED = 0x00000002;

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool SetWindowPos(
        IntPtr hWnd,
        IntPtr hWndInsertAfter,
        int X,
        int Y,
        int cx,
        int cy,
        uint uFlags
    );

    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    public static readonly IntPtr HWND_NOTOPMOST = new IntPtr(-2);

    public const int SW_SHOW = 5;
    public const int SW_RESTORE = 9;

    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_SHOWWINDOW = 0x0040;
    public const uint SWP_NOACTIVATE = 0x0010;
}
"@


# -----------------------------------------------------------------------
# Logging (writes to the Intune Management Extension log folder)
# -----------------------------------------------------------------------
$FixedLogName = 'AutopilotOverlay'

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
    # The UI thread and the webhook runspace write at the same time: the named mutex makes them
    # take turns, so no line is lost to a file that the other writer holds open
    $mutex = New-Object System.Threading.Mutex($false, 'Local\AutopilotOverlayLog')
    $owned = $false
    try {
        try { $owned = $mutex.WaitOne(5000) } catch [System.Threading.AbandonedMutexException] { $owned = $true }
        $Line | Out-File -FilePath $LogFile -Append -Encoding utf8
    } finally {
        if ($owned) { $mutex.ReleaseMutex() }
        $mutex.Dispose()
    }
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
# Load the OverlayState helpers (after the logging initialisation)
# -----------------------------------------------------------------------
$StateHelperPath = Join-Path $PSScriptRoot 'OverlayState.ps1'
if (Test-Path -LiteralPath $StateHelperPath) {
    . $StateHelperPath
} else {
    Log-Warning "OverlayState.ps1 not found at $StateHelperPath - state cannot be written"
}

Log-Info "Script started"

# -----------------------------------------------------------------------
# Already done? state.json first, completed.flag as fallback
# -----------------------------------------------------------------------
$_alreadyDone = $false
if (Get-Command -Name 'Get-OverlayState' -ErrorAction SilentlyContinue) {
    try {
        $_existingState = Get-OverlayState
        if (-not [string]::IsNullOrWhiteSpace($_existingState.completedUtc)) {
            $_alreadyDone = $true
            Log-Info "completedUtc found in state.json ($($_existingState.completedUtc)) - overlay already completed"
        } elseif (-not [string]::IsNullOrWhiteSpace($_existingState.recoveredUtc)) {
            $_alreadyDone = $true
            Log-Info "recoveredUtc found in state.json ($($_existingState.recoveredUtc)) - watchdog recovery already done, overlay not started again"
        }
    } catch {
        Log-Warning "Reading state.json failed at start check: $($_.Exception.Message)"
    }
}
if (-not $_alreadyDone -and (Test-Path -LiteralPath $FlagFile)) {
    $_alreadyDone = $true
    Log-Info "completed.flag found - overlay already completed"
}
if ($_alreadyDone) {
    Log-Info "Script exits - overlay was completed before"
    exit 0
}

# -----------------------------------------------------------------------
# INI parser
# -----------------------------------------------------------------------
function Read-Ini {
    param([string]$Path)
    $result = @{}
    if (-not (Test-Path -LiteralPath $Path)) {
        Log-Warning "overlay.ini not found at $Path - continuing with default settings"
        return $result
    }
    $section = ''
    foreach ($line in Get-Content -LiteralPath $Path -Encoding UTF8) {
        $line = $line.Trim()
        if ($line -match '^\[(.+)\]$') {
            $section = $Matches[1]
            # A section that appears twice is merged; a later key wins
            if (-not $result.ContainsKey($section)) { $result[$section] = @{} }
        } elseif ($line -match '^([^=;#]+)=(.*)$' -and $section) {
            $key   = $Matches[1].Trim()
            $value = $Matches[2].Trim()
            $result[$section][$key] = $value
        }
    }
    return $result
}

$Ini = Read-Ini -Path $IniFile

# -----------------------------------------------------------------------
# Variable substitution - replaces $VarName in the check values
# -----------------------------------------------------------------------
$Variables = if ($Ini['Variables']) { $Ini['Variables'] } else { @{} }

function Resolve-IniVariables {
    param([string]$Value)
    foreach ($varName in $Variables.Keys) {
        $Value = $Value -replace [regex]::Escape("`$$varName"), $Variables[$varName]
    }
    return $Value
}

# Substitute the Checks section
if ($Ini['Checks']) {
    $resolvedChecks = @{}
    foreach ($key in $Ini['Checks'].Keys) {
        $resolvedChecks[$key] = Resolve-IniVariables -Value $Ini['Checks'][$key]
    }
    $Ini['Checks'] = $resolvedChecks
}

# -----------------------------------------------------------------------
# Read settings from the ini
# -----------------------------------------------------------------------
function Get-IniSeconds {
    # Whole number from [Countdown]; a missing, empty or non-numeric value gives the default
    param([string]$Key, [int]$Default)
    $raw = if ($Ini['Countdown']) { $Ini['Countdown'][$Key] } else { $null }
    if ([string]::IsNullOrWhiteSpace($raw)) { return $Default }
    $num = 0
    if ([int]::TryParse($raw, [ref]$num)) { return $num }
    Log-Warning "[Countdown] $Key='$raw' is not a whole number of seconds - using $Default"
    return $Default
}

$ClientName     = if ($Ini['Client'] -and $Ini['Client']['Name'])               { $Ini['Client']['Name'] }               else { 'Unknown' }
$TotalSeconds   = Get-IniSeconds -Key 'TotalSeconds'   -Default 900
$MinimumSeconds = Get-IniSeconds -Key 'MinimumSeconds' -Default 120
$MaximumSeconds = Get-IniSeconds -Key 'MaximumSeconds' -Default $DefaultMaximumSeconds
$Checks         = if ($Ini['Checks'])                                            { $Ini['Checks'] }                        else { @{} }
$WebhookUrl     = if ($Ini['Webhook'] -and $Ini['Webhook']['Url'] -and $Ini['Webhook']['Url'] -ne 'PASTE_WEBHOOK_URL_HERE') { $Ini['Webhook']['Url'] } else { $null }
$StagingWebhookUrl = if ($Ini['StagingWebhook'] -and $Ini['StagingWebhook']['Url'] -and $Ini['StagingWebhook']['Url'] -ne 'PASTE_WEBHOOK_URL_HERE') { $Ini['StagingWebhook']['Url'] } else { $null }

# Enforce the minimum
if ($MinimumSeconds -lt 120) {
    Log-Warning "MinimumSeconds was set to $MinimumSeconds but must be at least 120. Enforcing 120 seconds."
    $MinimumSeconds = 120
}
if ($MaximumSeconds -lt $MinimumSeconds) {
    Log-Warning "MaximumSeconds ($MaximumSeconds) is less than MinimumSeconds ($MinimumSeconds). Enforcing MinimumSeconds as MaximumSeconds."
    $MaximumSeconds = $MinimumSeconds
}
if ($TotalSeconds -gt $MaximumSeconds) {
    Log-Warning "TotalSeconds ($TotalSeconds) is more than MaximumSeconds ($MaximumSeconds). Enforcing MaximumSeconds as TotalSeconds."
    $TotalSeconds = $MaximumSeconds
}
if ($TotalSeconds -lt $MinimumSeconds) {
    Log-Warning "TotalSeconds ($TotalSeconds) is less than MinimumSeconds ($MinimumSeconds). Enforcing MinimumSeconds as TotalSeconds."
    $TotalSeconds = $MinimumSeconds
}

Log-Info "Client: $ClientName | Countdown: $TotalSeconds sec | Minimum: $MinimumSeconds sec | Checks: $($Checks.Count)"

# -----------------------------------------------------------------------
# Screen texts - [Text] section in overlay.ini, English default per line
# -----------------------------------------------------------------------
function Get-IniText {
    param([string]$Key, [string]$Default)
    if ($Ini['Text'] -and -not [string]::IsNullOrWhiteSpace($Ini['Text'][$Key])) { return $Ini['Text'][$Key] }
    return $Default
}

# Assigned to the TextBlocks after the XAML is loaded (.Text), so they are never parsed as XAML
$TextTitle         = Get-IniText -Key 'Title'         -Default 'Your device is being set up'
$TextSubtitle      = Get-IniText -Key 'Subtitle'      -Default 'Security policies and settings are being applied.'
$TextRestartNotice = Get-IniText -Key 'RestartNotice' -Default 'Your device restarts automatically when the setup is complete.'
$TextPowerNotice   = Get-IniText -Key 'PowerNotice'   -Default 'Keep your device switched on. On a laptop: keep the lid open and the charger connected.'
# Goes into a quoted shutdown.exe argument, so no double quotes, and shutdown /c takes at most 512 characters
$TextRestartMessage = (Get-IniText -Key 'RestartMessage' -Default 'Setup complete. Your device restarts now.').Replace('"', "'")
if ($TextRestartMessage.Length -gt $RestartMessageMaxLength) {
    Log-Warning "RestartMessage has $($TextRestartMessage.Length) characters - shortened to $RestartMessageMaxLength"
    $TextRestartMessage = $TextRestartMessage.Substring(0, $RestartMessageMaxLength)
}

# -----------------------------------------------------------------------
# Check functions
# -----------------------------------------------------------------------
function Test-RegistryCheck {
    param([string]$KeyPath)
    # Format: HKLM\SOFTWARE\...\ValueName         -> check that the value = 1
    # Format: HKLM\SOFTWARE\...\ValueName|6       -> check that the value = 6
    # Hive: HKLM\, HKLM:\, HKEY_LOCAL_MACHINE\, HKCU\, HKCU:\ or HKEY_CURRENT_USER\ (HKCU = the signed-in user)
    try {
        $expectedValue = 1
        if ($KeyPath -match '\|') {
            $parts       = $KeyPath -split '\|', 2
            $KeyPath     = $parts[0].Trim()
            $expectedValue = $parts[1].Trim()
            # Numeric when possible, otherwise string
            $numVal = 0
            if ([int]::TryParse($expectedValue, [ref]$numVal)) {
                $expectedValue = $numVal
            }
        }
        $KeyPath = $KeyPath -replace '^(?i)(HKLM:?|HKEY_LOCAL_MACHINE)\\', 'HKLM:\' -replace '^(?i)(HKCU:?|HKEY_CURRENT_USER)\\', 'HKCU:\'
        if ($KeyPath -notmatch '^HK(LM|CU):\\.+\\[^\\]+$') {
            Log-Warning "Registry check '$KeyPath' does not start with HKLM\ or HKCU\ or has no value name - counts as waiting"
            return $false
        }
        $valueName = Split-Path -Path $KeyPath -Leaf
        $regPath   = Split-Path -Path $KeyPath -Parent
        $val = Get-ItemProperty -LiteralPath $regPath -Name $valueName -ErrorAction SilentlyContinue
        return ($val -and $val.$valueName -eq $expectedValue)
    } catch {
        return $false
    }
}

function Test-FileCheck {
    param([string]$FilePath)
    return (Test-Path -LiteralPath $FilePath)
}

function Test-ServiceCheck {
    param([string]$ServiceNames)
    # Comma-separated list - one of the services must exist
    foreach ($name in ($ServiceNames -split ',')) {
        $svc = Get-Service -Name $name.Trim() -ErrorAction SilentlyContinue
        if ($svc) { return $true }
    }
    return $false
}

function Test-VpnCheck {
    param([string]$VpnName)
    try {
        $vpn = Get-VpnConnection -Name $VpnName -ErrorAction SilentlyContinue
        if (-not $vpn) {
            $vpn = Get-VpnConnection -Name $VpnName -AllUserConnection -ErrorAction SilentlyContinue
        }
        return ($null -ne $vpn)
    } catch {
        return $false
    }
}

function Test-AppxCheck {
    param([string]$PackageName)
    try {
        $pkg = Get-AppxPackage -Name $PackageName -ErrorAction SilentlyContinue
        return ($null -ne $pkg)
    } catch {
        return $false
    }
}

function Test-AllChecks {
    if ($Checks.Count -eq 0) { return $true }
    $waiting = [System.Collections.Generic.List[string]]::new()
    $okList  = [System.Collections.Generic.List[string]]::new()

    foreach ($checkName in $Checks.Keys) {
        $value = [string]$Checks[$checkName]

        # An invalid or unknown check counts as waiting (fail-closed); the countdown stays the safety net
        $colonIdx = $value.IndexOf(':')
        if ($colonIdx -lt 1 -or $colonIdx -ge ($value.Length - 1)) {
            Log-Warning "Invalid check definition '$checkName=$value' - expected type:parameter; counts as waiting"
            $waiting.Add($checkName)
            continue
        }

        $type  = $value.Substring(0, $colonIdx).Trim().ToLowerInvariant()
        $param = $value.Substring($colonIdx + 1).Trim()

        $passed = switch ($type) {
            'registry' { Test-RegistryCheck -KeyPath $param }
            'file'     { Test-FileCheck     -FilePath $param }
            'service'  { Test-ServiceCheck  -ServiceNames $param }
            'vpn'      { Test-VpnCheck      -VpnName $param }
            'appx'     { Test-AppxCheck     -PackageName $param }
            default    {
                Log-Warning "Unknown check type '$type' for '$checkName' - counts as waiting (types: registry, file, service, vpn, appx)"
                $false
            }
        }

        if ($passed) { $okList.Add($checkName) } else { $waiting.Add($checkName) }
    }

    if ($okList.Count -gt 0) {
        Log-Info "Passed ($($okList.Count)): $($okList -join ', ')"
    }
    if ($waiting.Count -gt 0) {
        Log-Info "Still waiting for ($($waiting.Count)): $($waiting -join ', ')"
    }

    return ($waiting.Count -eq 0)
}

# -----------------------------------------------------------------------
# Active Setup reset and fatal errors
# -----------------------------------------------------------------------
$script:ActiveSetupReset = $false

function Reset-OwnActiveSetupKey {
    # Active Setup starts the overlay once per user. Removing the HKCU key makes the overlay
    # start again at the next sign-in if it stops now without completing
    # (hard reset, killed process, fatal error). After completion the overlay exits at start
    # (completedUtc / completed.flag) and the cleanup removes the HKLM key.
    try {
        Remove-Item -LiteralPath $ActiveSetupHKCU -Recurse -Force -ErrorAction Stop
        Log-Info "HKCU Active Setup entry removed - overlay starts again at next sign-in if it does not complete"
    } catch {
        Log-Warning "Removing HKCU Active Setup entry failed (possibly already absent): $($_.Exception.Message)"
    }
}

function Stop-OverlayAfterFatalError {
    # Explorer writes the HKCU key only after the launcher has finished, so after an early fatal error
    # wait for it (at most $ActiveSetupWaitSeconds) and remove it: the next sign-in tries again.
    param([string]$Message)
    Log-Error "Fatal error in overlay: $Message"
    if (Get-Command -Name 'Update-OverlayState' -ErrorAction SilentlyContinue) {
        try { $null = Update-OverlayState -Updates @{ lastError = $Message } } catch { }
    }
    if ($script:ActiveSetupReset) { return }
    $script:ActiveSetupReset = $true
    $waited = 0
    while (-not (Test-Path -LiteralPath $ActiveSetupHKCU) -and $waited -lt $ActiveSetupWaitSeconds) {
        Start-Sleep -Seconds 1
        $waited++
    }
    if (Test-Path -LiteralPath $ActiveSetupHKCU) {
        Reset-OwnActiveSetupKey
    } else {
        Log-Warning "HKCU Active Setup key did not appear within $ActiveSetupWaitSeconds seconds - not removed; the overlay may not start again at the next sign-in"
    }
}

# -----------------------------------------------------------------------
# WPF overlay
# -----------------------------------------------------------------------
Log-Info "Starting overlay"

$XAML = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="#CC000000"
        Topmost="True"
        ShowInTaskbar="False"
        Cursor="Wait">

    <Grid>
        <StackPanel VerticalAlignment="Center" HorizontalAlignment="Center">

            <TextBlock x:Name="TitleText"
                       Foreground="White"
                       FontSize="28"
                       FontWeight="Bold"
                       HorizontalAlignment="Center"
                       Margin="0,0,0,20"/>

            <TextBlock x:Name="SubtitleText"
                       Foreground="#CCCCCC"
                       FontSize="16"
                       HorizontalAlignment="Center"
                       Margin="0,0,0,40"/>

            <TextBlock x:Name="CountdownLabel"
                       Text="00:00"
                       Foreground="#00AAFF"
                       FontSize="72"
                       FontWeight="Bold"
                       HorizontalAlignment="Center"
                       FontFamily="Segoe UI"
                       Margin="0,0,0,30"/>

            <ProgressBar x:Name="ProgressBar"
                         Width="500"
                         Height="8"
                         Minimum="0"
                         Maximum="900"
                         Value="900"
                         Foreground="#00AAFF"
                         Background="#333333"
                         Margin="0,0,0,30"/>

            <TextBlock x:Name="RestartNoticeText"
                       Foreground="#888888"
                       FontSize="12"
                       HorizontalAlignment="Center"
                       Margin="0,0,0,8"/>

            <TextBlock x:Name="PowerNoticeText"
                       Foreground="#888888"
                       FontSize="12"
                       HorizontalAlignment="Center"/>

        </StackPanel>
    </Grid>
</Window>
'@

try {
    $Reader = [System.Xml.XmlReader]::Create([System.IO.StringReader]$XAML)
    $Window = [Windows.Markup.XamlReader]::Load($Reader)
    $Window.WindowStyle   = 'None'
    $Window.ResizeMode    = 'NoResize'
    $Window.Topmost       = $true
    $Window.ShowInTaskbar = $false
    $Window.Focusable     = $true

    # Explicit screen size - WindowState=Maximized is not reliable with AllowsTransparency=True
    $primaryScreen = [System.Windows.Forms.Screen]::PrimaryScreen
    $Window.Left   = $primaryScreen.Bounds.Left
    $Window.Top    = $primaryScreen.Bounds.Top
    $Window.Width  = $primaryScreen.Bounds.Width
    $Window.Height = $primaryScreen.Bounds.Height

    # Texts as plain text: braces, ampersands or angle brackets in overlay.ini are shown as typed
    $Window.FindName('TitleText').Text         = $TextTitle
    $Window.FindName('SubtitleText').Text      = $TextSubtitle
    $Window.FindName('RestartNoticeText').Text = $TextRestartNotice
    $Window.FindName('PowerNoticeText').Text   = $TextPowerNotice

    $CountdownLabel      = $Window.FindName('CountdownLabel')
    $ProgressBar         = $Window.FindName('ProgressBar')
    $ProgressBar.Maximum = $TotalSeconds
    $ProgressBar.Value   = $TotalSeconds
    $script:Remaining    = $TotalSeconds

    $initMinutes = [int][math]::Floor($TotalSeconds / 60)
    $initSeconds = [int]($TotalSeconds % 60)
    $CountdownLabel.Text = "$($initMinutes.ToString('D2')):$($initSeconds.ToString('D2'))"
} catch {
    Stop-OverlayAfterFatalError -Message "Overlay window could not be created: $($_.Exception.Message)"
    exit 1
}

# -----------------------------------------------------------------------
# Window and completion helpers
# -----------------------------------------------------------------------
$script:Completing = $false
$script:SecondaryWindows = [System.Collections.Generic.List[object]]::new()

function Force-WindowFocus {
    param([System.Windows.Window]$Win)
    try {
        if (-not $Win) { return }
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($Win)
        $hwnd   = $helper.Handle
        if ($hwnd -eq [IntPtr]::Zero) { return }

        $null = [WinAPI]::ShowWindow($hwnd, [WinAPI]::SW_RESTORE)
        $null = [WinAPI]::SetWindowPos(
            $hwnd, [WinAPI]::HWND_TOPMOST,
            0, 0, 0, 0,
            [WinAPI]::SWP_NOMOVE -bor [WinAPI]::SWP_NOSIZE -bor [WinAPI]::SWP_SHOWWINDOW
        )

        $fgHwnd  = [WinAPI]::GetForegroundWindow()
        [uint32]$dummy = 0
        $fgThread = [WinAPI]::GetWindowThreadProcessId($fgHwnd, [ref]$dummy)
        $myThread = [WinAPI]::GetCurrentThreadId()
        $attached = $false

        try {
            if ($fgThread -ne 0 -and $fgThread -ne $myThread) {
                $attached = [WinAPI]::AttachThreadInput($myThread, $fgThread, $true)
            }
            Start-Sleep -Milliseconds 50
            $Win.Topmost = $true
            $null = [WinAPI]::BringWindowToTop($hwnd)
            $null = [WinAPI]::SetForegroundWindow($hwnd)
            $null = $Win.Activate()
            $null = $Win.Focus()
            Start-Sleep -Milliseconds 50
            $null = [WinAPI]::BringWindowToTop($hwnd)
            $null = [WinAPI]::SetForegroundWindow($hwnd)
        } finally {
            if ($attached) {
                $null = [WinAPI]::AttachThreadInput($myThread, $fgThread, $false)
            }
        }
    } catch {
        Log-Warning "Force-WindowFocus failed: $($_.Exception.Message)"
    }
}

function Assert-OverlayTopMost {
    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($Window)
        $hwnd   = $helper.Handle
        if ($hwnd -ne [IntPtr]::Zero) {
            $Window.Topmost = $true
            $null = [WinAPI]::SetWindowPos(
                $hwnd, [WinAPI]::HWND_TOPMOST,
                0, 0, 0, 0,
                [WinAPI]::SWP_NOMOVE -bor [WinAPI]::SWP_NOSIZE -bor [WinAPI]::SWP_SHOWWINDOW
            )
        }
        foreach ($secWin in $script:SecondaryWindows) {
            try {
                $secHelper = New-Object System.Windows.Interop.WindowInteropHelper($secWin)
                $secHwnd   = $secHelper.Handle
                if ($secHwnd -ne [IntPtr]::Zero) {
                    $secWin.Topmost = $true
                    $null = [WinAPI]::SetWindowPos(
                        $secHwnd, [WinAPI]::HWND_TOPMOST,
                        0, 0, 0, 0,
                        [WinAPI]::SWP_NOMOVE -bor [WinAPI]::SWP_NOSIZE -bor [WinAPI]::SWP_SHOWWINDOW
                    )
                }
            } catch { }
        }
    } catch {
        Log-Warning "Assert-OverlayTopMost failed: $($_.Exception.Message)"
    }
}

# -----------------------------------------------------------------------
# Cover secondary screens
# -----------------------------------------------------------------------
$script:SecondaryXAML = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="#CC000000"
        Topmost="True"
        ShowInTaskbar="False"
        Cursor="Wait">
    <Grid IsHitTestVisible="False"/>
</Window>
"@

function Add-SecondaryScreenWindow {
    param([System.Windows.Forms.Screen]$Screen)
    try {
        $SecReader = [System.Xml.XmlReader]::Create([System.IO.StringReader]$script:SecondaryXAML)
        $SecWindow = [Windows.Markup.XamlReader]::Load($SecReader)
        $SecWindow.WindowStyle   = 'None'
        $SecWindow.ResizeMode    = 'NoResize'
        $SecWindow.Topmost       = $true
        $SecWindow.ShowInTaskbar = $false
        $SecWindow.Left          = $Screen.Bounds.Left
        $SecWindow.Top           = $Screen.Bounds.Top
        $SecWindow.Width         = $Screen.Bounds.Width
        $SecWindow.Height        = $Screen.Bounds.Height
        $SecWindow.Show()
        $script:SecondaryWindows.Add($SecWindow)
        Log-Info "Secondary screen covered: $($Screen.Bounds.Left),$($Screen.Bounds.Top) $($Screen.Bounds.Width)x$($Screen.Bounds.Height)"
    } catch {
        Log-Warning "Secondary screen could not be covered: $($_.Exception.Message)"
    }
}

function Show-SecondaryScreenOverlays {
    $screens = [System.Windows.Forms.Screen]::AllScreens
    foreach ($screen in $screens) {
        if ($screen.Primary) { continue }
        Add-SecondaryScreenWindow -Screen $screen
    }
}

function Sync-SecondaryScreenOverlays {
    # Looks for newly connected screens and covers them as well
    $screens = [System.Windows.Forms.Screen]::AllScreens
    foreach ($screen in $screens) {
        if ($screen.Primary) { continue }

        $alreadyCovered = $script:SecondaryWindows | Where-Object {
            $_.Left   -eq $screen.Bounds.Left   -and
            $_.Top    -eq $screen.Bounds.Top     -and
            $_.Width  -eq $screen.Bounds.Width   -and
            $_.Height -eq $screen.Bounds.Height
        }
        if ($alreadyCovered) { continue }

        Log-Info "New screen detected during overlay - covering it"
        Add-SecondaryScreenWindow -Screen $screen
    }
}

function Close-SecondaryScreenOverlays {
    foreach ($secWin in $script:SecondaryWindows) {
        try { $secWin.Close() } catch { }
    }
    $script:SecondaryWindows.Clear()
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

function Invoke-2ndRingWebhook {
    # [Webhook] in overlay.ini: called once when the essential setup is done, for example to
    # add the device to a group with less urgent software (the "second ring").
    if (-not $WebhookUrl) {
        Log-Info "No webhook URL configured - 2ndRing step skipped"
        return
    }
    $Body = @{
        DeviceName    = $env:COMPUTERNAME
        EntraDeviceId = Get-EntraDeviceId -Attempts 3
    } | ConvertTo-Json -Compress
    try {
        $null = Invoke-RestMethod -Uri $WebhookUrl -Method Post -Body $Body -ContentType 'application/json' -TimeoutSec 15 -ErrorAction Stop
    } catch {
        Log-Warning "Webhook call failed: $($_.Exception.Message) - the watchdog sends it after the restart"
        return
    }
    Log-Info "Webhook called - device $env:COMPUTERNAME requested for 2ndRing ($Body)"
    if (Get-Command -Name 'Update-OverlayState' -ErrorAction SilentlyContinue) {
        try {
            $null = Update-OverlayState -Updates @{ webhookSentUtc = Format-UtcNow; webhookSource = 'overlay' }
        } catch {
            Log-Warning "Writing webhookSentUtc to state.json failed: $($_.Exception.Message)"
        }
    }
}

function Invoke-StagingClearWebhook {
    # Clears the Intune device category Staging (runbook Set-DeviceStaging, Action = Clear).
    # Same moment as the [Webhook]. If this fails, stagingClearedUtc stays empty and the
    # watchdog sends Clear after the restart.
    if (-not $StagingWebhookUrl) {
        Log-Info "No StagingWebhook URL configured - Staging step skipped"
        return
    }
    $Body = @{
        Action        = 'Clear'
        DeviceName    = $env:COMPUTERNAME
        EntraDeviceId = Get-EntraDeviceId
    } | ConvertTo-Json -Compress
    for ($attempt = 1; $attempt -le 3; $attempt++) {
        try {
            $null = Invoke-RestMethod -Uri $StagingWebhookUrl -Method Post -Body $Body -ContentType 'application/json' -TimeoutSec 15 -ErrorAction Stop
        } catch {
            Log-Warning "Staging webhook failed (attempt $attempt of 3): $($_.Exception.Message)"
            if ($attempt -lt 3) { Start-Sleep -Seconds 3 }
            continue
        }
        Log-Info "Staging webhook called (Clear) - $Body"
        if (Get-Command -Name 'Update-OverlayState' -ErrorAction SilentlyContinue) {
            try {
                $null = Update-OverlayState -Updates @{ stagingClearedUtc = Format-UtcNow }
            } catch {
                Log-Warning "Writing stagingClearedUtc to state.json failed: $($_.Exception.Message)"
            }
        }
        return
    }
    Log-Warning "Staging webhook did not succeed - the watchdog sends Clear after the restart"
}

# The webhooks run in a separate runspace, so the countdown, the checks and the focus keep running
# while a call waits for its timeout. The runspace gets copies of the functions and settings it needs.
$script:WebhookFired = $false
$script:WebhookRun   = $null

function Start-Webhooks {
    param([string]$Reason)
    $script:WebhookFired = $true
    Log-Info "$Reason - calling the webhooks in the background"
    try {
        $iss = [System.Management.Automation.Runspaces.InitialSessionState]::CreateDefault()
        foreach ($name in 'Write-Log', 'Log-Info', 'Log-Warning', 'Log-Error', 'Get-EntraDeviceId', 'Invoke-2ndRingWebhook', 'Invoke-StagingClearWebhook') {
            $iss.Commands.Add((New-Object System.Management.Automation.Runspaces.SessionStateFunctionEntry($name, (Get-Item -LiteralPath "function:$name").Definition)))
        }
        foreach ($name in 'LogFile', 'IsSystem', 'IsInteractiveSession', 'WebhookUrl', 'StagingWebhookUrl', 'StateHelperPath') {
            $iss.Variables.Add((New-Object System.Management.Automation.Runspaces.SessionStateVariableEntry($name, (Get-Variable -Name $name -ValueOnly), '')))
        }
        $ps = [powershell]::Create($iss)
        $null = $ps.AddScript('if (Test-Path -LiteralPath $StateHelperPath) { . $StateHelperPath }; Invoke-2ndRingWebhook; Invoke-StagingClearWebhook')
        $script:WebhookRun = @{ PowerShell = $ps; Handle = $ps.BeginInvoke() }
    } catch {
        Log-Warning "Could not start the webhooks: $($_.Exception.Message) - the watchdog sends them after the restart"
    }
}

function Test-WebhooksRunning {
    return ($null -ne $script:WebhookRun -and -not $script:WebhookRun.Handle.IsCompleted)
}

function Complete-Overlay {
    if ($script:Completing) { return }
    $script:Completing = $true

    try { $Timer.Stop() } catch { }
    try { $CheckTimer.Stop() } catch { }
    try { $ForegroundTimer.Stop() } catch { }
    if ($script:WebhookRun) {
        try { $script:WebhookRun.PowerShell.EndInvoke($script:WebhookRun.Handle) | Out-Null } catch { }
        try { $script:WebhookRun.PowerShell.Dispose() } catch { }
    }

    Log-Info "Overlay completed - writing completedUtc"
    $completedWritten = $false
    if (Get-Command -Name 'Update-OverlayState' -ErrorAction SilentlyContinue) {
        try {
            $null = Update-OverlayState -Updates @{ completedUtc = Format-UtcNow; lastError = $null }
        } catch {
            Log-Warning "Writing completedUtc to state.json failed: $($_.Exception.Message)"
        }
        # Read back from disk: only a completedUtc that is really there prevents a second overlay
        $completedWritten = -not [string]::IsNullOrWhiteSpace((Read-StateValue -Name 'completedUtc'))
    }

    Close-SecondaryScreenOverlays
    try { $Window.Close() } catch { }

    if (-not $completedWritten) {
        Stop-OverlayAfterFatalError -Message "completedUtc is not in state.json - overlay closed without a restart; it starts again at the next sign-in"
        return
    }
    Log-Info "completedUtc written - restarting in 10 seconds"
    $null = & shutdown.exe /r /t 10 /c $TextRestartMessage 2>&1
    if ($LASTEXITCODE -ne 0) {
        Log-Error "shutdown.exe failed with exit code $LASTEXITCODE - no restart; the overlay is closed"
    }
}

# -----------------------------------------------------------------------
# Countdown timer (every second)
# -----------------------------------------------------------------------
$Timer = New-Object System.Windows.Threading.DispatcherTimer
$Timer.Interval = [TimeSpan]::FromSeconds(1)

$script:WaitLogged = $false

$Timer.Add_Tick({
    if ($script:Remaining -gt 0) { $script:Remaining-- }

    $minutes = [int][math]::Floor($script:Remaining / 60)
    $seconds = [int]($script:Remaining % 60)
    $CountdownLabel.Text = "$($minutes.ToString('D2')):$($seconds.ToString('D2'))"
    $ProgressBar.Value   = [math]::Min($script:Remaining, $ProgressBar.Maximum)

    # Fallback: MinimumSeconds reached and the webhooks not called yet. Only when the countdown
    # started above MinimumSeconds, so the webhooks never fire at the start.
    if (-not $script:WebhookFired -and $TotalSeconds -gt $MinimumSeconds -and $script:Remaining -le $MinimumSeconds) {
        Start-Webhooks -Reason 'MinimumSeconds reached (fallback: not all checks were green)'
    }

    if ($script:Remaining -le 0) {
        # Only when TotalSeconds equals MinimumSeconds and the checks never passed
        if (-not $script:WebhookFired) {
            Start-Webhooks -Reason 'Countdown expired (TotalSeconds equals MinimumSeconds, checks not green)'
        }
        if (Test-WebhooksRunning) {
            if (-not $script:WaitLogged) {
                $script:WaitLogged = $true
                Log-Info "Countdown expired - waiting for the webhooks to finish before the restart"
            }
            return
        }
        Log-Info "Countdown expired"
        Complete-Overlay
    }
})

# -----------------------------------------------------------------------
# Check timer (every 30 seconds)
# -----------------------------------------------------------------------
$CheckTimer = New-Object System.Windows.Threading.DispatcherTimer
$CheckTimer.Interval = [TimeSpan]::FromSeconds(30)

$CheckTimer.Add_Tick({
    # Only at the first check (after ~30 sec): Explorer writes the HKCU key after the launcher has finished
    if (-not $script:ActiveSetupReset -and -not $script:Completing) {
        $script:ActiveSetupReset = $true
        Reset-OwnActiveSetupKey
    }

    Sync-SecondaryScreenOverlays
    Log-Info "Running periodic checks..."
    $allGreen = Test-AllChecks

    if ($allGreen -and -not $script:WebhookFired) {
        if ($script:Remaining -gt $MinimumSeconds) {
            Start-Webhooks -Reason "All checks green - timer reset to $MinimumSeconds sec"
            $script:Remaining    = $MinimumSeconds
            $ProgressBar.Maximum = $MinimumSeconds
            $ProgressBar.Value   = $MinimumSeconds
            $minutes = [int][math]::Floor($MinimumSeconds / 60)
            $seconds = [int]($MinimumSeconds % 60)
            $CountdownLabel.Text = "$($minutes.ToString('D2')):$($seconds.ToString('D2'))"
        } else {
            Start-Webhooks -Reason 'All checks green'
        }
    }
})

# -----------------------------------------------------------------------
# Foreground timer (every second - keeps the overlay on top)
# -----------------------------------------------------------------------
$ForegroundTimer = New-Object System.Windows.Threading.DispatcherTimer
$ForegroundTimer.Interval = [TimeSpan]::FromSeconds(1)

$ForegroundTimer.Add_Tick({
    if ($script:Completing) {
        $ForegroundTimer.Stop()
        return
    }
    try {
        Assert-OverlayTopMost
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($Window)
        $hwnd   = $helper.Handle
        if ([WinAPI]::GetForegroundWindow() -ne $hwnd) {
            Force-WindowFocus -Win $Window
        }
    } catch {
        Log-Warning "Foreground timer tick failed: $($_.Exception.Message)"
    }
})

# -----------------------------------------------------------------------
# Window events
# -----------------------------------------------------------------------
$Window.Add_Loaded({
    try {
        Assert-OverlayTopMost
        Force-WindowFocus -Win $Window
        Log-Info "Overlay loaded - foreground enforced"
    } catch {
        Log-Warning "Foreground at load failed: $($_.Exception.Message)"
    }
})

$Window.Add_ContentRendered({
    Show-SecondaryScreenOverlays
    Assert-OverlayTopMost
    Force-WindowFocus -Win $Window

    $Timer.Start()
    $CheckTimer.Start()
    $ForegroundTimer.Start()

    Log-Info "Overlay visible, timers started"

    try {
        $syncIme = New-Object -ComObject Shell.Application
        $syncIme.open('intunemanagementextension://synccompliance')
        Log-Info "IME compliance sync triggered"
    } catch {
        Log-Warning "IME sync failed: $($_.Exception.Message)"
    }

    try {
        [Windows.Management.MdmSessionManager,Windows.Management,ContentType=WindowsRuntime]
        $mdmSession = [Windows.Management.MdmSessionManager]::TryCreateSession()
        $mdmSession.StartAsync()
        Log-Info "MDM sync triggered via MdmSessionManager"
    } catch {
        Log-Warning "MDM sync failed: $($_.Exception.Message)"
    }

    Log-Info "Running initial checks..."
    Test-AllChecks | Out-Null

    try {
        Assert-OverlayTopMost
        Force-WindowFocus -Win $Window
        Log-Info "Window focus enforced initially"
    } catch {
        Log-Warning "Initial focus could not be fully enforced: $($_.Exception.Message)"
    }
})

$Window.Add_Activated({
    try {
        Assert-OverlayTopMost
    } catch {
        Log-Warning "TopMost assert on activated failed: $($_.Exception.Message)"
    }
})

$Window.Add_Deactivated({
    try {
        Assert-OverlayTopMost
        Force-WindowFocus -Win $Window
        Log-Info "Window focus restored after deactivation"
    } catch {
        Log-Warning "Focus after deactivation could not be restored: $($_.Exception.Message)"
    }
})

$Window.Add_Closing({
    # Only Complete-Overlay closes the window, also while it waits for the webhooks at 00:00
    param($s, $e)
    if (-not $script:Completing) {
        $e.Cancel = $true
    }
})

# -----------------------------------------------------------------------
# Block sleep and display-off while the overlay runs.
# Applies to this process only and ends automatically when it exits or the device restarts.
# ES_DISPLAY_REQUIRED is needed for Modern Standby (display off = standby).
# Closing the lid, the power button and a critical battery are not blocked by this.
# -----------------------------------------------------------------------
try {
    $esFlags  = [WinAPI]::ES_CONTINUOUS -bor [WinAPI]::ES_SYSTEM_REQUIRED -bor [WinAPI]::ES_DISPLAY_REQUIRED
    $esResult = [WinAPI]::SetThreadExecutionState($esFlags)
    if ($esResult -eq 0) {
        Log-Warning "SetThreadExecutionState failed - sleep not blocked"
    } else {
        Log-Info "Sleep and display-off blocked while the overlay runs"
    }
} catch {
    Log-Warning "SetThreadExecutionState error: $($_.Exception.Message)"
}

try {
    $Window.ShowDialog() | Out-Null
} catch {
    $fatalMessage = $_.Exception.Message
    Close-SecondaryScreenOverlays
    Stop-OverlayAfterFatalError -Message $fatalMessage
}

Log-Info "Script finished"
