# Shared helpers for the tests. Dot-source from a test script.
# The tests never run the installer, watchdog, cleanup or overlay against the real
# C:\ProgramData\AutopilotOverlay, the registry or the task scheduler: they use copies with
# patched paths in a work folder and mocks for webhooks, scheduled tasks and shutdown.

$SrcDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'src'
$script:Passed = 0
$script:Failed = 0

function New-TestWorkDir {
    param([string]$WorkDir, [string]$Name)
    if (-not $WorkDir) { $WorkDir = Join-Path ([IO.Path]::GetTempPath()) 'autopilot-overlay-tests' }
    $dir = Join-Path $WorkDir $Name
    if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    return $dir
}

function Assert-Test {
    param([string]$Name, [bool]$Condition, [string]$Detail = '')
    if ($Condition) {
        $script:Passed++
        Write-Host "PASS  $Name"
    } else {
        $script:Failed++
        Write-Host "FAIL  $Name  $Detail" -ForegroundColor Red
    }
}

function Write-TestSummary {
    param([string]$Suite)
    Write-Host "RESULT $Suite (PS $($PSVersionTable.PSVersion)): $script:Passed passed, $script:Failed failed"
}

# Function definitions from a source script, by name, as text (via the AST)
function Get-SrcFunction {
    param([string]$File, [string[]]$Name)
    $ast = [System.Management.Automation.Language.Parser]::ParseFile((Join-Path $SrcDir $File), [ref]$null, [ref]$null)
    $ast.FindAll({ $args[0] -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true) |
        Where-Object { $_.Name -in $Name } | ForEach-Object { $_.Extent.Text }
}

# Text between two marker lines of a source script (start included, end excluded)
function Get-SrcBlock {
    param([string]$File, [string]$Start, [string]$End)
    $text = Get-Content -LiteralPath (Join-Path $SrcDir $File) -Raw
    $i = $text.IndexOf($Start)
    $j = $text.IndexOf($End, $i + 1)
    if ($i -lt 0 -or $j -lt 0) { throw "Block '$Start' .. '$End' not found in $File" }
    return $text.Substring($i, $j - $i)
}

# The cleanup script that the installer generates (here-string in the installer)
function Get-GeneratedCleanup {
    $inst = Get-Content -LiteralPath (Join-Path $SrcDir 'Install-AutopilotOverlay.ps1') -Raw
    $m = [regex]::Match($inst, "(?s)\`$CleanupContent = @'\r?\n(.*?)\r?\n'@")
    if (-not $m.Success) { throw 'Cleanup here-string not found in the installer' }
    return $m.Groups[1].Value
}

# Copy of a source file with replacements; throws when a replacement does not apply
function Copy-Patched {
    param(
        [string]$File, [string]$Destination, [System.Collections.IDictionary]$Patches = @{}, [string]$Text,
        # Safety: strings that may not be left in the copy (real paths the script writes to)
        [string[]]$MustNotContain = @('C:\ProgramData\AutopilotOverlay')
    )
    if (-not $Text) { $Text = Get-Content -LiteralPath (Join-Path $SrcDir $File) -Raw }
    $Text = $Text -replace "`r?`n", "`r`n"
    foreach ($k in $Patches.Keys) {
        $new = $Text.Replace($k, $Patches[$k])
        if ($new -eq $Text) { throw "Patch not applied in $File`: $k" }
        $Text = $new
    }
    foreach ($bad in $MustNotContain) {
        if ($Text.Contains($bad)) { throw "Patched $File still contains '$bad'" }
    }
    [IO.File]::WriteAllText($Destination, $Text, [Text.UTF8Encoding]::new($true))
}
