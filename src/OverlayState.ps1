# -----------------------------------------------------------------------
# OverlayState.ps1
# Dot-source AFTER the logging initialisation in every script that reads or writes state.
# Requires: Log-Info, Log-Warning and Log-Error functions in scope.
# Get-OverlayState and Update-OverlayState throw when state.json exists but cannot be read
# (locked, no permission): the caller decides what to do. They never end the script.
# -----------------------------------------------------------------------

$OverlayRoot       = 'C:\ProgramData\AutopilotOverlay'
$StateFilePath     = Join-Path $OverlayRoot 'state.json'
$InstalledFlagPath = Join-Path $OverlayRoot 'installed.flag'

$ValidWebhookSources = @('overlay', 'watchdog')

# -----------------------------------------------------------------------
# Internal helpers
# -----------------------------------------------------------------------
function Get-OverlayStateDefault {
    return [ordered]@{
        installedUtc   = $null
        completedUtc   = $null
        recoveredUtc   = $null
        webhookSentUtc = $null
        webhookSource  = $null
        recoveryReason = $null
        lastError      = $null
        stagingClearedUtc = $null
        watchdogGaveUpUtc = $null
    }
}

function Format-UtcNow {
    return [datetime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
}

function Ensure-OverlayRoot {
    if (-not (Test-Path -LiteralPath $OverlayRoot)) {
        try {
            New-Item -Path $OverlayRoot -ItemType Directory -Force -ErrorAction Stop | Out-Null
            Log-Info "Overlay folder created: $OverlayRoot"
        } catch {
            Log-Warning "Could not create overlay folder $OverlayRoot`: $($_.Exception.Message)"
        }
    }
}

# The overlay runs as the user and writes state.json, but the folder only gives Users read and
# execute. So state.json keeps an explicit Write entry for Users (S-1-5-32-545, a SID because the
# group name is localized). A state.json created by SYSTEM (installer, watchdog rebuild) gets it here.
# In user context the entry is already there, so nothing is changed.
function Set-StateFileUserWrite {
    $acl = Get-Acl -LiteralPath $StateFilePath -ErrorAction Stop
    $sid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $has = $acl.GetAccessRules($true, $false, [System.Security.Principal.SecurityIdentifier]) | Where-Object {
        $_.IdentityReference -eq $sid -and $_.AccessControlType -eq 'Allow' -and
        ($_.FileSystemRights -band [System.Security.AccessControl.FileSystemRights]::Write) -eq [System.Security.AccessControl.FileSystemRights]::Write
    }
    if ($has) { return }
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($sid, 'Write', 'None', 'None', 'Allow')))
    Set-Acl -LiteralPath $StateFilePath -AclObject $acl -ErrorAction Stop
    Log-Info "Write permission for Users restored on state.json"
}

# Returns $true when the file was written
function Write-StateFile {
    param([pscustomobject]$State)
    try {
        $State | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $StateFilePath -Encoding UTF8 -ErrorAction Stop
    } catch {
        Log-Warning "Could not write state.json to $StateFilePath`: $($_.Exception.Message)"
        return $false
    }
    try {
        Set-StateFileUserWrite
    } catch {
        Log-Warning "Could not restore the write permission for Users on state.json: $($_.Exception.Message)"
    }
    return $true
}

function Build-DefaultState {
    # Tries to reconstruct installedUtc from installed.flag as a fallback
    $defaults = Get-OverlayStateDefault

    if (Test-Path -LiteralPath $InstalledFlagPath) {
        try {
            $item = Get-Item -LiteralPath $InstalledFlagPath -ErrorAction Stop
            $defaults.installedUtc = $item.CreationTimeUtc.ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
            Log-Warning "installedUtc reconstructed from installed.flag - timestamp may be unreliable"
        } catch {
            Log-Warning "installed.flag exists but CreationTimeUtc could not be read: $($_.Exception.Message)"
        }
    }

    return [pscustomobject]$defaults
}

function Merge-StateWithDefaults {
    param([object]$Parsed)
    $defaults = Get-OverlayStateDefault
    foreach ($key in @($defaults.Keys)) {
        $prop = $Parsed.PSObject.Properties[$key]
        if ($null -ne $prop) {
            $defaults[$key] = $prop.Value
        }
    }
    return [pscustomobject]$defaults
}

# -----------------------------------------------------------------------
# Get-OverlayState
# -----------------------------------------------------------------------
function Get-OverlayState {
    Ensure-OverlayRoot

    # A: state.json missing - normal recovery path
    if (-not (Test-Path -LiteralPath $StateFilePath)) {
        Log-Warning "state.json missing - creating default state"
        $defaultState = Build-DefaultState
        $null = Write-StateFile -State $defaultState
        return $defaultState
    }

    # B: state.json exists - read and validate
    try {
        $raw = Get-Content -LiteralPath $StateFilePath -Raw -ErrorAction Stop
    } catch {
        # Not rebuilt: the file may be fine and only locked for a moment
        Log-Error "Could not read state.json: $($_.Exception.Message)"
        throw "Could not read state.json: $($_.Exception.Message)"
    }

    if ([string]::IsNullOrWhiteSpace($raw)) {
        Log-Error "state.json is empty - rebuilding"
        try {
            $corruptName = "state.corrupt-$(Get-Date -Format 'yyyyMMdd-HHmmss').json"
            Rename-Item -LiteralPath $StateFilePath -NewName $corruptName -Force -ErrorAction SilentlyContinue
        } catch { }
        $recovered = Build-DefaultState
        $recovered.lastError = "state.json was empty when read"
        $null = Write-StateFile -State $recovered
        return $recovered
    }

    try {
        $parsed = $raw | ConvertFrom-Json -ErrorAction Stop
    } catch {
        Log-Error "state.json contains invalid JSON - rebuilding: $($_.Exception.Message)"
        try {
            $corruptName = "state.corrupt-$(Get-Date -Format 'yyyyMMdd-HHmmss').json"
            Rename-Item -LiteralPath $StateFilePath -NewName $corruptName -Force -ErrorAction SilentlyContinue
        } catch { }
        $recovered = Build-DefaultState
        $recovered.lastError = "state.json contained invalid JSON: $($_.Exception.Message)"
        $null = Write-StateFile -State $recovered
        return $recovered
    }

    return Merge-StateWithDefaults -Parsed $parsed
}

# -----------------------------------------------------------------------
# Update-OverlayState
# -----------------------------------------------------------------------
function Update-OverlayState {
    param(
        [Parameter(Mandatory)][hashtable]$Updates
    )

    $state = Get-OverlayState

    $stateHash = [ordered]@{
        installedUtc   = $state.installedUtc
        completedUtc   = $state.completedUtc
        recoveredUtc   = $state.recoveredUtc
        webhookSentUtc = $state.webhookSentUtc
        webhookSource  = $state.webhookSource
        recoveryReason = $state.recoveryReason
        lastError      = $state.lastError
        stagingClearedUtc = $state.stagingClearedUtc
        watchdogGaveUpUtc = $state.watchdogGaveUpUtc
    }

    foreach ($key in $Updates.Keys) {
        # Unknown key
        if (-not $stateHash.Contains($key)) {
            Log-Warning "Update-OverlayState: unknown property '$key' - skipped"
            continue
        }

        $value = $Updates[$key]

        # Enforce UTC format on datetime values
        if ($value -is [datetime]) {
            $value = $value.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ', [cultureinfo]::InvariantCulture)
        }

        # webhookSource validation
        if ($key -eq 'webhookSource' -and $null -ne $value -and $value -notin $ValidWebhookSources) {
            Log-Warning "Update-OverlayState: invalid webhookSource '$value' - skipped"
            continue
        }

        # Protect completedUtc and recoveredUtc against being overwritten
        if ($key -in 'completedUtc', 'recoveredUtc' -and -not [string]::IsNullOrWhiteSpace($stateHash[$key])) {
            Log-Warning "Update-OverlayState: $key is already set - overwrite blocked"
            continue
        }

        $stateHash[$key] = $value
    }

    $updated = [pscustomobject]$stateHash
    $null = Write-StateFile -State $updated
    return $updated
}

# -----------------------------------------------------------------------
# Read-StateValue - reads one field straight from disk, to prove that a write arrived
# -----------------------------------------------------------------------
function Read-StateValue {
    param([Parameter(Mandatory)][string]$Name)
    try {
        $parsed = Get-Content -LiteralPath $StateFilePath -Raw -ErrorAction Stop | ConvertFrom-Json -ErrorAction Stop
        return [string]$parsed.$Name
    } catch {
        Log-Warning "Could not read $Name from state.json: $($_.Exception.Message)"
        return ''
    }
}
