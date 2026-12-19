#Requires -Version 5.1
<#
.SYNOPSIS
    EZ Triage: a window for running Eric Zimmerman's tools against collected evidence.
    Start it with Start-EZTriage.cmd (or: powershell -STA -ExecutionPolicy Bypass -File EZTriage.ps1).
#>
param(
    [string]$ToolsPath,   # optional: preselect the EZ Tools folder
    [string]$Evidence,    # optional: open this collection on start
    [string]$CaseDir,     # optional: case folder (default: next to the evidence)
    [switch]$NoAdmin      # optional: do not ask for administrator rights on start
)
$ErrorActionPreference = 'Stop'
$AppRoot = $PSScriptRoot
$EnginePath = Join-Path $AppRoot 'lib\EZTriage.Engine.psm1'

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

function Show-Message([string]$Text, [string]$Icon = 'Information', [string]$Buttons = 'OK') {
    [Windows.MessageBox]::Show($Text, 'EZ Triage', $Buttons, $Icon)
}

# The launcher hides the console, so startup errors must surface as a message box.
trap {
    Show-Message "EZ Triage could not start:`n`n$($_.Exception.Message)`n`n$($_.InvocationInfo.PositionMessage)" 'Error' | Out-Null
    exit 1
}

Import-Module $EnginePath -Force

# Relaunch when needed: WPF needs an STA thread, and reading a mounted drive's $MFT/$J
# (and locked files) needs administrator rights. The elevated copy gets -NoAdmin so it
# never loops. If the UAC prompt is declined, EZ Triage carries on without admin rights.
$needSta = [Threading.Thread]::CurrentThread.ApartmentState -ne 'STA'
$needAdmin = -not $NoAdmin -and -not (Test-EztElevated)
if ($needSta -or $needAdmin) {
    $relaunch = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', (Format-EztArg $PSCommandPath))
    foreach ($kv in $PSBoundParameters.GetEnumerator()) {
        if ($kv.Key -eq 'NoAdmin') { continue }
        $relaunch += @("-$($kv.Key)", (Format-EztArg ([string]$kv.Value)))
    }
    if ($needAdmin) {
        try {
            Start-Process powershell.exe -ArgumentList ($relaunch + '-NoAdmin') -Verb RunAs -WorkingDirectory $AppRoot
            return
        } catch { }   # UAC declined: continue without admin rights
    }
    if ($needSta) {
        if ($NoAdmin -or $needAdmin) { $relaunch += '-NoAdmin' }
        Start-Process powershell.exe -ArgumentList $relaunch
        return
    }
}

#region Settings

$SettingsFile = Join-Path $env:APPDATA 'EZTriage\settings.json'

function Get-DefaultToolsPath {
    # Get-ZimmermanTools.ps1 now puts the current build in a 'net' folder; older downloads used 'net9'.
    $parent = Split-Path $AppRoot
    $candidates = foreach ($base in @($AppRoot, $parent, 'C:\Tools')) {
        foreach ($sub in @('net', 'net9', 'EZTools\net', 'EZTools\net9', 'EZTools')) { Join-Path $base $sub }
    }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath (Join-Path $c 'MFTECmd.exe')) { return (Resolve-Path -LiteralPath $c).Path }
    }
    ''
}

function Read-Settings {
    $cfg = @{
        ToolsPath = ''; CaseRoot = ''; LastEvidenceDir = ''; LightSlots = 3; Policy = 'Ask'
        Preset = 'FOR508 triage'; Selected = @((Get-EztPresets)['FOR508 triage']); Options = Get-EztDefaultOptions
    }
    if (Test-Path -LiteralPath $SettingsFile) {
        try {
            $j = Get-Content -LiteralPath $SettingsFile -Raw | ConvertFrom-Json
            foreach ($k in 'ToolsPath', 'CaseRoot', 'LastEvidenceDir', 'LightSlots', 'Policy', 'Preset') { if ($null -ne $j.$k) { $cfg[$k] = $j.$k } }
            if ($null -ne $j.Selected) { $cfg.Selected = @($j.Selected) }
            if ($j.Options) { foreach ($p in $j.Options.PSObject.Properties) { if ($cfg.Options.ContainsKey($p.Name)) { $cfg.Options[$p.Name] = $p.Value } } }
            $cfg.Options.MftFiles = @($cfg.Options.MftFiles); $cfg.Options.EvtxLogs = @($cfg.Options.EvtxLogs)
        } catch { }
    }
    if (-not $cfg.ToolsPath -or -not (Test-Path -LiteralPath $cfg.ToolsPath)) { $cfg.ToolsPath = Get-DefaultToolsPath }
    $cfg
}

function Save-Settings {
    try {
        $st = $S.Settings
        $st.Selected = @($S.Selected)
        $st.Options = $S.Options
        [void](New-Item -ItemType Directory -Path (Split-Path $SettingsFile) -Force)
        ([pscustomobject]$st) | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $SettingsFile -Encoding UTF8
    } catch { }
}

#endregion

#region Window

[xml]$xaml = Get-Content -LiteralPath (Join-Path $AppRoot 'lib\MainWindow.xaml') -Raw
$Window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in $xaml.SelectNodes('//*[@*[local-name()="Name"]]')) {
    $name = $n.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')
    if (-not $name) { $name = $n.GetAttribute('Name') }
    if ($name) { $ui[$name] = $Window.FindName($name) }
}

$script:S = @{
    Settings = Read-Settings; ToolInfo = $null; Evidence = $null; EvidenceLoading = $false; EvidenceSeq = 0
    Avail = @{}; EvidenceLogs = @(); Previous = @{}; Rows = @{}; LogRows = @{}; PresetButtons = @{}
    Focus = 'EvtxECmd'; Selected = New-Object 'System.Collections.Generic.List[string]'
    Bg = New-Object Collections.ArrayList; Run = $null; Plan = $null; Batch = $null
    AllLog = New-Object Text.StringBuilder; LogItems = @{}; ViewPath = ''; ViewSize = -1; Suspend = $false
}
$S.Options = $S.Settings.Options
foreach ($id in $S.Settings.Selected) { if (-not $S.Selected.Contains($id)) { $S.Selected.Add($id) } }

$Brush = @{
    Text = '#1B1F23'; Muted = '#5A636E'; Faint = '#7A838D'; Good = '#1E7B46'; Warn = '#8A5A00'; Bad = '#B3261E'; Busy = '#0F6CBD'
    Focus = '#E5F1FB'; Preset = '#DCEBFA'
}
$catalog = Get-EztCatalog
$ui.LblVersion.Text = "EZ Triage $(Get-EztVersion)"

# Fit the screen it opens on (collection laptops are often 1366x768 or 1080p at 125%).
$work = [Windows.SystemParameters]::WorkArea
if ($Window.Height -gt $work.Height - 10) { $Window.Height = [Math]::Max($Window.MinHeight, $work.Height - 10) }
if ($Window.Width -gt $work.Width - 10) { $Window.Width = [Math]::Max($Window.MinWidth, $work.Width - 10) }
if ($work.Height -lt 860) { $Window.WindowState = 'Maximized' }

#endregion

#region Background work (keeps the window responsive)

function Start-Background([string]$Script, [object[]]$Arguments, [scriptblock]$OnDone) {
    $ps = [powershell]::Create()
    [void]$ps.AddScript($Script)
    foreach ($a in $Arguments) { [void]$ps.AddArgument($a) }
    [void]$S.Bg.Add(@{ PS = $ps; Handle = $ps.BeginInvoke(); OnDone = $OnDone })
}

function Update-Background {
    foreach ($b in @($S.Bg)) {
        if (-not $b.Handle.IsCompleted) { continue }
        [void]$S.Bg.Remove($b)
        $result = $null; $err = $null
        try { $result = $b.PS.EndInvoke($b.Handle) } catch { $err = $_.Exception.InnerException; if (-not $err) { $err = $_.Exception } }
        if (-not $err -and $b.PS.Streams.Error.Count) { $err = $b.PS.Streams.Error[0].Exception }
        $b.PS.Dispose()
        try { & $b.OnDone $(if ($result -and $result.Count) { $result[0] } else { $null }) $err } catch { $ui.LblStatus.Text = "Error: $($_.Exception.Message)" }
    }
}

#endregion

#region Tools folder

function Set-ToolsFolder([string]$Path) {
    $Path = $Path.Trim().Trim('"')
    $ui.TxtTools.Text = $Path
    $S.ToolInfo = $null
    $ui.BtnOpenTE.IsEnabled = $false
    $ui.BtnOpenTE.ToolTip = 'Timeline Explorer was not found in the EZ Tools folder'
    if (-not $Path) { $ui.LblTools.Text = 'Point to the folder with MFTECmd.exe, PECmd.exe and the other tools.'; Update-All; return }
    $ti = Find-EztTools -Path $Path
    if (-not $ti.Tools.Count) {
        $ui.LblTools.Text = 'No EZ Tools found in this folder.'
        $ui.LblTools.Foreground = $Brush.Bad
    } else {
        $S.ToolInfo = $ti
        $S.Settings.ToolsPath = $Path
        if ($ti.TimelineExplorer) { $ui.BtnOpenTE.IsEnabled = $true; $ui.BtnOpenTE.ToolTip = "Open CSV output in Timeline Explorer ($($ti.TimelineExplorer))" }
        $total = $catalog.Count
        $msg = "$($ti.Tools.Count) of $total tools found"
        if ($ti.Missing.Count) { $msg += " (missing: $($ti.Missing -join ', '))" }
        if ($ti.DotNet.Message) { $msg += ". $($ti.DotNet.Message)" }
        $ui.LblTools.Text = $msg
        $ui.LblTools.Foreground = $(if ($ti.DotNet.Ok) { $Brush.Muted } else { $Brush.Bad })
        $ui.LblVersion.Text = "EZ Triage $(Get-EztVersion)  |  $($ti.DotNet.Message)"
    }
    Update-EvtxRecover -ToolsChanged
    Update-BatchList
    Update-All
}

function Update-BatchList {
    $S.Suspend = $true
    $ui.CmbBatch.Items.Clear()
    $files = @(); if ($S.ToolInfo) { $files = @($S.ToolInfo.BatchFiles) }
    if (-not $files.Count) { $files = @('DFIRBatch.reb') }
    foreach ($f in $files) { [void]$ui.CmbBatch.Items.Add($f) }
    $want = $S.Options.RecmdBatch
    if ($want -and -not $ui.CmbBatch.Items.Contains($want)) { [void]$ui.CmbBatch.Items.Add($want) }
    $ui.CmbBatch.SelectedItem = $want
    if ($null -eq $ui.CmbBatch.SelectedItem) { $ui.CmbBatch.SelectedIndex = 0 }
    $S.Suspend = $false
}

#endregion

#region Evidence and case folder

function Get-ParentDir([string]$Path) {
    # Parent folder, or '' for a drive root or an empty path. Split-Path in PowerShell 5.1
    # throws on "F:" and returns '' for "F:\", which then breaks Join-Path.
    $p = $Path.Trim().Trim('"').TrimEnd('\')
    if (-not $p -or $p -match '^[A-Za-z]:$') { return '' }
    try { $d = [IO.Path]::GetDirectoryName($p) } catch { return '' }
    if ($d) { $d } else { '' }
}

function Get-DefaultCaseDir([string]$EvidencePath) {
    $p = $EvidencePath.Trim().Trim('"').TrimEnd('\')
    if ($p -match '^[A-Za-z]:$') { $leaf = 'Drive_' + $p.Substring(0, 1).ToUpperInvariant() }
    elseif ($p -like '*.zip') { $leaf = [IO.Path]::GetFileNameWithoutExtension($p) }
    else { $leaf = [IO.Path]::GetFileName($p) }
    if (-not $leaf) { $leaf = 'Evidence' }
    $root = $S.Settings.CaseRoot
    if (-not $root -or -not (Test-Path -LiteralPath $root)) {
        # Next to the collection; for a mounted drive (no parent) on the Desktop, so the
        # case output is never written onto the evidence drive by default.
        $root = Get-ParentDir $p
        if (-not $root) { $root = Join-Path ([Environment]::GetFolderPath('Desktop')) 'EZTriage Cases' }
    }
    Join-Path $root "${leaf}_EZTriage"
}

function Get-CaseDirFor([string]$EvidencePath) {
    # With several collections the case box holds a parent folder; each collection gets
    # <name>_EZTriage inside it (the same layout as Invoke-EZTriage.ps1 -CaseRoot).
    $c = $ui.TxtCase.Text.Trim().Trim('"')
    if (-not $c) { return '' }
    if ($S.Batch) {
        $leaf = if ($EvidencePath -like '*.zip') { [IO.Path]::GetFileNameWithoutExtension($EvidencePath) } else { Split-Path $EvidencePath.TrimEnd('\') -Leaf }
        return Join-Path $c "${leaf}_EZTriage"
    }
    $c
}

function Get-ExtractDir {
    $ev = if ($S.Batch) { $S.Batch[0] } else { $ui.TxtEvidence.Text.Trim().Trim('"') }
    $case = Get-CaseDirFor $ev
    if ($ev -notlike '*.zip' -or -not $case) { return $null }
    Join-Path $case ('Evidence\' + [IO.Path]::GetFileNameWithoutExtension($ev))
}

function Clear-Batch {
    $S.Batch = $null
    $ui.TxtEvidence.IsReadOnly = $false
}

function Set-EvidenceBatch([string[]]$Paths, [bool]$ResetCase = $true) {
    # Several ZIPs: the same tools and options run on each, one at a time. The tool list
    # and command preview are worked out from the first collection.
    $S.Batch = @($Paths | Sort-Object)
    $ui.TxtEvidence.IsReadOnly = $true
    if ($ResetCase) {
        $root = $S.Settings.CaseRoot
        if (-not $root -or -not (Test-Path -LiteralPath $root)) { $root = Split-Path $S.Batch[0] }
        $ui.TxtCase.Text = $root
    }
    $names = @($S.Batch | ForEach-Object { Split-Path $_ -Leaf })
    Set-Evidence $S.Batch[0] $false ("{0} collections: {1}" -f $names.Count, ($names -join ';  '))
}

function Update-EvidenceSelection {
    # Re-read the current selection (after the tools or case folder changed).
    if ($S.Batch) { Set-EvidenceBatch $S.Batch $false }
    elseif ($ui.TxtEvidence.Text.Trim()) { Set-Evidence $ui.TxtEvidence.Text $false }
}

function Set-Evidence([string]$Path, [bool]$ResetCase = $true, [string]$Display = '') {
    $Path = $Path.Trim().Trim('"')
    if ($Path -match '^[A-Za-z]:$') { $Path += '\' }
    $ui.TxtEvidence.Text = $(if ($Display) { $Display } else { $Path })
    $S.Evidence = $null; $S.Avail = @{}; $S.EvidenceLogs = @()
    if (-not $Path) { $ui.LblEvidence.Text = 'A KAPE or Velociraptor collection (folder or ZIP), or a mounted drive.'; Update-All; return }
    if ($ResetCase) { $ui.TxtCase.Text = Get-DefaultCaseDir $Path }
    $S.EvidenceSeq++
    $seq = $S.EvidenceSeq
    $S.EvidenceLoading = $true
    $ui.LblEvidence.Foreground = $Brush.Muted
    $ui.LblEvidence.Text = 'Reading evidence...'
    $toolsPath = if ($S.ToolInfo) { $S.ToolInfo.Path } else { '' }
    # One line in multi-collection mode, so the options panel keeps its height.
    $prefix = if ($S.Batch) { "$($S.Batch.Count) collections; the tool list and commands use the first one. " } else { '' }
    Start-Background -Script {
        param($EnginePath, $Path, $ExtractTo, $ToolsPath, $Options)
        Import-Module $EnginePath
        $ev = Open-EztEvidence -Path $Path -ExtractTo $ExtractTo
        $ti = if ($ToolsPath) { Find-EztTools -Path $ToolsPath } else { $null }
        $avail = @{}; $logs = @()
        if (-not $ev.Error) {
            $avail = Get-EztAvailability -Evidence $ev -Options $Options -ToolInfo $ti
            foreach ($v in $ev.Volumes) {
                foreach ($d in @(Resolve-EztPath $ev $v 'Windows\System32\winevt\Logs')) {
                    $logs += @((Get-EztChildren $ev $d).Values | Where-Object { $_.Name -like '*.evtx' } | ForEach-Object { $_.Name })
                }
            }
        }
        [pscustomobject]@{ Evidence = $ev; Avail = $avail; Logs = @($logs | Sort-Object -Unique) }
    }.ToString() -Arguments @($EnginePath, $Path, (Get-ExtractDir), $toolsPath, $S.Options) -OnDone {
        param($r, $err)
        if ($seq -ne $S.EvidenceSeq) { return }   # a newer selection replaced this one
        $S.EvidenceLoading = $false
        if ($err) { $ui.LblEvidence.Text = "Could not read evidence: $($err.Message)"; $ui.LblEvidence.Foreground = $Brush.Bad; Update-All; return }
        if ($r.Evidence.Error) { $ui.LblEvidence.Text = $r.Evidence.Error; $ui.LblEvidence.Foreground = $Brush.Bad; Update-All; return }
        $S.Evidence = $r.Evidence; $S.Avail = $r.Avail; $S.EvidenceLogs = @($r.Logs)
        $text = "${prefix}Detected: $($r.Evidence.Description)"
        if (-not $prefix) {   # with several collections the line stays short
            if ($r.Evidence.IsZip -and -not $r.Evidence.Extracted) { $text += '. The ZIP is extracted once into the case folder when you start.' }
            elseif ($r.Evidence.Extracted) { $text += '. Using the copy extracted earlier.' }
        }
        if ($r.Evidence.Warnings.Count) { $text += "`n" + ($r.Evidence.Warnings -join "`n") }
        $ui.LblEvidence.Text = $text
        $ui.LblEvidence.Foreground = $(if ($r.Evidence.Volumes.Count) { $Brush.Muted } else { $Brush.Warn })
        $S.Settings.LastEvidenceDir = Get-ParentDir $Path
        Build-LogList
        Update-All
    }.GetNewClosure()
    Update-All
}

function Update-CaseInfo {
    $S.Previous = @{}
    $case = $ui.TxtCase.Text.Trim()
    if ($S.Batch) {
        $ui.LblCase.Text = if ($case) { "Each collection gets its own <name>_EZTriage folder in here. Tools already processed there are skipped (Ask counts as Skip)." } else { 'Choose a folder. Each collection gets its own case folder in it.' }
        Update-LogViewList
        return
    }
    if (-not $case) { $ui.LblCase.Text = 'Output goes here, one folder per tool.'; return }
    if (-not (Test-Path -LiteralPath $case)) { $ui.LblCase.Text = 'New case folder. It is created when you start.'; Update-LogViewList; return }
    foreach ($t in $catalog) {
        $m = Join-Path $case "$($t.Category)\$($t.Id)\_eztriage.json"
        if (Test-Path -LiteralPath $m) {
            try {
                $j = Get-Content -LiteralPath $m -Raw | ConvertFrom-Json
                $ok = @($j.Jobs | Where-Object { $_.Status -in 'Done', 'Warnings' })
                if ($ok.Count) { $S.Previous[$t.Id] = ($ok | ForEach-Object Finished | Sort-Object | Select-Object -Last 1) }
            } catch { }
        }
    }
    $done = if ($S.Previous.Count -eq 1) { '1 tool' } else { "$($S.Previous.Count) tools" }
    $ui.LblCase.Text = if ($S.Previous.Count) { "Existing case: $done already processed here. They are marked in the list." } else { 'Existing folder. Output goes into it, one folder per tool.' }
    Update-LogViewList
}

#endregion

#region Tool list

function New-Text([string]$Text, [string]$Color = $Brush.Text, [string]$Weight = 'Normal') {
    $t = New-Object Windows.Controls.TextBlock
    $t.Text = $Text; $t.Foreground = $Color; $t.FontWeight = $Weight
    $t
}

function Build-ToolList {
    $ui.PnlTools.Children.Clear()
    $S.Rows = @{}
    $groups = New-Object Collections.Specialized.OrderedDictionary
    foreach ($t in $catalog) { if (-not $groups.Contains($t.Group)) { $groups[$t.Group] = New-Object Collections.ArrayList }; [void]$groups[$t.Group].Add($t) }
    foreach ($g in $groups.Keys) {
        $h = New-Text $g $Brush.Muted 'SemiBold'
        $h.Margin = '2,8,0,2'
        [void]$ui.PnlTools.Children.Add($h)
        foreach ($t in $groups[$g]) {
            $border = New-Object Windows.Controls.Border
            $border.CornerRadius = 2; $border.Padding = '4,0,2,0'
            $grid = New-Object Windows.Controls.Grid
            foreach ($w in 'Auto', '*') { $cd = New-Object Windows.Controls.ColumnDefinition; $cd.Width = $w; $grid.ColumnDefinitions.Add($cd) }
            $chk = New-Object Windows.Controls.CheckBox
            $chk.VerticalAlignment = 'Center'; $chk.Tag = $t.Id; $chk.Margin = '0,0,6,0'
            $chk.ToolTip = "Run $($t.Id)"
            $chk.Add_Click({ param($src, $evt) Set-ToolSelected $src.Tag ([bool]$src.IsChecked) })
            $btn = New-Object Windows.Controls.Button
            $btn.Tag = $t.Id; $btn.Background = 'Transparent'; $btn.BorderBrush = 'Transparent'; $btn.Padding = '2,4'
            $btn.HorizontalContentAlignment = 'Stretch'; $btn.Cursor = 'Hand'; $btn.ToolTip = "Show $($t.Id) options"
            $inner = New-Object Windows.Controls.DockPanel
            $status = New-Text '' $Brush.Muted
            $status.Margin = '8,0,0,0'
            [Windows.Controls.DockPanel]::SetDock($status, 'Right')
            $name = New-Object Windows.Controls.TextBlock
            $name.TextTrimming = 'CharacterEllipsis'
            $r1 = New-Object Windows.Documents.Run -ArgumentList $t.Id
            $r2 = New-Object Windows.Documents.Run -ArgumentList "  $($t.Artifact)"
            $r2.Foreground = $Brush.Muted
            $name.Inlines.Add($r1); $name.Inlines.Add($r2)
            [void]$inner.Children.Add($status); [void]$inner.Children.Add($name)
            $btn.Content = $inner
            $btn.Add_Click({ param($src, $evt) Set-Focus $src.Tag })
            [Windows.Controls.Grid]::SetColumn($btn, 1)
            [void]$grid.Children.Add($chk); [void]$grid.Children.Add($btn)
            $border.Child = $grid
            [void]$ui.PnlTools.Children.Add($border)
            $S.Rows[$t.Id] = @{ Border = $border; Check = $chk; Status = $status }
        }
    }
}

function Build-Presets {
    foreach ($name in (Get-EztPresets).Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $name; $b.Tag = $name; $b.Margin = '0,0,4,4'; $b.Padding = '8,2'; $b.MinHeight = 24
        $b.Add_Click({ param($src, $evt) Set-Preset $src.Tag })
        [void]$ui.PnlPresets.Children.Add($b)
        $S.PresetButtons[$name] = $b
    }
}

function Set-Preset([string]$Name) {
    $S.Settings.Preset = $Name
    $S.Selected.Clear()
    foreach ($id in (Get-EztPresets)[$Name]) { $S.Selected.Add($id) }
    Update-All
}

function Set-ToolSelected([string]$Id, [bool]$On) {
    if ($On -and -not $S.Selected.Contains($Id)) { $S.Selected.Add($Id) }
    if (-not $On) { [void]$S.Selected.Remove($Id) }
    $S.Settings.Preset = ''
    foreach ($p in (Get-EztPresets).GetEnumerator()) {
        if (-not (Compare-Object @($p.Value) @($S.Selected)) -and $p.Value.Count -eq $S.Selected.Count) { $S.Settings.Preset = $p.Key }
    }
    Set-Focus $Id
}

function Get-ToolRunStatus([string]$Id) {
    if (-not $S.Plan) { return $null }
    $tp = $S.Plan.Tools | Where-Object { $_.Tool.Id -eq $Id }
    if (-not $tp -or -not $tp.Jobs.Count) { return $null }
    $st = @($tp.Jobs | ForEach-Object Status)
    foreach ($k in 'Running', 'Failed', 'Cancelled', 'Warnings', 'NoOutput', 'Queued', 'Done', 'Skipped') { if ($st -contains $k) { return $k } }
    $null
}

function Update-ToolRows {
    $running = Test-RunActive
    foreach ($t in $catalog) {
        $row = $S.Rows[$t.Id]
        $installed = $S.ToolInfo -and $S.ToolInfo.Tools[$t.Id]
        $row.Check.IsChecked = $S.Selected.Contains($t.Id)
        $row.Check.IsEnabled = [bool]$installed -and -not $running
        $row.Border.Background = $(if ($S.Focus -eq $t.Id) { $Brush.Focus } else { 'Transparent' })
        $text = ''; $color = $Brush.Muted
        $rs = Get-ToolRunStatus $t.Id
        if (-not $S.ToolInfo) { $text = '' }
        elseif (-not $installed) { $text = 'not installed'; $color = $Brush.Faint }
        elseif ($rs -and ($running -or $rs -ne 'Queued')) {
            $text = Get-EztStatusText $rs
            $color = switch ($rs) { 'Done' { $Brush.Good } 'Running' { $Brush.Busy } 'Warnings' { $Brush.Warn } 'NoOutput' { $Brush.Warn } 'Failed' { $Brush.Bad } default { $Brush.Muted } }
        }
        elseif ($S.Evidence) {
            $a = $S.Avail[$t.Id]
            if ($S.Previous.ContainsKey($t.Id)) { $text = 'processed ' + ([string]$S.Previous[$t.Id]).Split(' ')[0]; $color = $Brush.Warn }
            elseif ($a) { $text = $a }
            else { $text = 'not found'; $color = $Brush.Faint }
        }
        $row.Status.Text = $text; $row.Status.Foreground = $color
    }
    foreach ($kv in $S.PresetButtons.GetEnumerator()) {
        $kv.Value.Background = $(if ($S.Settings.Preset -eq $kv.Key) { $Brush.Preset } else { [Windows.SystemColors]::ControlBrush })
        $kv.Value.IsEnabled = -not $running
    }
}

#endregion

#region Options panel

function Set-Focus([string]$Id) {
    $S.Focus = $Id
    $t = $catalog | Where-Object Id -eq $Id
    $ui.GrpOptions.Header = "$Id options"
    $ui.LblToolDesc.Text = $t.Description
    $ui.PnlMft.Visibility = $(if ($Id -eq 'MFTECmd') { 'Visible' } else { 'Collapsed' })
    $ui.PnlEvtx.Visibility = $(if ($Id -eq 'EvtxECmd') { 'Visible' } else { 'Collapsed' })
    $ui.PnlRecmd.Visibility = $(if ($Id -eq 'RECmd') { 'Visible' } else { 'Collapsed' })
    $ui.LblNoOptions.Visibility = $(if ($Id -in 'MFTECmd', 'EvtxECmd', 'RECmd') { 'Collapsed' } else { 'Visible' })
    Update-All
}

function Write-OptionsToUi {
    $S.Suspend = $true
    $o = $S.Options
    $ui.ChkMftMFT.IsChecked = $o.MftFiles -contains 'MFT'
    $ui.ChkMftJ.IsChecked = $o.MftFiles -contains 'J'
    $ui.ChkMftLogFile.IsChecked = $o.MftFiles -contains 'LogFile'
    $ui.ChkMftBoot.IsChecked = $o.MftFiles -contains 'Boot'
    $ui.ChkMftSDS.IsChecked = $o.MftFiles -contains 'SDS'
    $ui.ChkMftAt.IsChecked = [bool]$o.MftAllTimestamps
    $ui.ChkMftRs.IsChecked = [bool]$o.MftRecoverSlack
    $ui.RbEvtxKey.IsChecked = $o.EvtxMode -eq 'Key'
    $ui.RbEvtxPick.IsChecked = $o.EvtxMode -eq 'Pick'
    $ui.RbEvtxAll.IsChecked = $o.EvtxMode -eq 'All'
    $ui.RbIdFor508.IsChecked = $o.EvtxIdMode -eq 'FOR508'
    $ui.RbIdWeb.IsChecked = $o.EvtxIdMode -eq 'WebServer'
    $ui.RbIdAll.IsChecked = $o.EvtxIdMode -eq 'All'
    $ui.RbIdCustom.IsChecked = $o.EvtxIdMode -eq 'Custom'
    $ui.TxtCustomIds.Text = $o.EvtxCustomIds
    $ui.ChkEvtxRr.IsChecked = [bool]$o.EvtxRecover
    $ids = (Get-EztFor508Ids) -split ','
    $ui.LblIdFor508.Text = "FOR508 event IDs ($($ids.Count))"
    $ui.RbIdFor508.ToolTip = "The $($ids.Count) event IDs from config\EventIds-FOR508.txt, the list used by Automate_EvtxECmd.ps1"
    $web = (Get-EztWebIds) -split ','
    $ui.LblIdWeb.Text = "Web server (IIS) ($($web.Count))"
    $ui.RbIdWeb.ToolTip = "The FOR508 event IDs plus the IIS and ASP.NET ones in config\EventIds-WebServer.txt (ASP.NET 1309/1310/1316 ViewState and errors, w3wp.exe crashes, IIS worker process failures, IIS configuration changes). With FOR508 key logs, the IIS logs in config\EventLogs-WebServer.txt are read too."
    $S.Suspend = $false
}

function Read-OptionsFromUi {
    if ($S.Suspend) { return }
    $o = $S.Options
    $files = @()
    foreach ($k in 'MFT', 'J', 'LogFile', 'Boot', 'SDS') { if ($ui["ChkMft$k"].IsChecked) { $files += $k } }
    $o.MftFiles = $files
    $o.MftAllTimestamps = [bool]$ui.ChkMftAt.IsChecked
    $o.MftRecoverSlack = [bool]$ui.ChkMftRs.IsChecked
    $o.EvtxMode = if ($ui.RbEvtxAll.IsChecked) { 'All' } elseif ($ui.RbEvtxPick.IsChecked) { 'Pick' } else { 'Key' }
    $prevIdMode = $o.EvtxIdMode
    $o.EvtxIdMode = if ($ui.RbIdAll.IsChecked) { 'All' } elseif ($ui.RbIdCustom.IsChecked) { 'Custom' } elseif ($ui.RbIdWeb.IsChecked) { 'WebServer' } else { 'FOR508' }
    $o.EvtxCustomIds = $ui.TxtCustomIds.Text
    $o.EvtxRecover = [bool]$ui.ChkEvtxRr.IsChecked
    Update-EvtxRecover
    if ($ui.CmbBatch.SelectedItem) { $o.RecmdBatch = [string]$ui.CmbBatch.SelectedItem }
    if ($o.EvtxMode -eq 'Key') { $o.EvtxLogs = @(Get-EztEvtxKeyLogs $o.EvtxIdMode) }
    elseif ($o.EvtxMode -eq 'Pick') {
        # Logs ticked earlier that have no row right now (not in this evidence) stay ticked.
        $ticked = @($S.LogRows.Keys | Where-Object { $S.LogRows[$_].IsChecked })
        $kept = @(@($o.EvtxLogs) | Where-Object { $_ -and -not $S.LogRows.ContainsKey($_) })
        $o.EvtxLogs = @($ticked + $kept | Select-Object -Unique)
    }
    # Web server adds the IIS logs to the key logs, so the list is rebuilt when that changes.
    if (($prevIdMode -eq 'WebServer') -ne ($o.EvtxIdMode -eq 'WebServer')) { Build-LogList } else { Update-LogChecks }
    Update-All
}

function Update-EvtxRecover([switch]$ToolsChanged) {
    # --rr only exists in newer EvtxECmd builds. The installed one is asked (its help) when the
    # box is ticked or the tools folder changes, so a run never fails on an unknown option.
    if ($ToolsChanged) { $ui.LblEvtxRr.Visibility = 'Collapsed' }
    if (-not $S.Options.EvtxRecover) { return }
    $exe = if ($S.ToolInfo) { $S.ToolInfo.Tools['EvtxECmd'] } else { '' }
    if (-not $exe) { return }
    [Windows.Input.Mouse]::OverrideCursor = [Windows.Input.Cursors]::Wait
    try { $ok = Test-EztToolOption $exe '--rr' } finally { [Windows.Input.Mouse]::OverrideCursor = $null }
    if ($ok) { $ui.LblEvtxRr.Visibility = 'Collapsed'; return }
    $S.Options.EvtxRecover = $false
    $S.Suspend = $true; $ui.ChkEvtxRr.IsChecked = $false; $S.Suspend = $false
    $ui.LblEvtxRr.Text = "EvtxECmd $($S.ToolInfo.Versions['EvtxECmd']) in your EZ Tools folder does not have --rr. Update EZ Tools to use it."
    $ui.LblEvtxRr.Visibility = 'Visible'
}

function Build-LogList {
    $ui.PnlLogList.Children.Clear()
    $S.LogRows = @{}
    $key = @(Get-EztEvtxKeyLogs $S.Options.EvtxIdMode)
    $present = @{}; foreach ($l in $S.EvidenceLogs) { $present[$l] = $true }
    # Key logs first, then the logs in the evidence and any others ticked earlier.
    $names = @($key) + @(@($S.EvidenceLogs) + @($S.Options.EvtxLogs) | Where-Object { $_ -and $key -notcontains $_ } | Sort-Object -Unique)
    foreach ($n in $names) {
        $c = New-Object Windows.Controls.CheckBox
        $c.Tag = $n; $c.Margin = '0,1'
        $tb = New-Object Windows.Controls.TextBlock
        $tb.Inlines.Add((New-Object Windows.Documents.Run -ArgumentList $n))
        if ($key -contains $n) {
            $kind = if (@(Get-EztKeyLogs) -contains $n) { 'key log' } else { 'web server log' }
            $tag = if (-not $S.Evidence -or $present[$n]) { "  $kind" } else { "  $kind, not in evidence" }
            $r = New-Object Windows.Documents.Run -ArgumentList $tag
            $r.Foreground = $(if (-not $S.Evidence -or $present[$n]) { $Brush.Muted } else { $Brush.Faint })
            $tb.Inlines.Add($r)
        }
        $c.Content = $tb
        $c.Add_Click({
                param($src, $evt)
                if (-not $ui.RbEvtxPick.IsChecked) { $S.Suspend = $true; $ui.RbEvtxPick.IsChecked = $true; $S.Suspend = $false }
                Read-OptionsFromUi
            })
        [void]$ui.PnlLogList.Children.Add($c)
        $S.LogRows[$n] = $c
    }
    Update-LogChecks
    Update-LogFilter
}

function Update-LogChecks {
    $o = $S.Options
    $all = $o.EvtxMode -eq 'All'
    foreach ($kv in $S.LogRows.GetEnumerator()) {
        $kv.Value.IsChecked = $all -or (@($o.EvtxLogs) -contains $kv.Key)
        $kv.Value.IsEnabled = -not $all
    }
    $sel = @($o.EvtxLogs)
    if ($all) { $ui.LblEvtxCount.Text = "$($S.EvidenceLogs.Count) logs in evidence" }
    else {
        $found = @($sel | Where-Object { $S.EvidenceLogs -contains $_ }).Count
        $ui.LblEvtxCount.Text = if ($S.Evidence) { "$found of $($sel.Count) ticked logs are in the evidence" } else { "$($sel.Count) ticked" }
    }
    # Keep the EvtxECmd row in the tool list in step (it was worked out when the evidence was read).
    if ($S.Evidence -and $S.Avail -and $S.Avail['EvtxECmd']) {
        $S.Avail['EvtxECmd'] = if ($all) { "$($S.EvidenceLogs.Count) logs" } else { "$found of $($sel.Count) logs" }
    }
}

function Update-LogFilter {
    $f = $ui.TxtLogFilter.Text.Trim()
    foreach ($kv in $S.LogRows.GetEnumerator()) {
        $kv.Value.Visibility = $(if (-not $f -or $kv.Key -like "*$f*") { 'Visible' } else { 'Collapsed' })
    }
}

function Update-Preview {
    if (-not $S.ToolInfo) { $ui.TxtPreview.Text = 'Choose the EZ Tools folder first.'; return }
    if ($S.EvidenceLoading) { $ui.TxtPreview.Text = 'Reading evidence...'; return }
    if (-not $S.Evidence) { $ui.TxtPreview.Text = 'Choose evidence to see the exact commands.'; return }
    try {
        $case = if ($S.Batch) { Get-CaseDirFor $S.Batch[0] } else { $ui.TxtCase.Text.Trim() }
        if (-not $case) { $case = '<case folder>' }
        $plan = New-EztPlan -Evidence $S.Evidence -CaseDir $case -ToolIds @($S.Focus) -ToolInfo $S.ToolInfo -Options $S.Options
        $text = Get-EztCommandPreview -Plan $plan -ToolId $S.Focus
        if ($plan.Prep.Count -and $S.Focus -in 'RECmd', 'SBECmd', 'AmcacheParser', 'AppCompatCacheParser', 'SrumECmd') {
            $text = "# hives are first copied to <case>\_work\hives and restored to full size (Velociraptor stores them trimmed)`r`n" + $text
        }
        if ($S.Focus -in 'WxTCmd', 'SQLECmd' -and @($plan.Prep | Where-Object Kind -eq 'SqliteStage').Count) {
            $text = "# databases are first copied to <case>\_work\sqlite so SQLite never touches the evidence`r`n" + $text
        }
        $ui.TxtPreview.Text = $text
    } catch { $ui.TxtPreview.Text = "Could not build the command: $($_.Exception.Message)" }
}

#endregion

#region Log view

function Read-SharedText([string]$Path, [int]$MaxBytes = 2MB) {
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        if ($fs.Length -gt $MaxBytes) { $fs.Position = $fs.Length - $MaxBytes }
        $r = New-Object IO.StreamReader -ArgumentList $fs, ([Text.Encoding]::UTF8)
        $t = $r.ReadToEnd()
        if ($fs.Length -gt $MaxBytes) { $t = "[showing the last $([int]($MaxBytes / 1MB)) MB; open in Notepad for the full log]`r`n" + $t }
        $t
    } finally { $fs.Dispose() }
}

function Add-LogViewItem([string]$Label, [string]$Path) {
    if ($S.LogItems.ContainsKey($Path)) { return }
    $item = New-Object Windows.Controls.ComboBoxItem
    $item.Content = $Label; $item.Tag = $Path
    [void]$ui.CmbLogView.Items.Add($item)
    $S.LogItems[$Path] = $item
}

function Update-LogViewList {
    # "All tools" first, then every tool log already in the case folder.
    $case = $ui.TxtCase.Text.Trim()
    $keep = $ui.CmbLogView.SelectedItem
    $keepPath = if ($keep) { $keep.Tag } else { '' }
    $ui.CmbLogView.Items.Clear(); $S.LogItems = @{}
    Add-LogViewItem 'All tools (run log)' '*'
    if ($case -and (Test-Path -LiteralPath $case)) {
        foreach ($t in $catalog) {
            foreach ($dir in @(Get-ChildItem -LiteralPath (Join-Path $case $t.Category) -Directory -Filter "$($t.Id)*" -ErrorAction SilentlyContinue)) {
                foreach ($f in @(Get-ChildItem -LiteralPath $dir.FullName -Filter '*.log' -File -Recurse -ErrorAction SilentlyContinue | Sort-Object Name)) {
                    $label = if ($dir.Name -ne $t.Id) { "$($dir.Name)  -  $($f.Name)" } else { "$($t.Id)  -  $($f.Name)" }
                    Add-LogViewItem $label $f.FullName
                }
            }
        }
    }
    $sel = if ($keepPath -and $S.LogItems.ContainsKey($keepPath)) { $S.LogItems[$keepPath] } else { $S.LogItems['*'] }
    $ui.CmbLogView.SelectedItem = $sel
}

function Show-SelectedLog([bool]$Force = $true) {
    $item = $ui.CmbLogView.SelectedItem
    if (-not $item) { return }
    $path = [string]$item.Tag
    if ($path -eq '*') {
        if ($S.AllLog.Length -eq 0) {
            $case = $ui.TxtCase.Text.Trim().Trim('"')
            $caseLog = if ($case) { Join-Path $case 'EZTriage.log' } else { '' }
            if ($caseLog -and (Test-Path -LiteralPath $caseLog)) {
                if ($Force -or $S.ViewPath -ne $caseLog) { $ui.TxtLog.Text = Read-SharedText $caseLog; $ui.TxtLog.ScrollToEnd() }
                $S.ViewPath = $caseLog
            } else { $ui.TxtLog.Text = 'Nothing has run yet.'; $S.ViewPath = '' }
        } elseif ($Force -or $S.ViewPath -ne '*') {
            $ui.TxtLog.Text = $S.AllLog.ToString(); $ui.TxtLog.ScrollToEnd(); $S.ViewPath = '*'
        }
        return
    }
    if (-not (Test-Path -LiteralPath $path)) { $ui.TxtLog.Text = 'Log not written yet.'; return }
    $size = (Get-Item -LiteralPath $path).Length
    if ($Force -or $S.ViewPath -ne $path -or $S.ViewSize -ne $size) {
        $atEnd = $ui.TxtLog.VerticalOffset + $ui.TxtLog.ViewportHeight -ge $ui.TxtLog.ExtentHeight - 20
        $ui.TxtLog.Text = Read-SharedText $path
        if ($Force -or $atEnd) { $ui.TxtLog.ScrollToEnd() }
        $S.ViewPath = $path; $S.ViewSize = $size
    }
}

function Get-SelectedLogPath {
    $item = $ui.CmbLogView.SelectedItem
    if (-not $item) { return $null }
    if ($item.Tag -eq '*') {
        $case = $ui.TxtCase.Text.Trim().Trim('"')
        if (-not $case) { return $null }
        $p = Join-Path $case 'EZTriage.log'; if (Test-Path -LiteralPath $p) { return $p }; return $null
    }
    [string]$item.Tag
}

function Get-OutputCsvs {
    # CSVs of the tool picked under "Show", or of every tool when "All tools" is picked.
    $case = $ui.TxtCase.Text.Trim()
    $item = $ui.CmbLogView.SelectedItem
    if (-not $case -or -not (Test-Path -LiteralPath $case)) { return @() }
    # With several collections, "All tools" covers every <name>_EZTriage folder in the parent folder.
    $cases = if ($S.Batch) { @(Get-ChildItem -LiteralPath $case -Directory -Filter '*_EZTriage' -ErrorAction SilentlyContinue | ForEach-Object FullName) } else { @($case) }
    $dirs = if ($item -and $item.Tag -ne '*') { @(Split-Path ([string]$item.Tag)) }
    else { @(foreach ($c in $cases) { $catalog | ForEach-Object { $_.Category } | Select-Object -Unique | ForEach-Object { Join-Path $c $_ } | Where-Object { Test-Path -LiteralPath $_ } }) }
    @(foreach ($d in $dirs) { Get-ChildItem -LiteralPath $d -Filter '*.csv' -File -Recurse -ErrorAction SilentlyContinue }) |
        Where-Object { -not (Test-RecmdSplitCsv $_) -and (Test-CsvHasRows $_.FullName) } |
        Sort-Object FullName
}

function Test-RecmdSplitCsv($File) {
    # RECmd writes the combined result (RECmd_DFIRBatch.csv) plus the same rows split per category
    # in a subfolder: "Split by category" (renamed after the run) or a bare timestamp (older cases).
    # Only the combined file is offered.
    $dir = Split-Path $File.FullName
    (Split-Path $dir -Leaf) -match '^\d{14}$|Split by category( \(\d+\))?$' -and (Split-Path (Split-Path $dir) -Leaf) -like 'RECmd*'
}

function Test-CsvHasRows([string]$Path) {
    # Several tools write header-only CSVs when they find nothing; those are left out of the menu.
    try {
        $r = New-Object IO.StreamReader -ArgumentList $Path
        try { [void]$r.ReadLine(); $line = $r.ReadLine(); return [bool]($line -and $line.Trim()) } finally { $r.Dispose() }
    } catch { return $true }
}

function Open-TimelineExplorer([string]$Csv) {
    Start-Process -FilePath $S.ToolInfo.TimelineExplorer -ArgumentList "`"$Csv`""
    $ui.LblStatus.Text = "Opening $(Split-Path $Csv -Leaf) in Timeline Explorer"
}

function Show-TimelineExplorerMenu {
    if (-not ($S.ToolInfo -and $S.ToolInfo.TimelineExplorer)) { return }
    $csvs = @(Get-OutputCsvs)
    if (-not $csvs.Count) { $ui.LblStatus.Text = 'No CSV output yet for this selection.'; return }
    if ($csvs.Count -eq 1) { Open-TimelineExplorer $csvs[0].FullName; return }
    $case = $ui.TxtCase.Text.Trim().TrimEnd('\')
    $menu = New-Object Windows.Controls.ContextMenu
    foreach ($f in $csvs) {
        $rel = if ($f.FullName.StartsWith($case + '\', [StringComparison]::OrdinalIgnoreCase)) { $f.FullName.Substring($case.Length + 1) } else { $f.FullName }
        $mi = New-Object Windows.Controls.MenuItem
        # A TextBlock header keeps underscores in file names (a string header treats "_" as an access key).
        $mi.Header = New-Text ('{0}    {1:n1} MB' -f $rel, ($f.Length / 1MB))
        $mi.Tag = $f.FullName
        $mi.Add_Click({ param($src, $evt) Open-TimelineExplorer ([string]$src.Tag) })
        [void]$menu.Items.Add($mi)
    }
    $menu.PlacementTarget = $ui.BtnOpenTE
    $menu.Placement = 'Bottom'
    $menu.IsOpen = $true
}

#endregion

#region Run

function Show-ConflictDialog($Plan) {
    $dx = [xml]@'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Already processed" SizeToContent="WidthAndHeight" WindowStartupLocation="CenterOwner" ResizeMode="NoResize"
        FontFamily="Segoe UI" FontSize="12" ShowInTaskbar="False">
  <StackPanel Margin="16" MaxWidth="620">
    <TextBlock TextWrapping="Wrap" Text="These tools already ran against this evidence in this case folder:"/>
    <TextBlock x:Name="TxtList" Margin="0,8,0,8" FontFamily="Consolas"/>
    <TextBlock TextWrapping="Wrap" Foreground="#5A636E" Text="Skip keeps the earlier output and runs only what is new. Run again writes to a new folder next to the old one (for example MFTECmd_run2). Overwrite deletes the earlier output first."/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,14,0,0">
      <Button x:Name="BtnSkip" Content="Skip them" IsDefault="True" MinWidth="90" Padding="10,3"/>
      <Button x:Name="BtnNew" Content="Run again in new folder" Margin="6,0,0,0" Padding="10,3"/>
      <Button x:Name="BtnOver" Content="Overwrite" Margin="6,0,0,0" MinWidth="80" Padding="10,3"/>
      <Button x:Name="BtnStop" Content="Cancel" IsCancel="True" Margin="6,0,0,0" MinWidth="80" Padding="10,3"/>
    </StackPanel>
  </StackPanel>
</Window>
'@
    $dlg = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $dx))
    $dlg.Owner = $Window
    $lines = foreach ($c in $Plan.Conflicts) {
        $when = ($c.Previous | ForEach-Object Finished | Sort-Object | Select-Object -Last 1)
        $diff = if (@($c.Previous | Where-Object { -not $_.SameOptions }).Count) { '  (different options this time)' } else { '' }
        '{0,-22} {1}{2}' -f $c.Tool.Id, $when, $diff
    }
    $dlg.FindName('TxtList').Text = ($lines -join "`n")
    $script:DialogResult = $null
    $dlg.FindName('BtnSkip').Add_Click({ $script:DialogResult = 'Skip'; $dlg.Close() })
    $dlg.FindName('BtnNew').Add_Click({ $script:DialogResult = 'NewFolder'; $dlg.Close() })
    $dlg.FindName('BtnOver').Add_Click({ $script:DialogResult = 'Overwrite'; $dlg.Close() })
    $dlg.FindName('BtnStop').Add_Click({ $dlg.Close() })
    [void]$dlg.ShowDialog()
    $script:DialogResult
}

function Start-Run {
    if (-not $S.ToolInfo) { Show-Message 'Choose the EZ Tools folder first.' 'Warning' | Out-Null; return }
    if (-not $S.Evidence) { Show-Message 'Choose the evidence first.' 'Warning' | Out-Null; return }
    $case = $ui.TxtCase.Text.Trim().Trim('"')
    if (-not $case) { Show-Message 'Choose a case folder.' 'Warning' | Out-Null; return }
    $ids = @($catalog | Where-Object { $S.Selected.Contains($_.Id) -and $S.ToolInfo.Tools[$_.Id] } | ForEach-Object Id)
    if (-not $ids.Count) { Show-Message 'Tick at least one tool.' 'Warning' | Out-Null; return }
    Read-OptionsFromUi
    if ($ids -contains 'EvtxECmd' -and $S.Options.EvtxMode -eq 'Pick' -and -not @($S.Options.EvtxLogs).Count) {
        Show-Message "EvtxECmd is set to 'Only the logs I tick below', but no logs are ticked.`n`nTick some logs, or choose 'FOR508 key logs'." 'Warning' | Out-Null
        Set-Focus 'EvtxECmd'
        return
    }
    if (-not $S.ToolInfo.DotNet.Ok) {
        if ((Show-Message "$($S.ToolInfo.DotNet.Message)`n`nStart anyway?" 'Warning' 'YesNo') -ne 'Yes') { return }
    }
    if ($S.Batch) { Start-BatchRun $case $ids; return }
    $evRoot = $S.Evidence.Path.TrimEnd('\')
    if ($case.StartsWith($evRoot + '\', [StringComparison]::OrdinalIgnoreCase) -and -not $S.Evidence.IsZip) {
        if ((Show-Message "The case folder is inside the evidence folder. Output would mix with the evidence.`n`nContinue anyway?" 'Warning' 'YesNo') -ne 'Yes') { return }
    }
    Read-OptionsFromUi
    Save-Settings

    $plan = New-EztPlan -Evidence $S.Evidence -CaseDir $case -ToolIds $ids -ToolInfo $S.ToolInfo -Options $S.Options
    if ($plan.Conflicts.Count) {
        $policy = [string]$ui.CmbPolicy.SelectedItem
        $choice = switch ($policy) { 'Skip' { 'Skip' } 'New folder' { 'NewFolder' } 'Overwrite' { 'Overwrite' } default { Show-ConflictDialog $plan } }
        if (-not $choice) { return }
        Set-EztConflictPolicy -Plan $plan -Policy $choice
    }

    $S.Plan = $plan
    [void]$S.AllLog.Clear()
    $state = New-EztState
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
            param($EnginePath, $Plan, $State, $Slots)
            Import-Module $EnginePath
            Invoke-EztPlan -Plan $Plan -State $State -LightSlots $Slots
        }.ToString()).AddArgument($EnginePath).AddArgument($plan).AddArgument($state).AddArgument([int]$ui.CmbSlots.SelectedItem)
    $S.Run = @{ PS = $ps; Handle = $ps.BeginInvoke(); State = $state; Started = Get-Date }
    Update-LogViewList
    $ui.CmbLogView.SelectedItem = $S.LogItems['*']
    $ui.TxtLog.Text = ''
    Set-Running $true
}

function Start-BatchRun([string]$Root, [string[]]$Ids) {
    # Runs the same tools and options on every selected collection, one at a time, in one
    # background runspace. Nobody can be asked per collection, so "Ask" means Skip here.
    Read-OptionsFromUi
    Save-Settings
    $policy = switch ([string]$ui.CmbPolicy.SelectedItem) { 'New folder' { 'NewFolder' } 'Overwrite' { 'Overwrite' } default { 'Skip' } }
    $items = @(foreach ($p in $S.Batch) {
            [pscustomobject]@{ Path = $p; Name = (Split-Path $p -Leaf); Case = (Get-CaseDirFor $p); Status = 'Queued'; Detail = ''; Time = '' }
        })
    $batch = [hashtable]::Synchronized(@{
            Items = $items; Index = 0; State = $null; Plan = $null; Done = $false; Cancel = $false
            LogQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
        })
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
            param($EnginePath, $Batch, $Ids, $ToolInfo, $Options, $Policy, $Slots)
            Import-Module $EnginePath
            $n = 0
            foreach ($it in $Batch.Items) {
                $n++
                if ($Batch.Cancel) { $it.Status = 'Cancelled'; continue }
                $Batch.Index = $n; $it.Status = 'Running'
                $sw = [Diagnostics.Stopwatch]::StartNew()
                $Batch.LogQueue.Enqueue("===== [$n/$($Batch.Items.Count)] $($it.Name) =====")
                $problems = @()
                try {
                    $extract = if ($it.Path -like '*.zip') { Join-Path $it.Case ('Evidence\' + [IO.Path]::GetFileNameWithoutExtension($it.Path)) } else { $null }
                    $ev = Open-EztEvidence -Path $it.Path -ExtractTo $extract
                    if ($ev.Error) { throw $ev.Error }
                    $plan = New-EztPlan -Evidence $ev -CaseDir $it.Case -ToolIds $Ids -ToolInfo $ToolInfo -Options $Options
                    if ($plan.Conflicts) { Set-EztConflictPolicy -Plan $plan -Policy $Policy }
                    $state = New-EztState
                    $state.LogQueue = $Batch.LogQueue   # one log stream for the whole batch
                    $Batch.Plan = $plan; $Batch.State = $state
                    if ($Batch.Cancel) { $it.Status = 'Cancelled'; continue }
                    Invoke-EztPlan -Plan $plan -State $state -LightSlots $Slots
                    if ($state.Error) { $problems += "run stopped: $($state.Error)" }
                    foreach ($tp in $plan.Tools) {
                        if ($tp.Missing) { $problems += "$($tp.Tool.Id) not installed"; continue }
                        foreach ($j in $tp.Jobs) { if ($j.Status -in 'Failed', 'Cancelled') { $problems += "$($j.Label) $(Get-EztStatusText $j.Status)" } }
                    }
                } catch {
                    $problems += "could not process: $($_.Exception.Message)"
                    $Batch.LogQueue.Enqueue("$((Get-Date).ToString('HH:mm:ss'))  ERROR $($it.Name): $($_.Exception.Message)")
                }
                $it.Time = Format-EztDuration $sw.Elapsed
                $it.Status = if ($Batch.Cancel) { 'Cancelled' } elseif ($problems) { 'Problem' } else { 'OK' }
                $it.Detail = if ($problems) { $problems -join '; ' } else { $it.Case }
            }
            $Batch.Done = $true
        }.ToString()).AddArgument($EnginePath).AddArgument($batch).AddArgument($Ids).AddArgument($S.ToolInfo).AddArgument($S.Options).AddArgument($policy).AddArgument([int]$ui.CmbSlots.SelectedItem)
    $S.Plan = $null
    [void]$S.AllLog.Clear()
    $S.Run = @{ PS = $ps; Handle = $ps.BeginInvoke(); State = $null; Batch = $batch; Started = Get-Date }
    Update-LogViewList
    $ui.CmbLogView.SelectedItem = $S.LogItems['*']
    $ui.TxtLog.Text = ''
    if ([string]$ui.CmbPolicy.SelectedItem -eq 'Ask') { $ui.LblStatus.Text = "Running $($items.Count) collections. 'If already processed' is Ask, so tools already processed in a collection's folder are skipped." }
    Set-Running $true
}

function Complete-BatchRun($Run) {
    $b = $Run.Batch
    $line = $null; $tail = New-Object Text.StringBuilder
    while ($b.LogQueue.TryDequeue([ref]$line)) { [void]$tail.AppendLine($line) }
    try { $Run.PS.EndInvoke($Run.Handle) | Out-Null } catch { [void]$tail.AppendLine("ERROR $($_.Exception.Message)") }
    if ($Run.PS.Streams.Error.Count) { [void]$tail.AppendLine("ERROR " + $Run.PS.Streams.Error[0].ToString()) }
    $Run.PS.Dispose()
    $items = @($b.Items)
    $ok = @($items | Where-Object Status -eq 'OK').Count
    $bad = @($items | Where-Object Status -eq 'Problem')
    $cancelled = @($items | Where-Object Status -eq 'Cancelled').Count
    $elapsed = Format-EztDuration ((Get-Date) - $Run.Started)
    $summary = "Finished $($items.Count) collections in ${elapsed}: $ok OK" + $(if ($bad.Count) { ", $($bad.Count) with problems" }) + $(if ($cancelled) { ", $cancelled cancelled" })
    [void]$tail.AppendLine('')
    [void]$tail.AppendLine('===== Summary =====')
    foreach ($it in $items) { [void]$tail.AppendLine(('{0,-9} {1,-8} {2}  {3}' -f $it.Status, $it.Time, $it.Name, $it.Detail)) }
    [void]$tail.AppendLine($summary)
    [void]$S.AllLog.Append($tail.ToString())
    if ($ui.CmbLogView.SelectedItem -and $ui.CmbLogView.SelectedItem.Tag -eq '*') { $ui.TxtLog.AppendText($tail.ToString()); $ui.TxtLog.ScrollToEnd(); $S.ViewPath = '*' }
    $S.Run = $null
    $S.Plan = $null   # the tool list goes back to what the first collection contains
    $ui.PrgRun.IsIndeterminate = $false; $ui.PrgRun.Value = 100
    $ui.LblRun.Text = $summary
    $ui.LblStatus.Text = if ($bad.Count) { "$summary. Problems in: $(($bad | ForEach-Object Name) -join ', ') (see the summary in the log)" } else { $summary }
    Set-Running $false
    Update-CaseInfo
    [Media.SystemSounds]::Asterisk.Play()
}

function Test-RunActive {
    # True while a run (single or several collections) is still going.
    $r = $S.Run
    if (-not $r) { return $false }
    if ($r.Batch) { return -not $r.Batch.Done }
    -not $r.State.Done
}

function Set-Running([bool]$On) {
    foreach ($c in 'TxtTools', 'BtnTools', 'TxtEvidence', 'BtnEvFolder', 'BtnEvZip', 'TxtCase', 'BtnCase', 'BtnStart', 'BtnSelectAll', 'BtnSelectNone', 'PnlMft', 'PnlEvtx', 'PnlRecmd', 'CmbSlots', 'CmbPolicy', 'BtnSearchIocs') {
        $ui[$c].IsEnabled = -not $On
    }
    $ui.BtnCancel.IsEnabled = $On
    $ui.PrgRun.IsIndeterminate = $false
    Update-All
}

function Update-Run {
    $run = $S.Run
    if (-not $run) { return }
    $b = $run.Batch
    if ($b) {
        # Several collections: follow whichever one is running now.
        if ($b.State) { $run.State = $b.State }
        if ($b.Plan) { $S.Plan = $b.Plan }
        # Invoke-EztPlan clears Cancel when it starts, so keep passing a cancel on.
        if ($b.Cancel -and $b.State -and -not $b.State.Cancel) { $b.State.Cancel = $true }
    }
    $st = $run.State
    # Plain assignments: "$x = if ...{ $queue }" would unroll the queue into its items.
    $queue = $null
    if ($b) { $queue = $b.LogQueue } else { $queue = $st.LogQueue }
    $line = $null; $new = New-Object Text.StringBuilder
    while ($queue.TryDequeue([ref]$line)) { [void]$new.AppendLine($line) }
    if ($new.Length) {
        [void]$S.AllLog.Append($new.ToString())
        if ($S.ViewPath -eq '*' -or ($ui.CmbLogView.SelectedItem -and $ui.CmbLogView.SelectedItem.Tag -eq '*')) {
            if ($S.ViewPath -ne '*') { $ui.TxtLog.Text = ''; $S.ViewPath = '*' }
            $ui.TxtLog.AppendText($new.ToString()); $ui.TxtLog.ScrollToEnd()
        }
    }
    foreach ($tp in $S.Plan.Tools) {
        foreach ($j in $tp.Jobs) {
            if ($j.OutDir -and $j.Status -ne 'Queued' -and $j.Status -ne 'Skipped') { Add-LogViewItem "$(Split-Path $j.OutDir -Leaf)  -  $($j.LogName)" (Join-Path $j.OutDir $j.LogName) }
        }
    }
    $elapsed = Format-EztDuration ((Get-Date) - $run.Started)
    if ($b) {
        $cur = $b.Items[[Math]::Max(0, $b.Index - 1)]
        $tag = "[$([Math]::Max(1, $b.Index))/$($b.Items.Count)] "
        $name = "     $($cur.Name)"
        if ($b.Done) { Complete-BatchRun $run; return }
        if (-not $st -or $st.Done) { $ui.LblRun.Text = "${tag}Opening collection...  ($elapsed)$name"; $ui.PrgRun.IsIndeterminate = $true; Update-ToolRows; return }
    } else { $tag = ''; $name = '' }
    switch ($st.Phase) {
        'Hashing' { $ui.LblRun.Text = "${tag}Hashing evidence ZIP (SHA-256)... $($st.HashPercent)%  ($elapsed)"; $ui.PrgRun.IsIndeterminate = $false; $ui.PrgRun.Value = $st.HashPercent }
        'Extracting' { $ui.LblRun.Text = "${tag}Extracting ZIP... $($st.ExtractPercent)%  ($elapsed)"; $ui.PrgRun.IsIndeterminate = $false; $ui.PrgRun.Value = $st.ExtractPercent }
        'Preparing' { $ui.LblRun.Text = "${tag}Preparing registry hives...  ($elapsed)"; $ui.PrgRun.IsIndeterminate = $true }
        'Running' {
            $now = @($S.Plan.Tools | ForEach-Object { $_.Jobs } | Where-Object Status -eq 'Running' | ForEach-Object Label)
            $ui.PrgRun.IsIndeterminate = $false
            $ui.PrgRun.Value = $(if ($st.Total) { 100 * $st.Completed / $st.Total } else { 0 })
            $ui.LblRun.Text = "${tag}$($st.Completed) of $($st.Total) done  ($elapsed)" + $(if ($now.Count) { '   Running: ' + ($now -join ', ') } else { '' })
        }
    }
    # Name last, so a long collection name is what gets trimmed. Only after the switch set the text (no repeats).
    if ($name -and $st.Phase -in 'Hashing', 'Extracting', 'Preparing', 'Running') { $ui.LblRun.Text += $name }
    if ($ui.CmbLogView.SelectedItem -and $ui.CmbLogView.SelectedItem.Tag -ne '*') { Show-SelectedLog $false }
    Update-ToolRows
    if ($st.Done -and $run.Handle.IsCompleted) {
        try { $run.PS.EndInvoke($run.Handle) | Out-Null } catch { }
        if ($run.PS.Streams.Error.Count) { [void]$S.AllLog.AppendLine("ERROR " + $run.PS.Streams.Error[0].ToString()) }
        $run.PS.Dispose()
        $S.Run = $null
        $ui.PrgRun.IsIndeterminate = $false; $ui.PrgRun.Value = 100
        $ui.LblRun.Text = $st.Summary
        $ui.LblStatus.Text = $st.Summary
        Set-Running $false
        Update-CaseInfo
        $failed = @($S.Plan.Tools | ForEach-Object { $_.Jobs } | Where-Object { $_.Status -in 'Failed' })
        if ($failed.Count) { $ui.LblStatus.Text = "$($st.Summary). Check the log of: $(($failed | ForEach-Object Label) -join ', ')" }
        [Media.SystemSounds]::Asterisk.Play()
    }
}

#endregion

#region IOC search

function Show-SearchWindow {
    if (Test-RunActive) { Show-Message 'Tools are still running. Search their output when the run has finished.' 'Warning' | Out-Null; return }
    [xml]$sx = Get-Content -LiteralPath (Join-Path $AppRoot 'lib\SearchWindow.xaml') -Raw
    $dlg = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $sx))
    $dlg.Owner = $Window
    $w = @{ Dialog = $dlg; Result = $null }
    foreach ($n in $sx.SelectNodes('//*[@*[local-name()="Name"]]')) {
        $name = $n.GetAttribute('Name', 'http://schemas.microsoft.com/winfx/2006/xaml')
        if ($name) { $w[$name] = $dlg.FindName($name) }
    }
    $script:SW = $w
    # IOCs are kept only while EZ Triage is open (never saved to disk with the settings).
    $w.TxtRoot.Text = $ui.TxtCase.Text.Trim()
    $w.TxtIocs.Text = [string]$S.LastIocs
    $hasTE = [bool]($S.ToolInfo -and $S.ToolInfo.TimelineExplorer)
    if (-not $hasTE) { $w.BtnOpenHits.Content = 'Open hits'; $w.BtnOpenHits.ToolTip = 'Timeline Explorer is not in the EZ Tools folder, so Hits.csv opens with the default program' }
    Update-SearchIocCount

    $w.TxtIocs.Add_TextChanged({ Update-SearchIocCount })
    $w.BtnRoot.Add_Click({ $p = Select-Folder 'Case folder, or a folder that holds several case folders' $script:SW.TxtRoot.Text; if ($p) { $script:SW.TxtRoot.Text = $p } })
    $w.BtnClear.Add_Click({ $script:SW.TxtIocs.Text = ''; [void]$script:SW.TxtIocs.Focus() })
    $w.BtnLoad.Add_Click({
            $d = New-Object Microsoft.Win32.OpenFileDialog
            $d.Filter = 'Text files (*.txt)|*.txt|All files (*.*)|*.*'
            $d.Title = 'IOC list (one per line)'
            if ($d.ShowDialog($script:SW.Dialog)) { $script:SW.TxtIocs.Text = Get-Content -LiteralPath $d.FileName -Raw }
        })
    $w.BtnSearch.Add_Click({ try { Start-Search } catch { Set-SearchBusy $false; Show-Message "Could not start the search: $($_.Exception.Message)" 'Error' | Out-Null } })
    $w.BtnStop.Add_Click({ Stop-Search })
    $w.BtnOpenHits.Add_Click({ Open-SearchFile $script:SW.Result.HitsPath })
    $w.BtnOpenSummary.Add_Click({ Open-SearchFile $script:SW.Result.SummaryPath })
    $w.BtnOpenLog.Add_Click({ Start-Process notepad.exe -ArgumentList "`"$($script:SW.Result.LogPath)`"" })
    $w.BtnOpenDir.Add_Click({ Start-Process explorer.exe -ArgumentList "`"$($script:SW.Result.OutDir)`"" })

    $t = New-Object Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromMilliseconds(200)
    $t.Add_Tick({ try { Update-Search } catch { $script:SW.LblProgress.Text = "Error: $($_.Exception.Message)" } })
    $w.Timer = $t
    $t.Start()
    $dlg.Add_Closing({
            param($src, $evt)
            $r = $script:SearchRun
            if (-not $r) { return }
            if ((Show-Message 'The search is still running. Stop it and close?' 'Warning' 'YesNo') -ne 'Yes') { $evt.Cancel = $true; return }
            Stop-Search
            $deadline = (Get-Date).AddSeconds(10)
            while (-not $r.Handle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
            Update-Search
        })
    $dlg.Add_Closed({ $script:SW.Timer.Stop(); $S.LastIocs = $script:SW.TxtIocs.Text })
    [void]$w.TxtIocs.Focus()
    [void]$dlg.ShowDialog()
}

function Update-SearchIocCount {
    $iocs = @(ConvertFrom-EztIocText $script:SW.TxtIocs.Text)
    if (-not $iocs.Count) { $script:SW.LblIocs.Text = ''; return }
    $one = @{ Text = 'name/path/other'; IP = 'IP'; Hash = 'hash' }
    $many = @{ Text = 'names/paths/other'; IP = 'IPs'; Hash = 'hashes' }
    $parts = foreach ($t in 'Text', 'IP', 'Hash') {
        $c = @($iocs | Where-Object Type -eq $t).Count
        if ($c -eq 1) { "1 $($one[$t])" } elseif ($c) { "$c $($many[$t])" }
    }
    $msg = "$($iocs.Count) IOC$(if ($iocs.Count -ne 1) { 's' }): $($parts -join ', ')"
    $short = @($iocs | Where-Object Short | ForEach-Object Ioc)
    if ($short.Count) { $msg += ".  Very short, may match a lot: $($short -join ', ')" }
    if (@($iocs | Where-Object Type -eq 'Hash').Count) { $msg += '.  Hashes: EZ Tools output mostly has only Amcache SHA1s, so search file names too.' }
    $script:SW.LblIocs.Text = $msg
}

function Set-SearchBusy([bool]$On) {
    $w = $script:SW
    foreach ($c in 'TxtRoot', 'BtnRoot', 'BtnLoad', 'BtnClear', 'BtnSearch') { $w[$c].IsEnabled = -not $On }
    $w.TxtIocs.IsReadOnly = $On
    $w.BtnStop.IsEnabled = $On
    $hasResult = (-not $On) -and [bool]$w.Result
    foreach ($c in 'BtnOpenHits', 'BtnOpenSummary', 'BtnOpenLog', 'BtnOpenDir') { $w[$c].IsEnabled = $hasResult }
}

function Start-Search {
    $w = $script:SW
    $root = $w.TxtRoot.Text.Trim().Trim('"')
    if (-not $root -or -not (Test-Path -LiteralPath $root -PathType Container)) { Show-Message 'Choose the case folder to search.' 'Warning' | Out-Null; return }
    if (-not @(Get-EztSearchCases $root).Count) {
        Show-Message "No EZ Triage case folder found at:`n$root`n`nChoose a case folder (it has EZTriage.log and a runs folder), or a folder that holds several case folders." 'Warning' | Out-Null
        return
    }
    $iocs = @(ConvertFrom-EztIocText $w.TxtIocs.Text)
    if (-not $iocs.Count) { Show-Message 'Enter at least one IOC.' 'Warning' | Out-Null; return }
    $short = @($iocs | Where-Object Short | ForEach-Object Ioc)
    if ($short.Count -and (Show-Message "These are very short and may match a lot of rows:`n`n$($short -join "`n")`n`nSearch anyway?" 'Warning' 'YesNo') -ne 'Yes') { return }
    $S.LastIocs = $w.TxtIocs.Text
    $w.Result = $null
    $state = New-EztState
    $ps = [powershell]::Create()
    [void]$ps.AddScript({
            param($EnginePath, $Root, $Iocs, $State)
            Import-Module $EnginePath
            Invoke-EztSearch -Path $Root -Iocs $Iocs -State $State
        }.ToString()).AddArgument($EnginePath).AddArgument($root).AddArgument($iocs).AddArgument($state)
    $script:SearchRun = @{ PS = $ps; Handle = $ps.BeginInvoke(); State = $state; Started = Get-Date }
    $w.TxtResults.Text = ''
    $w.PrgSearch.Value = 0
    $w.LblProgress.Text = 'Starting...'
    Set-SearchBusy $true
}

function Stop-Search {
    $r = $script:SearchRun
    if (-not $r) { return }
    $r.State.Cancel = $true
    $sc = $r.State.Scanner
    if ($sc) { $sc.Cancel = $true }
    $script:SW.LblProgress.Text = 'Cancelling...'
}

function Update-Search {
    $r = $script:SearchRun
    if (-not $r) { return }
    $w = $script:SW; $st = $r.State
    $line = $null
    while ($st.LogQueue.TryDequeue([ref]$line)) { $w.TxtResults.AppendText($line + "`r`n") }
    if (-not $r.Handle.IsCompleted) {
        $total = [double]$st.BytesTotal; $done = [double]$st.BytesDone
        $sc = $st.Scanner
        if ($sc) { $done += $sc.BytesRead }
        if ($total -gt 0) { $w.PrgSearch.Value = [Math]::Min(100, 100 * $done / $total); $done = [Math]::Min($done, $total) }
        $elapsed = Format-EztDuration ((Get-Date) - $r.Started)
        if ($st.FileCount -and -not $w.LblProgress.Text.StartsWith('Cancelling')) {
            $w.LblProgress.Text = "File $($st.FileIndex) of $($st.FileCount), $(Format-EztBytes $done) of $(Format-EztBytes $total)  ($elapsed)    $($st.CurrentFile)"
        }
        return
    }
    $err = $null
    try { [void]$r.PS.EndInvoke($r.Handle) } catch { $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }; $err = $e.Message }
    if (-not $err -and $r.PS.Streams.Error.Count) { $err = $r.PS.Streams.Error[0].ToString() }
    $r.PS.Dispose()
    $script:SearchRun = $null
    $res = $st.Result
    if ($res) {
        $w.Result = $res
        $w.TxtResults.Text = Format-EztSearchSummary $res
        $w.PrgSearch.Value = 100
        $w.LblProgress.Text = $st.Summary
        $ui.LblStatus.Text = $st.Summary
    } else {
        $msg = if ($st.Error) { $st.Error } elseif ($err) { $err } else { 'unknown error' }
        $w.LblProgress.Text = "Search failed: $msg"
        $w.PrgSearch.Value = 0
    }
    Set-SearchBusy $false
    [Media.SystemSounds]::Asterisk.Play()
}

function Open-SearchFile([string]$Path) {
    if ($S.ToolInfo -and $S.ToolInfo.TimelineExplorer) { Open-TimelineExplorer $Path } else { Start-Process -FilePath $Path }
}

#endregion

#region Refresh

function Update-All {
    if ($S.Suspend) { return }
    Update-ToolRows
    Update-Preview
    $n = @($catalog | Where-Object { $S.Selected.Contains($_.Id) -and $S.ToolInfo -and $S.ToolInfo.Tools[$_.Id] }).Count
    $running = [bool]$S.Run
    $tools = if ($n -eq 1) { '1 tool' } else { "$n tools" }
    $ui.BtnStart.Content = if ($n -and $S.Batch) { "Start ($tools x $($S.Batch.Count) collections)" } elseif ($n) { "Start ($tools)" } else { 'Start' }
    $ui.BtnStart.IsEnabled = (-not $running) -and $n -gt 0 -and $S.Evidence -and $S.ToolInfo
    if (-not $running -and -not $ui.LblRun.Text) { $ui.LblRun.Text = 'Ready' }
}

$script:FolderPickerSource = @'
using System;
using System.Runtime.InteropServices;

namespace EZTriage {
    // The Explorer-style folder picker (IFileOpenDialog with FOS_PICKFOLDERS). .NET Framework's
    // FolderBrowserDialog only offers the old tree dialog.
    public static class FolderPicker {
        [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")]
        private class FileOpenDialogCom { }

        [ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IFileDialog {
            [PreserveSig] int Show(IntPtr parent);
            void SetFileTypes(uint count, IntPtr filters);
            void SetFileTypeIndex(uint index);
            void GetFileTypeIndex(out uint index);
            void Advise(IntPtr events, out uint cookie);
            void Unadvise(uint cookie);
            void SetOptions(uint options);
            void GetOptions(out uint options);
            void SetDefaultFolder(IShellItem item);
            void SetFolder(IShellItem item);
            void GetFolder(out IShellItem item);
            void GetCurrentSelection(out IShellItem item);
            void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string name);
            void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string name);
            void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string title);
            void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string text);
            void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string label);
            void GetResult(out IShellItem item);
            void AddPlace(IShellItem item, int place);
            void SetDefaultExtension([MarshalAs(UnmanagedType.LPWStr)] string ext);
            void Close(int hr);
            void SetClientGuid(ref Guid guid);
            void ClearClientData();
            void SetFilter(IntPtr filter);
        }

        [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IShellItem {
            void BindToHandler(IntPtr bc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
            void GetParent(out IShellItem parent);
            void GetDisplayName(uint sigdn, [MarshalAs(UnmanagedType.LPWStr)] out string name);
            void GetAttributes(uint mask, out uint attributes);
            void Compare(IShellItem other, uint hint, out int order);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void SHCreateItemFromParsingName(string path, IntPtr bc, [MarshalAs(UnmanagedType.LPStruct)] Guid riid, out IShellItem item);

        private const uint FOS_PICKFOLDERS = 0x20, FOS_FORCEFILESYSTEM = 0x40, FOS_PATHMUSTEXIST = 0x800;
        private const uint SIGDN_FILESYSPATH = 0x80058000;

        // Returns the chosen folder, or null when the user cancels.
        public static string Pick(IntPtr owner, string title, string startFolder) {
            IFileDialog dialog = (IFileDialog)new FileOpenDialogCom();
            try {
                uint options;
                dialog.GetOptions(out options);
                dialog.SetOptions(options | FOS_PICKFOLDERS | FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST);
                if (!String.IsNullOrEmpty(title)) dialog.SetTitle(title);
                if (!String.IsNullOrEmpty(startFolder)) {
                    try {
                        IShellItem folder;
                        SHCreateItemFromParsingName(startFolder, IntPtr.Zero, typeof(IShellItem).GUID, out folder);
                        dialog.SetFolder(folder);
                    } catch (Exception) { }   // a start folder that cannot be opened is not an error
                }
                if (dialog.Show(owner) != 0) return null;   // cancelled
                IShellItem result;
                dialog.GetResult(out result);
                string path;
                result.GetDisplayName(SIGDN_FILESYSPATH, out path);
                return path;
            } finally {
                Marshal.ReleaseComObject(dialog);
            }
        }
    }
}
'@

function Select-Folder([string]$Description, [string]$Start) {
    # The Explorer-style picker needs a little C# compiled on first use. Where that is blocked
    # (some locked-down workstations), the classic folder tree is used instead.
    if ($null -eq $script:ModernPicker) {
        try { Add-Type -TypeDefinition $script:FolderPickerSource -Language CSharp -ErrorAction Stop; $script:ModernPicker = $true }
        catch { $script:ModernPicker = $false }
    }
    if ($script:ModernPicker) {
        try {
            $owner = (New-Object Windows.Interop.WindowInteropHelper $Window).Handle
            $from = if ($Start -and (Test-Path -LiteralPath $Start)) { (Resolve-Path -LiteralPath $Start).Path } else { '' }
            return [EZTriage.FolderPicker]::Pick($owner, $Description, $from)
        } catch { $script:ModernPicker = $false }
    }
    $d = New-Object Windows.Forms.FolderBrowserDialog
    $d.Description = $Description; $d.ShowNewFolderButton = $true
    if ($Start -and (Test-Path -LiteralPath $Start)) { $d.SelectedPath = $Start }
    if ($d.ShowDialog() -eq 'OK') { return $d.SelectedPath }
    $null
}

#endregion

#region Wire up

Build-Presets
Build-ToolList
Write-OptionsToUi
Build-LogList   # before any evidence is read, so ticking options never sees an empty log list
foreach ($i in 1..6) { [void]$ui.CmbSlots.Items.Add($i) }
$ui.CmbSlots.SelectedItem = [int]$S.Settings.LightSlots
if ($null -eq $ui.CmbSlots.SelectedItem) { $ui.CmbSlots.SelectedItem = 3 }
foreach ($p in 'Ask', 'Skip', 'New folder', 'Overwrite') { [void]$ui.CmbPolicy.Items.Add($p) }
$ui.CmbPolicy.SelectedItem = $S.Settings.Policy
if ($null -eq $ui.CmbPolicy.SelectedItem) { $ui.CmbPolicy.SelectedItem = 'Ask' }

$ui.BtnTools.Add_Click({ $p = Select-Folder 'Folder with the EZ Tools (MFTECmd.exe, PECmd.exe, ...)' $ui.TxtTools.Text; if ($p) { Set-ToolsFolder $p; Update-EvidenceSelection } })
$ui.TxtTools.Add_LostFocus({ if ($ui.TxtTools.Text.Trim() -ne $S.Settings.ToolsPath -or -not $S.ToolInfo) { Set-ToolsFolder $ui.TxtTools.Text } })
$ui.BtnEvFolder.Add_Click({ $p = Select-Folder 'Collection folder or mounted drive' $S.Settings.LastEvidenceDir; if ($p) { Clear-Batch; Set-Evidence $p } })
$ui.BtnEvZip.Add_Click({
        $d = New-Object Microsoft.Win32.OpenFileDialog
        $d.Filter = 'ZIP collections (*.zip)|*.zip|All files (*.*)|*.*'
        $d.Multiselect = $true
        $d.Title = 'Choose one or more ZIP collections (Ctrl or Shift for several)'
        if ($S.Settings.LastEvidenceDir -and (Test-Path -LiteralPath $S.Settings.LastEvidenceDir)) { $d.InitialDirectory = $S.Settings.LastEvidenceDir }
        if ($d.ShowDialog($Window)) {
            if ($d.FileNames.Count -gt 1) { Set-EvidenceBatch $d.FileNames }
            else { Clear-Batch; Set-Evidence $d.FileName }
        }
    })
$ui.TxtEvidence.Add_LostFocus({ $t = $ui.TxtEvidence.Text.Trim(); if (-not $S.Batch -and $t -and (-not $S.Evidence -or $S.Evidence.Path -ne $t) -and -not $S.EvidenceLoading) { Set-Evidence $t } })
$ui.BtnCase.Add_Click({
        $title = if ($S.Batch) { 'Folder for the case folders (one per collection)' } else { 'Folder for the case folder (a <name>_EZTriage folder is made in it)' }
        $p = Select-Folder $title $(if ($S.Batch) { $ui.TxtCase.Text } else { Get-ParentDir $ui.TxtCase.Text })
        if ($p) {
            $p = $p.TrimEnd('\')
            if ($p -match '^[A-Za-z]:$') { $p += '\' }
            if ($S.Batch) {
                $ui.TxtCase.Text = $p
                $S.Settings.CaseRoot = $p
            } else {
                # The picked folder holds the case folder, so the <name>_EZTriage naming is kept.
                # Picking an existing case folder (to add tools to it) uses it as it is.
                $ev = $ui.TxtEvidence.Text.Trim().Trim('"')
                if ((Split-Path $p -Leaf) -like '*_EZTriage' -or (Test-EztCaseDir $p) -or -not $ev) {
                    $ui.TxtCase.Text = $p
                    $S.Settings.CaseRoot = Get-ParentDir $p
                } else {
                    $ui.TxtCase.Text = Join-Path $p (Split-Path (Get-DefaultCaseDir $ev) -Leaf)
                    $S.Settings.CaseRoot = $p
                }
            }
            Update-CaseInfo
            if ($S.Evidence -and $S.Evidence.IsZip) { Update-EvidenceSelection } else { Update-All }
        }
    })
$ui.TxtCase.Add_TextChanged({ Update-CaseInfo; Update-ToolRows })
$ui.TxtCase.Add_LostFocus({ if ($S.Evidence -and $S.Evidence.IsZip -and $S.Evidence.ExtractDir -ne (Get-ExtractDir)) { Update-EvidenceSelection } else { Update-Preview } })
foreach ($tb in 'TxtTools', 'TxtEvidence', 'TxtCase') {
    $ui[$tb].Add_KeyDown({ param($src, $evt) if ($evt.Key -eq 'Return') { [void]$src.MoveFocus((New-Object Windows.Input.TraversalRequest 'Next')) } })
}

foreach ($c in 'ChkMftMFT', 'ChkMftJ', 'ChkMftLogFile', 'ChkMftBoot', 'ChkMftSDS', 'ChkMftAt', 'ChkMftRs', 'RbEvtxKey', 'RbEvtxPick', 'RbEvtxAll', 'RbIdFor508', 'RbIdWeb', 'RbIdAll', 'RbIdCustom', 'ChkEvtxRr') {
    $ui[$c].Add_Click({ Read-OptionsFromUi })
}
$ui.TxtCustomIds.Add_TextChanged({ if (-not $S.Suspend) { if (-not $ui.RbIdCustom.IsChecked -and $ui.TxtCustomIds.IsFocused) { $ui.RbIdCustom.IsChecked = $true }; Read-OptionsFromUi } })
$ui.TxtLogFilter.Add_TextChanged({ Update-LogFilter })
$ui.CmbBatch.Add_SelectionChanged({ Read-OptionsFromUi })
$ui.BtnBatch.Add_Click({
        $d = New-Object Microsoft.Win32.OpenFileDialog
        $d.Filter = 'RECmd batch files (*.reb)|*.reb'
        if ($d.ShowDialog($Window)) { if (-not $ui.CmbBatch.Items.Contains($d.FileName)) { [void]$ui.CmbBatch.Items.Add($d.FileName) }; $ui.CmbBatch.SelectedItem = $d.FileName }
    })

$ui.BtnSelectAll.Add_Click({
        $S.Selected.Clear()
        foreach ($t in $catalog) { if ($S.ToolInfo -and $S.ToolInfo.Tools[$t.Id] -and (-not $S.Evidence -or $S.Avail[$t.Id])) { $S.Selected.Add($t.Id) } }
        $S.Settings.Preset = ''; Update-All
    })
$ui.BtnSelectNone.Add_Click({ $S.Selected.Clear(); $S.Settings.Preset = ''; Update-All })

$ui.BtnStart.Add_Click({ try { Start-Run } catch { Show-Message "Could not start: $($_.Exception.Message)" 'Error' | Out-Null; Set-Running $false } })
$ui.BtnCancel.Add_Click({
        if (-not $S.Run) { return }
        if ($S.Run.Batch) { $S.Run.Batch.Cancel = $true }
        if ($S.Run.State) { $S.Run.State.Cancel = $true }
        $ui.LblRun.Text = 'Cancelling...'
    })
$ui.BtnOpenCase.Add_Click({ $c = $ui.TxtCase.Text.Trim(); if ($c -and (Test-Path -LiteralPath $c)) { Start-Process explorer.exe -ArgumentList "`"$c`"" } else { $ui.LblStatus.Text = 'The case folder does not exist yet.' } })
$ui.CmbLogView.Add_SelectionChanged({ Show-SelectedLog $true })
$ui.BtnOpenLog.Add_Click({ $p = Get-SelectedLogPath; if ($p) { Start-Process notepad.exe -ArgumentList "`"$p`"" } })
$ui.BtnOpenToolDir.Add_Click({ $p = Get-SelectedLogPath; if ($p) { Start-Process explorer.exe -ArgumentList "/select,`"$p`"" } })
$ui.BtnOpenTE.Add_Click({ Show-TimelineExplorerMenu })
$ui.BtnSearchIocs.Add_Click({ Show-SearchWindow })

# An unexpected error in a button handler is shown in the status bar instead of closing the window.
$Window.Dispatcher.Add_UnhandledException({
        param($src, $evt)
        $evt.Handled = $true
        $msg = $evt.Exception.Message
        if ($evt.Exception.InnerException) { $msg = $evt.Exception.InnerException.Message }
        $ui.LblStatus.Text = "Error: $msg"
        $ui.LblStatus.Foreground = $Brush.Bad
    })

$timer = New-Object Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(200)
$timer.Add_Tick({
        try { Update-Background; Update-Run } catch { $ui.LblStatus.Text = "Error: $($_.Exception.Message)" }
    })
$timer.Start()

$Window.Add_Closing({
        param($src, $evt)
        if ($S.Run) {
            if ((Show-Message 'Tools are still running. Stop them and close?' 'Warning' 'YesNo') -ne 'Yes') { $evt.Cancel = $true; return }
            if ($S.Run.Batch) { $S.Run.Batch.Cancel = $true }
            if ($S.Run.State) { $S.Run.State.Cancel = $true }
            $deadline = (Get-Date).AddSeconds(5)
            while (-not $S.Run.Handle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 }
        }
        $S.Settings.LightSlots = [int]$ui.CmbSlots.SelectedItem
        $S.Settings.Policy = [string]$ui.CmbPolicy.SelectedItem
        Save-Settings
    })

$Window.Add_ContentRendered({
        if ($ToolsPath) { $S.Settings.ToolsPath = $ToolsPath }
        if ($S.Settings.ToolsPath) { Set-ToolsFolder $S.Settings.ToolsPath } else { Update-All }
        Set-Focus $S.Focus
        if ($Evidence) {
            if ($CaseDir) { $ui.TxtCase.Text = $CaseDir }
            Set-Evidence $Evidence (-not $CaseDir)
        }
        Update-CaseInfo
    })

#endregion

[void]$Window.ShowDialog()
