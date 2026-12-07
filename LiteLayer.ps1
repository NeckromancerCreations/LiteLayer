<#
    LiteLayer
    Prepares DVDStyler projects for single layer (DVD5) or dual layer (DVD9) discs
    and checks finished DVD ISOs for valid layer break positions before burning.

    Tab 1 (Prepare project):
      Sets the disc capacity and video bitrate in a .dvds project, and for DVD9 adds
      extra plain cells (not chapters) through the middle of the movie so the
      finished ISO always has a cell that can serve as the layer break.
    Tab 2 (Check ISO):
      Reads the ISO's file table and IFO cell tables (no full scan, so it is quick even
      over the network) and lists every cell that meets the DVD+R DL layer break rules.
#>
param([switch]$SelfTest)

$ErrorActionPreference = 'Stop'

# ---------------------------------------------------------------------------
# Constants (sectors are 2048 bytes)
# ---------------------------------------------------------------------------
$script:SectorSize   = 2048
$script:Dvd5Sectors  = 2295104      # DVD+R single layer
$script:Dvd9Sectors  = 4173824      # DVD+R DL total
$script:L0MaxSectors = 2086912      # DVD+R DL layer 0 capacity
$script:XlinkNs      = 'http://www.w3.org/1999/xlink'

# ---------------------------------------------------------------------------
# Time helpers
# ---------------------------------------------------------------------------
function ConvertTo-Seconds([string]$t) {
    $t = $t.Trim()
    if ($t -eq '') { return 0.0 }
    $parts = $t.Split(':')
    $v = 0.0
    foreach ($p in $parts) { $v = $v * 60 + [double]::Parse($p, [Globalization.CultureInfo]::InvariantCulture) }
    return $v
}

function Format-DvdsTime([double]$s) {
    $h = [math]::Floor($s / 3600)
    $m = [math]::Floor(($s % 3600) / 60)
    $sec = $s % 60
    $secStr = $sec.ToString('00.000', [Globalization.CultureInfo]::InvariantCulture)
    if ($h -gt 0) { return ('{0}:{1:00}:{2}' -f $h, $m, $secStr) }
    return ('{0}:{1}' -f $m, $secStr)
}

function Format-Runtime([double]$s) {
    $h = [math]::Floor($s / 3600); $m = [math]::Floor(($s % 3600) / 60); $sec = [math]::Floor($s % 60)
    return ('{0}:{1:00}:{2:00}' -f $h, $m, $sec)
}

# ---------------------------------------------------------------------------
# DVDStyler project handling
# DVDStyler writes xlink: attributes without declaring the namespace, so the
# declaration is added for parsing and stripped again when saving.
# ---------------------------------------------------------------------------
function Read-DvdsProject([string]$path) {
    $raw = [IO.File]::ReadAllText($path)
    if ($raw -notmatch 'xmlns:xlink=') {
        $raw = $raw -replace '<dvdstyler ', ('<dvdstyler xmlns:xlink="' + $script:XlinkNs + '" ')
    }
    $doc = New-Object System.Xml.XmlDocument
    $doc.PreserveWhitespace = $true
    $doc.LoadXml($raw)
    return $doc
}

function Save-DvdsProject([System.Xml.XmlDocument]$doc, [string]$path) {
    $settings = New-Object System.Xml.XmlWriterSettings
    $settings.Encoding = New-Object System.Text.UTF8Encoding($false)
    $settings.Indent = $false
    $ms = New-Object System.IO.MemoryStream
    $w = [System.Xml.XmlWriter]::Create($ms, $settings)
    $doc.Save($w); $w.Flush(); $w.Close()
    $text = (New-Object System.Text.UTF8Encoding($false)).GetString($ms.ToArray())
    $text = $text.Replace(' xmlns:xlink="' + $script:XlinkNs + '"', '')
    $text = $text -replace ' />', '/>'
    [IO.File]::WriteAllText($path, $text, (New-Object System.Text.UTF8Encoding($false)))
}

function Get-ProjectTitles([System.Xml.XmlDocument]$doc) {
    # Every <vob file="..."> under a <titles> section is a title video.
    $list = @()
    $i = 0
    foreach ($vob in $doc.SelectNodes('//titles/pgc/vob[@file]')) {
        $i++
        $list += [pscustomobject]@{ Index = $i; Node = $vob; File = $vob.GetAttribute('file') }
    }
    return $list
}

function Get-VobCells([System.Xml.XmlElement]$vob) {
    # Returns cell objects whether the project uses the chapters="" shorthand or <cell> elements.
    $cells = @()
    $chap = $vob.GetAttribute('chapters')
    if ($chap) {
        foreach ($t in $chap.Split(',')) { if ($t.Trim()) { $cells += [pscustomobject]@{ Start = (ConvertTo-Seconds $t); Raw = $t.Trim(); Chapter = $true; Node = $null } } }
    }
    foreach ($c in $vob.SelectNodes('cell')) {
        $st = $c.GetAttribute('start')
        $cells += [pscustomobject]@{ Start = (ConvertTo-Seconds $st); Raw = $st; Chapter = ($c.GetAttribute('chapter') -eq '1'); Node = $c }
    }
    return $cells | Sort-Object Start
}

function Get-AudioKbps([System.Xml.XmlDocument]$doc, [System.Xml.XmlElement]$vob) {
    $root = $doc.DocumentElement
    $ac3 = 192
    if ($root.GetAttribute('audioBitrate')) { $ac3 = [int]$root.GetAttribute('audioBitrate') }
    $total = 0
    foreach ($a in $vob.SelectNodes('audio')) {
        switch ($a.GetAttribute('format')) {
            '0' { }                    # omitted
            '1' { $total += 448 }      # copy, assume worst common case
            '2' { $total += 224 }      # MP2
            '3' { $total += $ac3 }     # AC3
            '4' { $total += 1536 }     # PCM 48 kHz 16 bit stereo
            default { $total += 448 }
        }
    }
    return $total
}

function Set-ProjectLayout {
    param(
        [System.Xml.XmlDocument]$Doc,
        [System.Xml.XmlElement]$Vob,
        [ValidateSet('DVD5', 'DVD9')][string]$Target,
        [int]$VideoKbps,                 # 0 means Auto
        [double]$RuntimeSec,
        [double]$StartPct = 50.5,
        [double]$EndPct = 60,
        [double]$IntervalSec = 5,
        [bool]$RemoveOldCells = $true
    )
    $root = $Doc.DocumentElement
    if ($Target -eq 'DVD9') { $root.SetAttribute('capacity', '1') } else { $root.RemoveAttribute('capacity') }
    if ($VideoKbps -gt 0) { $root.SetAttribute('videoBitrate', [string]$VideoKbps) } else { $root.RemoveAttribute('videoBitrate') }

    # Gather existing cells and convert the chapters shorthand to <cell> elements.
    $cells = @(Get-VobCells $Vob)
    $Vob.RemoveAttribute('chapters')
    foreach ($c in @($Vob.SelectNodes('cell'))) {
        $prev = $c.PreviousSibling
        if ($prev -and ($prev.NodeType -eq 'Whitespace' -or $prev.NodeType -eq 'SignificantWhitespace')) { [void]$Vob.RemoveChild($prev) }
        [void]$Vob.RemoveChild($c)
    }

    $keep = @()
    $removed = 0
    foreach ($c in $cells) {
        if ($c.Chapter -or -not $RemoveOldCells) { $keep += $c } else { $removed++ }
    }

    $added = 0
    if ($Target -eq 'DVD9') {
        if ($RuntimeSec -le 0) { throw 'Runtime is needed to place layer break cells.' }
        $from = $RuntimeSec * $StartPct / 100
        $to = $RuntimeSec * $EndPct / 100
        $existing = @($keep | ForEach-Object { $_.Start })
        for ($t = [math]::Ceiling($from); $t -le $to; $t += $IntervalSec) {
            $near = $false
            foreach ($e in $existing) { if ([math]::Abs($e - $t) -lt 2) { $near = $true; break } }
            if (-not $near) {
                $keep += [pscustomobject]@{ Start = [double]$t; Raw = (Format-DvdsTime $t); Chapter = $false; Node = $null }
                $added++
            }
        }
    }

    # Rewrite cells in time order with matching indentation.
    $indent = "`n          "
    $closing = $Vob.LastChild
    foreach ($c in ($keep | Sort-Object Start)) {
        if ($c.Node) { $el = $c.Node } else {
            $el = $Doc.CreateElement('cell')
            $el.SetAttribute('start', $c.Raw)
            if ($c.Chapter) { $el.SetAttribute('chapter', '1') }
        }
        $ws = $Doc.CreateWhitespace($indent)
        if ($closing -and $closing.NodeType -eq 'Whitespace') {
            [void]$Vob.InsertBefore($ws, $closing); [void]$Vob.InsertBefore($el, $closing)
        } else {
            [void]$Vob.AppendChild($ws); [void]$Vob.AppendChild($el)
        }
    }
    return [pscustomobject]@{
        Chapters = @($keep | Where-Object Chapter).Count
        Added = $added
        Removed = $removed
    }
}

function Find-FFprobe {
    $cmd = Get-Command ffprobe -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $candidates = @(
        "$env:ProgramFiles\DVDStyler\bin\ffprobe.exe",
        "$env:ProgramFiles\ffmpeg\bin\ffprobe.exe",
        "$env:LOCALAPPDATA\Microsoft\WinGet\Links\ffprobe.exe"
    )
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    try {
        $desk = [Environment]::GetFolderPath('Desktop')
        $hit = Get-ChildItem -Path $desk -Filter ffprobe.exe -Recurse -Depth 3 -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($hit) { return $hit.FullName }
        $wg = "$env:LOCALAPPDATA\Microsoft\WinGet\Packages"
        if (Test-Path $wg) {
            $hit = Get-ChildItem -Path $wg -Filter ffprobe.exe -Recurse -Depth 5 -ErrorAction SilentlyContinue | Select-Object -First 1
            if ($hit) { return $hit.FullName }
        }
    } catch { }
    return $null
}

function Get-MediaRuntime([string]$file) {
    $probe = Find-FFprobe
    if (-not $probe) { throw 'ffprobe was not found. Type the runtime in by hand, or install FFmpeg: winget install Gyan.FFmpeg' }
    $out = & $probe -v error -show_entries format=duration -of csv=p=0 -- "$file" 2>$null
    $d = 0.0
    if (-not [double]::TryParse(($out | Select-Object -First 1), [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$d)) {
        throw "ffprobe could not read the runtime of $file"
    }
    return $d
}

function Resolve-VideoPath([string]$projectPath, [string]$file) {
    if ([IO.Path]::IsPathRooted($file)) { return $file }
    return [IO.Path]::Combine([IO.Path]::GetDirectoryName($projectPath), $file)
}

# ---------------------------------------------------------------------------
# ISO reader (ISO 9660 directory + IFO cell address tables)
# ---------------------------------------------------------------------------
function Read-Bytes([IO.FileStream]$fs, [long]$offset, [int]$count) {
    $buf = New-Object byte[] $count
    [void]$fs.Seek($offset, 'Begin')
    $read = 0
    while ($read -lt $count) {
        $n = $fs.Read($buf, $read, $count - $read)
        if ($n -le 0) { break }
        $read += $n
    }
    return , $buf
}

function Get-U32LE([byte[]]$b, [int]$o) { return [uint32]$b[$o] -bor ([uint32]$b[$o + 1] -shl 8) -bor ([uint32]$b[$o + 2] -shl 16) -bor ([uint32]$b[$o + 3] -shl 24) }
function Get-U32BE([byte[]]$b, [int]$o) { return ([uint32]$b[$o] -shl 24) -bor ([uint32]$b[$o + 1] -shl 16) -bor ([uint32]$b[$o + 2] -shl 8) -bor [uint32]$b[$o + 3] }
function Get-U16BE([byte[]]$b, [int]$o) { return ([int]$b[$o] -shl 8) -bor [int]$b[$o + 1] }

function Read-IsoDirectory([IO.FileStream]$fs, [uint32]$lba, [uint32]$size) {
    $data = Read-Bytes $fs ([long]$lba * $script:SectorSize) ([int]$size)
    $entries = @()
    $pos = 0
    while ($pos -lt $data.Length) {
        $len = $data[$pos]
        if ($len -eq 0) {
            $pos = ([math]::Floor($pos / $script:SectorSize) + 1) * $script:SectorSize
            continue
        }
        $extent = Get-U32LE $data ($pos + 2)
        $dlen = Get-U32LE $data ($pos + 10)
        $flags = $data[$pos + 25]
        $nlen = $data[$pos + 32]
        $name = [Text.Encoding]::ASCII.GetString($data, $pos + 33, $nlen)
        if ($nlen -eq 1 -and ($data[$pos + 33] -eq 0 -or $data[$pos + 33] -eq 1)) { $name = '' }
        $name = ($name -split ';')[0].TrimEnd('.')
        if ($name) {
            $entries += [pscustomobject]@{ Name = $name.ToUpperInvariant(); Lba = $extent; Size = $dlen; IsDir = (($flags -band 2) -ne 0) }
        }
        $pos += $len
    }
    return $entries
}

function Get-IsoLayerBreakReport([string]$isoPath) {
    $fs = [IO.File]::Open($isoPath, 'Open', 'Read', 'ReadWrite')
    try {
        $totalSectors = [long][math]::Ceiling($fs.Length / $script:SectorSize)
        $pvd = Read-Bytes $fs (16 * $script:SectorSize) $script:SectorSize
        if ([Text.Encoding]::ASCII.GetString($pvd, 1, 5) -ne 'CD001') { throw 'This file has no ISO 9660 file table, so it does not look like a DVD video ISO.' }
        $rootLba = Get-U32LE $pvd (156 + 2)
        $rootSize = Get-U32LE $pvd (156 + 10)
        $root = Read-IsoDirectory $fs $rootLba $rootSize
        $vts = $root | Where-Object { $_.IsDir -and $_.Name -eq 'VIDEO_TS' } | Select-Object -First 1
        if (-not $vts) { throw 'No VIDEO_TS folder was found in this ISO.' }
        $files = Read-IsoDirectory $fs $vts.Lba $vts.Size

        $cells = @()
        foreach ($ifo in ($files | Where-Object { $_.Name -match '^VTS_(\d\d)_0\.IFO$' } | Sort-Object Name)) {
            $n = $Matches[1]
            $ifoHead = Read-Bytes $fs ([long]$ifo.Lba * $script:SectorSize) $script:SectorSize
            if ([Text.Encoding]::ASCII.GetString($ifoHead, 0, 12) -ne 'DVDVIDEO-VTS') { continue }
            $cadtSector = Get-U32BE $ifoHead 0xE0
            if ($cadtSector -eq 0) { continue }
            $hdr = Read-Bytes $fs (([long]$ifo.Lba + $cadtSector) * $script:SectorSize) 8
            $lastByte = Get-U32BE $hdr 4
            $tbl = Read-Bytes $fs (([long]$ifo.Lba + $cadtSector) * $script:SectorSize) ([int]$lastByte + 1)

            # Title VOB files may be split; map relative sectors through each part.
            $parts = @($files | Where-Object { $_.Name -match ('^VTS_' + $n + '_([1-9])\.VOB$') } | Sort-Object Name)
            if ($parts.Count -eq 0) { continue }
            $segments = @(); $relStart = [long]0
            foreach ($p in $parts) {
                $secs = [long][math]::Ceiling($p.Size / $script:SectorSize)
                $segments += [pscustomobject]@{ RelStart = $relStart; Lba = [long]$p.Lba; Sectors = $secs }
                $relStart += $secs
            }
            for ($o = 8; $o + 12 -le $tbl.Length; $o += 12) {
                $vobId = Get-U16BE $tbl $o
                $cellId = $tbl[$o + 2]
                $rel = [long](Get-U32BE $tbl ($o + 4))
                $abs = $null
                foreach ($s in $segments) { if ($rel -ge $s.RelStart -and $rel -lt ($s.RelStart + $s.Sectors)) { $abs = $s.Lba + ($rel - $s.RelStart); break } }
                if ($null -eq $abs) { continue }
                $cells += [pscustomobject]@{ Vts = [int]$n; VobId = $vobId; CellId = $cellId; Lba = $abs }
            }
        }

        $minL0 = [long][math]::Ceiling($totalSectors / 2)
        $valid = @($cells | Where-Object { ($_.Lba % 16) -eq 0 -and $_.Lba -ge $minL0 -and $_.Lba -le $script:L0MaxSectors } | Sort-Object Lba)
        $best = $valid | Select-Object -First 1

        if ($totalSectors -le $script:Dvd5Sectors) { $verdict = 'Fits a single layer DVD. No layer break needed.'; $status = 'ok' }
        elseif ($totalSectors -gt $script:Dvd9Sectors) { $verdict = 'Too big for a dual layer DVD.'; $status = 'bad' }
        elseif ($valid.Count -gt 0) { $verdict = ('Ready for DVD+R DL. {0} valid layer break cells found.' -f $valid.Count); $status = 'ok' }
        else { $verdict = 'No valid layer break cell. Prepare the project with LiteLayer and rebuild before burning.'; $status = 'bad' }

        return [pscustomobject]@{
            TotalSectors = $totalSectors
            SizeGB = [math]::Round($fs.Length / 1GB, 2)
            CellCount = $cells.Count
            Cells = $cells
            MinL0 = $minL0
            Valid = $valid
            Best = $best
            Verdict = $verdict
            Status = $status
        }
    } finally { $fs.Dispose() }
}

# ---------------------------------------------------------------------------
# Self test hook (used during development, no GUI)
# ---------------------------------------------------------------------------
if ($SelfTest) { return }

# ---------------------------------------------------------------------------
# GUI
# ---------------------------------------------------------------------------
Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Windows.Forms

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="LiteLayer" Width="760" Height="700" WindowStartupLocation="CenterScreen"
        Background="#1E1E1E" Foreground="#E6E6E6" FontFamily="Segoe UI" FontSize="13">
  <Window.Resources>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="#2B2B2B"/><Setter Property="Foreground" Value="#E6E6E6"/>
      <Setter Property="BorderBrush" Value="#444"/><Setter Property="Padding" Value="4,3"/>
    </Style>
    <Style TargetType="Button">
      <Setter Property="Background" Value="#3A3A3A"/><Setter Property="Foreground" Value="#E6E6E6"/>
      <Setter Property="BorderBrush" Value="#555"/><Setter Property="Padding" Value="12,4"/><Setter Property="Margin" Value="6,0,0,0"/>
    </Style>
    <Style TargetType="TextBlock"><Setter Property="Foreground" Value="#E6E6E6"/><Setter Property="VerticalAlignment" Value="Center"/></Style>
    <Style TargetType="RadioButton"><Setter Property="Foreground" Value="#E6E6E6"/><Setter Property="Margin" Value="0,0,18,0"/></Style>
    <Style TargetType="CheckBox"><Setter Property="Foreground" Value="#E6E6E6"/></Style>
  </Window.Resources>
  <TabControl Background="#1E1E1E" BorderBrush="#333" Margin="8">
    <TabItem Header="Prepare project">
      <Grid Margin="12" Background="#1E1E1E">
        <Grid.RowDefinitions>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/>
          <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/>
        </Grid.RowDefinitions>
        <Grid.ColumnDefinitions><ColumnDefinition Width="150"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>

        <TextBlock Grid.Row="0" Text="DVDStyler project"/>
        <DockPanel Grid.Row="0" Grid.Column="1" Margin="0,4">
          <Button x:Name="BtnBrowseProj" DockPanel.Dock="Right" Content="Browse"/>
          <TextBox x:Name="TxtProject" IsReadOnly="True"/>
        </DockPanel>

        <TextBlock Grid.Row="1" Text="Title"/>
        <ComboBox x:Name="CmbTitle" Grid.Row="1" Grid.Column="1" Margin="0,4"/>

        <TextBlock Grid.Row="2" Text="Runtime (h:mm:ss)"/>
        <DockPanel Grid.Row="2" Grid.Column="1" Margin="0,4">
          <Button x:Name="BtnDetect" DockPanel.Dock="Right" Content="Detect with ffprobe"/>
          <TextBox x:Name="TxtRuntime" Width="120" HorizontalAlignment="Left"/>
          <TextBlock x:Name="LblCells" Margin="12,0,0,0" Foreground="#9A9A9A"/>
        </DockPanel>

        <TextBlock Grid.Row="3" Text="Target disc"/>
        <StackPanel Grid.Row="3" Grid.Column="1" Orientation="Horizontal" Margin="0,6">
          <RadioButton x:Name="RbDvd5" Content="DVD5 single layer (4.7 GB)"/>
          <RadioButton x:Name="RbDvd9" Content="DVD9 dual layer (8.5 GB)" IsChecked="True"/>
        </StackPanel>

        <TextBlock Grid.Row="4" Text="Video bitrate"/>
        <StackPanel Grid.Row="4" Grid.Column="1" Orientation="Horizontal" Margin="0,4">
          <ComboBox x:Name="CmbBitrate" Width="140"/>
          <TextBlock x:Name="LblMaxRate" Margin="12,0,0,0" Foreground="#9A9A9A"/>
        </StackPanel>

        <TextBlock Grid.Row="5" Text="Layer break cells"/>
        <StackPanel Grid.Row="5" Grid.Column="1" Orientation="Horizontal" Margin="0,4">
          <TextBlock Text="from"/><TextBox x:Name="TxtStartPct" Width="50" Margin="6,0" Text="50.5"/>
          <TextBlock Text="% to"/><TextBox x:Name="TxtEndPct" Width="50" Margin="6,0" Text="60"/>
          <TextBlock Text="% every"/><TextBox x:Name="TxtInterval" Width="40" Margin="6,0" Text="5"/>
          <TextBlock Text="seconds"/>
        </StackPanel>

        <CheckBox x:Name="ChkRemoveOld" Grid.Row="6" Grid.Column="1" Margin="0,6" IsChecked="True"
                  Content="Remove existing non chapter cells first (old layer break cells)"/>

        <StackPanel Grid.Row="7" Grid.Column="1" Orientation="Horizontal" Margin="0,8">
          <TextBlock x:Name="LblEstimate" Foreground="#9A9A9A" Width="420" TextWrapping="Wrap"/>
          <Button x:Name="BtnApply" Content="Apply to project" Padding="18,6"/>
        </StackPanel>

        <TextBox x:Name="TxtLog" Grid.Row="8" Grid.ColumnSpan="2" Margin="0,10,0,0" IsReadOnly="True"
                 TextWrapping="Wrap" VerticalScrollBarVisibility="Auto" FontFamily="Consolas" FontSize="12"/>
      </Grid>
    </TabItem>
    <TabItem Header="Check ISO">
      <Grid Margin="12" Background="#1E1E1E">
        <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/></Grid.RowDefinitions>
        <DockPanel Grid.Row="0" Margin="0,4">
          <TextBlock Text="DVD ISO" Width="80"/>
          <Button x:Name="BtnCheck" DockPanel.Dock="Right" Content="Check layer break"/>
          <Button x:Name="BtnBrowseIso" DockPanel.Dock="Right" Content="Browse"/>
          <TextBox x:Name="TxtIso" IsReadOnly="True"/>
        </DockPanel>
        <TextBlock x:Name="LblVerdict" Grid.Row="1" Margin="0,12" FontSize="15" FontWeight="SemiBold" TextWrapping="Wrap"/>
        <TextBox x:Name="TxtIsoLog" Grid.Row="2" IsReadOnly="True" TextWrapping="NoWrap"
                 VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" FontFamily="Consolas" FontSize="12"/>
      </Grid>
    </TabItem>
  </TabControl>
</Window>
'@

$window = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$ui = @{}
foreach ($n in 'BtnBrowseProj','TxtProject','CmbTitle','TxtRuntime','BtnDetect','LblCells','RbDvd5','RbDvd9','CmbBitrate','LblMaxRate',
               'TxtStartPct','TxtEndPct','TxtInterval','ChkRemoveOld','LblEstimate','BtnApply','TxtLog',
               'BtnBrowseIso','BtnCheck','TxtIso','LblVerdict','TxtIsoLog') { $ui[$n] = $window.FindName($n) }

$state = @{ Doc = $null; Titles = @(); Path = $null }

foreach ($b in @('Auto (fill the disc)', '4000', '5000', '6000', '6500', '7000', '7500', '8000', '8500', '9000')) { [void]$ui.CmbBitrate.Items.Add($b) }
$ui.CmbBitrate.SelectedIndex = 0

function Write-Log([string]$msg) {
    $ui.TxtLog.AppendText(('[{0}] {1}' -f (Get-Date -Format 'HH:mm:ss'), $msg) + "`r`n")
    $ui.TxtLog.ScrollToEnd()
}

function Get-SelectedTitle {
    if ($ui.CmbTitle.SelectedIndex -lt 0 -or $state.Titles.Count -eq 0) { return $null }
    return $state.Titles[$ui.CmbTitle.SelectedIndex]
}

function Get-RuntimeSeconds {
    try { return ConvertTo-Seconds $ui.TxtRuntime.Text } catch { return 0 }
}

function Update-Estimate {
    $t = Get-SelectedTitle
    if (-not $t -or -not $state.Doc) { $ui.LblEstimate.Text = ''; $ui.LblMaxRate.Text = ''; return }
    $cells = @(Get-VobCells $t.Node)
    $ui.LblCells.Text = ('{0} chapters, {1} other cells' -f @($cells | Where-Object Chapter).Count, @($cells | Where-Object { -not $_.Chapter }).Count)
    $rt = Get-RuntimeSeconds
    $audio = Get-AudioKbps $state.Doc $t.Node
    if ($rt -le 0) { $ui.LblEstimate.Text = 'Enter or detect the runtime to see a size estimate.'; $ui.LblMaxRate.Text = ''; return }
    $capBytes = if ($ui.RbDvd9.IsChecked) { $script:Dvd9Sectors * 2048.0 } else { $script:Dvd5Sectors * 2048.0 }
    $usable = $capBytes * 0.97
    $maxVideo = [math]::Floor(($usable * 8 / 1000 / $rt) - $audio)
    $maxVideo = [math]::Min($maxVideo, 9800 - $audio)
    $ui.LblMaxRate.Text = ('max that fits: about {0} kbps (audio {1} kbps)' -f $maxVideo, $audio)
    $sel = [string]$ui.CmbBitrate.SelectedItem
    if ($sel -like 'Auto*') {
        $ui.LblEstimate.Text = 'Auto: DVDStyler picks the bitrate to fill the disc.'
        $ui.LblEstimate.Foreground = '#9A9A9A'
    } else {
        $kbps = [int]$sel
        $bytes = ($kbps + $audio) * 1000 / 8 * $rt * 1.02
        $gb = [math]::Round($bytes / 1e9, 2)
        $fits = $bytes -le $capBytes
        $ui.LblEstimate.Text = ('Estimated size {0} GB, {1}' -f $gb, $(if ($fits) { 'fits the disc.' } else { 'too big for this disc.' }))
        $ui.LblEstimate.Foreground = $(if ($fits) { '#7CD992' } else { '#FF6B5A' })
    }
}

function Load-Project([string]$path) {
    $state.Doc = Read-DvdsProject $path
    $state.Path = $path
    $state.Titles = @(Get-ProjectTitles $state.Doc)
    $ui.TxtProject.Text = $path
    $ui.CmbTitle.Items.Clear()
    foreach ($t in $state.Titles) { [void]$ui.CmbTitle.Items.Add(('Title {0}: {1}' -f $t.Index, [IO.Path]::GetFileName($t.File))) }
    if ($state.Titles.Count -eq 0) { Write-Log 'No title videos found in this project.'; return }
    $ui.CmbTitle.SelectedIndex = 0
    $root = $state.Doc.DocumentElement
    if ($root.GetAttribute('capacity') -eq '1') { $ui.RbDvd9.IsChecked = $true } else { $ui.RbDvd5.IsChecked = $true }
    $vb = $root.GetAttribute('videoBitrate')
    if ($vb -and $ui.CmbBitrate.Items.Contains($vb)) { $ui.CmbBitrate.SelectedItem = $vb } elseif (-not $vb) { $ui.CmbBitrate.SelectedIndex = 0 }
    Write-Log ('Loaded {0} ({1} title(s)).' -f [IO.Path]::GetFileName($path), $state.Titles.Count)
    Update-Estimate
}

$ui.BtnBrowseProj.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'DVDStyler projects (*.dvds)|*.dvds'
    if ($dlg.ShowDialog()) { try { Load-Project $dlg.FileName } catch { Write-Log ('Could not read project: ' + $_.Exception.Message) } }
})

$ui.BtnDetect.Add_Click({
    $t = Get-SelectedTitle
    if (-not $t) { return }
    $video = Resolve-VideoPath $state.Path $t.File
    Write-Log ('Reading runtime of ' + [IO.Path]::GetFileName($video) + ' ...')
    $window.Cursor = 'Wait'
    try {
        $sec = Get-MediaRuntime $video
        $ui.TxtRuntime.Text = Format-Runtime $sec
        Write-Log ('Runtime ' + (Format-Runtime $sec))
    } catch { Write-Log $_.Exception.Message } finally { $window.Cursor = $null }
    Update-Estimate
})

$ui.CmbTitle.Add_SelectionChanged({ $ui.TxtRuntime.Text = ''; Update-Estimate })
$ui.CmbBitrate.Add_SelectionChanged({ Update-Estimate })
$ui.RbDvd5.Add_Checked({ Update-Estimate })
$ui.RbDvd9.Add_Checked({ Update-Estimate })
$ui.TxtRuntime.Add_TextChanged({ Update-Estimate })

$ui.BtnApply.Add_Click({
    $t = Get-SelectedTitle
    if (-not $t) { Write-Log 'Open a project first.'; return }
    $target = $(if ($ui.RbDvd9.IsChecked) { 'DVD9' } else { 'DVD5' })
    $rt = Get-RuntimeSeconds
    if ($target -eq 'DVD9' -and $rt -le 0) { Write-Log 'Detect or type the runtime first, it is needed to place the layer break cells.'; return }
    $sel = [string]$ui.CmbBitrate.SelectedItem
    $kbps = $(if ($sel -like 'Auto*') { 0 } else { [int]$sel })
    try {
        $startPct = [double]::Parse($ui.TxtStartPct.Text, [Globalization.CultureInfo]::InvariantCulture)
        $endPct = [double]::Parse($ui.TxtEndPct.Text, [Globalization.CultureInfo]::InvariantCulture)
        $interval = [double]::Parse($ui.TxtInterval.Text, [Globalization.CultureInfo]::InvariantCulture)
        if ($startPct -lt 50 -or $endPct -le $startPct -or $interval -lt 1) { throw 'Window must start at 50% or later, end after it starts, and step at least 1 second.' }

        $backup = $state.Path + '.' + (Get-Date -Format 'yyyyMMdd_HHmmss') + '.bak'
        Copy-Item -LiteralPath $state.Path -Destination $backup
        $r = Set-ProjectLayout -Doc $state.Doc -Vob $t.Node -Target $target -VideoKbps $kbps -RuntimeSec $rt `
             -StartPct $startPct -EndPct $endPct -IntervalSec $interval -RemoveOldCells ([bool]$ui.ChkRemoveOld.IsChecked)
        Save-DvdsProject $state.Doc $state.Path
        Write-Log ('Saved for {0}. Chapters kept: {1}. Layer break cells added: {2}. Old cells removed: {3}.' -f $target, $r.Chapters, $r.Added, $r.Removed)
        Write-Log ('Backup: ' + [IO.Path]::GetFileName($backup))
        Write-Log 'If DVDStyler has this project open, reopen it there before building.'
        Load-Project $state.Path
    } catch { Write-Log ('Not saved: ' + $_.Exception.Message) }
})

$ui.BtnBrowseIso.Add_Click({
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Filter = 'Disc images (*.iso)|*.iso'
    if ($dlg.ShowDialog()) { $ui.TxtIso.Text = $dlg.FileName }
})

$ui.BtnCheck.Add_Click({
    if (-not $ui.TxtIso.Text) { return }
    $window.Cursor = 'Wait'
    try {
        $r = Get-IsoLayerBreakReport $ui.TxtIso.Text
        $ui.LblVerdict.Text = $r.Verdict
        $ui.LblVerdict.Foreground = $(if ($r.Status -eq 'ok') { '#7CD992' } else { '#FF6B5A' })
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.AppendLine(('Image size      {0} GB ({1:N0} sectors)' -f $r.SizeGB, $r.TotalSectors))
        [void]$sb.AppendLine(('Title cells     {0}' -f $r.CellCount))
        if ($r.TotalSectors -gt $script:Dvd5Sectors) {
            [void]$sb.AppendLine(('Break must be   between sector {0:N0} and {1:N0}, on a multiple of 16' -f $r.MinL0, $script:L0MaxSectors))
            if ($r.Best) {
                [void]$sb.AppendLine(('Best break      sector {0:N0} (VTS {1}, cell {2}), layer 0 holds {3:P1}' -f $r.Best.Lba, $r.Best.Vts, $r.Best.CellId, ($r.Best.Lba / $r.TotalSectors)))
                [void]$sb.AppendLine('')
                [void]$sb.AppendLine('All valid break cells:')
                foreach ($c in $r.Valid) { [void]$sb.AppendLine(('  sector {0,10:N0}   VTS {1}  VOB {2,3}  cell {3,3}' -f $c.Lba, $c.Vts, $c.VobId, $c.CellId)) }
            }
        }
        $ui.TxtIsoLog.Text = $sb.ToString()
    } catch {
        $ui.LblVerdict.Text = 'Could not read the ISO: ' + $_.Exception.Message
        $ui.LblVerdict.Foreground = '#FF6B5A'
    } finally { $window.Cursor = $null }
})

[void]$window.ShowDialog()
