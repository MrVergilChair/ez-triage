#Requires -Version 5.1
# EZ Triage engine: finds EZ Tools, reads evidence (folder, mounted drive, KAPE,
# Velociraptor, ZIP), plans tool runs and executes them in parallel.
# No GUI code lives here so the same engine drives the window and the CLI.

$script:ModuleRoot = Split-Path -Parent $PSScriptRoot
$script:ModuleFile = $PSCommandPath
$script:EngineVersion = '1.3.0'   # the one place the version is set

#region Tool catalog

function Get-EztVersion { $script:EngineVersion }

function Get-EztCatalog {
    # Category = output folder. Heavy tools run one at a time; light tools run alongside.
    @(
        [pscustomobject]@{ Id = 'MFTECmd'; Group = 'File system'; Category = 'FileSystem'; Exe = 'MFTECmd.exe'; Heavy = $true
            Artifact = 'NTFS metadata'; Description = 'Parses NTFS metadata files. Pick only the ones you need; $J and $LogFile take the longest.' }
        [pscustomobject]@{ Id = 'RBCmd'; Group = 'File system'; Category = 'FileSystem'; Exe = 'RBCmd.exe'; Heavy = $false
            Artifact = 'Recycle Bin'; Description = 'Deleted files with their original path and deletion time.' }
        [pscustomobject]@{ Id = 'PECmd'; Group = 'Execution'; Category = 'Execution'; Exe = 'PECmd.exe'; Heavy = $false
            Artifact = 'Prefetch'; Description = 'Run counts and the last 8 run times per program. One CSV row per prefetch file, plus a timeline CSV.' }
        [pscustomobject]@{ Id = 'AmcacheParser'; Group = 'Execution'; Category = 'Execution'; Exe = 'AmcacheParser.exe'; Heavy = $false
            Artifact = 'Amcache.hve'; Description = 'Program paths, install information and SHA1 hashes.' }
        [pscustomobject]@{ Id = 'AppCompatCacheParser'; Group = 'Execution'; Category = 'Execution'; Exe = 'AppCompatCacheParser.exe'; Heavy = $false
            Artifact = 'Shimcache'; Description = 'Shimcache entries from the SYSTEM hive.' }
        [pscustomobject]@{ Id = 'EvtxECmd'; Group = 'Event logs'; Category = 'EventLogs'; Exe = 'EvtxECmd.exe'; Heavy = $true
            Artifact = 'Event logs'; Description = 'Event logs to one CSV, normalized with the bundled maps. Defaults to the FOR508 key logs and event IDs so it finishes quickly.' }
        [pscustomobject]@{ Id = 'RECmd'; Group = 'Registry'; Category = 'Registry'; Exe = 'RECmd.exe'; Heavy = $true
            Artifact = 'Registry hives'; Description = 'Runs a batch file across every hive found (SYSTEM, SOFTWARE, SAM, NTUSER, UsrClass, Amcache). Transaction logs are replayed automatically.' }
        [pscustomobject]@{ Id = 'SBECmd'; Group = 'Registry'; Category = 'Registry'; Exe = 'SBECmd.exe'; Heavy = $false
            Artifact = 'ShellBags'; Description = 'Folders each user browsed, from NTUSER.DAT and UsrClass.dat. All users.' }
        [pscustomobject]@{ Id = 'LECmd'; Group = 'User activity'; Category = 'UserActivity'; Exe = 'LECmd.exe'; Heavy = $false
            Artifact = 'LNK files'; Description = 'Shortcut targets, volume serial numbers and timestamps. Every .lnk on the volume, all users.' }
        [pscustomobject]@{ Id = 'JLECmd'; Group = 'User activity'; Category = 'UserActivity'; Exe = 'JLECmd.exe'; Heavy = $false
            Artifact = 'Jump Lists'; Description = 'Recently opened files per application. All users.' }
        [pscustomobject]@{ Id = 'SrumECmd'; Group = 'User activity'; Category = 'UserActivity'; Exe = 'SrumECmd.exe'; Heavy = $false
            Artifact = 'SRUM'; Description = 'Per-application network and resource usage by hour (SRUDB.dat with the SOFTWARE hive).' }
        [pscustomobject]@{ Id = 'WxTCmd'; Group = 'User activity'; Category = 'UserActivity'; Exe = 'WxTCmd.exe'; Heavy = $false
            Artifact = 'Windows Timeline'; Description = 'ActivitiesCache.db for every user profile found.' }
        [pscustomobject]@{ Id = 'SQLECmd'; Group = 'User activity'; Category = 'UserActivity'; Exe = 'SQLECmd.exe'; Heavy = $false
            Artifact = 'Browser databases'; Description = 'SQLite databases under Users matched by the bundled maps (Chrome, Edge, Firefox and more).' }
        [pscustomobject]@{ Id = 'RecentFileCacheParser'; Group = 'Other'; Category = 'Other'; Exe = 'RecentFileCacheParser.exe'; Heavy = $false
            Artifact = 'Windows 7 only'; Description = 'RecentFileCache.bcf, found on Windows 7 and Server 2008 R2 only.' }
        [pscustomobject]@{ Id = 'SumECmd'; Group = 'Other'; Category = 'Other'; Exe = 'SumECmd.exe'; Heavy = $false
            Artifact = 'Server only'; Description = 'User Access Logging databases, found on Windows Server only.' }
    )
}

function Get-EztPresets {
    [ordered]@{
        'FOR508 triage' = @('MFTECmd', 'RBCmd', 'PECmd', 'AmcacheParser', 'AppCompatCacheParser', 'EvtxECmd', 'RECmd', 'SBECmd', 'LECmd', 'JLECmd', 'SrumECmd', 'WxTCmd', 'SQLECmd')
        'Execution'     = @('PECmd', 'AmcacheParser', 'AppCompatCacheParser', 'EvtxECmd', 'SrumECmd')
        'File system'   = @('MFTECmd', 'RBCmd', 'LECmd', 'SBECmd')
        'Event logs'    = @('EvtxECmd')
        'User activity' = @('SBECmd', 'LECmd', 'JLECmd', 'WxTCmd', 'SQLECmd', 'SrumECmd')
    }
}

function Get-EztDefaultOptions {
    @{
        MftFiles       = @('MFT')        # any of MFT, J, LogFile, Boot, SDS
        MftAllTimestamps = $false
        MftRecoverSlack  = $false
        EvtxMode       = 'Key'           # Key | Pick | All
        EvtxLogs       = @(Get-EztKeyLogs)
        EvtxIdMode     = 'FOR508'        # FOR508 | WebServer | All | Custom
        EvtxCustomIds  = ''
        EvtxRecover    = $false          # EvtxECmd --rr: records in chunk slack and cleared chunks
        RecmdBatch     = 'DFIRBatch.reb'   # same author and categories as Kroll_Batch, ~60% more keys
    }
}

function Read-EztListFile([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { return @() }
    @(Get-Content -LiteralPath $Path | ForEach-Object { $_.Trim() } | Where-Object { $_ -and -not $_.StartsWith('#') })
}

function Get-EztKeyLogs { Read-EztListFile (Join-Path $script:ModuleRoot 'config\EventLogs-FOR508.txt') }

function Get-EztFor508Ids {
    $ids = (Read-EztListFile (Join-Path $script:ModuleRoot 'config\EventIds-FOR508.txt')) -join ','
    ConvertTo-EztIdList $ids
}

# "Web server (IIS)": the FOR508 IDs and key logs plus the IIS / ASP.NET ones.
function Get-EztWebLogs { Read-EztListFile (Join-Path $script:ModuleRoot 'config\EventLogs-WebServer.txt') }
function Get-EztWebIds {
    $web = (Read-EztListFile (Join-Path $script:ModuleRoot 'config\EventIds-WebServer.txt')) -join ','
    ConvertTo-EztIdList ((Get-EztFor508Ids) + ',' + $web)
}
function Get-EztEvtxKeyLogs([string]$IdMode) {
    $logs = @(Get-EztKeyLogs)
    if ($IdMode -eq 'WebServer') { $logs = @($logs + @(Get-EztWebLogs) | Select-Object -Unique) }
    $logs
}

function ConvertTo-EztIdList([string]$Text) {
    # Normalizes "4624, 4625`n4688" into "4624,4625,4688"; drops anything that is not a number.
    (@($Text -split '[,\s;]+' | Where-Object { $_ -match '^\d+$' } | Select-Object -Unique)) -join ','
}

#endregion

#region EZ Tools discovery

function Find-EztTools {
    param([Parameter(Mandatory)][string]$Path)
    $result = [ordered]@{ Path = $Path; Tools = @{}; Versions = @{}; BatchFiles = @(); Missing = @(); DotNet = $null; TimelineExplorer = '' }
    if (-not (Test-Path -LiteralPath $Path -PathType Container)) { return [pscustomobject]$result }

    # EZ Tools ship either flat or with a subfolder per tool (EvtxECmd\, RECmd\, SQLECmd\).
    $exes = @{}
    foreach ($f in (Get-ChildItem -LiteralPath $Path -Filter '*.exe' -File -Recurse -Depth 2 -ErrorAction SilentlyContinue)) {
        if (-not $exes.ContainsKey($f.Name)) { $exes[$f.Name] = $f.FullName }
    }
    foreach ($t in Get-EztCatalog) {
        if ($exes.ContainsKey($t.Exe)) {
            $result.Tools[$t.Id] = $exes[$t.Exe]
            try { $result.Versions[$t.Id] = [Diagnostics.FileVersionInfo]::GetVersionInfo($exes[$t.Exe]).FileVersion } catch { $result.Versions[$t.Id] = '' }
        } else { $result.Missing += $t.Id }
    }
    # Timeline Explorer (Get-ZimmermanTools puts it in TimelineExplorer\) opens the CSV output.
    if ($exes.ContainsKey('TimelineExplorer.exe')) { $result.TimelineExplorer = $exes['TimelineExplorer.exe'] }
    if ($result.Tools['RECmd']) {
        $bd = Join-Path (Split-Path $result.Tools['RECmd']) 'BatchExamples'
        if (Test-Path -LiteralPath $bd) { $result.BatchFiles = @(Get-ChildItem -LiteralPath $bd -Filter '*.reb' -File | Sort-Object Name | ForEach-Object Name) }
    }
    $result.DotNet = Test-EztDotNet $result.Tools
    [pscustomobject]$result
}

function Test-EztToolOption([string]$Exe, [string]$Option) {
    # Options added in newer EZ Tools builds (EvtxECmd --rr) are only passed when the
    # installed build lists them in its help. Cached until the exe changes.
    if (-not $Exe -or -not (Test-Path -LiteralPath $Exe)) { return $false }
    if (-not $script:ToolOptionCache) { $script:ToolOptionCache = @{} }
    $key = '{0}|{1}|{2}' -f $Exe, (Get-Item -LiteralPath $Exe).LastWriteTimeUtc.Ticks, $Option
    if ($script:ToolOptionCache.ContainsKey($key)) { return $script:ToolOptionCache[$key] }
    $ok = $false
    try {
        $psi = New-Object Diagnostics.ProcessStartInfo $Exe, '--help'
        $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
        $p = [Diagnostics.Process]::Start($psi)
        $err = $p.StandardError.ReadToEndAsync()
        $out = $p.StandardOutput.ReadToEndAsync()
        if ($p.WaitForExit(30000)) {
            $ok = ($out.Result + "`n" + $err.Result) -match ('(?m)^\s*' + [regex]::Escape($Option) + '(\s|$)')
        } else { try { $p.Kill() } catch { } }
    } catch { $ok = $false }
    $script:ToolOptionCache[$key] = $ok
    $ok
}

function Test-EztDotNet($Tools) {
    # Framework-dependent EZ Tools name the .NET version they need in *.runtimeconfig.json.
    $exe = @($Tools.Values) | Select-Object -First 1
    if (-not $exe) { return [pscustomobject]@{ Ok = $true; Needed = ''; Message = '' } }
    $cfg = [IO.Path]::ChangeExtension($exe, '.runtimeconfig.json')
    if (-not (Test-Path -LiteralPath $cfg)) { return [pscustomobject]@{ Ok = $true; Needed = ''; Message = 'Self-contained build' } }
    try {
        $j = Get-Content -LiteralPath $cfg -Raw | ConvertFrom-Json
        $fw = $j.runtimeOptions.framework
        if (-not $fw) { $fw = @($j.runtimeOptions.frameworks)[0] }
        $major = ($fw.version -split '\.')[0]
    } catch { return [pscustomobject]@{ Ok = $true; Needed = ''; Message = '' } }

    # The tool's .exe launcher looks for a runtime of its own architecture. On ARM64 Windows,
    # x64 tools (the EZ Tools builds) need the x64 runtime, which lives in dotnet\x64, not the
    # native ARM64 runtime in dotnet\.
    $osArch = Get-EztOsArchitecture
    $exeArch = Get-EztExeArchitecture $exe
    $pf = if ($env:ProgramW6432) { $env:ProgramW6432 } else { $env:ProgramFiles }
    $native = @(Join-Path $pf 'dotnet')
    if ($env:DOTNET_ROOT) { $native += $env:DOTNET_ROOT }
    $dirs = $native
    $archNote = ''
    if ($osArch -eq 'ARM64' -and $exeArch -eq 'x64') {
        $dirs = @(Join-Path $pf 'dotnet\x64')
        if ($env:DOTNET_ROOT_X64) { $dirs += $env:DOTNET_ROOT_X64 }
        $archNote = 'x64 '
    } elseif ($exeArch -eq 'x86' -and $osArch -ne 'x86') {
        $dirs = @(Join-Path ${env:ProgramFiles(x86)} 'dotnet')
        if ($env:DOTNET_ROOT_X86) { $dirs += $env:DOTNET_ROOT_X86 }
        $archNote = 'x86 '
    }
    $found = Test-EztRuntimeIn -Dirs $dirs -Major $major
    $msg = if ($found) { ".NET $major ${archNote}runtime found" }
    elseif ($archNote -and (Test-EztRuntimeIn -Dirs $native -Major $major)) {
        ".NET $major runtime found, but only the $osArch version. The EZ Tools are $exeArch programs: install the $exeArch .NET $major Runtime as well or the tools will not start."
    } else { ".NET $major ${archNote}runtime NOT found. Install the ${archNote}.NET $major Runtime or the tools will not start." }
    [pscustomobject]@{ Ok = $found; Needed = $major; Message = $msg }
}

function Test-EztRuntimeIn([string[]]$Dirs, [string]$Major) {
    foreach ($d in $Dirs) {
        $r = Join-Path $d 'shared\Microsoft.NETCore.App'
        if ((Test-Path -LiteralPath $r) -and (Get-ChildItem -LiteralPath $r -Directory -Filter "$Major.*" -ErrorAction SilentlyContinue)) { return $true }
    }
    $false
}

function Get-EztOsArchitecture {
    # The real OS architecture, even when PowerShell itself runs emulated (x64 PowerShell on ARM64).
    try {
        $a = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Session Manager\Environment' -Name PROCESSOR_ARCHITECTURE -ErrorAction Stop).PROCESSOR_ARCHITECTURE
    } catch { $a = $env:PROCESSOR_ARCHITECTURE }
    switch ($a) { 'AMD64' { 'x64' } 'ARM64' { 'ARM64' } 'x86' { 'x86' } default { "$a" } }
}

function Get-EztExeArchitecture([string]$Path) {
    # Machine field of the PE header: 0x8664 x64, 0xAA64 ARM64, 0x014C x86.
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $br = New-Object IO.BinaryReader $fs
            $fs.Position = 0x3C; $fs.Position = $br.ReadInt32() + 4
            switch ($br.ReadUInt16()) { 0x8664 { 'x64' } 0xAA64 { 'ARM64' } 0x014C { 'x86' } default { '' } }
        } finally { $fs.Dispose() }
    } catch { '' }
}

#endregion

#region Evidence model
# Evidence is a tree of nodes: @{ Name; Path; IsDir; Size; Children }. Folder children are
# read lazily from disk; ZIP children are built from the entry list. Velociraptor names
# are URL-decoded ("C%3A" -> "C:") so every lookup uses real Windows names.

function ConvertFrom-EztVeloName([string]$Name) {
    if ($Name.IndexOf('%') -lt 0) { return $Name }
    try { [Uri]::UnescapeDataString($Name) } catch { $Name }
}

function New-EztNode([string]$Name, [string]$Path, [bool]$IsDir, [long]$Size, [string]$Rel = '') {
    # Rel = decoded path relative to the evidence root (used to rebuild clean paths).
    @{ Name = $Name; Path = $Path; IsDir = $IsDir; Size = $Size; Children = $null; Rel = $Rel }
}

function Join-EztRel([string]$Parent, [string]$Name) { if ($Parent) { "$Parent\$Name" } else { $Name } }

function Get-EztChildren($Evidence, $Node) {
    if ($null -ne $Node.Children) { return $Node.Children }
    $h = @{}   # PowerShell hashtables are case-insensitive, like NTFS
    if ($Node.IsDir -and -not $Evidence.IsZip) {
        try {
            $di = New-Object IO.DirectoryInfo -ArgumentList $Node.Path
            foreach ($fsi in $di.EnumerateFileSystemInfos()) {
                $name = if ($Evidence.Decode) { ConvertFrom-EztVeloName $fsi.Name } else { $fsi.Name }
                if ($h.ContainsKey($name)) { continue }
                $isDir = ($fsi.Attributes -band [IO.FileAttributes]::Directory) -ne 0
                $size = 0; if (-not $isDir) { $size = $fsi.Length }
                $h[$name] = New-EztNode $name $fsi.FullName $isDir $size (Join-EztRel $Node.Rel $name)
            }
        } catch { }
    }
    $Node.Children = $h
    $h
}

function Get-EztSafeSegment([string]$Seg) {
    # Turns a ZIP entry segment into a legal Windows file name (and blocks ".." escapes).
    $s = $Seg -replace '[<>:"|?*\x00-\x1f]', '_'
    if ($s -eq '..' -or $s -eq '.') { $s = '_' + $s }
    $s = $s -replace '[. ]+$', '_'
    if ($s -match '^(?i)(CON|PRN|AUX|NUL|COM\d|LPT\d)(\..*)?$') { $s = '_' + $s }
    if (-not $s) { $s = '_' }
    $s
}

function ConvertTo-EztCleanPath([string]$Path) {
    # Trims quotes and a trailing backslash, but keeps a drive root as "F:\": a bare "F:"
    # means the current folder on that drive, not its root.
    $p = $Path.Trim().Trim('"')
    if ($p -match '^[A-Za-z]:\\*$') { return $p.Substring(0, 2) + '\' }
    $p.TrimEnd('\')
}

function Open-EztEvidence {
    param(
        [Parameter(Mandatory)][string]$Path,
        [string]$ExtractTo   # where a ZIP is (or will be) extracted
    )
    $Path = ConvertTo-EztCleanPath $Path
    $ev = [pscustomobject]@{
        Path = $Path; Type = 'Unknown'; Description = ''; IsZip = $false; Decode = $false; TreeDecoded = $false
        ZipPath = $null; ExtractDir = $null; Extracted = $false; ZipBytes = 0
        Root = $null; Volumes = @(); Hostname = ''; Warnings = @(); Error = $null
    }
    if (-not (Test-Path -LiteralPath $Path)) { $ev.Error = 'Path not found.'; return $ev }

    $item = Get-Item -LiteralPath $Path -Force
    if (-not $item.PSIsContainer) {
        $ext = $item.Extension.ToLowerInvariant()
        if ($ext -in '.e01', '.ex01', '.vhd', '.vhdx', '.vmdk', '.raw', '.dd', '.img', '.001') {
            $ev.Error = "Disk images are not read directly. Mount it first (Arsenal Image Mounter, or double-click a VHDX) and point to the mounted drive."
            return $ev
        }
        if ($ext -ne '.zip') { $ev.Error = 'Choose a folder, a mounted drive or a .zip collection.'; return $ev }
        $ev.IsZip = $true; $ev.ZipPath = $item.FullName; $ev.ZipBytes = $item.Length
        if (-not $ExtractTo) { $ExtractTo = Join-Path $item.DirectoryName ($item.BaseName) }
        $ev.ExtractDir = $ExtractTo
        if (Test-EztExtracted $ev) {
            # Already extracted earlier: read the extracted copy from disk instead of the ZIP.
            $ev.Extracted = $true; $ev.IsZip = $false
            $ev.Root = New-EztNode '' $ev.ExtractDir $true 0
        } else {
            $ev.Root = Read-EztZipTree $ev
            if ($ev.Error) { return $ev }
        }
    } else {
        $ev.Root = New-EztNode '' $item.FullName $true 0
    }

    # Identify the collection type from markers at (or just below) the root.
    $top = Get-EztChildren $ev $ev.Root
    $veloRoot = $null
    if ($top.ContainsKey('uploads') -and ($top.ContainsKey('client_info.json') -or $top.ContainsKey('collection_context.json') -or $top.ContainsKey('uploads.json'))) {
        $veloRoot = $ev.Root
    } else {
        foreach ($c in $top.Values) {
            if (-not $c.IsDir) { continue }
            $cc = Get-EztChildren $ev $c
            if ($cc.ContainsKey('uploads') -and ($cc.ContainsKey('client_info.json') -or $cc.ContainsKey('collection_context.json'))) { $veloRoot = $c; break }
        }
    }
    if ($veloRoot) {
        $ev.Type = 'Velociraptor'; $ev.Decode = $true
        # Children were read before we knew to decode; reset the cache so names decode.
        $veloName = if ($veloRoot -eq $ev.Root) { $null } else { $veloRoot.Name }
        Reset-EztChildren $ev $ev.Root
        $veloRoot = if ($veloName) { (Get-EztChildren $ev $ev.Root)[$veloName] } else { $ev.Root }
        $vc = Get-EztChildren $ev $veloRoot
        if ($vc.ContainsKey('client_info.json')) {
            $ci = $vc['client_info.json']
            try {
                if ($ev.IsZip) { $ev.Hostname = (Read-EztZipText $ev $ci.ZipEntry | ConvertFrom-Json).Hostname }
                else { $ev.Hostname = (Get-Content -LiteralPath $ci.Path -Raw | ConvertFrom-Json).Hostname }
            } catch { }
        }
    }

    $ev.Volumes = @(Find-EztVolumes $ev)
    if ($ev.Type -eq 'Unknown') {
        $kape = Test-EztKape $ev
        if ($kape) { $ev.Type = 'KAPE' }
        elseif ($item.PSIsContainer -and $item.FullName -match '^[A-Za-z]:\\?$') { $ev.Type = 'Mounted drive' }
        elseif ($ev.Volumes.Count) { $ev.Type = 'Folder' }
    }
    if ($ev.Type -eq 'Mounted drive') {
        # Only when the drive itself is the volume (not a drive holding collections).
        $rootIsVolume = @($ev.Volumes | Where-Object { $_.Roots -contains $ev.Root }).Count -gt 0
        $live = $false
        if ($rootIsVolume -or -not $ev.Volumes.Count) { $live = Add-EztLiveNtfsFiles $ev }
        if ($live -and -not $ev.Volumes.Count) { $ev.Volumes = @(Find-EztVolumes $ev) }
        if ($live -and -not (Test-EztElevated)) {
            $ev.Warnings += 'MFTECmd reads $MFT and $J straight from the drive, which needs administrator rights. Restart EZ Triage and click Yes when Windows asks.'
        } elseif (-not $live) {
            $ev.Warnings += 'NTFS system files ($MFT, $J) are hidden on a mounted drive. Collect them with KAPE if MFTECmd shows not found.'
        }
    }
    if (-not $ev.Volumes.Count) { $ev.Warnings += 'No Windows volume found (looked for Windows, Users, $MFT folders).' }

    $what = $ev.Type
    if ($ev.IsZip -or $ev.Extracted) { $what += ' (ZIP)' }
    $vols = ($ev.Volumes | ForEach-Object { $_.Label }) -join ', '
    $ev.Description = if ($ev.Volumes.Count) { "$what. Volumes: $vols" } else { $what }
    if ($ev.Hostname) { $ev.Description += ". Host: $($ev.Hostname)" }
    $ev
}

function Test-EztElevated {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    (New-Object Security.Principal.WindowsPrincipal $id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Add-EztLiveNtfsFiles($Evidence) {
    # A mounted NTFS volume hides its metadata files ($MFT, $LogFile, $UsnJrnl:$J...) from a
    # folder listing, but MFTECmd reads them straight from the volume (F:\$MFT) when run as
    # administrator. Adds them to the root listing so MFTECmd can be chosen.
    $root = $Evidence.Root
    try { $fmt = (New-Object IO.DriveInfo -ArgumentList $root.Path).DriveFormat } catch { return $false }
    if ($fmt -ne 'NTFS') { return $false }
    $drive = $root.Path.TrimEnd('\')
    $top = Get-EztChildren $Evidence $root
    foreach ($n in '$MFT', '$LogFile', '$Boot', '$Secure:$SDS') {
        if ($top.ContainsKey($n)) { continue }
        $size = 0
        if ($n -eq '$MFT') { try { $size = (New-Object IO.FileInfo -ArgumentList ($drive + '\$MFT')).Length } catch { } }
        $top[$n] = New-EztNode $n ($drive + '\' + $n) $false $size $n
    }
    $ext = $top['$Extend']
    if (-not $ext) { $ext = New-EztNode '$Extend' ($drive + '\$Extend') $true 0 '$Extend'; $top['$Extend'] = $ext }
    $ec = Get-EztChildren $Evidence $ext
    # Data drives often have no USN journal. fsutil can only tell as administrator (and
    # MFTECmd cannot read the drive without it anyway).
    $journal = $true
    if (Test-EztElevated) {
        & (Join-Path $env:SystemRoot 'System32\fsutil.exe') usn queryjournal $drive 2>&1 | Out-Null
        $journal = $LASTEXITCODE -eq 0
    }
    if ($journal -and -not $ec.ContainsKey('$UsnJrnl:$J')) { $ec['$UsnJrnl:$J'] = New-EztNode '$UsnJrnl:$J' ($drive + '\$Extend\$UsnJrnl:$J') $false 0 '$Extend\$UsnJrnl:$J' }
    $true
}

function Reset-EztChildren($Evidence, $Node) {
    if ($Evidence.IsZip) {
        # ZIP trees are prebuilt (already decoded when Velociraptor was spotted in the entry list).
        if (-not $Evidence.TreeDecoded) { $Evidence.Root = Read-EztZipTree $Evidence }
        return
    }
    $Node.Children = $null
}

function Test-EztKape($Evidence) {
    $top = Get-EztChildren $Evidence $Evidence.Root
    foreach ($n in $top.Keys) { if ($n -like '*_ConsoleLog.txt' -or $n -like '*CopyLog*.csv' -or $n -like '*_SkipLog.csv') { return $true } }
    foreach ($v in $Evidence.Volumes) {
        foreach ($r in $v.Roots) { if ($r.Path -match '\\[A-Za-z]$' -and $r -ne $Evidence.Root) { return $true } }
    }
    $false
}

function Get-EztZipDir($Evidence, $Dirs, [string]$Prefix) {
    # Returns (creating as needed) the directory node for a ZIP path prefix like "uploads/auto".
    $node = $null
    if ($Dirs.TryGetValue($Prefix, [ref]$node)) { return $node }
    $i = $Prefix.LastIndexOf('/')
    $parent = if ($i -lt 0) { $Dirs[''] } else { Get-EztZipDir $Evidence $Dirs $Prefix.Substring(0, $i) }
    $raw = $Prefix.Substring($i + 1)
    $name = if ($Evidence.Decode) { ConvertFrom-EztVeloName $raw } else { $raw }
    if ($parent.Children.ContainsKey($name)) { $node = $parent.Children[$name] }
    else {
        $node = New-EztNode $name ($parent.Path + '\' + (Get-EztSafeSegment $raw)) $true 0 (Join-EztRel $parent.Rel $name)
        $node.Children = @{}
        $parent.Children[$name] = $node
    }
    $Dirs[$Prefix] = $node
    $node
}

function Read-EztZipTree($Evidence) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $root = New-EztNode '' $Evidence.ExtractDir $true 0
    $root.Children = @{}
    try {
        $zip = [IO.Compression.ZipFile]::OpenRead($Evidence.ZipPath)
    } catch { $Evidence.Error = "Cannot open ZIP: $($_.Exception.Message)"; return $root }
    try {
        # Decide on Velociraptor name decoding before building, so the tree is built once.
        $hasInfo = $false; $hasUploads = $false
        foreach ($e in $zip.Entries) {
            $n = $e.FullName
            if (-not $hasInfo -and $n -match '^([^/]+/)?(client_info|collection_context)\.json$') { $hasInfo = $true }
            if (-not $hasUploads -and $n -match '^([^/]+/)?uploads/') { $hasUploads = $true }
            if ($hasInfo -and $hasUploads) { break }
        }
        $Evidence.Decode = $hasInfo -and $hasUploads
        $Evidence.TreeDecoded = $Evidence.Decode
        $dirs = New-Object 'System.Collections.Generic.Dictionary[string,object]' ([StringComparer]::OrdinalIgnoreCase)
        $dirs[''] = $root
        foreach ($e in $zip.Entries) {
            $full = $e.FullName.Replace('\', '/').Trim('/')
            if (-not $full) { continue }
            if ($e.FullName.EndsWith('/') -or $e.FullName.EndsWith('\')) { [void](Get-EztZipDir $Evidence $dirs $full); continue }
            $i = $full.LastIndexOf('/')
            $parent = if ($i -lt 0) { $root } else { Get-EztZipDir $Evidence $dirs $full.Substring(0, $i) }
            $raw = $full.Substring($i + 1)
            $name = if ($Evidence.Decode) { ConvertFrom-EztVeloName $raw } else { $raw }
            if ($parent.Children.ContainsKey($name)) { continue }
            $node = New-EztNode $name ($parent.Path + '\' + (Get-EztSafeSegment $raw)) $false $e.Length (Join-EztRel $parent.Rel $name)
            $node.ZipEntry = $e.FullName
            $parent.Children[$name] = $node
        }
    } finally { $zip.Dispose() }
    $root
}

function Read-EztZipText($Evidence, [string]$EntryName) {
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zip = [IO.Compression.ZipFile]::OpenRead($Evidence.ZipPath)
    try {
        $e = $zip.GetEntry($EntryName)
        $r = New-Object IO.StreamReader -ArgumentList $e.Open()
        try { $r.ReadToEnd() } finally { $r.Dispose() }
    } finally { $zip.Dispose() }
}

function Get-EztExtractMarker([string]$Dir) { Join-Path $Dir '.eztriage-extracted.json' }

function Test-EztExtracted($Evidence) {
    $m = Get-EztExtractMarker $Evidence.ExtractDir
    if (-not (Test-Path -LiteralPath $m)) { return $false }
    try {
        $j = Get-Content -LiteralPath $m -Raw | ConvertFrom-Json
        $zi = Get-Item -LiteralPath $Evidence.ZipPath
        return ($j.Complete -and $j.ZipBytes -eq $zi.Length -and $j.ZipLastWrite -eq $zi.LastWriteTimeUtc.ToString('o'))
    } catch { return $false }
}

function Expand-EztZip {
    # Extracts once into ExtractDir; a marker records the ZIP size/time so reruns reuse it.
    param($Evidence, $State)
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $zi = Get-Item -LiteralPath $Evidence.ZipPath
    [void](New-Item -ItemType Directory -Path $Evidence.ExtractDir -Force)
    $zip = [IO.Compression.ZipFile]::OpenRead($Evidence.ZipPath)
    try {
        $total = [long]0; foreach ($e in $zip.Entries) { $total += $e.Length }
        $done = [long]0; $count = 0
        foreach ($e in $zip.Entries) {
            if ($State -and $State.Cancel) { throw 'Cancelled' }
            $segs = @($e.FullName -split '[\\/]' | Where-Object { $_ -ne '' })
            if (-not $segs) { continue }
            $target = $Evidence.ExtractDir
            foreach ($s in $segs) { $target = $target + '\' + (Get-EztSafeSegment $s) }
            if ($e.FullName.EndsWith('/') -or $e.FullName.EndsWith('\')) {
                [void][IO.Directory]::CreateDirectory((Get-EztLongPath $target)); continue
            }
            [void][IO.Directory]::CreateDirectory((Get-EztLongPath (Split-Path $target)))
            [IO.Compression.ZipFileExtensions]::ExtractToFile($e, (Get-EztLongPath $target), $true)
            $done += $e.Length; $count++
            if ($State -and ($count % 50 -eq 0)) { $State.ExtractPercent = [int](100.0 * $done / [Math]::Max([long]1, $total)) }
        }
    } finally { $zip.Dispose() }
    @{ Complete = $true; ZipPath = $zi.FullName; ZipBytes = $zi.Length; ZipLastWrite = $zi.LastWriteTimeUtc.ToString('o'); ExtractedAt = (Get-Date).ToString('o') } |
        ConvertTo-Json | Set-Content -LiteralPath (Get-EztExtractMarker $Evidence.ExtractDir) -Encoding UTF8
    if ($State) { $State.ExtractPercent = 100 }
}

function Get-EztLongPath([string]$Path) {
    if ($Path.Length -lt 240 -or $Path.StartsWith('\\?\')) { return $Path }
    if ($Path.StartsWith('\\')) { return '\\?\UNC\' + $Path.Substring(2) }
    '\\?\' + $Path
}

#region Velociraptor hive repair
# Velociraptor stores sparse files compacted and writes a <file>.idx describing the
# original layout. Registry hives and their .LOG files lose trailing zero pages that
# way, which breaks transaction log replay. Registry tools therefore read full-size
# copies rebuilt under <case>\_work\hives. The evidence itself is never modified.

$script:HiveNamePattern = '^(?i)(NTUSER\.DAT|UsrClass\.dat|SYSTEM|SOFTWARE|SAM|SECURITY|DEFAULT|COMPONENTS|DRIVERS|BBI|ELAM|Amcache\.hve|Syscache\.hve|User\.dat|UserClasses\.dat|settings\.dat)$'

function Get-EztHiveFiles($Evidence, $Volume) {
    $list = New-Object Collections.ArrayList
    $stack = New-Object Collections.Stack
    foreach ($r in $Volume.Roots) { $stack.Push($r) }
    while ($stack.Count) {
        $n = $stack.Pop()
        $ch = Get-EztChildren $Evidence $n
        foreach ($c in $ch.Values) {
            if ($c.IsDir) { $stack.Push($c); continue }
            if ($c.Size -gt 0 -and $c.Name -match $script:HiveNamePattern) {
                [void]$list.Add($c)
                foreach ($s in 'LOG', 'LOG1', 'LOG2') { $k = "$($c.Name).$s"; if ($ch.ContainsKey($k)) { [void]$list.Add($ch[$k]) } }
            }
        }
    }
    $list.ToArray()
}

function Copy-EztVeloFile([string]$Src, [string]$Dst) {
    # Returns $true when the file had to be rebuilt from its .idx ranges.
    $idx = "$Src.idx"
    if (-not (Test-Path -LiteralPath $idx)) {
        Copy-Item -LiteralPath $Src -Destination $Dst -Force
        # KAPE output is read-only; working copies must be writable (esentutl, log replay).
        $fi = New-Object IO.FileInfo -ArgumentList $Dst
        if ($fi.IsReadOnly) { $fi.IsReadOnly = $false }
        return $false
    }
    $ranges = @((Get-Content -LiteralPath $idx -Raw | ConvertFrom-Json).ranges)
    $total = [long]0; foreach ($r in $ranges) { $total += [long]$r.length }
    $in = [IO.File]::Open($Src, 'Open', 'Read', 'ReadWrite')
    $out = [IO.File]::Create($Dst)
    try {
        $out.SetLength($total)
        $buf = New-Object byte[] (1MB)
        foreach ($r in $ranges) {
            $left = [long]$r.file_length
            if ($left -le 0) { continue }   # sparse range: stays zero
            $in.Position = [long]$r.file_offset
            $out.Position = [long]$r.original_offset
            while ($left -gt 0) {
                $n = $in.Read($buf, 0, [int][Math]::Min([long]$buf.Length, $left))
                if ($n -le 0) { break }
                $out.Write($buf, 0, $n); $left -= $n
            }
        }
    } finally { $in.Dispose(); $out.Dispose() }
    try { [IO.File]::SetLastWriteTimeUtc($Dst, [IO.File]::GetLastWriteTimeUtc($Src)) } catch { }
    $true
}

function Get-EztSafeRel([string]$Rel) { (($Rel -split '\\') | ForEach-Object { Get-EztSafeSegment $_ }) -join '\' }

function Get-EztHivePath($Volume, $Node, [string]$HiveStage) {
    if ($HiveStage) { Join-Path $HiveStage (Get-EztSafeRel (Get-EztLogicalPath $Volume $Node)) } else { $Node.Path }
}

function Invoke-EztHiveStage($Evidence, $Volume, [string]$Dir, $State) {
    $marker = Join-Path $Dir '.eztriage-hives.json'
    if (Test-Path -LiteralPath $marker) {
        try {
            $m = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json
            if ($m.Complete -and $m.Evidence -eq $Evidence.Path) { Write-EztLog $State "Registry hives for $($Volume.Label): reusing repaired copies from an earlier run"; return }
        } catch { }
    }
    if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $files = @(Get-EztHiveFiles $Evidence $Volume)
    $rebuilt = 0
    foreach ($f in $files) {
        if ($State -and $State.Cancel) { throw 'Cancelled' }
        $dst = Join-Path $Dir (Get-EztSafeRel (Get-EztLogicalPath $Volume $f))
        [void][IO.Directory]::CreateDirectory((Split-Path $dst))
        if (Copy-EztVeloFile $f.Path $dst) { $rebuilt++ }
    }
    @{ Complete = $true; Evidence = $Evidence.Path; Files = $files.Count; Rebuilt = $rebuilt; Created = (Get-Date).ToString('o') } |
        ConvertTo-Json | Set-Content -LiteralPath $marker -Encoding UTF8
    Write-EztLog $State ("Registry hives for {0}: copied {1} files, {2} restored to full size from Velociraptor sparse uploads ({3:n1}s)" -f $Volume.Label, $files.Count, $rebuilt, $sw.Elapsed.TotalSeconds)
}

#endregion

#region SQLite staging
# WxTCmd and SQLECmd open databases with SQLite, which needs write access next to the
# file (WAL/-shm) and may checkpoint the WAL into the database. That fails on read-only
# KAPE output and would modify evidence elsewhere, so databases (plus -wal/-shm/-journal)
# under Users are copied to <case>\_work\sqlite and parsed from there.

function Test-EztSqliteFile([string]$Path) {
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $buf = New-Object byte[] 16
            if ($fs.Read($buf, 0, 16) -lt 16) { return $false }
            return ([Text.Encoding]::ASCII.GetString($buf, 0, 15) -eq 'SQLite format 3')
        } finally { $fs.Dispose() }
    } catch { return $false }
}

function Invoke-EztSqliteStage($Evidence, $Volume, [string]$Dir, $State) {
    $marker = Join-Path $Dir '.eztriage-sqlite.json'
    if (Test-Path -LiteralPath $marker) {
        try { $m = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json; if ($m.Complete -and $m.Evidence -eq $Evidence.Path) { Write-EztLog $State "SQLite databases for $($Volume.Label): reusing copies from an earlier run"; return } } catch { }
    }
    if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $count = 0; $bytes = [long]0
    $stack = New-Object Collections.Stack
    foreach ($u in @(Resolve-EztPath $Evidence $Volume 'Users')) { $stack.Push($u) }
    while ($stack.Count) {
        if ($State -and $State.Cancel) { throw 'Cancelled' }
        $n = $stack.Pop()
        $ch = Get-EztChildren $Evidence $n
        foreach ($c in @($ch.Values)) {
            if ($c.IsDir) { $stack.Push($c); continue }
            if ($c.Size -lt 512 -or $c.Name -match '\.(idx|wal|shm|journal|log\d?|tmp|dll|exe|lnk|pf|evtx)$' -or $c.Name -match '-(wal|shm|journal)$') { continue }
            if (-not (Test-EztSqliteFile $c.Path)) { continue }
            $rel = Get-EztSafeRel (Get-EztLogicalPath $Volume $c)
            $dst = Join-Path $Dir $rel
            [void][IO.Directory]::CreateDirectory((Split-Path $dst))
            [void](Copy-EztVeloFile $c.Path $dst)
            foreach ($sfx in '-wal', '-shm', '-journal') {
                $k = $c.Name + $sfx
                if ($ch.ContainsKey($k)) { [void](Copy-EztVeloFile $ch[$k].Path ($dst + $sfx)) }
            }
            $count++; $bytes += $c.Size
        }
    }
    @{ Complete = $true; Evidence = $Evidence.Path; Files = $count; Created = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content -LiteralPath $marker -Encoding UTF8
    Write-EztLog $State ("SQLite databases for {0}: copied {1} databases ({2:n0} MB) to a working folder so the evidence is not modified ({3:n1}s)" -f $Volume.Label, $count, ($bytes / 1MB), $sw.Elapsed.TotalSeconds)
}

#endregion

#region SRUM repair
# SRUDB.dat from a running machine is almost always "dirty". SrumECmd refuses it, so a
# copy is recovered (esentutl /r) or repaired (esentutl /p) under <case>\_work\srum and
# the clean database is parsed from a folder of its own (stale logs make ESE retry).

function Invoke-EztEsentutl([string]$Arguments, [string]$WorkDir) {
    $psi = New-Object Diagnostics.ProcessStartInfo -ArgumentList (Join-Path $env:SystemRoot 'System32\esentutl.exe'), $Arguments
    $psi.WorkingDirectory = $WorkDir; $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
    $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
    $p = [Diagnostics.Process]::Start($psi)
    $out = $p.StandardOutput.ReadToEndAsync(); $err = $p.StandardError.ReadToEndAsync()
    if (-not $p.WaitForExit(600000)) { try { $p.Kill() } catch { }; return [pscustomobject]@{ Exit = -1; Text = 'timed out' } }
    [pscustomobject]@{ Exit = $p.ExitCode; Text = $out.Result + $err.Result }
}

function Get-EztEseState([string]$Db) {
    $r = Invoke-EztEsentutl "/mh `"$Db`"" (Split-Path $Db)
    if ($r.Text -match 'State:\s*([^\r\n]+)') { return $Matches[1].Trim() }
    'Unknown'
}

function Invoke-EztSrumRepair($Evidence, $Volume, [string]$Dir, $State) {
    $db = Join-Path $Dir 'db\SRUDB.dat'
    $marker = Join-Path $Dir '.eztriage-srum.json'
    if ((Test-Path -LiteralPath $marker) -and (Test-Path -LiteralPath $db)) {
        try { $m = Get-Content -LiteralPath $marker -Raw | ConvertFrom-Json; if ($m.Evidence -eq $Evidence.Path) { Write-EztLog $State "SRUM: reusing the repaired copy from an earlier run ($($m.Result))"; return } } catch { }
    }
    $sru = Resolve-EztFirst $Evidence $Volume @('Windows\System32\sru')
    if (-not $sru) { return }
    if (Test-Path -LiteralPath $Dir) { Remove-Item -LiteralPath $Dir -Recurse -Force }
    [void](New-Item -ItemType Directory -Path (Join-Path $Dir 'db') -Force)
    foreach ($f in (Get-EztChildren $Evidence $sru).Values) {
        if ($f.IsDir -or $f.Name -like '*.idx') { continue }
        [void](Copy-EztVeloFile $f.Path (Join-Path $Dir $f.Name))
    }
    $work = Join-Path $Dir 'SRUDB.dat'
    $result = Get-EztEseState $work
    if ($result -notmatch 'Clean') {
        Write-EztLog $State "SRUM: database is '$result'. Recovering a copy with esentutl /r"
        [void](Invoke-EztEsentutl '/r sru /i /o' $Dir)
        $result = Get-EztEseState $work
        if ($result -notmatch 'Clean') {
            Write-EztLog $State 'SRUM: recovery not possible (logs incomplete). Repairing the copy with esentutl /p'
            [void](Invoke-EztEsentutl '/p SRUDB.dat /o' $Dir)
            $result = Get-EztEseState $work
            if ($result -match 'Clean') { $result = 'repaired' }
        } else { $result = 'recovered' }
    } else { $result = 'already clean' }
    Copy-Item -LiteralPath $work -Destination $db -Force
    @{ Evidence = $Evidence.Path; Result = $result; Created = (Get-Date).ToString('o') } | ConvertTo-Json | Set-Content -LiteralPath $marker -Encoding UTF8
    $lvl = if ($result -match 'Dirty|Unknown') { 'WARN' } else { 'INFO' }
    Write-EztLog $State "SRUM: database $result" $lvl
}

#endregion

function Test-EztVolumeRoot($Children) {
    if ($Children.ContainsKey('$MFT') -or $Children.ContainsKey('$Extend') -or $Children.ContainsKey('$Recycle.Bin')) { return $true }
    $w = $Children['Windows']; $u = $Children['Users']
    if ($w -and $w.IsDir) { return $true }
    if ($u -and $u.IsDir) { return $true }
    if ($Children.ContainsKey('Documents and Settings')) { return $true }
    $false
}

function Find-EztVolumes($Evidence) {
    # Breadth-first search for folders that look like the root of a Windows volume.
    # Several physical roots can map to one volume (Velociraptor keeps NTFS files apart).
    $vols = [ordered]@{}
    $queue = New-Object Collections.Queue
    $queue.Enqueue(@($Evidence.Root, 0))
    $visited = 0
    while ($queue.Count -gt 0 -and $visited -lt 4000) {
        $item = $queue.Dequeue(); $node = $item[0]; $depth = $item[1]; $visited++
        $ch = Get-EztChildren $Evidence $node
        if (Test-EztVolumeRoot $ch) {
            $key = Get-EztVolumeKey $Evidence $node
            if (-not $vols.Contains($key)) { $vols[$key] = [pscustomobject]@{ Key = $key; Label = $key; Roots = New-Object Collections.ArrayList } }
            [void]$vols[$key].Roots.Add($node)
            continue
        }
        if ($depth -ge 6) { continue }
        foreach ($c in $ch.Values) {
            # Skip EZ Triage case folders (they can sit on the evidence drive): their staged
            # copies (_work, Evidence) would show up as extra volumes.
            if ($c.IsDir -and $c.Name -notin 'results', 'System Volume Information', '$RECYCLE.BIN' -and $c.Name -notlike '*_EZTriage') { $queue.Enqueue(@($c, $depth + 1)) }
        }
    }
    foreach ($v in $vols.Values) { if ($v.Key -match '^[A-Z]$') { $v.Label = "$($v.Key):" } }
    @($vols.Values)
}

function Get-EztVolumeKey($Evidence, $Node) {
    $name = $Node.Name
    if ($Node -eq $Evidence.Root) {
        if ($Node.Path -match '^([A-Za-z]):\\?$') { return $Matches[1].ToUpperInvariant() }
        $name = Split-Path $Node.Path -Leaf
    }
    if ($name -match '(?:^|\\|^\\\\[.?]\\)([A-Za-z])(?::)?\\?$') { return $Matches[1].ToUpperInvariant() }
    if ($name -match 'HarddiskVolumeShadowCopy(\d+)') { return "VSS$($Matches[1])" }
    if ($name) { return $name }
    'Volume'
}

function Resolve-EztPath($Evidence, $Volume, [string]$Logical) {
    # Returns every node matching a logical path ("Users\*\NTUSER.DAT") across the volume's roots.
    $segs = @($Logical -split '\\' | Where-Object { $_ -ne '' })
    $current = New-Object Collections.ArrayList
    foreach ($r in $Volume.Roots) { [void]$current.Add($r) }
    foreach ($s in $segs) {
        $next = New-Object Collections.ArrayList
        $wild = $s.Contains('*') -or $s.Contains('?')
        foreach ($n in $current) {
            if (-not $n.IsDir) { continue }
            $ch = Get-EztChildren $Evidence $n
            if ($wild) { foreach ($c in $ch.Values) { if ($c.Name -like $s) { [void]$next.Add($c) } } }
            elseif ($ch.ContainsKey($s)) { [void]$next.Add($ch[$s]) }
        }
        $current = $next
        if ($current.Count -eq 0) { break }
    }
    $current.ToArray()   # callers wrap in @() for a stable array
}

function Get-EztLogicalPath($Volume, $Node) {
    # "Users\alice\NTUSER.DAT" for a node, relative to whichever volume root holds it.
    foreach ($r in $Volume.Roots) {
        if ($r.Rel -eq '') { return $Node.Rel }
        if ($Node.Rel.StartsWith($r.Rel + '\', [StringComparison]::OrdinalIgnoreCase)) { return $Node.Rel.Substring($r.Rel.Length + 1) }
    }
    $Node.Name
}

function Resolve-EztFirst($Evidence, $Volume, [string[]]$Candidates) {
    foreach ($c in $Candidates) {
        $r = @(Resolve-EztPath $Evidence $Volume $c)
        if ($r.Count) { return $r[0] }
    }
    $null
}

#endregion

#region Planning

function Format-EztArg([string]$Value) {
    # Quotes one argument the way CommandLineToArgvW expects (trailing backslashes doubled).
    if ($Value -eq '') { return '""' }
    if ($Value -notmatch '[\s"]' -and -not $Value.EndsWith('\')) { return $Value }
    $sb = New-Object Text.StringBuilder
    [void]$sb.Append('"')
    $bs = 0
    foreach ($ch in $Value.ToCharArray()) {
        if ($ch -eq '\') { $bs++; continue }
        if ($ch -eq '"') { [void]$sb.Append('\', 2 * $bs + 1); $bs = 0; [void]$sb.Append('"'); continue }
        if ($bs) { [void]$sb.Append('\', $bs); $bs = 0 }
        [void]$sb.Append($ch)
    }
    if ($bs) { [void]$sb.Append('\', 2 * $bs) }
    [void]$sb.Append('"')
    $sb.ToString()
}

function Join-EztArgs([object[]]$Parts) { ($Parts | ForEach-Object { Format-EztArg ([string]$_) }) -join ' ' }

function New-EztJob {
    param($Tool, [string]$Key, [string]$Label, [object[]]$ArgList, [string]$SubDir = '', [string]$LogName, [long]$Weight = 0, $Stage = $null, [string]$Inputs = '')
    # Tools sharing a Lock never run at the same time (WxTCmd and SQLECmd both unpack
    # SQLite.Interop.dll into the tools folder and crash if they collide).
    $lock = if ($Tool.Id -in 'WxTCmd', 'SQLECmd') { 'sqlite' } else { '' }
    [pscustomobject]@{
        ToolId = $Tool.Id; Key = $Key; Label = $Label; Heavy = $Tool.Heavy; Lock = $lock
        ArgList = $ArgList; SubDir = $SubDir; LogName = $LogName; Weight = $Weight; Stage = $Stage; Inputs = $Inputs
        OutDir = ''; Exe = ''; Arguments = ''; Signature = ''; Requires = @(); Status = 'Queued'; Detail = ''; Started = $null; Finished = $null; ExitCode = $null; Outputs = 0
    }
}

function Get-EztToolInputs {
    # Works out what each tool would read on one volume. Returns jobs (without output paths)
    # plus a short "found" summary used by the GUI before anything runs.
    param($Evidence, $Volume, $Tool, $Options, $ToolInfo, [bool]$MultiVolume, [string]$HiveStage = '', [string]$SrumStage = '', [string]$SqliteStage = '')
    $p = if ($MultiVolume) { "$($Volume.Key)_" } else { '' }
    $jobs = New-Object Collections.ArrayList
    $found = ''
    switch ($Tool.Id) {
        'MFTECmd' {
            $map = [ordered]@{
                MFT     = @('$MFT')
                J       = @('$Extend\$UsnJrnl:$J', '$Extend\$J', '$Extend\$UsnJrnl_$J', '$J')
                LogFile = @('$LogFile')
                Boot    = @('$Boot')
                SDS     = @('$Secure:$SDS', '$Secure_$SDS', '$SDS')
            }
            $mft = Resolve-EztFirst $Evidence $Volume $map.MFT
            $have = @()
            foreach ($k in $map.Keys) {
                $n = Resolve-EztFirst $Evidence $Volume $map[$k]
                if (-not $n) { continue }
                $have += $k
                if ($Options.MftFiles -notcontains $k) { continue }
                $a = @('-f', $n.Path)
                if ($k -eq 'J' -and $mft) { $a += @('-m', $mft.Path) }
                if ($k -eq 'MFT') { if ($Options.MftAllTimestamps) { $a += '--at' }; if ($Options.MftRecoverSlack) { $a += '--rs' } }
                $a += @('--csv', '{OUT}', '--csvf', "$p$k.csv")
                [void]$jobs.Add((New-EztJob $Tool "MFTECmd:$($Volume.Key):$k" "MFTECmd $k" $a -LogName "MFTECmd_$p$k.log" -Weight $n.Size -Inputs $n.Path))
            }
            $found = if ($have) { ($have | ForEach-Object { '$' + $_ }) -join ' ' } else { '' }
        }
        'RBCmd' {
            $n = Resolve-EztFirst $Evidence $Volume @('$Recycle.Bin', 'RECYCLER')
            if ($n) {
                $count = @((Get-EztChildren $Evidence $n).Values).Count
                [void]$jobs.Add((New-EztJob $Tool "RBCmd:$($Volume.Key)" 'RBCmd' @('-d', $n.Path, '-q', '--csv', '{OUT}', '--csvf', "${p}RBCmd_Output.csv") -LogName "RBCmd$p.log" -Inputs $n.Path))
                $found = "$count SIDs"
            }
        }
        'PECmd' {
            $n = Resolve-EztFirst $Evidence $Volume @('Windows\Prefetch')
            if ($n) {
                $count = @((Get-EztChildren $Evidence $n).Values | Where-Object { $_.Name -like '*.pf' }).Count
                if ($count) {
                    [void]$jobs.Add((New-EztJob $Tool "PECmd:$($Volume.Key)" 'PECmd' @('-d', $n.Path, '-q', '--csv', '{OUT}', '--csvf', "${p}PECmd_Output.csv") -LogName "PECmd$p.log" -Inputs $n.Path))
                    $found = "$count files"
                }
            }
        }
        'AmcacheParser' {
            $n = Resolve-EztFirst $Evidence $Volume @('Windows\AppCompat\Programs\Amcache.hve')
            if ($n) {
                [void]$jobs.Add((New-EztJob $Tool "AmcacheParser:$($Volume.Key)" 'AmcacheParser' @('-f', (Get-EztHivePath $Volume $n $HiveStage), '-i', '--csv', '{OUT}', '--csvf', "${p}Amcache.csv") -LogName "AmcacheParser$p.log" -Inputs $n.Path))
                $found = 'found'
            }
        }
        'AppCompatCacheParser' {
            $n = Resolve-EztFirst $Evidence $Volume @('Windows\System32\config\SYSTEM')
            if ($n) {
                [void]$jobs.Add((New-EztJob $Tool "AppCompatCacheParser:$($Volume.Key)" 'AppCompatCacheParser' @('-f', (Get-EztHivePath $Volume $n $HiveStage), '--csv', '{OUT}', '--csvf', "${p}AppCompatCache.csv") -LogName "AppCompatCacheParser$p.log" -Inputs $n.Path))
                $found = 'SYSTEM hive'
            }
        }
        'EvtxECmd' {
            $logsDir = Resolve-EztFirst $Evidence $Volume @('Windows\System32\winevt\Logs', 'Windows\System32\winevt\logs')
            if ($logsDir) {
                $all = @((Get-EztChildren $Evidence $logsDir).Values | Where-Object { $_.Name -like '*.evtx' })
                $ids = switch ($Options.EvtxIdMode) { 'FOR508' { Get-EztFor508Ids } 'WebServer' { Get-EztWebIds } 'Custom' { ConvertTo-EztIdList $Options.EvtxCustomIds } default { '' } }
                $a = @('-d', '{SRC}', '--csv', '{OUT}', '--csvf', "${p}EvtxECmd_Output.csv")
                if ($ids) { $a += @('--inc', $ids) }
                if ($Options.EvtxRecover) { $a += '--rr' }
                if ($Options.EvtxMode -eq 'All') {
                    $a[1] = $logsDir.Path
                    $w = [long]0; foreach ($x in $all) { $w += $x.Size }
                    [void]$jobs.Add((New-EztJob $Tool "EvtxECmd:$($Volume.Key)" 'EvtxECmd' $a -LogName "EvtxECmd$p.log" -Weight $w -Inputs $logsDir.Path))
                    $found = "$($all.Count) logs"
                } else {
                    $want = @($Options.EvtxLogs)
                    if ($Options.EvtxMode -eq 'Key') { $want = @($want + @(Get-EztEvtxKeyLogs $Options.EvtxIdMode) | Select-Object -Unique) }
                    $pick = @($all | Where-Object { $want -contains $_.Name })
                    if ($pick.Count) {
                        $w = [long]0; foreach ($x in $pick) { $w += $x.Size }
                        $stage = @($pick | ForEach-Object { @{ From = $_.Path; Name = $_.Name } })
                        [void]$jobs.Add((New-EztJob $Tool "EvtxECmd:$($Volume.Key)" 'EvtxECmd' $a -LogName "EvtxECmd$p.log" -Weight $w -Stage $stage -Inputs "$($pick.Count) selected logs"))
                    }
                    $found = "$($pick.Count) of $($want.Count) logs"
                }
            }
        }
        'RECmd' {
            # Only roots that hold hives (Velociraptor also keeps near-empty "\\.\C:" roots).
            $roots = @($Volume.Roots | Where-Object {
                    $one = [pscustomobject]@{ Roots = @($_) }
                    @(Resolve-EztPath $Evidence $one 'Windows\System32\config\SYSTEM').Count -or @(Resolve-EztPath $Evidence $one 'Users\*\NTUSER.DAT').Count
                })
            $batchDir = if ($ToolInfo -and $ToolInfo.Tools['RECmd']) { Join-Path (Split-Path $ToolInfo.Tools['RECmd']) 'BatchExamples' } else { 'BatchExamples' }
            $batch = if ([IO.Path]::IsPathRooted($Options.RecmdBatch)) { $Options.RecmdBatch } else { Join-Path $batchDir $Options.RecmdBatch }
            $bname = 'RECmd_' + [IO.Path]::GetFileNameWithoutExtension($batch)   # RECmd_DFIRBatch.csv: says which batch file made it
            if ($HiveStage -and $roots.Count) {
                [void]$jobs.Add((New-EztJob $Tool "RECmd:$($Volume.Key)" 'RECmd' @('-d', $HiveStage, '--bn', $batch, '--csv', '{OUT}', '--csvf', "$p$bname.csv") -LogName "RECmd$p.log" -Inputs $HiveStage))
            } else {
                $i = 0
                foreach ($r in $roots) {
                    $i++; $sfx = if ($roots.Count -gt 1) { "_$i" } else { '' }
                    [void]$jobs.Add((New-EztJob $Tool "RECmd:$($Volume.Key)$sfx" 'RECmd' @('-d', $r.Path, '--bn', $batch, '--csv', '{OUT}', '--csvf', "$p${bname}$sfx.csv") -LogName "RECmd$p$sfx.log" -Inputs $r.Path))
                }
            }
            $hives = @(Resolve-EztPath $Evidence $Volume 'Windows\System32\config\SYSTEM').Count + @(Resolve-EztPath $Evidence $Volume 'Windows\System32\config\SOFTWARE').Count + @(Resolve-EztPath $Evidence $Volume 'Users\*\NTUSER.DAT').Count
            if ($roots.Count) { $found = "$hives main hives" }
        }
        'SBECmd' {
            $n = Resolve-EztFirst $Evidence $Volume @('Users', 'Documents and Settings')
            if ($n) {
                $u = @(Resolve-EztPath $Evidence $Volume 'Users\*\NTUSER.DAT').Count
                [void]$jobs.Add((New-EztJob $Tool "SBECmd:$($Volume.Key)" 'SBECmd' @('-d', (Get-EztHivePath $Volume $n $HiveStage), '--csv', '{OUT}', '--csvf', "${p}SBECmd_Output.csv") -LogName "SBECmd$p.log" -Inputs $n.Path))
                $found = "$u users"
            }
        }
        'LECmd' {
            $roots = @($Volume.Roots | Where-Object { $c = Get-EztChildren $Evidence $_; $c.ContainsKey('Users') -or $c.ContainsKey('ProgramData') -or $c.ContainsKey('Documents and Settings') })
            $i = 0
            foreach ($r in $roots) {
                $i++; $sfx = if ($roots.Count -gt 1) { "_$i" } else { '' }
                [void]$jobs.Add((New-EztJob $Tool "LECmd:$($Volume.Key)$sfx" 'LECmd' @('-d', $r.Path, '-q', '--csv', '{OUT}', '--csvf', "${p}LECmd_Output$sfx.csv") -LogName "LECmd$p$sfx.log" -Inputs $r.Path))
            }
            # KAPE moves files with over-long paths to <tdest>\LongFileNames (original path in *_OriginalPathInfo.txt).
            $top = Get-EztChildren $Evidence $Evidence.Root
            if ($Evidence.Type -eq 'KAPE' -and $top.ContainsKey('LongFileNames') -and $Volume -eq $Evidence.Volumes[0]) {
                $lfn = $top['LongFileNames']
                if (@((Get-EztChildren $Evidence $lfn).Values | Where-Object { $_.Name -like '*.lnk' }).Count) {
                    [void]$jobs.Add((New-EztJob $Tool 'LECmd:LongFileNames' 'LECmd LongFileNames' @('-d', $lfn.Path, '-q', '--csv', '{OUT}', '--csvf', 'LECmd_LongFileNames.csv') -LogName 'LECmd_LongFileNames.log' -Inputs $lfn.Path))
                }
            }
            $recent = @(Resolve-EztPath $Evidence $Volume 'Users\*\AppData\Roaming\Microsoft\Windows\Recent').Count
            if ($roots.Count) { $found = "$recent users with Recent" }
        }
        'JLECmd' {
            $n = Resolve-EztFirst $Evidence $Volume @('Users')
            $ad = @(Resolve-EztPath $Evidence $Volume 'Users\*\AppData\Roaming\Microsoft\Windows\Recent\AutomaticDestinations') + @(Resolve-EztPath $Evidence $Volume 'Users\*\AppData\Roaming\Microsoft\Windows\Recent\CustomDestinations')
            if ($n -and $ad.Count) {
                [void]$jobs.Add((New-EztJob $Tool "JLECmd:$($Volume.Key)" 'JLECmd' @('-d', $n.Path, '-q', '--csv', '{OUT}', '--csvf', "${p}JLECmd_Output.csv") -LogName "JLECmd$p.log" -Inputs $n.Path))
                $cnt = 0; foreach ($d in $ad) { $cnt += @((Get-EztChildren $Evidence $d).Values).Count }
                $found = "$cnt files"
            }
        }
        'SrumECmd' {
            $n = Resolve-EztFirst $Evidence $Volume @('Windows\System32\sru\SRUDB.dat')
            if ($n) {
                $a = @('-f', $(if ($SrumStage) { Join-Path $SrumStage 'db\SRUDB.dat' } else { $n.Path }))
                $sw = Resolve-EztFirst $Evidence $Volume @('Windows\System32\config\SOFTWARE')
                if ($sw) { $a += @('-r', (Get-EztHivePath $Volume $sw $HiveStage)) }
                $a += @('--csv', '{OUT}')
                [void]$jobs.Add((New-EztJob $Tool "SrumECmd:$($Volume.Key)" 'SrumECmd' $a -SubDir $(if ($MultiVolume) { $Volume.Key } else { '' }) -LogName "SrumECmd$p.log" -Weight $n.Size -Inputs $n.Path))
                $found = 'SRUDB.dat'
            }
        }
        'WxTCmd' {
            $dbs = @(Resolve-EztPath $Evidence $Volume 'Users\*\AppData\Local\ConnectedDevicesPlatform\*\ActivitiesCache.db')
            foreach ($db in $dbs) {
                $parts = $db.Path -split '\\'
                $user = '?'; for ($i = 0; $i -lt $parts.Count - 1; $i++) { if ($parts[$i] -eq 'Users') { $user = $parts[$i + 1] } }
                $acct = Split-Path (Split-Path $db.Path) -Leaf
                $sub = Get-EztSafeSegment "$p${user}_$acct"
                $src = if ($SqliteStage) { Join-Path $SqliteStage (Get-EztSafeRel (Get-EztLogicalPath $Volume $db)) } else { $db.Path }
                [void]$jobs.Add((New-EztJob $Tool "WxTCmd:$($Volume.Key):$user/$acct" "WxTCmd $user" @('-f', $src, '--csv', '{OUT}') -SubDir $sub -LogName "WxTCmd_$sub.log" -Inputs $db.Path))
            }
            if ($dbs.Count) { $found = "$($dbs.Count) databases" }
        }
        'SQLECmd' {
            $n = Resolve-EztFirst $Evidence $Volume @('Users')
            if ($n) {
                $src = if ($SqliteStage) { Join-Path $SqliteStage 'Users' } else { $n.Path }
                [void]$jobs.Add((New-EztJob $Tool "SQLECmd:$($Volume.Key)" 'SQLECmd' @('-d', $src, '--csv', '{OUT}') -SubDir $(if ($MultiVolume) { $Volume.Key } else { '' }) -LogName "SQLECmd$p.log" -Inputs $n.Path))
                $found = 'Users folder'
            }
        }
        'RecentFileCacheParser' {
            $n = Resolve-EztFirst $Evidence $Volume @('Windows\AppCompat\Programs\RecentFileCache.bcf')
            if ($n) {
                [void]$jobs.Add((New-EztJob $Tool "RecentFileCacheParser:$($Volume.Key)" 'RecentFileCacheParser' @('-f', $n.Path, '-q', '--csv', '{OUT}', '--csvf', "${p}RecentFileCache.csv") -LogName "RecentFileCacheParser$p.log" -Inputs $n.Path))
                $found = 'found'
            }
        }
        'SumECmd' {
            $n = Resolve-EztFirst $Evidence $Volume @('Windows\System32\LogFiles\Sum')
            if ($n) {
                [void]$jobs.Add((New-EztJob $Tool "SumECmd:$($Volume.Key)" 'SumECmd' @('-d', $n.Path, '--csv', '{OUT}') -SubDir $(if ($MultiVolume) { $Volume.Key } else { '' }) -LogName "SumECmd$p.log" -Inputs $n.Path))
                $found = 'found'
            }
        }
    }
    [pscustomobject]@{ Jobs = @($jobs); Found = $found }
}

function Get-EztAvailability {
    # Per tool: what was found in the evidence (for the tool list before running).
    param($Evidence, $Options, $ToolInfo)
    $res = @{}
    $multi = $Evidence.Volumes.Count -gt 1
    foreach ($t in Get-EztCatalog) {
        $f = @()
        foreach ($v in $Evidence.Volumes) {
            $r = Get-EztToolInputs -Evidence $Evidence -Volume $v -Tool $t -Options $Options -ToolInfo $ToolInfo -MultiVolume $multi
            if ($r.Found) { $f += $(if ($multi) { "$($v.Label) $($r.Found)" } else { $r.Found }) }
        }
        $res[$t.Id] = ($f -join '; ')
    }
    $res
}

function Get-EztMarkerPath([string]$Dir) { Join-Path $Dir '_eztriage.json' }

function Read-EztMarker([string]$Dir) {
    $m = Get-EztMarkerPath $Dir
    if (-not (Test-Path -LiteralPath $m)) { return $null }
    try { Get-Content -LiteralPath $m -Raw | ConvertFrom-Json } catch { $null }
}

function Get-EztJobSignature($Job) {
    # Arguments minus output paths: if these match, the earlier run did the same work.
    (@($Job.ArgList | Where-Object { $_ -ne '{OUT}' -and $_ -ne '{SRC}' }) -join '|') + '|stage:' + (@($Job.Stage | ForEach-Object { $_.Name }) -join ',')
}

function New-EztPlan {
    # Builds the full job list for the selected tools and spots earlier runs in the case folder.
    param(
        [Parameter(Mandatory)]$Evidence,
        [Parameter(Mandatory)][string]$CaseDir,
        [Parameter(Mandatory)][string[]]$ToolIds,
        [Parameter(Mandatory)]$ToolInfo,
        $Options = (Get-EztDefaultOptions)
    )
    $catalog = Get-EztCatalog
    $multi = $Evidence.Volumes.Count -gt 1
    $hiveTools = 'RECmd', 'SBECmd', 'AmcacheParser', 'AppCompatCacheParser', 'SrumECmd'
    $useStage = $Evidence.Decode -and @($ToolIds | Where-Object { $hiveTools -contains $_ }).Count
    $prep = @(); $lastPrep = @()   # the slow SQLite scan goes last so quick steps unblock tools sooner
    $stages = @{}; $srum = @{}; $sqlite = @{}
    foreach ($v in $Evidence.Volumes) {
        $stages[$v.Key] = ''; $srum[$v.Key] = ''; $sqlite[$v.Key] = ''
        if (($ToolIds -contains 'WxTCmd' -or $ToolIds -contains 'SQLECmd') -and @(Resolve-EztPath $Evidence $v 'Users').Count) {
            $sqlite[$v.Key] = Join-Path $CaseDir "_work\sqlite\$($v.Key)"
            $lastPrep += [pscustomobject]@{ Kind = 'SqliteStage'; Volume = $v; Dir = $sqlite[$v.Key] }
        }
        if ($useStage) {
            $stages[$v.Key] = Join-Path $CaseDir "_work\hives\$($v.Key)"
            $prep += [pscustomobject]@{ Kind = 'HiveStage'; Volume = $v; Dir = $stages[$v.Key] }
        }
        if ($ToolIds -contains 'SrumECmd' -and (Resolve-EztFirst $Evidence $v @('Windows\System32\sru\SRUDB.dat'))) {
            $srum[$v.Key] = Join-Path $CaseDir "_work\srum\$($v.Key)"
            $prep += [pscustomobject]@{ Kind = 'SrumRepair'; Volume = $v; Dir = $srum[$v.Key] }
        }
    }
    $prep += $lastPrep
    $tools = New-Object Collections.ArrayList
    foreach ($id in $ToolIds) {
        $t = $catalog | Where-Object Id -eq $id
        if (-not $t) { continue }
        $exe = $ToolInfo.Tools[$id]
        $jobs = @()
        foreach ($v in $Evidence.Volumes) {
            $hs = if ($hiveTools -contains $id) { $stages[$v.Key] } else { '' }
            $qs = if ($id -in 'WxTCmd', 'SQLECmd') { $sqlite[$v.Key] } else { '' }
            $vj = @((Get-EztToolInputs -Evidence $Evidence -Volume $v -Tool $t -Options $Options -ToolInfo $ToolInfo -MultiVolume $multi -HiveStage $hs -SrumStage $srum[$v.Key] -SqliteStage $qs).Jobs)
            # Jobs that read prepared copies wait for that preparation step only.
            $req = @()
            if ($hs) { $req += "HiveStage:$($v.Key)" }
            if ($qs) { $req += "SqliteStage:$($v.Key)" }
            if ($id -eq 'SrumECmd' -and $srum[$v.Key]) { $req += "SrumRepair:$($v.Key)" }
            foreach ($j in $vj) { $j.Requires = $req }
            $jobs += $vj
        }
        $dir = Join-Path (Join-Path $CaseDir $t.Category) $t.Id
        $marker = Read-EztMarker $dir
        $previous = @()
        foreach ($j in $jobs) {
            $j.Exe = $exe
            $j.Signature = Get-EztJobSignature $j
            if ($marker -and $marker.Jobs) {
                $old = $marker.Jobs | Where-Object { $_.Key -eq $j.Key -and $_.Status -in 'Done', 'Warnings' } | Select-Object -Last 1
                if ($old) { $previous += [pscustomobject]@{ Job = $j; Finished = $old.Finished; SameOptions = ($old.Signature -eq $j.Signature) } }
            }
        }
        [void]$tools.Add([pscustomobject]@{
                Tool = $t; Exe = $exe; Jobs = $jobs; Dir = $dir; Previous = $previous
                Missing = (-not $exe); NoInput = ($jobs.Count -eq 0); Decision = 'Run'
            })
    }
    [pscustomobject]@{
        Evidence = $Evidence; CaseDir = $CaseDir; Options = $Options; ToolInfo = $ToolInfo; Tools = @($tools); Prep = $prep
        Conflicts = @($tools | Where-Object { $_.Previous.Count -gt 0 })
    }
}

function Set-EztConflictPolicy {
    # Skip: leave earlier output alone and skip those jobs.
    # NewFolder: run the whole tool again into <Tool>_run2 (run3, ...).
    # Overwrite: clear the tool folder and run everything again.
    param($Plan, [ValidateSet('Skip', 'NewFolder', 'Overwrite')][string]$Policy, [string[]]$ToolIds)
    foreach ($tp in $Plan.Conflicts) {
        if ($ToolIds -and $ToolIds -notcontains $tp.Tool.Id) { continue }
        $tp.Decision = $Policy
    }
}

function Get-EztNextRunDir([string]$Dir) {
    $n = 2
    while (Test-Path -LiteralPath "${Dir}_run$n") { $n++ }
    "${Dir}_run$n"
}

#endregion

#region Execution

function Write-EztLog {
    param($State, [string]$Message, [string]$Level = 'INFO')
    $line = '{0}  {1,-5} {2}' -f (Get-Date).ToString('HH:mm:ss'), $Level, $Message
    if ($State) {
        $State.LogQueue.Enqueue($line)
        if ($State.LogWriter) { try { $State.LogWriter.WriteLine($line) } catch { } }
    } else { Write-Host $line }
}

function New-EztState {
    [hashtable]::Synchronized(@{
            Cancel = $false; Done = $false; Running = $false; Phase = 'Idle'; ExtractPercent = 0; HashPercent = 0; EvidenceSha256 = ''
            LogQueue = New-Object 'System.Collections.Concurrent.ConcurrentQueue[string]'
            Jobs = @(); Total = 0; Completed = 0; Summary = ''; LogWriter = $null; CaseLog = ''; RunFile = ''
            Error = $null
        })
}

function Start-EztProcess($Job) {
    $psi = New-Object Diagnostics.ProcessStartInfo
    $psi.FileName = $Job.Exe
    $psi.Arguments = $Job.Arguments
    $psi.WorkingDirectory = Split-Path $Job.Exe
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true          # EZ Tools need a console; a hidden one is enough
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
    [Diagnostics.Process]::Start($psi)
}

function Read-EztPending($Run) {
    # Drains whatever output lines are ready without blocking (ReadLineAsync + polling).
    foreach ($k in 'Out', 'Err') {
        $taskName = "${k}Task"; $reader = $Run["${k}Reader"]
        while ($true) {
            if ($null -eq $Run[$taskName]) {
                if ($Run["${k}Eof"]) { break }
                $Run[$taskName] = $reader.ReadLineAsync()
            }
            $t = $Run[$taskName]
            if (-not $t.IsCompleted) { break }
            $line = $null
            try { $line = $t.Result } catch { $line = $null }
            $Run[$taskName] = $null
            if ($null -eq $line) { $Run["${k}Eof"] = $true; break }
            $Run.Writer.WriteLine($line)
            if ($line -match 'Unhandled exception') { $Run.Fatal = $true }
            if ($line -match '(?i)\b(error|exception)\b' -and $line -notmatch '(?i)\b0 errors?\b') { $Run.Errors++; if ($Run.ErrorSample.Count -lt 3) { [void]$Run.ErrorSample.Add($line.Trim()) } }
            if ($line -match '(?i)(not found|no files found|nothing to process|found 0 )' -and $line -notmatch '(?i)administrator privileges') { $Run.NothingHint = $line.Trim() }
            if (-not $Run.FailHint -and $line -match '^(There was an error|Error processing file|Unhandled exception)') { $Run.FailHint = $line.Trim() }
        }
    }
}

function Invoke-EztPlan {
    param(
        [Parameter(Mandatory)]$Plan,
        $State = (New-EztState),
        [int]$LightSlots = 3
    )
    $State.Running = $true; $State.Done = $false; $State.Cancel = $false
    $State.CaseDir = $Plan.CaseDir
    $prepRunner = $null; $prepHandle = $null; $preps = @()
    $ev = $Plan.Evidence
    [void](New-Item -ItemType Directory -Path $Plan.CaseDir -Force)
    $State.CaseLog = Join-Path $Plan.CaseDir 'EZTriage.log'
    $sw0 = New-Object IO.StreamWriter -ArgumentList $State.CaseLog, $true, ([Text.Encoding]::UTF8)
    $sw0.AutoFlush = $true
    $State.LogWriter = [IO.TextWriter]::Synchronized($sw0)   # written from two threads
    $runStart = Get-Date
    try {
        Write-EztLog $State "=== EZ Triage $script:EngineVersion run started ==="
        Write-EztLog $State "Evidence: $($ev.Path) [$($ev.Description)]"
        Write-EztLog $State "Case folder: $($Plan.CaseDir)"

        # Fingerprint the collection so the run record proves which evidence was processed.
        # Folders and drives are not hashed here (hash them when you acquire them).
        if ($ev.ZipPath) {
            $State.Phase = 'Hashing'
            Write-EztLog $State 'Hashing the evidence ZIP (SHA-256)'
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $State.EvidenceSha256 = Get-EztSha256 -Path $ev.ZipPath -State $State
            Write-EztLog $State ("Evidence SHA-256: {0} ({1:n1}s)" -f $State.EvidenceSha256, $sw.Elapsed.TotalSeconds)
        }

        if ($ev.IsZip -and -not $ev.Extracted) {
            $State.Phase = 'Extracting'
            Write-EztLog $State "Extracting ZIP once to $($ev.ExtractDir) (reused by later runs)"
            $sw = [Diagnostics.Stopwatch]::StartNew()
            Expand-EztZip -Evidence $ev -State $State
            $ev.Extracted = $true
            Write-EztLog $State ("Extraction finished in {0:n0} s" -f $sw.Elapsed.TotalSeconds)
        }
        # Preparation (hive repair, SRUM repair) runs on its own thread while tools that
        # do not need it are already working.
        $State.PrepDone = [hashtable]::Synchronized(@{})
        $preps = @($Plan.Prep | Where-Object { $_ })
        if ($preps.Count) {
            $prepRunner = [powershell]::Create()
            [void]$prepRunner.AddScript({
                    param($ModuleFile, $Evidence, $Preps, $State)
                    Import-Module $ModuleFile
                    foreach ($pp in $Preps) {
                        $key = "$($pp.Kind):$($pp.Volume.Key)"
                        try {
                            if ($pp.Kind -eq 'HiveStage') { Invoke-EztHiveStage -Evidence $Evidence -Volume $pp.Volume -Dir $pp.Dir -State $State }
                            if ($pp.Kind -eq 'SrumRepair') { Invoke-EztSrumRepair -Evidence $Evidence -Volume $pp.Volume -Dir $pp.Dir -State $State }
                            if ($pp.Kind -eq 'SqliteStage') { Invoke-EztSqliteStage -Evidence $Evidence -Volume $pp.Volume -Dir $pp.Dir -State $State }
                        } catch { Write-EztLog $State "$($pp.Kind) failed: $($_.Exception.Message)" 'WARN' }
                        $State.PrepDone[$key] = $true
                    }
                }.ToString()).AddArgument($script:ModuleFile).AddArgument($ev).AddArgument($preps).AddArgument($State)
            $prepHandle = $prepRunner.BeginInvoke()
        }

        # Resolve folders and decisions into concrete jobs.
        $jobs = New-Object Collections.ArrayList
        foreach ($tp in $Plan.Tools) {
            if ($tp.Missing) { Write-EztLog $State "$($tp.Tool.Id): not installed in the EZ Tools folder. Skipped." 'WARN'; continue }
            if ($tp.NoInput) { Write-EztLog $State "$($tp.Tool.Id): no input found in the evidence. Nothing to do."; continue }
            $dir = $tp.Dir
            $skipKeys = @()
            switch ($tp.Decision) {
                'Skip' { $skipKeys = @($tp.Previous | ForEach-Object { $_.Job.Key }) }
                'NewFolder' { $dir = Get-EztNextRunDir $tp.Dir }
                'Overwrite' { if (Test-Path -LiteralPath $tp.Dir) { Remove-Item -LiteralPath $tp.Dir -Recurse -Force } }
            }
            $tp | Add-Member -NotePropertyName RunDir -NotePropertyValue $dir -Force
            foreach ($j in $tp.Jobs) {
                if ($skipKeys -contains $j.Key) {
                    $j.Status = 'Skipped'; $j.Detail = 'already processed'
                    Write-EztLog $State "$($j.Label): output from an earlier run exists. Skipped."
                    continue
                }
                $j.OutDir = if ($j.SubDir) { Join-Path $dir $j.SubDir } else { $dir }
                [void]$jobs.Add($j)
            }
        }
        $State.Jobs = @($Plan.Tools | ForEach-Object { $_.Jobs })
        $State.Total = $jobs.Count; $State.Completed = 0
        $State.Phase = 'Running'

        $heavyQ = New-Object Collections.ArrayList
        foreach ($j in ($jobs | Where-Object Heavy | Sort-Object Weight -Descending)) { [void]$heavyQ.Add($j) }
        $lightQ = New-Object Collections.ArrayList
        foreach ($j in ($jobs | Where-Object { -not $_.Heavy })) { [void]$lightQ.Add($j) }
        $running = New-Object Collections.ArrayList

        while (($heavyQ.Count + $lightQ.Count + $running.Count) -gt 0) {
            if ($State.Cancel) {
                foreach ($r in $running) { try { $r.Process.Kill() } catch { }; $r.Job.Status = 'Cancelled'; Complete-EztRun $State $r $true }
                $running.Clear()
                foreach ($q in $heavyQ, $lightQ) { foreach ($j in $q) { $j.Status = 'Cancelled' }; $q.Clear() }
                Write-EztLog $State 'Run cancelled.' 'WARN'
                break
            }
            foreach ($r in @($running)) {
                Read-EztPending $r
                if ($r.Process.HasExited -and $r.OutEof -and $r.ErrEof) {
                    Complete-EztRun $State $r $false
                    [void]$running.Remove($r)
                    $State.Completed++
                }
            }
            $heavyRunning = @($running | Where-Object { $_.Job.Heavy }).Count
            $lightRunning = $running.Count - $heavyRunning
            if ($heavyRunning -eq 0 -and $heavyQ.Count) {
                $next = Get-EztNextJob $heavyQ $running $State
                if ($next) { $r = Start-EztJob $State $next; if ($r) { [void]$running.Add($r) } else { $State.Completed++ } }
            }
            # When no heavy work is left, light tools get the spare slot.
            $slots = $LightSlots; if ($heavyQ.Count -eq 0 -and $heavyRunning -eq 0) { $slots = $LightSlots + 1 }
            while ($lightRunning -lt $slots -and $lightQ.Count) {
                $next = Get-EztNextJob $lightQ $running $State
                if (-not $next) { break }
                $r = Start-EztJob $State $next; if ($r) { [void]$running.Add($r); $lightRunning++ } else { $State.Completed++ }
            }
            # Safety net: if preparation died without flagging, report it and do not wait forever.
            if ($prepHandle -and $prepHandle.IsCompleted -and -not $State.PrepReported) {
                $State.PrepReported = $true
                foreach ($e in $prepRunner.Streams.Error) { Write-EztLog $State "Preparation error: $e" 'ERROR' }
                try { [void]$prepRunner.EndInvoke($prepHandle) } catch { Write-EztLog $State "Preparation stopped: $($_.Exception.InnerException.Message)" 'ERROR' }
                foreach ($pp in $preps) { $State.PrepDone["$($pp.Kind):$($pp.Volume.Key)"] = $true }
            }
            Start-Sleep -Milliseconds 100
        }
        if ($prepHandle) { while (-not $prepHandle.IsCompleted) { Start-Sleep -Milliseconds 100 } }

        # Per-tool markers make reruns smart; the run file is the audit trail.
        foreach ($tp in $Plan.Tools) {
            if (-not $tp.PSObject.Properties['RunDir']) { continue }
            $ran = @($tp.Jobs | Where-Object { $_.Status -notin 'Queued', 'Skipped' })
            if (-not $ran.Count -or -not (Test-Path -LiteralPath $tp.RunDir)) { continue }
            $old = Read-EztMarker $tp.RunDir
            $list = New-Object Collections.ArrayList
            if ($old -and $old.Jobs) { foreach ($o in $old.Jobs) { if ($ran.Key -notcontains $o.Key) { [void]$list.Add($o) } } }
            foreach ($j in $ran) {
                [void]$list.Add([pscustomobject]@{ Key = $j.Key; Status = $j.Status; Signature = $j.Signature; Finished = $(if ($j.Finished) { $j.Finished.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }); Command = "$($j.Exe) $($j.Arguments)" })
            }
            [pscustomobject]@{ Tool = $tp.Tool.Id; Version = $Plan.ToolInfo.Versions[$tp.Tool.Id]; Evidence = $ev.Path; Jobs = @($list) } |
                ConvertTo-Json -Depth 5 | Set-Content -LiteralPath (Get-EztMarkerPath $tp.RunDir) -Encoding UTF8
        }
    } catch {
        $State.Error = $_.Exception.Message
        Write-EztLog $State "Run stopped: $($_.Exception.Message)" 'ERROR'
    } finally {
        $all = @($Plan.Tools | ForEach-Object { $_.Jobs })
        $counts = $all | Group-Object Status | ForEach-Object { "$($_.Count) $(Get-EztStatusText $_.Name)" }
        $elapsed = (Get-Date) - $runStart
        $State.Summary = if ($State.Error) { 'Stopped after {0}: {1}' -f (Format-EztDuration $elapsed), $State.Error }
        else { 'Finished in {0}: {1}' -f (Format-EztDuration $elapsed), ($counts -join ', ') }
        Write-EztLog $State $State.Summary
        try { Save-EztRunRecord $Plan $runStart $all $State } catch { Write-EztLog $State "Could not write run record: $($_.Exception.Message)" 'WARN' }
        if ($prepRunner) {
            if ($prepHandle) { $deadline = (Get-Date).AddSeconds(30); while (-not $prepHandle.IsCompleted -and (Get-Date) -lt $deadline) { Start-Sleep -Milliseconds 100 } }
            try { $prepRunner.Stop() } catch { }; $prepRunner.Dispose()
        }
        if ($State.LogWriter) { $State.LogWriter.Dispose(); $State.LogWriter = $null }
        $State.Phase = 'Done'; $State.Running = $false; $State.Done = $true
    }
}

function Get-EztNextJob($List, $Running, $State) {
    # First queued job whose preparation is finished and that does not clash with a
    # running one (same tool or same lock).
    foreach ($j in $List) {
        $ready = $true
        foreach ($req in @($j.Requires)) { if ($req -and -not $State.PrepDone[$req]) { $ready = $false } }
        if (-not $ready) { continue }
        $clash = $false
        foreach ($r in $Running) {
            if ($r.Job.ToolId -eq $j.ToolId -or ($j.Lock -and $r.Job.Lock -eq $j.Lock)) { $clash = $true; break }
        }
        if (-not $clash) { $List.Remove($j); return $j }
    }
    $null
}

function Get-EztStatusText([string]$Status) {
    switch ($Status) {
        'Done' { 'done' } 'Warnings' { 'done with warnings' } 'NoOutput' { 'no output' } 'Failed' { 'failed' }
        'Skipped' { 'skipped' } 'Cancelled' { 'cancelled' } 'Running' { 'running' } 'Queued' { 'queued' } default { $Status }
    }
}

function Format-EztDuration([TimeSpan]$T) {
    if ($T.TotalHours -ge 1) { return '{0}h {1}m' -f [int][Math]::Floor($T.TotalHours), $T.Minutes }
    if ($T.TotalMinutes -ge 1) { return '{0}m {1}s' -f [int][Math]::Floor($T.TotalMinutes), $T.Seconds }
    '{0:n1}s' -f $T.TotalSeconds
}

function Start-EztJob($State, $Job) {
    try {
        [void](New-Item -ItemType Directory -Path $Job.OutDir -Force)
        $src = ''
        if ($Job.Stage) {
            # Copy only the chosen event logs to a staging folder, like Automate_EvtxECmd.ps1.
            $src = Join-Path (Join-Path $State.CaseDir '_staging') ($Job.Key -replace '[:\\/]', '_')
            if (Test-Path -LiteralPath $src) { Remove-Item -LiteralPath $src -Recurse -Force }
            [void](New-Item -ItemType Directory -Path $src -Force)
            foreach ($s in $Job.Stage) { Copy-Item -LiteralPath $s.From -Destination (Join-Path $src $s.Name) -Force }
            Add-Member -InputObject $Job -NotePropertyName StageDir -NotePropertyValue $src -Force
        }
        $resolved = foreach ($a in $Job.ArgList) { if ($a -eq '{OUT}') { $Job.OutDir } elseif ($a -eq '{SRC}') { $src } else { $a } }
        $Job.Arguments = Join-EztArgs @($resolved)
        $logPath = Join-Path $Job.OutDir $Job.LogName
        $writer = New-Object IO.StreamWriter -ArgumentList $logPath, $false, ([Text.Encoding]::UTF8)
        $writer.AutoFlush = $true
        $writer.WriteLine("# EZ Triage $script:EngineVersion  $((Get-Date).ToString('yyyy-MM-dd HH:mm:ss'))")
        $writer.WriteLine("# Command: `"$($Job.Exe)`" $($Job.Arguments)")
        $writer.WriteLine('')
        $Job.Started = Get-Date
        $Job.Status = 'Running'
        $p = Start-EztProcess $Job
        Write-EztLog $State "$($Job.Label): started$(if ($Job.Heavy) { ' (heavy)' })"
        @{
            Job = $Job; Process = $p; Writer = $writer; LogPath = $logPath
            OutReader = $p.StandardOutput; ErrReader = $p.StandardError; OutTask = $null; ErrTask = $null; OutEof = $false; ErrEof = $false
            Fatal = $false; Errors = 0; ErrorSample = New-Object Collections.ArrayList; NothingHint = ''; FailHint = ''
        }
    } catch {
        $Job.Status = 'Failed'; $Job.Detail = $_.Exception.Message; $Job.Finished = Get-Date
        Write-EztLog $State "$($Job.Label): could not start: $($_.Exception.Message)" 'ERROR'
        $null
    }
}

function Complete-EztRun($State, $Run, [bool]$Cancelled) {
    $j = $Run.Job
    $j.Finished = Get-Date
    try { $Run.Process.WaitForExit(2000) | Out-Null; $j.ExitCode = $Run.Process.ExitCode } catch { }
    # EZ Tools return 0 even when they fail, so judge by output files and log content.
    $outputs = @(Get-ChildItem -LiteralPath $j.OutDir -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object { $_.Extension -in '.csv', '.json', '.html', '.xml', '.txt' -and $_.LastWriteTime -ge $j.Started.AddSeconds(-2) -and $_.FullName -ne $Run.LogPath -and $_.FullName -notlike '*\_staging\*' })
    $j.Outputs = $outputs.Count
    $dur = Format-EztDuration ($j.Finished - $j.Started)
    if ($Cancelled) { $j.Status = 'Cancelled'; $j.Detail = 'cancelled' }
    elseif ($Run.Fatal) { $j.Status = 'Failed'; $j.Detail = 'tool crashed (see log)' }
    elseif ($outputs.Count -eq 0 -and $Run.FailHint) {
        $j.Status = 'Failed'
        $j.Detail = $Run.FailHint; if ($j.Detail.Length -gt 180) { $j.Detail = $j.Detail.Substring(0, 180) + '...' }
        if ($j.ToolId -eq 'AppCompatCacheParser' -and $j.Detail -match 'Index and count|out of bounds') {
            $j.Detail = 'the ShimCache value in this SYSTEM hive is incomplete, usually because the live hive was copied mid-write. Re-collect, or use a raw (KAPE) copy'
        }
    }
    elseif ($outputs.Count -eq 0) {
        $j.Status = 'NoOutput'
        $j.Detail = if ($Run.NothingHint) { $Run.NothingHint } else { 'no CSV written' }
    }
    elseif ($Run.Errors -gt 0) { $j.Status = 'Warnings'; $j.Detail = "$($Run.Errors) error lines" }
    else { $j.Status = 'Done'; $j.Detail = "$($outputs.Count) files" }
    $Run.Writer.WriteLine('')
    $Run.Writer.WriteLine("# Finished: $($j.Status) ($($j.Detail)) in $dur, exit code $($j.ExitCode)")
    $Run.Writer.Dispose()
    if ($j.PSObject.Properties['StageDir'] -and $j.StageDir -and (Test-Path -LiteralPath $j.StageDir)) {
        Remove-Item -LiteralPath $j.StageDir -Recurse -Force -ErrorAction SilentlyContinue
        $parent = Split-Path $j.StageDir
        if ((Split-Path $parent -Leaf) -eq '_staging' -and -not (Get-ChildItem -LiteralPath $parent -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $parent -Force -ErrorAction SilentlyContinue }
    }
    if ($j.ToolId -eq 'RECmd' -and $j.Status -in 'Done', 'Warnings') { Rename-EztRecmdSplitDir $j $State }
    $lvl = switch ($j.Status) { 'Done' { 'INFO' } 'Warnings' { 'WARN' } 'NoOutput' { 'WARN' } default { 'ERROR' } }
    $msg = "$($j.Label): $(Get-EztStatusText $j.Status) in $dur ($($j.Detail))"
    if ($j.Status -eq 'Warnings' -and $Run.ErrorSample.Count) { $msg += ". First: $($Run.ErrorSample[0])" }
    Write-EztLog $State $msg $lvl
}

function Get-EztSha256 {
    # SHA-256 of a file, read in chunks so a run can be cancelled while a large ZIP is hashed.
    param([Parameter(Mandatory)][string]$Path, $State)
    $sha = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
    try {
        $buf = New-Object byte[] (4MB)
        $done = [long]0; $len = [Math]::Max([long]1, $fs.Length)
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            if ($State -and $State.Cancel) { throw 'Cancelled' }
            [void]$sha.TransformBlock($buf, 0, $n, $null, 0)
            $done += $n
            if ($State) { $State.HashPercent = [int](100.0 * $done / $len) }
        }
        [void]$sha.TransformFinalBlock($buf, 0, 0)
        -join ($sha.Hash | ForEach-Object { $_.ToString('X2') })
    } finally { $fs.Dispose(); $sha.Dispose() }
}

function Get-EztToolHashes($Plan, $Jobs) {
    # The .exe of each tool that ran plus its .dll (where the code of the .NET builds lives).
    $seen = @{}
    foreach ($j in @($Jobs | Where-Object { $_.Arguments -and $_.Exe })) {
        if ($seen.ContainsKey($j.ToolId)) { continue }
        $files = foreach ($f in @($j.Exe, [IO.Path]::ChangeExtension($j.Exe, '.dll'))) {
            if (Test-Path -LiteralPath $f) {
                try { [pscustomobject]@{ Path = $f; Sha256 = (Get-EztSha256 -Path $f) } } catch { [pscustomobject]@{ Path = $f; Sha256 = "error: $($_.Exception.Message)" } }
            }
        }
        $seen[$j.ToolId] = [pscustomobject]@{ Tool = $j.ToolId; Version = $Plan.ToolInfo.Versions[$j.ToolId]; Files = @($files) }
    }
    @($seen.Values | Sort-Object Tool)
}

function Rename-EztRecmdSplitDir($Job, $State) {
    # Besides the combined CSV, RECmd writes the same rows split per category into a subfolder
    # named only by a timestamp (20261122182622). Rename it to say what it holds.
    $i = [array]::IndexOf(@($Job.ArgList), '--csvf')
    $base = if ($i -ge 0) { [IO.Path]::GetFileNameWithoutExtension([string]$Job.ArgList[$i + 1]) } else { '' }
    $volume = if ($base -match '^(.+?)_RECmd_') { "$($Matches[1]) - " } else { '' }   # several volumes: "C - Split by category"
    $dirs = @(Get-ChildItem -LiteralPath $Job.OutDir -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d{14}$' -and $_.CreationTime -ge $Job.Started.AddSeconds(-2) })
    foreach ($d in $dirs) {
        $name = "${volume}Split by category"; $n = 2
        while (Test-Path -LiteralPath (Join-Path $Job.OutDir $name)) { $name = "${volume}Split by category ($n)"; $n++ }
        try { Rename-Item -LiteralPath $d.FullName -NewName $name -ErrorAction Stop }
        catch { Write-EztLog $State "RECmd: could not rename $($d.Name) to '$name': $($_.Exception.Message)" 'WARN' }
    }
}

function Save-EztRunRecord($Plan, [datetime]$Start, $Jobs, $State) {
    $dir = Join-Path $Plan.CaseDir 'runs'
    [void](New-Item -ItemType Directory -Path $dir -Force)
    $ev = $Plan.Evidence
    $evHash = if ($State -and $State.EvidenceSha256) { $State.EvidenceSha256 } else { $null }
    $hashNote = if ($evHash) { 'SHA-256 of the evidence ZIP' } elseif ($ev.ZipPath) { 'not hashed (run stopped before hashing finished)' } else { 'not hashed: folder or drive evidence' }
    $rec = [pscustomobject]@{
        EZTriageVersion = $script:EngineVersion
        Started = $Start.ToString('o'); Finished = (Get-Date).ToString('o')
        Computer = $env:COMPUTERNAME; User = $env:USERNAME
        Evidence = [pscustomobject]@{ Path = $ev.Path; Type = $ev.Type; Description = $ev.Description; ExtractDir = $ev.ExtractDir; Sha256 = $evHash; Hash = $hashNote }
        ToolsPath = $Plan.ToolInfo.Path
        ToolBinaries = @(Get-EztToolHashes $Plan $Jobs)
        Options = $Plan.Options
        Jobs = @($Jobs | ForEach-Object {
                [pscustomobject]@{
                    Tool = $_.ToolId; Key = $_.Key; Version = $Plan.ToolInfo.Versions[$_.ToolId]; Status = $_.Status; Detail = $_.Detail
                    Command = $(if ($_.Arguments) { "`"$($_.Exe)`" $($_.Arguments)" } else { '' })
                    OutDir = $_.OutDir; Started = $(if ($_.Started) { $_.Started.ToString('o') }); Finished = $(if ($_.Finished) { $_.Finished.ToString('o') }); ExitCode = $_.ExitCode; Outputs = $_.Outputs
                }
            })
    }
    $rec | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath (Join-Path $dir ($Start.ToString('yyyyMMdd_HHmmss') + '.json')) -Encoding UTF8
}

function Get-EztCommandPreview {
    # Commands as they will run, with output folders filled in. Used by the GUI preview.
    param($Plan, [string]$ToolId)
    $tp = $Plan.Tools | Where-Object { $_.Tool.Id -eq $ToolId }
    if (-not $tp) { return '' }
    if ($tp.Missing) { return "$ToolId is not in the EZ Tools folder." }
    if ($tp.NoInput) { return "Nothing to parse: no input for $ToolId was found in this evidence." }
    $lines = foreach ($j in $tp.Jobs) {
        $out = if ($j.SubDir) { Join-Path $tp.Dir $j.SubDir } else { $tp.Dir }
        $src = '<case>\_staging\evtx'
        $resolved = foreach ($a in $j.ArgList) { if ($a -eq '{OUT}') { $out } elseif ($a -eq '{SRC}') { $src } else { $a } }
        $cmd = (Split-Path $j.Exe -Leaf) + ' ' + (Join-EztArgs @($resolved))
        if ($j.Stage) { "# copies $($j.Stage.Count) selected logs to a staging folder first`r`n$cmd" } else { $cmd }
    }
    ($lines -join "`r`n`r`n")
}

#endregion

#region IOC search

function Initialize-EztScanner {
    # The matching loop is compiled C# (lib\IocScanner.cs): in PowerShell it would take tens of
    # minutes on a large MFT CSV. Types live for the whole process, so this compiles once.
    if ('EZTriage.IocScanner' -as [type]) { return }
    $src = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'IocScanner.cs') -Raw
    try { Add-Type -TypeDefinition $src -Language CSharp -ErrorAction Stop }
    catch { throw "The search needs to compile a small C# helper (lib\IocScanner.cs) and this machine blocked it: $($_.Exception.Message)" }
}

function ConvertFrom-EztIocText([string]$Text) {
    # One IOC per line. Blank lines and lines starting with # are ignored, duplicates dropped, and
    # defanged notation from threat reports is undone (10[.]1[.]1[.]1, hxxp://, evil[.]com).
    $seen = New-Object 'System.Collections.Generic.HashSet[string]' ([StringComparer]::OrdinalIgnoreCase)
    foreach ($raw in ($Text -split '\r?\n')) {
        $t = $raw.Trim().Trim('"').Trim()
        if (-not $t -or $t.StartsWith('#')) { continue }
        $t = $t -replace '\[\.\]|\(\.\)|\{\.\}|\[dot\]|\(dot\)', '.' -replace '\[:\]', ':' -replace '\[@\]|\[at\]', '@' -replace '^hxxp', 'http'
        if (-not $seen.Add($t)) { continue }
        $type = if ($t -match '^(\d{1,3}\.){3}\d{1,3}$') { 'IP' } elseif ($t -match '^([0-9a-f]{32}|[0-9a-f]{40}|[0-9a-f]{64})$') { 'Hash' } else { 'Text' }
        [pscustomobject]@{ Ioc = $t; Type = $type; Short = ($t.Length -lt 4) }
    }
}

function Test-EztCaseDir([string]$Dir) {
    (Test-Path -LiteralPath (Join-Path $Dir 'EZTriage.log')) -or (Test-Path -LiteralPath (Join-Path $Dir 'runs'))
}

function Get-EztSearchCases([string]$Path) {
    # A case folder, or a folder that holds several case folders (several collections).
    $Path = ConvertTo-EztCleanPath $Path
    if (-not $Path -or -not (Test-Path -LiteralPath $Path -PathType Container)) { return }
    if (Test-EztCaseDir $Path) { return $Path }
    Get-ChildItem -LiteralPath $Path -Directory -ErrorAction SilentlyContinue | Where-Object { Test-EztCaseDir $_.FullName } | Sort-Object Name | ForEach-Object FullName
}

function Get-EztSearchFiles([string]$Case, [string]$HostName) {
    # Every tool CSV in a case. Left out: RECmd's "Split by category" folder (the same rows as the
    # combined CSV, so every registry hit would count twice), staging copies, the extracted evidence
    # and earlier search results (only the tool output folders are read).
    $Case = $Case.TrimEnd('\')
    foreach ($cat in @(Get-EztCatalog | ForEach-Object Category | Select-Object -Unique)) {
        $dir = Join-Path $Case $cat
        if (-not (Test-Path -LiteralPath $dir)) { continue }
        foreach ($f in Get-ChildItem -LiteralPath $dir -Filter '*.csv' -File -Recurse -ErrorAction SilentlyContinue) {
            if ($f.Extension -ne '.csv') { continue }
            $rel = $f.FullName.Substring($Case.Length + 1)
            if ($rel -match '\\_staging\\' -or $rel -match '\\RECmd[^\\]*\\([^\\]* - )?(Split by category( \(\d+\))?|\d{14})\\') { continue }
            [pscustomobject]@{ Path = $f.FullName; Rel = $rel; Length = $f.Length; Case = $Case; Host = $HostName }
        }
    }
}

function Format-EztBytes([double]$Bytes) {
    if ($Bytes -ge 1GB) { return '{0:n1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:n1} MB' -f ($Bytes / 1MB) }
    '{0:n0} KB' -f [Math]::Ceiling($Bytes / 1KB)
}

function Invoke-EztSearch {
    # Searches every tool CSV in one case folder, or in each case folder under a folder of cases.
    # Only reads the output. Results go to <Path>\Search\<date>_<time>\:
    #   Hits.csv       one row per matching row (at most $Cap per IOC per file)
    #   Summary.csv    one row per IOC per host, with the true hit count
    #   SearchLog.txt  what was searched, what was not, the IOCs, and the SHA-256 of Hits.csv
    #   IOCs.txt       the IOC list as searched
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][object[]]$Iocs,
        $State = (New-EztState),
        [ValidateRange(1, 10000000)][int]$Cap = 10000
    )
    $start = Get-Date
    $State.Running = $true; $State.Done = $false; $State.Phase = 'Searching'; $State.Error = $null; $State.Result = $null
    $State.BytesDone = [long]0; $State.BytesTotal = [long]0; $State.CurrentFile = ''; $State.FileIndex = 0; $State.FileCount = 0; $State.Scanner = $null
    try {
        $Path = ConvertTo-EztCleanPath $Path
        if (-not $Iocs.Count) { throw 'No IOCs to search for.' }
        $cases = @(Get-EztSearchCases $Path)
        if (-not $cases.Count) { throw "No EZ Triage case folder found at $Path. Choose a case folder, or a folder that holds several case folders." }
        Initialize-EztScanner
        $hostOf = @{}
        foreach ($c in $cases) { $hostOf[$c] = (Split-Path $c -Leaf) -replace '_EZTriage$', '' }
        $files = @(foreach ($c in $cases) { Get-EztSearchFiles $c $hostOf[$c] })
        # Byte-identical copies in one case are searched once, or every hit in them would count twice
        # (MFTECmd 2026.11 writes the $MFT CSV again when it parses $J with -m). Only files of equal
        # size are hashed. The shortest name is kept (MFT.csv over 2026..._MFTECmd_$MFT_Output.csv).
        $dupes = New-Object Collections.ArrayList
        $keep = New-Object Collections.ArrayList
        foreach ($g in @($files | Group-Object { "$($_.Case)|$($_.Length)" })) {
            if ($g.Count -eq 1 -or $g.Group[0].Length -eq 0) { $keep.AddRange(@($g.Group)); continue }
            foreach ($h in @($g.Group | Group-Object { $p = $_.Path; try { Get-EztSha256 -Path $p } catch { $p } })) {
                $sorted = @($h.Group | Sort-Object { $_.Rel.Length }, Rel)
                [void]$keep.Add($sorted[0])
                foreach ($d in @($sorted | Select-Object -Skip 1)) { [void]$dupes.Add([pscustomobject]@{ Host = $d.Host; File = $d.Rel; SameAs = $sorted[0].Rel }) }
            }
        }
        $files = @($keep | Sort-Object Case, Rel)
        foreach ($d in $dupes) { Write-EztLog $State "Skipping $($d.Host)\$($d.File): identical to $($d.SameAs)" }
        $State.FileCount = $files.Count
        $State.BytesTotal = [long]($files | Measure-Object Length -Sum).Sum

        $outDir = Join-Path $Path ('Search\' + $start.ToString('yyyyMMdd_HHmmss'))
        [void](New-Item -ItemType Directory -Path $outDir -Force)
        $hitsPath = Join-Path $outDir 'Hits.csv'
        $summaryPath = Join-Path $outDir 'Summary.csv'
        $logPath = Join-Path $outDir 'SearchLog.txt'
        @($Iocs | ForEach-Object Ioc) | Set-Content -LiteralPath (Join-Path $outDir 'IOCs.txt') -Encoding UTF8

        Write-EztLog $State "Searching $($files.Count) CSV files ($(Format-EztBytes $State.BytesTotal)) in $($cases.Count) case folder$(if ($cases.Count -ne 1) { 's' }) for $($Iocs.Count) IOC$(if ($Iocs.Count -ne 1) { 's' })"
        foreach ($i in @($Iocs | Where-Object Short)) { Write-EztLog $State "'$($i.Ioc)' is very short and may match a lot of rows" 'WARN' }

        $names = [string[]]@($Iocs | ForEach-Object Ioc)
        $ips = [bool[]]@($Iocs | ForEach-Object { $_.Type -eq 'IP' })
        $scanner = New-Object EZTriage.IocScanner -ArgumentList $names, $ips
        $scanner.Cap = $Cap
        $State.Scanner = $scanner
        if ($State.Cancel) { $scanner.Cancel = $true }

        $agg = @{}
        $searched = New-Object Collections.ArrayList
        $skipped = New-Object Collections.ArrayList
        $broken = 0; $cancelled = $false
        $writer = New-Object IO.StreamWriter -ArgumentList $hitsPath, $false, (New-Object Text.UTF8Encoding $true)
        try {
            $writer.WriteLine([EZTriage.IocScanner]::HitsHeader)
            $n = 0
            foreach ($f in $files) {
                $n++
                if ($State.Cancel) { $cancelled = $true; break }
                $State.FileIndex = $n; $State.CurrentFile = "$($f.Host)\$($f.Rel)"
                try { $r = $scanner.ScanFile($f.Path, $f.Host, $f.Rel, $writer) }
                catch {
                    $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
                    [void]$skipped.Add([pscustomobject]@{ Host = $f.Host; File = $f.Rel; Reason = $e.Message })
                    Write-EztLog $State "Could not read $($f.Host)\$($f.Rel): $($e.Message)" 'WARN'
                    $State.BytesDone += $f.Length
                    continue
                }
                $State.BytesDone += $f.Length
                [void]$searched.Add([pscustomobject]@{ Host = $f.Host; File = $f.Rel; Size = $f.Length; Rows = $r.Records; Complete = -not $r.Cancelled })
                $broken += $r.BrokenRecords
                for ($k = 0; $k -lt $names.Count; $k++) {
                    $cnt = $r.Counts[$k]
                    if (-not $cnt) { continue }
                    $key = "$k|$($f.Host)"
                    if (-not $agg.ContainsKey($key)) { $agg[$key] = @{ Hits = [long]0; Saved = [long]0; Where = New-Object Collections.ArrayList } }
                    $a = $agg[$key]
                    $a.Hits += $cnt; $a.Saved += [Math]::Min($cnt, [long]$Cap)
                    [void]$a.Where.Add($(if ($cnt -gt $Cap) { "$($f.Rel) ($cnt, first $Cap saved)" } else { "$($f.Rel) ($cnt)" }))
                }
                if ($r.Cancelled) { $cancelled = $true; break }
            }
        } finally { $writer.Dispose() }

        $rows = @(for ($k = 0; $k -lt $names.Count; $k++) {
                foreach ($c in $cases) {
                    $a = $agg["$k|$($hostOf[$c])"]
                    [pscustomobject]@{
                        Ioc = $names[$k]; Type = $Iocs[$k].Type; Host = $hostOf[$c]
                        Hits = $(if ($a) { $a.Hits } else { 0 }); SavedInHitsCsv = $(if ($a) { $a.Saved } else { 0 })
                        FoundIn = $(if ($a) { $a.Where -join '; ' } else { '' })
                    }
                }
            })
        $rows | Export-Csv -LiteralPath $summaryPath -NoTypeInformation -Encoding UTF8
        $hitsHash = Get-EztSha256 -Path $hitsPath
        $finished = Get-Date
        $result = [pscustomobject]@{
            Path = $Path; OutDir = $outDir; HitsPath = $hitsPath; SummaryPath = $summaryPath; LogPath = $logPath; HitsSha256 = $hitsHash
            Cases = $cases; Iocs = $Iocs; Summary = $rows; Searched = @($searched); Skipped = @($skipped); Duplicates = @($dupes); BrokenRecords = $broken
            Files = $files.Count; Bytes = $State.BytesTotal; Cancelled = $cancelled; Cap = $Cap; Elapsed = ($finished - $start)
        }

        $status = if ($cancelled) { 'CANCELLED: the results are partial (files below marked "stopped early" or missing were not fully searched)' }
        elseif ($skipped.Count) { "Finished, but $($skipped.Count) file(s) could not be read (listed below): they were not searched" }
        else { 'Finished: every file listed below was searched in full' }
        $log = New-Object Collections.Generic.List[string]
        $log.Add("EZ Triage $script:EngineVersion IOC search")
        $log.Add("Started:   $($start.ToString('yyyy-MM-dd HH:mm:ss zzz'))")
        $log.Add("Finished:  $($finished.ToString('yyyy-MM-dd HH:mm:ss zzz'))  ($(Format-EztDuration $result.Elapsed))")
        $log.Add("Searched:  $Path")
        $log.Add("Computer:  $env:COMPUTERNAME   User: $env:USERNAME")
        $log.Add("Status:    $status")
        $log.Add("Hits.csv SHA-256: $hitsHash")
        $log.Add('')
        $log.Add('How matching works')
        $log.Add('- Case-insensitive "contains" on every row of every tool CSV. IPs match exactly: 10.1.1.1 does not match 10.1.1.10.')
        $log.Add("- Hits.csv keeps at most $Cap rows per IOC per file. Summary.csv has the true counts.")
        $log.Add('- Only EZ Tools output was searched, not the evidence itself. A tool or event log that was not processed was not searched.')
        $log.Add('- Hashes: EZ Tools output holds few file hashes (mainly the SHA1 in Amcache). A SHA256 or MD5 from a report usually finds nothing even if the file was there; search the file name too.')
        $log.Add('- The Details column shows each non-empty field of the row on one line. Source and SourceLine point to the original row.')
        $log.Add('')
        $log.Add("IOCs ($($Iocs.Count))")
        foreach ($i in $Iocs) { $log.Add("  $($i.Type.PadRight(5)) $($i.Ioc)") }
        $log.Add('')
        $log.Add('Results')
        foreach ($row in $rows) { $log.Add(('  {0,-40} {1,-24} {2,12:n0}' -f $row.Ioc, $row.Host, $row.Hits)) }
        $log.Add('')
        $log.Add("Files searched ($($searched.Count), $(Format-EztBytes (($searched | Measure-Object Size -Sum).Sum)))")
        foreach ($s in $searched) { $log.Add(('  {0}\{1}   {2}, {3:n0} rows{4}' -f $s.Host, $s.File, (Format-EztBytes $s.Size), $s.Rows, $(if (-not $s.Complete) { '   STOPPED EARLY (cancelled)' }))) }
        if ($dupes.Count) {
            $log.Add('')
            $log.Add("Identical copies searched only once ($($dupes.Count)): same size and SHA-256 as the file named")
            foreach ($d in $dupes) { $log.Add("  $($d.Host)\$($d.File)   = $($d.SameAs)") }
        }
        if ($skipped.Count) {
            $log.Add('')
            $log.Add("Files that could not be read ($($skipped.Count)): NOT searched")
            foreach ($s in $skipped) { $log.Add("  $($s.Host)\$($s.File)   $($s.Reason)") }
        }
        if ($cancelled) {
            $done = @{}; foreach ($s in $searched) { $done["$($s.Host)\$($s.File)"] = $true }
            $left = @($files | Where-Object { -not $done["$($_.Host)\$($_.Rel)"] -and -not ($skipped | Where-Object File -eq $_.Rel) })
            if ($left.Count) {
                $log.Add('')
                $log.Add("Files not searched because the search was cancelled ($($left.Count))")
                foreach ($s in $left) { $log.Add("  $($s.Host)\$($s.Rel)") }
            }
        }
        if ($broken) {
            $log.Add('')
            $log.Add("$broken row(s) had unbalanced quotes and were cut at 16 MB. Everything up to the cut was searched.")
        }
        $log | Set-Content -LiteralPath $logPath -Encoding UTF8

        # One line in each case's log, so the case history shows the search happened.
        $total = [long]($rows | Measure-Object Hits -Sum).Sum
        foreach ($c in $cases) {
            $hits = [long](@($rows | Where-Object Host -eq $hostOf[$c]) | Measure-Object Hits -Sum).Sum
            $line = '{0}  {1,-5} IOC search on {2}: {3} IOCs, {4:n0} hits in this case{5}. Results: {6}' -f $finished.ToString('HH:mm:ss'), 'INFO', $finished.ToString('yyyy-MM-dd'), $Iocs.Count, $hits, $(if ($cancelled) { ' (cancelled, partial)' }), $outDir
            try { [IO.File]::AppendAllText((Join-Path $c 'EZTriage.log'), $line + "`r`n", (New-Object Text.UTF8Encoding $false)) } catch { }
        }

        $State.Summary = "Search $(if ($cancelled) { 'cancelled' } else { 'finished' }): {0:n0} hits for $($Iocs.Count) IOCs in $(Format-EztDuration $result.Elapsed)" -f $total
        Write-EztLog $State $State.Summary $(if ($cancelled -or $skipped.Count) { 'WARN' } else { 'INFO' })
        $State.Result = $result
        $result
    } catch {
        $State.Error = $_.Exception.Message
        Write-EztLog $State "Search failed: $($_.Exception.Message)" 'ERROR'
        throw
    } finally {
        $State.Scanner = $null
        $State.Running = $false; $State.Done = $true
    }
}

function Format-EztSearchSummary($Result) {
    # The short text shown in the window and printed by Search-EZTriage.ps1.
    $sb = New-Object Text.StringBuilder
    $caseWord = if ($Result.Cases.Count -eq 1) { 'case folder' } else { 'case folders' }
    [void]$sb.AppendLine(('Searched {0} CSV files ({1}) in {2} {3} in {4}.' -f $Result.Searched.Count, (Format-EztBytes $Result.Bytes), $Result.Cases.Count, $caseWord, (Format-EztDuration $Result.Elapsed)))
    if ($Result.Cancelled) { [void]$sb.AppendLine('CANCELLED: partial results. SearchLog.txt lists what was not searched.') }
    if ($Result.Skipped.Count) { [void]$sb.AppendLine("$($Result.Skipped.Count) file(s) could not be read and were NOT searched (see SearchLog.txt).") }
    [void]$sb.AppendLine('')
    # One line per IOC; with several case folders, the hosts it was found on are listed under it.
    $w = [Math]::Min(48, [Math]::Max(4, (@($Result.Iocs | ForEach-Object { $_.Ioc.Length }) | Measure-Object -Maximum).Maximum))
    [void]$sb.AppendLine(('{0}  {1,-4}  {2,12}' -f 'IOC'.PadRight($w), 'Type', 'Hits'))
    $capped = $false
    foreach ($i in $Result.Iocs) {
        $rows = @($Result.Summary | Where-Object { $_.Ioc -eq $i.Ioc })
        $total = [long]($rows | Measure-Object Hits -Sum).Sum
        $mark = ''
        if (@($rows | Where-Object { $_.Hits -gt $_.SavedInHitsCsv }).Count) { $capped = $true; $mark = ' *' }
        $name = if ($i.Ioc.Length -gt $w) { $i.Ioc.Substring(0, $w - 3) + '...' } else { $i.Ioc.PadRight($w) }
        [void]$sb.AppendLine(('{0}  {1,-4}  {2,12:n0}{3}' -f $name, $i.Type, $total, $mark))
        if ($Result.Cases.Count -gt 1) {
            foreach ($r in @($rows | Where-Object Hits)) { [void]$sb.AppendLine(('    {0,12:n0}  {1}' -f $r.Hits, $r.Host)) }
        }
    }
    if ($capped) { [void]$sb.AppendLine(''); [void]$sb.AppendLine("* More than $($Result.Cap) hits in one file: only the first $($Result.Cap) per file are in Hits.csv. Summary.csv has the full counts.") }
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Results: $($Result.OutDir)")
    $sb.ToString()
}

#endregion

# Everything is exported: background runspaces import this module and call internal steps.
Export-ModuleMember -Function *-Ezt*
