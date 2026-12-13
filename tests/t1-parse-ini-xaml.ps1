# t1: parser (all scripts and the generated cleanup), ini parser and settings, XAML texts,
# RestartMessage. Runs in Windows PowerShell 5.1 and PowerShell 7. Shows no window.
param([string]$WorkDir)
. (Join-Path $PSScriptRoot 'TestHelpers.ps1')
$work = New-TestWorkDir -WorkDir $WorkDir -Name 't1'

# 1. Parse every script and the generated cleanup
foreach ($f in Get-ChildItem -LiteralPath $SrcDir -Filter *.ps1) {
    $errs = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs) | Out-Null
    Assert-Test "parse $($f.Name)" ($errs.Count -eq 0) ($errs | ForEach-Object { $_.Message })
}
$errs = $null
[System.Management.Automation.Language.Parser]::ParseInput((Get-GeneratedCleanup), [ref]$null, [ref]$errs) | Out-Null
Assert-Test 'parse generated cleanup' ($errs.Count -eq 0) ($errs | ForEach-Object { $_.Message })
foreach ($f in Get-ChildItem -LiteralPath $SrcDir) {
    $nonAscii = @([IO.File]::ReadAllBytes($f.FullName) | Where-Object { $_ -gt 127 }).Count
    Assert-Test "ASCII only $($f.Name)" ($nonAscii -eq 0) "$nonAscii non-ASCII bytes"
}

# 2. Ini parser and settings - the real code of AutopilotOverlay.ps1
$script:Warnings = [System.Collections.Generic.List[string]]::new()
function Log-Info    { param($Message) }
function Log-Warning { param($Message) $script:Warnings.Add($Message) }
function Log-Error   { param($Message) $script:Warnings.Add($Message) }
foreach ($f in Get-SrcFunction -File 'AutopilotOverlay.ps1' -Name 'Read-Ini', 'Get-IniText') { . ([scriptblock]::Create($f)) }
$settingsCode = Get-SrcBlock -File 'AutopilotOverlay.ps1' -Start '# Variable substitution' -End 'Log-Info "Client:'
$textCode     = Get-SrcBlock -File 'AutopilotOverlay.ps1' -Start '# Assigned to the TextBlocks' -End '# Check functions'
$topVars      = Get-SrcBlock -File 'AutopilotOverlay.ps1' -Start '$DefaultMaximumSeconds' -End 'Add-Type -AssemblyName PresentationFramework'

function Get-Settings {
    param([string]$IniPath)
    $script:Warnings.Clear()
    . ([scriptblock]::Create($topVars))
    $Ini = Read-Ini -Path $IniPath
    . ([scriptblock]::Create($settingsCode))
    . ([scriptblock]::Create($textCode))
    [pscustomobject]@{
        Total = $TotalSeconds; Min = $MinimumSeconds; Max = $MaximumSeconds; Webhook = $WebhookUrl
        Title = $TextTitle; Subtitle = $TextSubtitle; Restart = $TextRestartMessage; Checks = $Checks
        Warnings = @($script:Warnings)
    }
}
function Write-Ini { param([string]$Name, [string]$Text, [Text.Encoding]$Encoding = [Text.UTF8Encoding]::new($false))
    $p = Join-Path $work "$Name.ini"; [IO.File]::WriteAllText($p, $Text, $Encoding); return $p }

$s = Get-Settings (Join-Path $SrcDir 'overlay.ini')
Assert-Test 'example ini: 1200/120/3600' ($s.Total -eq 1200 -and $s.Min -eq 120 -and $s.Max -eq 3600) "$($s.Total)/$($s.Min)/$($s.Max)"
Assert-Test 'example ini: placeholder webhook = none' ($null -eq $s.Webhook)
Assert-Test 'example ini: TriggerWHfB check on HKLM\SOFTWARE\TriggerWHfB\Installed|1' ($s.Checks['TriggerWHfB'] -eq 'registry:HKLM\SOFTWARE\TriggerWHfB\Installed|1') $s.Checks['TriggerWHfB']

$s = Get-Settings (Write-Ini 'nonnumeric' "[Countdown]`r`nTotalSeconds=20m`r`nMinimumSeconds=abc`r`n")
Assert-Test 'non-numeric: defaults 900/120' ($s.Total -eq 900 -and $s.Min -eq 120) "$($s.Total)/$($s.Min)"
Assert-Test 'non-numeric: warning per value' (@($s.Warnings | Where-Object { $_ -like '*not a whole number*' }).Count -eq 2) ($s.Warnings -join ' | ')

$s = Get-Settings (Write-Ini 'overflow' "[Countdown]`r`nTotalSeconds=99999999999`r`n")
Assert-Test 'overflow: no exception, default then fine' ($s.Total -eq 900) "$($s.Total)"

$s = Get-Settings (Write-Ini 'huge' "[Countdown]`r`nTotalSeconds=86400`r`n")
Assert-Test 'huge: capped at default maximum 3600' ($s.Total -eq 3600) "$($s.Total)"

$s = Get-Settings (Write-Ini 'maxset' "[Countdown]`r`nTotalSeconds=5000`r`nMaximumSeconds=7200`r`n")
Assert-Test 'MaximumSeconds setting raises the bound' ($s.Total -eq 5000) "$($s.Total)"

$s = Get-Settings (Write-Ini 'maxlow' "[Countdown]`r`nTotalSeconds=600`r`nMinimumSeconds=300`r`nMaximumSeconds=200`r`n")
Assert-Test 'MaximumSeconds below minimum: raised to minimum' ($s.Max -eq 300 -and $s.Total -eq 300) "$($s.Total)/$($s.Max)"

$s = Get-Settings (Write-Ini 'minlow' "[Countdown]`r`nTotalSeconds=60`r`nMinimumSeconds=30`r`n")
Assert-Test 'minimum below 120 raised; total raised to minimum' ($s.Min -eq 120 -and $s.Total -eq 120) "$($s.Total)/$($s.Min)"

$s = Get-Settings (Write-Ini 'empty-values' "[Countdown]`r`nTotalSeconds=`r`nMinimumSeconds=`r`n[Webhook]`r`nUrl=`r`n[Text]`r`nTitle=`r`n")
Assert-Test 'empty values: defaults' ($s.Total -eq 900 -and $null -eq $s.Webhook -and $s.Title -eq 'Your device is being set up')

$s = Get-Settings (Write-Ini 'dup-section' "[Text]`r`nTitle=A`r`n[Checks]`r`nX=file:C:\x`r`n[Text]`r`nSubtitle=B`r`n")
Assert-Test 'duplicate section merged (Title and Subtitle both kept)' ($s.Title -eq 'A' -and $s.Subtitle -eq 'B') "Title=$($s.Title) Subtitle=$($s.Subtitle)"

$s = Get-Settings (Write-Ini 'webhook-space' "[Webhook]`r`nUrl = PASTE_WEBHOOK_URL_HERE `r`n")
Assert-Test 'placeholder with spaces = none' ($null -eq $s.Webhook)

$s = Get-Settings (Write-Ini 'utf8bom' "[Text]`r`nTitle=Uw apparaat wordt ingericht - $([char]0xE9)$([char]0xE9)n moment`r`n" ([Text.UTF8Encoding]::new($true)))
Assert-Test 'UTF-8 with BOM: accents kept' ($s.Title -eq "Uw apparaat wordt ingericht - $([char]0xE9)$([char]0xE9)n moment") $s.Title

$s = Get-Settings (Write-Ini 'utf16' "[Countdown]`r`nTotalSeconds=300`r`n[Text]`r`nTitle=Uw apparaat`r`n" ([Text.Encoding]::Unicode))
Assert-Test 'UTF-16 (Notepad "Unicode") is read through its BOM' ($s.Total -eq 300 -and $s.Title -eq 'Uw apparaat') "$($s.Total) '$($s.Title)'"
$s = Get-Settings (Write-Ini 'ansi' "[Text]`r`nTitle=$([char]0xE9)$([char]0xE9)n`r`n" ([Text.Encoding]::GetEncoding(1252)))
Assert-Test 'ANSI file: accents are lost (README: save as UTF-8)' ($s.Title -ne "$([char]0xE9)$([char]0xE9)n") $s.Title
$s = Get-Settings (Write-Ini 'comment-inline' "[Text]`r`nTitle=Hello ; not a comment`r`n")
Assert-Test 'semicolon after a value is part of the value' ($s.Title -eq 'Hello ; not a comment') $s.Title

$s = Get-Settings (Write-Ini 'vars'"[Variables]`r`nTenantId=11111111-2222-3333-4444-555555555555`r`n[Checks]`r`nW=registry:HKLM\X\`$TenantId\Y|1`r`n")
Assert-Test 'variable substitution in checks' ($s.Checks['W'] -eq 'registry:HKLM\X\11111111-2222-3333-4444-555555555555\Y|1') $s.Checks['W']

# 3. RestartMessage: no double quotes, at most 500 characters
$s = Get-Settings (Write-Ini 'restart600' "[Text]`r`nRestartMessage=$('x' * 600)`r`n")
Assert-Test 'RestartMessage of 600 characters shortened to 500' ($s.Restart.Length -eq 500) "$($s.Restart.Length)"
Assert-Test 'RestartMessage shortening logged' (@($s.Warnings | Where-Object { $_ -like 'RestartMessage has 600 characters*' }).Count -eq 1)
$s = Get-Settings (Write-Ini 'restartquote' "[Text]`r`nRestartMessage=Say `"hi`" now`r`n")
Assert-Test 'RestartMessage double quotes replaced' ($s.Restart -eq "Say 'hi' now") $s.Restart

# 4. XAML: the real window XAML, texts assigned after loading (like the script does)
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
$xaml = [regex]::Match((Get-Content -LiteralPath (Join-Path $SrcDir 'AutopilotOverlay.ps1') -Raw), "(?s)\`$XAML = @'\r?\n(.*?)\r?\n'@").Groups[1].Value
Assert-Test 'XAML is a literal here-string without ini texts' ($xaml.Length -gt 0 -and $xaml -notmatch '\$Text')
$texts = @('{Binding}', '{Broken', '{Binding Path=Foo}', 'A & B <tag> "quoted"', "$([char]0xE9)$([char]0xE9)n moment", '&#x41; entity', '{}{literal}')
foreach ($t in $texts) {
    $shown = $null
    try {
        $w = [Windows.Markup.XamlReader]::Load([System.Xml.XmlReader]::Create([System.IO.StringReader]$xaml))
        foreach ($n in 'TitleText', 'SubtitleText', 'RestartNoticeText', 'PowerNoticeText') { $w.FindName($n).Text = $t }
        $shown = $w.FindName('TitleText').Text
        $w.Close()
    } catch {
        $shown = "LOAD FAILED: $($_.Exception.Message)"
    }
    Assert-Test "XAML title '$t' shown as typed" ($shown -ceq $t) "shown='$shown'"
}

Write-TestSummary 't1-parse-ini-xaml'
