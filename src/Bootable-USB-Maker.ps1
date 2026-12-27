<#
.SYNOPSIS
    Bootable USB Maker - Make a bootable USB stick from a Windows or Linux disc image, safely.

.DESCRIPTION
    PowerShell/WPF tool for making bootable USB sticks from ISO disc images.

    You pick a disc image (ISO) from your disc-image folder, a USB stick and a few options. The app:
      - lists only USB sticks and USB drives that are removable or external, never a drive inside the PC,
        the drive Windows runs from or one holding the page file, and (unless Settings allows it) nothing
        bigger than 256 GB. It looks again at the moment of wiping, in the elevated part too;
      - asks you to type the stick's drive letter before anything is wiped;
      - wipes the stick, makes one partition (GPT for UEFI PCs, or MBR for older BIOS PCs as well),
        formats it FAT32 or NTFS and copies the disc image's files onto it, with progress;
      - on FAT32, splits a Windows install.wim bigger than 4 GB into .swm parts with DISM, so it fits;
      - can add an autounattend.xml for Windows 11 that skips the TPM, Secure Boot and memory checks and
        allows a local account, while Setup still asks all its usual questions;
      - can write a "hybrid" image byte for byte instead (raw disk image, often called dd mode);
      - can check the stick afterwards against the disc image.
    Wiping and writing the stick needs admin, so that part runs in a second, elevated copy of this script
    (-UsbJob <job file>) and reports back through a status file.

    Project layout (house style):
        <project>\Source\               the git repo (this script is in Source\src\)
        <project>\Source\assets\        icon (.ico) and logo (.png)
        <project>\Source\tools\         icon maker and tests (not in the release)
        <project>\Builds\               "Bootable USB Maker v<version>\" release folders, their zips and
                                        "Bootable USB Maker.lnk", made by Build.cmd (no exe)
    Settings: %APPDATA%\Bootable USB Maker\settings.json    Logs: %APPDATA%\Bootable USB Maker\logs

.NOTES
    Author:    Jason Rhodes
    Copyright: (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
    Version:   see $script:AppVersion below and CHANGELOG.md
    Runs in Windows PowerShell 5.1 on an STA thread (WPF needs it).
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    # Internal: the elevated copy that wipes and writes the stick is started with the path of a job file.
    [string]$UsbJob,
    # Tests only (tools\Test-Worker.ps1): the worker accepts ONLY this attached test VHD, never a real disk.
    [string]$TestVhd,
    # Tests only: the worker copies into this folder under %TEMP% and touches no disk at all.
    [string]$TestFolder
)

$ErrorActionPreference = 'Stop'

# The version lives here and in CHANGELOG.md; Build.cmd stops if they disagree.
# Two-digit minor: 1.00, 1.01 ... 1.10. The release folder is "Bootable USB Maker v<version>".
$script:AppName     = 'Bootable USB Maker'
$script:AppVersion  = '1.03'
$script:Description = 'PowerShell/WPF tool for making bootable USB sticks from ISO disc images'
$script:Copyright   = 'Copyright (c) 2026 Jason Rhodes'
$script:RepoUrl     = 'https://github.com/jason4bury/Bootable-USB-Maker'
$script:IsPrivate   = $false
$script:AppId       = 'jason4bury.Bootable-USB-Maker'   # taskbar ID; the shortcut made by New-BootableUSBMakerShortcut.ps1 uses the same one

$script:Fat32FileLimit = 4GB - 1       # the biggest file FAT32 can hold
$script:MaxFat32Part   = 32000MB       # Windows only formats FAT32 up to 32 GB, so bigger sticks get a 32 GB partition
$script:SplitMB        = 3800          # .swm part size when install.wim is split
$script:SafeLimit      = 256GB         # USB drives bigger than this are hidden unless Settings allows them
$script:BasicDataGpt   = '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}'

#region SHARED
# ===========================================================================
#  Shared by the window and the elevated worker: which disks may be wiped,
#  what a disc image holds, stick names and the Windows 11 answer file.
# ===========================================================================
function Format-Size([double]$Bytes) {
    if ($Bytes -ge 1TB) { return '{0:N1} TB' -f ($Bytes / 1TB) }
    if ($Bytes -ge 1GB) { return '{0:N1} GB' -f ($Bytes / 1GB) }
    if ($Bytes -ge 1MB) { return '{0:N0} MB' -f ($Bytes / 1MB) }
    return '{0:N0} KB' -f ([Math]::Max(1.0, $Bytes / 1KB))
}

function Write-StatusFile {
    <# The worker's progress for the window: written to a .tmp file, then swapped in. The window reads it every
       400 ms, so the swap can meet the file open for a moment ("Cannot create a file when that file already
       exists"): try again a few times. A progress update that still can't be written is skipped (the next one
       follows in under a second); the last one (-MustWrite) keeps trying for a few seconds, then gives up loudly. #>
    param([string]$Path, [string]$Json, [switch]$MustWrite)
    $tmp = "$Path.tmp"
    $tries = if ($MustWrite) { 60 } else { 5 }
    for ($i = 1; $i -le $tries; $i++) {
        try {
            [IO.File]::WriteAllText($tmp, $Json, (New-Object Text.UTF8Encoding $false))
            if ([IO.File]::Exists($Path)) { [IO.File]::Replace($tmp, $Path, [NullString]::Value) } else { [IO.File]::Move($tmp, $Path) }
            return $true
        } catch {
            if ($i -eq $tries) { if ($MustWrite) { throw }; return $false }
            Start-Sleep -Milliseconds 50
        }
    }
}

function Read-StatusFile([string]$Path) {
    <# Reads the progress file without locking it, so the worker can always swap in the next one. #>
    $fs = New-Object IO.FileStream $Path, ([IO.FileMode]::Open), ([IO.FileAccess]::Read), ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
    try { return (New-Object IO.StreamReader $fs).ReadToEnd() } finally { $fs.Dispose() }
}

function Add-CopierType {
    <# BumWorker.Copier copies one file in big pieces, reading the next piece while the last one is written,
       so the stick never waits for the disc image. #>
    if ('BumWorker.Copier' -as [type]) { return }
    Add-Type -TypeDefinition @'
using System;
using System.IO;
namespace BumWorker {
    public sealed class Copier : IDisposable {
        private readonly FileStream src, dst;
        private byte[] next, spare;
        private IAsyncResult pending;
        /// <summary>Two buffers of the same size, shared by every file, so nothing big is made per file.</summary>
        public Copier(string from, string to, byte[] bufferA, byte[] bufferB) {
            next = bufferA; spare = bufferB;
            src = new FileStream(from, FileMode.Open, FileAccess.Read, FileShare.Read, 1, FileOptions.Asynchronous | FileOptions.SequentialScan);
            try { dst = new FileStream(to, FileMode.Create, FileAccess.Write, FileShare.None, 1, FileOptions.SequentialScan); }
            catch { src.Dispose(); throw; }
            pending = src.BeginRead(next, 0, next.Length, null, null);
        }
        /// <summary>Writes one piece (while the next is read) and returns its size; 0 when the file is done.</summary>
        public int Step() {
            if (pending == null) return 0;
            int n = src.EndRead(pending); pending = null;
            if (n <= 0) return 0;
            byte[] full = next; next = spare; spare = full;
            pending = src.BeginRead(next, 0, next.Length, null, null);
            dst.Write(full, 0, n);
            return n;
        }
        public void Dispose() {
            if (pending != null) { try { src.EndRead(pending); } catch { /* closing anyway: a failed read no longer matters */ } pending = null; }
            src.Dispose(); dst.Dispose();
        }
    }
}
'@
}

function Get-StepPercent([double]$From, [double]$To, [double]$Done, [double]$Total) {
    <# Where the progress bar is during a step that runs from From% to To%. Doubles throughout: sizes go far past 2 GB. #>
    if ($Total -le 0) { return $From }
    return $From + ($To - $From) * [Math]::Min(1.0, [Math]::Max(0.0, $Done / $Total))
}

function Get-TimeLeft([double]$Done, [double]$Total, [double]$Seconds) {
    <# "about 7 minutes left", from how fast it has gone so far. #>
    $rate = $Done / [Math]::Max(1.0, $Seconds)
    $left = ($Total - $Done) / [Math]::Max(1.0, $rate)
    if ($left -ge 90) { return 'about {0} minutes left' -f [Math]::Ceiling($left / 60.0) }
    return 'under 2 minutes left'
}
function Get-DiskFacts {
    <# What makes a disk off-limits: the disk Windows runs from, disks holding a page file, and each disk's media type. #>
    $windows = @(); $page = @(); $media = @{}
    try {
        $l = $env:SystemDrive.TrimEnd(':', '\')
        $windows += [int](Get-Partition -DriveLetter $l -ErrorAction Stop).DiskNumber
    } catch { Write-Verbose 'Windows disk not found' }
    try {
        foreach ($pf in @(Get-CimInstance Win32_PageFileUsage -ErrorAction Stop)) {
            $pl = ([string]$pf.Name).Substring(0, 1)
            try { $page += [int](Get-Partition -DriveLetter $pl -ErrorAction Stop).DiskNumber } catch { Write-Verbose "page file on $pl" }
        }
    } catch { Write-Verbose 'no page file list' }
    try { foreach ($dd in @(Get-CimInstance Win32_DiskDrive -ErrorAction Stop)) { $media[[int]$dd.Index] = [string]$dd.MediaType } } catch { Write-Verbose 'no media types' }
    return [pscustomobject]@{ WindowsDisks = $windows; PageFileDisks = $page; MediaTypes = $media }
}

function Get-DiskList {
    <# Every disk, with what's needed to decide whether it may be wiped. BUM_FAKE_DISKS=1 gives made-up disks (previews, tests). #>
    param($Facts)
    if ($env:BUM_FAKE_DISKS) {
        return @(
            [pscustomobject]@{ Number = 0; UniqueId = 'FAKE-NVME'; Name = 'Example NVMe SSD'; BusType = 'NVMe'; Size = 1TB; IsSystem = $true; IsBoot = $true; IsOffline = $false; IsWindowsDisk = $true; HasPageFile = $true; MediaType = 'Fixed hard disk media'; Letters = @('C:'); PartitionStyle = 'GPT' }
            [pscustomobject]@{ Number = 1; UniqueId = 'FAKE-SATA'; Name = 'Example SATA drive'; BusType = 'SATA'; Size = 4TB; IsSystem = $false; IsBoot = $false; IsOffline = $false; IsWindowsDisk = $false; HasPageFile = $false; MediaType = 'Fixed hard disk media'; Letters = @('D:'); PartitionStyle = 'GPT' }
            [pscustomobject]@{ Number = 5; UniqueId = 'FAKE-USBHDD'; Name = 'Example USB hard drive'; BusType = 'USB'; Size = 2TB; IsSystem = $false; IsBoot = $false; IsOffline = $false; IsWindowsDisk = $false; HasPageFile = $false; MediaType = 'External hard disk media'; Letters = @('G:'); PartitionStyle = 'GPT' }
            [pscustomobject]@{ Number = 7; UniqueId = 'FAKE-STICK'; Name = 'Example USB stick'; BusType = 'USB'; Size = 30.9GB; IsSystem = $false; IsBoot = $false; IsOffline = $false; IsWindowsDisk = $false; HasPageFile = $false; MediaType = 'Removable Media'; Letters = @('F:'); PartitionStyle = 'MBR' }
        )
    }
    if (-not $Facts) { $Facts = Get-DiskFacts }
    $list = foreach ($d in @(Get-Disk -ErrorAction SilentlyContinue)) {
        $n = [int]$d.Number
        $letters = @(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object { [int][char]$_.DriveLetter -gt 0 } | ForEach-Object { "$($_.DriveLetter):" })
        [pscustomobject]@{
            Number = $n; UniqueId = [string]$d.UniqueId; Name = ([string]$d.FriendlyName).Trim(); BusType = [string]$d.BusType; Size = [double]$d.Size
            IsSystem = [bool]$d.IsSystem; IsBoot = [bool]$d.IsBoot; IsOffline = [bool]$d.IsOffline
            IsWindowsDisk = ($Facts.WindowsDisks -contains $n); HasPageFile = ($Facts.PageFileDisks -contains $n)
            MediaType = [string]$Facts.MediaTypes[$n]; Letters = $letters; PartitionStyle = [string]$d.PartitionStyle
        }
    }
    return @($list)
}

function Get-DiskRefusal {
    <# '' when this disk is a USB stick (or external USB drive) the app may wipe; otherwise why not:
       Internal (not on USB), System (Windows, boot or page file), Fixed (USB but not removable or external),
       Empty (a card reader with no card) or TooBig (over the safe limit; MaxBytes 0 = no limit). #>
    param([Parameter(Mandatory)]$Disk, [double]$MaxBytes = $script:SafeLimit)
    if ($Disk.BusType -ne 'USB') { return 'Internal' }
    if ($Disk.IsSystem -or $Disk.IsBoot -or $Disk.IsWindowsDisk -or $Disk.HasPageFile) { return 'System' }
    if ($Disk.MediaType -notmatch 'Removable|External') { return 'Fixed' }
    if ($Disk.Size -le 0) { return 'Empty' }
    if ($MaxBytes -gt 0 -and $Disk.Size -gt $MaxBytes) { return 'TooBig' }
    return ''
}

function Get-WorkerRefusal {
    <# The worker's last look before wiping: '' when it may go on, otherwise why not.
       Normal run: the disk must pass Get-DiskRefusal and still be the stick that was chosen (same ID).
       Test run (-TestVhd): the disk must be the attached test VHD (a file-backed virtual disk, small) and nothing else. #>
    param([Parameter(Mandatory)]$Disk, [string]$ChosenId, [double]$MaxBytes = $script:SafeLimit, [int]$TestVhdNumber = -1)
    if ($TestVhdNumber -ge 0) {
        if ($Disk.BusType -ne 'File Backed Virtual') { return "Test run: refused a $($Disk.BusType) disk. Only the test VHD may be written." }
        if ($Disk.Number -ne $TestVhdNumber) { return 'Test run: that disk is not the test VHD.' }
        if ($Disk.Size -gt 4GB) { return 'Test run: the test VHD should be 4 GB or smaller.' }
        if ($Disk.IsSystem -or $Disk.IsBoot -or $Disk.IsWindowsDisk -or $Disk.HasPageFile) { return 'Test run: refused a system disk.' }
        return ''
    }
    if ($Disk.BusType -eq 'File Backed Virtual') { return 'That is a virtual disk, not a USB stick. Nothing was wiped.' }
    $why = Get-DiskRefusal -Disk $Disk -MaxBytes $MaxBytes
    if ($why) { return "That drive isn't a USB stick this app may wipe ($why). Nothing was wiped." }
    if ($ChosenId -and $Disk.UniqueId -ne $ChosenId) { return 'The USB stick list has changed since you chose it (a stick was taken out or put in). Nothing was wiped. Choose the stick again.' }
    return ''
}

function Open-IsoRoot {
    <# Opens a disc image read only and returns the folder to read it from. Without -WithLetter it gets no drive
       letter (the \\?\Volume{...}\ path is used), so Explorer and virus checkers don't announce a new drive.
       An image that's already open is used as it is. $script:IsoMountedHere says whether to close it afterwards. #>
    param([string]$Path, [switch]$WithLetter)
    $script:IsoMountedHere = $false
    $img = Get-DiskImage -ImagePath $Path
    if (-not $img.Attached) {
        $m = @{ ImagePath = $Path; StorageType = 'ISO'; Access = 'ReadOnly'; PassThru = $true }
        if (-not $WithLetter) { $m.NoDriveLetter = $true }
        $img = Mount-DiskImage @m
        $script:IsoMountedHere = $true
    }
    for ($i = 0; $i -lt 40; $i++) {
        $v = Get-Volume -DiskImage $img -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($v -and $v.DriveLetter) { return "$($v.DriveLetter):\" }
        if ($v -and $v.Path -and -not $WithLetter) { return [string]$v.Path }
        Start-Sleep -Milliseconds 250
    }
    if ($script:IsoMountedHere) { try { Dismount-DiskImage -ImagePath $Path | Out-Null } catch { Write-Verbose 'already closed' }; $script:IsoMountedHere = $false }
    throw "Windows opened the disc image but it couldn't be read."
}

function Get-IsoLayout {
    <# What a disc image holds, from its (opened) top folder: the kind (Windows installer, Uefi = starts UEFI
       PCs like most Linux images, Bios = older PCs only, Data = nothing that starts a PC), the processor,
       the Windows image file and size, files too big for FAT32, file count and total size. #>
    param([Parameter(Mandatory)][string]$Root, [double]$Fat32Limit = (4GB - 1))
    $files = @(Get-ChildItem -LiteralPath $Root -Recurse -Force -File -Attributes !ReparsePoint -ErrorAction SilentlyContinue)
    $total = [double](($files | Measure-Object -Property Length -Sum).Sum)
    $rel = @{}
    foreach ($f in $files) { $rel[$f.FullName.Substring($Root.TrimEnd('\').Length + 1).ToLowerInvariant()] = $f }
    $wim = ''; $wimSize = 0.0
    foreach ($w in 'sources\install.wim', 'sources\install.esd', 'sources\install.swm') {
        if ($rel.ContainsKey($w)) { $wim = $w; $wimSize = [double]$rel[$w].Length; break }
    }
    $efi = @($rel.Keys | Where-Object { $_ -match '^efi\\boot\\boot(x64|ia32|aa64|arm|riscv64)\.efi$' })
    $arch = ''
    if ($efi -match 'bootx64') { $arch = '64-bit (x64)' } elseif ($efi -match 'bootaa64') { $arch = 'ARM64' } elseif ($efi -match 'bootia32') { $arch = '32-bit (x86)' }
    $bios = [bool]($rel.ContainsKey('bootmgr') -or @($rel.Keys | Where-Object { $_ -match '(^|\\)(isolinux|syslinux)\\' -or $_ -match '^boot\\grub\\i386-pc\\' }).Count)
    $kind = if ($wim -and $rel.ContainsKey('sources\boot.wim')) { 'Windows' } elseif ($efi.Count) { 'Uefi' } elseif ($bios) { 'Bios' } else { 'Data' }
    $big = @($files | Where-Object { $_.Length -gt $Fat32Limit } | ForEach-Object { $_.FullName.Substring($Root.TrimEnd('\').Length + 1) } | Where-Object { $_.ToLowerInvariant() -ne 'sources\install.wim' })
    return [pscustomobject]@{
        Kind = $kind; Arch = $arch; Wim = $wim; WimSize = $wimSize; BigFiles = $big; Files = $files.Count; Total = $total
        HasBootsect = $rel.ContainsKey('boot\bootsect.exe'); HasUnattend = $rel.ContainsKey('autounattend.xml'); Bios = $bios
    }
}

function Test-HybridIso {
    <# True for a "hybrid" disc image: it starts with a partition table, so it can be written to a stick byte for byte. #>
    param([Parameter(Mandatory)][string]$Path)
    try {
        $fs = [IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
        try {
            $b = New-Object byte[] 512
            if ($fs.Read($b, 0, 512) -lt 512) { return $false }
        } finally { $fs.Dispose() }
        if ($b[510] -ne 0x55 -or $b[511] -ne 0xAA) { return $false }
        for ($i = 0; $i -lt 4; $i++) { if ($b[446 + 16 * $i + 4] -ne 0) { return $true } }
        return $false
    } catch { return $false }   # an image that can't be read is treated as not hybrid
}

function Get-SafeLabel {
    <# A name the stick's file system accepts: FAT32 11 plain capitals at most, NTFS 32 characters. #>
    param([string]$Text, [string]$FileSystem = 'FAT32')
    $t = ([string]$Text -replace '[\*\?/\\\|\.,;:\+=\[\]<>"]', ' ' -replace '\s+', ' ').Trim()
    if ($FileSystem -eq 'FAT32') {
        $t = ($t -replace '[^\x20-\x7E]', '').ToUpperInvariant()
        if ($t.Length -gt 11) {
            $cut = $t.Substring(0, 11)
            # Don't leave a one- or two-letter scrap of a cut word: UBUNTU 26 04 1 L gives UBUNTU 26, not UBUNTU 26 0.
            if ($t[11] -ne ' ' -and $cut -match '^(.{4,}) \S{1,2}$') { $cut = $Matches[1] }
            $t = $cut.Trim()
        }
    } elseif ($t.Length -gt 32) { $t = $t.Substring(0, 32).Trim() }
    if (-not $t) { $t = 'BOOT USB' }
    return $t
}

function New-AutoUnattend {
    <# autounattend.xml for Windows 11 Setup, read from the stick's top folder. Only what was ticked:
       -BypassChecks: LabConfig keys in the windowsPE pass (skip the TPM, Secure Boot and memory checks);
       -LocalAccount: BypassNRO in the specialize pass and no online-account screens in oobeSystem.
       Nothing else is answered, so Setup still asks every usual question (language, edition, disk, account). #>
    param([bool]$BypassChecks, [bool]$LocalAccount)
    $sb = New-Object Text.StringBuilder
    $ns = 'publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance"'
    [void]$sb.AppendLine('<?xml version="1.0" encoding="utf-8"?>')
    [void]$sb.AppendLine("<!-- Made by $script:AppName v$script:AppVersion ($script:RepoUrl). Windows Setup reads this file from the stick.")
    [void]$sb.AppendLine('     It only changes what was ticked in the app; Setup still asks all its usual questions. -->')
    [void]$sb.AppendLine('<unattend xmlns="urn:schemas-microsoft-com:unattend">')
    if ($BypassChecks) {
        [void]$sb.AppendLine('  <settings pass="windowsPE">')
        foreach ($arch in 'amd64', 'arm64') {
            [void]$sb.AppendLine("    <component name=`"Microsoft-Windows-Setup`" processorArchitecture=`"$arch`" $ns>")
            [void]$sb.AppendLine('      <RunSynchronous>')
            $order = 1
            foreach ($k in 'BypassTPMCheck', 'BypassSecureBootCheck', 'BypassRAMCheck') {
                [void]$sb.AppendLine("        <RunSynchronousCommand wcm:action=`"add`"><Order>$order</Order><Path>reg add HKLM\SYSTEM\Setup\LabConfig /v $k /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>")
                $order++
            }
            [void]$sb.AppendLine('      </RunSynchronous>')
            [void]$sb.AppendLine('    </component>')
        }
        [void]$sb.AppendLine('  </settings>')
    }
    if ($LocalAccount) {
        [void]$sb.AppendLine('  <settings pass="specialize">')
        foreach ($arch in 'amd64', 'arm64') {
            [void]$sb.AppendLine("    <component name=`"Microsoft-Windows-Deployment`" processorArchitecture=`"$arch`" $ns>")
            [void]$sb.AppendLine('      <RunSynchronous>')
            [void]$sb.AppendLine('        <RunSynchronousCommand wcm:action="add"><Order>1</Order><Path>reg add HKLM\SOFTWARE\Microsoft\Windows\CurrentVersion\OOBE /v BypassNRO /t REG_DWORD /d 1 /f</Path></RunSynchronousCommand>')
            [void]$sb.AppendLine('      </RunSynchronous>')
            [void]$sb.AppendLine('    </component>')
        }
        [void]$sb.AppendLine('  </settings>')
        [void]$sb.AppendLine('  <settings pass="oobeSystem">')
        foreach ($arch in 'amd64', 'arm64') {
            [void]$sb.AppendLine("    <component name=`"Microsoft-Windows-Shell-Setup`" processorArchitecture=`"$arch`" $ns>")
            [void]$sb.AppendLine('      <OOBE><HideOnlineAccountScreens>true</HideOnlineAccountScreens></OOBE>')
            [void]$sb.AppendLine('    </component>')
        }
        [void]$sb.AppendLine('  </settings>')
    }
    [void]$sb.AppendLine('</unattend>')
    return $sb.ToString()
}
#endregion SHARED

#region WORKER
# ===========================================================================
#  The elevated worker: looks at the stick once more, wipes it, writes it.
#  No window; it reports through the status file named in the job.
# ===========================================================================
function Invoke-UsbWorker {
    param([Parameter(Mandatory)][string]$JobPath, [string]$TestVhd, [string]$TestFolder)
    $env:BUM_FAKE_DISKS = $null   # the worker only ever looks at real disks (made-up ones are for previews)
    $job = Get-Content -LiteralPath $JobPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $statusPath = [string]$job.StatusPath
    $cancelPath = [string]$job.CancelPath
    $logPath = [string]$job.LogPath
    $testRun = [bool]($TestVhd -or $TestFolder)
    function Write-WorkLog([string]$Text) {
        try { Add-Content -LiteralPath $logPath -Value ('{0}  [worker] {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Text) -Encoding UTF8 } catch { Write-Verbose 'no log' }
    }
    function Set-WorkStatus([string]$Step, [double]$Percent, [string]$Text, [string]$Problem = '', [switch]$Done, [string]$Letter = '', [string]$Note = '') {
        $o = [ordered]@{ Step = $Step; Percent = [Math]::Round($Percent, 1); Text = $Text; Problem = $Problem; Done = [bool]$Done; Letter = $Letter; Note = $Note; Time = (Get-Date).ToString('o') }
        Write-StatusFile -Path $statusPath -Json (ConvertTo-Json -InputObject $o) -MustWrite:($Done -or $Problem)
    }
    function Test-Cancel { if (Test-Path -LiteralPath $cancelPath) { throw [OperationCanceledException]::new('Stopped. The stick is only partly made: make it again before you use it.') } }
    function Get-Letter($Partition) {
        $c = [int][char]$Partition.DriveLetter
        if ($c -gt 0) { return [string][char]$c }
        return ''
    }
    function Wait-Letter([int]$Disk, [int]$PartNo) {
        $l = ''
        for ($i = 0; $i -lt 60 -and -not $l; $i++) {
            $l = Get-Letter (Get-Partition -DiskNumber $Disk -PartitionNumber $PartNo)
            if (-not $l) {
                if ($i -eq 4) { Add-PartitionAccessPath -DiskNumber $Disk -PartitionNumber $PartNo -AssignDriveLetter -ErrorAction SilentlyContinue }
                Start-Sleep -Milliseconds 500
            }
        }
        return $l
    }
    function Get-CheckedDisk {
        <# Looks at the chosen disk again, right now, and stops unless it may be wiped. #>
        $n = [int]$job.DiskNumber
        $vhdNo = -1
        if ($TestVhd) {
            $img = Get-DiskImage -ImagePath $TestVhd
            if (-not $img.Attached -or $null -eq $img.Number) { throw 'Test run: the test VHD is not attached.' }
            $vhdNo = [int]$img.Number
        }
        $info = @(Get-DiskList | Where-Object { $_.Number -eq $n })
        if (-not $info.Count) { throw 'That USB stick is not there any more. Nothing was wiped.' }
        $why = Get-WorkerRefusal -Disk $info[0] -ChosenId ([string]$job.DiskId) -MaxBytes ([double]$job.MaxBytes) -TestVhdNumber $vhdNo
        if ($why) { throw $why }
        return $info[0]
    }

    $mountedHere = $false
    $iso = [string]$job.IsoPath
    $fat32Limit = $script:Fat32FileLimit
    $splitMB = $script:SplitMB
    if ($testRun -and $job.TestFat32Limit) { $fat32Limit = [double]$job.TestFat32Limit }   # tests: small files count as "too big", to try the split
    if ($testRun -and $job.TestSplitMB) { $splitMB = [int]$job.TestSplitMB }
    try {
        Write-WorkLog "Started: mode $($job.Mode), disk $($job.DiskNumber), $($job.Scheme) $($job.FileSystem), ISO $iso$(if ($TestVhd) { ", TEST VHD $TestVhd" })$(if ($TestFolder) { ", TEST FOLDER $TestFolder" })"
        if ($TestFolder) {
            $tempRoot = [IO.Path]::GetFullPath([IO.Path]::GetTempPath())
            if (-not ([IO.Path]::GetFullPath($TestFolder)).StartsWith($tempRoot, [StringComparison]::OrdinalIgnoreCase)) { throw 'Test run: the test folder must be inside %TEMP%.' }
        }
        if ($job.Mode -eq 'Raw') {
            # ------------------------------------------------------------------
            #  Raw disk image (dd mode): the image byte for byte onto the stick.
            # ------------------------------------------------------------------
            if ($TestFolder) { throw 'Test run: a raw image needs the test VHD, not a folder.' }
            $isoLen = (Get-Item -LiteralPath $iso).Length
            $disk = Get-CheckedDisk
            if ($disk.Size -lt $isoLen) { throw ('The stick is too small: it holds {0} and the image is {1}.' -f (Format-Size $disk.Size), (Format-Size $isoLen)) }
            $n = [int]$disk.Number
            Set-WorkStatus 'Wipe' 2 "Wiping $($disk.Name)..."
            Write-WorkLog "Raw write to disk $n ($($disk.Name), $(Format-Size $disk.Size), $($disk.BusType))"
            $d = Get-Disk -Number $n
            if ($d.IsOffline) { Set-Disk -Number $n -IsOffline $false }
            if ($d.IsReadOnly) { Set-Disk -Number $n -IsReadOnly $false }
            if ($d.PartitionStyle -ne 'RAW') { Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false }
            Test-Cancel
            if (-not ('BumWorker.RawDisk' -as [type])) {
                Add-Type -TypeDefinition @'
using System;
using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
namespace BumWorker {
    public static class RawDisk {
        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa, uint disposition, uint flags, IntPtr template);
        public static FileStream Open(int number, bool write) {
            uint access = write ? 0xC0000000u : 0x80000000u;          // read and write, or read
            uint flags = write ? 0x80000000u : 0u;                    // write through: straight to the stick
            SafeFileHandle h = CreateFile(@"\\.\PhysicalDrive" + number, access, 3u, IntPtr.Zero, 3u, flags, IntPtr.Zero);
            if (h.IsInvalid) { throw new Win32Exception(Marshal.GetLastWin32Error()); }
            return new FileStream(h, write ? FileAccess.ReadWrite : FileAccess.Read, 4096);
        }
    }
}
'@
            }
            $chunk = 4MB
            $sha = [Security.Cryptography.SHA256]::Create()
            $in = [IO.File]::OpenRead($iso)
            $out = [BumWorker.RawDisk]::Open($n, $true)
            $first = $null
            try {
                $buf = New-Object byte[] $chunk
                $done = 0.0
                $tick = [Diagnostics.Stopwatch]::StartNew(); $start = [Diagnostics.Stopwatch]::StartNew()
                $pos = 0L
                while (($r = $in.Read($buf, 0, $chunk)) -gt 0) {
                    while ($r -lt $chunk -and $pos + $r -lt $isoLen) { $more = $in.Read($buf, $r, $chunk - $r); if ($more -le 0) { break }; $r += $more }
                    [void]$sha.TransformBlock($buf, 0, $r, $null, 0)
                    $len = [int]([Math]::Ceiling($r / 512.0) * 512)          # whole sectors
                    if ($len -gt $r) { [Array]::Clear($buf, $r, $len - $r) }
                    if ($pos -eq 0) {
                        # The start of the image (its partition table) goes on last, so Windows doesn't
                        # open the stick's new partitions while the rest is still being written.
                        $first = New-Object byte[] $len; [Array]::Copy($buf, $first, $len)
                    } else {
                        $out.Position = $pos; $out.Write($buf, 0, $len)
                    }
                    $pos += $r; $done += $r
                    if ($tick.ElapsedMilliseconds -ge 500) {
                        $tick.Restart(); Test-Cancel
                        $rate = $done / [Math]::Max(1.0, $start.Elapsed.TotalSeconds)
                        Set-WorkStatus 'Write' (Get-StepPercent 5 85 $done $isoLen) ('Writing the image: {0} of {1}, {2} MB/s' -f (Format-Size $done), (Format-Size $isoLen), [Math]::Round($rate / 1MB, 1))
                    }
                }
                [void]$sha.TransformFinalBlock((New-Object byte[] 0), 0, 0)
                if ($first) { $out.Position = 0; $out.Write($first, 0, $first.Length) }
                $out.Flush()
            } finally { $out.Dispose(); $in.Dispose() }
            $isoHash = [BitConverter]::ToString($sha.Hash)
            Write-WorkLog ('Wrote {0} in {1:N0} s' -f (Format-Size $isoLen), $start.Elapsed.TotalSeconds)
            $note = ''
            if ($job.Check) {
                Set-WorkStatus 'Check' 86 'Checking the stick against the image...'
                $sha2 = [Security.Cryptography.SHA256]::Create()
                $rd = [BumWorker.RawDisk]::Open($n, $false)
                try {
                    $buf = New-Object byte[] $chunk
                    $left = [long]$isoLen; $read = 0.0
                    while ($left -gt 0) {
                        $want = [int][Math]::Min([long]$chunk, [long]([Math]::Ceiling($left / 512.0) * 512))
                        $got = $rd.Read($buf, 0, $want)
                        if ($got -le 0) { break }
                        $use = [int][Math]::Min([long]$got, $left)
                        [void]$sha2.TransformBlock($buf, 0, $use, $null, 0)
                        $left -= $use; $read += $use
                        if ($tick.ElapsedMilliseconds -ge 500) { $tick.Restart(); Test-Cancel; Set-WorkStatus 'Check' (Get-StepPercent 86 98 $read $isoLen) ('Checking: {0} of {1}' -f (Format-Size $read), (Format-Size $isoLen)) }
                    }
                    [void]$sha2.TransformFinalBlock((New-Object byte[] 0), 0, 0)
                } finally { $rd.Dispose() }
                if ($left -gt 0 -or [BitConverter]::ToString($sha2.Hash) -ne $isoHash) { throw "The check found the stick doesn't match the image. The stick may be failing: try another one." }
                $note = 'Checked: the stick matches the image byte for byte.'
                Write-WorkLog $note
            }
            try { Update-Disk -Number $n -ErrorAction Stop } catch { Write-WorkLog "Update-Disk: $($_.Exception.Message)" }
            Start-Sleep -Milliseconds 1500
            $letter = ''
            $p = @(Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Where-Object { [int][char]$_.DriveLetter -gt 0 } | Select-Object -First 1)
            if ($p.Count) { $letter = Get-Letter $p[0] }
            Write-WorkLog 'Finished (raw)'
            Set-WorkStatus 'Done' 100 'The stick is ready.' -Done -Letter $letter -Note $note
            return
        }

        # ----------------------------------------------------------------------
        #  Files: open the image, check it fits, wipe, partition, format, copy.
        # ----------------------------------------------------------------------
        Set-WorkStatus 'Iso' 1 'Opening the disc image...'
        # Opened without a drive letter (read through its \\?\Volume{...}\ path), so Explorer and virus checkers
        # don't pop up a "new drive" notice for it.
        $src = Open-IsoRoot $iso
        $mountedHere = $script:IsoMountedHere
        $layout = Get-IsoLayout -Root $src -Fat32Limit $fat32Limit
        if ($job.FileSystem -eq 'FAT32' -and $layout.Wim -eq 'sources\install.wim' -and $layout.WimSize -gt $fat32Limit -and $src.StartsWith('\\?\')) {
            # DISM splits install.wim from a drive letter, so this one case opens it again with a letter.
            if ($mountedHere) { Dismount-DiskImage -ImagePath $iso | Out-Null }
            $src = Open-IsoRoot $iso -WithLetter
            $mountedHere = $script:IsoMountedHere
        }
        Write-WorkLog ("Image: {0}, {1} files, {2}{3}, read from {4}" -f $layout.Kind, $layout.Files, (Format-Size $layout.Total), $(if ($layout.Wim) { ", Windows image $($layout.Wim) ($(Format-Size $layout.WimSize))" } else { '' }), $(if ($src.StartsWith('\\?\')) { 'the image (no drive letter)' } else { $src }))
        $fat = $job.FileSystem -eq 'FAT32'
        $split = $fat -and $layout.Wim -eq 'sources\install.wim' -and $layout.WimSize -gt $fat32Limit
        if ($fat) {
            if ($layout.Wim -eq 'sources\install.esd' -and $layout.WimSize -gt $fat32Limit) { throw "install.esd is $(Format-Size $layout.WimSize), too big for FAT32 and it can't be split. Choose NTFS." }
            if ($layout.BigFiles.Count) { throw "$($layout.BigFiles[0]) is bigger than 4 GB, which FAT32 can't hold. Choose NTFS (or a raw disk image, if the image allows it)." }
        }
        $all = @(Get-ChildItem -LiteralPath $src -Recurse -Force -File -Attributes !ReparsePoint)
        $dirs = @(Get-ChildItem -LiteralPath $src -Recurse -Force -Directory -Attributes !ReparsePoint)
        $files = @($all | Where-Object { -not ($split -and $_.FullName.Substring($src.Length).ToLowerInvariant() -eq 'sources\install.wim') })
        $total = [double](($files | Measure-Object -Property Length -Sum).Sum)
        $wimPath = Join-Path $src 'sources\install.wim'
        Test-Cancel

        $n = -1
        if ($TestFolder) {
            $dest = $TestFolder.TrimEnd('\') + '\'
            if (-not (Test-Path -LiteralPath $dest)) { New-Item -ItemType Directory -Path $dest -Force | Out-Null }
            $letter = ''
            Write-WorkLog "TEST: copying into $dest (no disk touched)"
        } else {
            $disk = Get-CheckedDisk
            $n = [int]$disk.Number
            if ($disk.Size -lt ($layout.Total + 64MB)) { throw ('The stick is too small: it holds {0} and the image needs {1}.' -f (Format-Size $disk.Size), (Format-Size $layout.Total)) }
            Set-WorkStatus 'Wipe' 3 "Wiping $($disk.Name)..."
            Write-WorkLog "Wiping disk $n ($($disk.Name), $(Format-Size $disk.Size), $($disk.BusType), was $($disk.PartitionStyle))"
            $d = Get-Disk -Number $n
            if ($d.IsOffline) { Set-Disk -Number $n -IsOffline $false }
            if ($d.IsReadOnly) { Set-Disk -Number $n -IsReadOnly $false }
            if ($d.PartitionStyle -ne 'RAW') { Clear-Disk -Number $n -RemoveData -RemoveOEM -Confirm:$false }
            # Removable sticks often stay MBR (not RAW) after Clear-Disk, and Initialize-Disk then fails with
            # "already initialized": only initialise a RAW disk, otherwise switch its partition style.
            $scheme = if ($job.Scheme -eq 'MBR') { 'MBR' } else { 'GPT' }
            $d = Get-Disk -Number $n
            if ($d.PartitionStyle -eq 'RAW') { Initialize-Disk -Number $n -PartitionStyle $scheme }
            elseif ($d.PartitionStyle -ne $scheme) { Set-Disk -Number $n -PartitionStyle $scheme }
            Get-Partition -DiskNumber $n -ErrorAction SilentlyContinue | Remove-Partition -Confirm:$false -ErrorAction SilentlyContinue
            Write-WorkLog "Ready to partition: $((Get-Disk -Number $n).PartitionStyle)"
            $np = @{ DiskNumber = $n; AssignDriveLetter = $true }
            if ($fat -and $disk.Size -gt ($script:MaxFat32Part + 16MB)) { $np.Size = $script:MaxFat32Part } else { $np.UseMaximumSize = $true }
            if ($scheme -eq 'GPT') { $np.GptType = $script:BasicDataGpt }
            else { $np.MbrType = $(if ($fat) { 'FAT32' } else { 'IFS' }); $np.IsActive = $true }
            $part = New-Partition @np
            Set-WorkStatus 'Format' 5 "Formatting the stick ($($job.FileSystem))..."
            $label = Get-SafeLabel ([string]$job.Label) ([string]$job.FileSystem)
            $fv = @{ Partition = $part; FileSystem = [string]$job.FileSystem; NewFileSystemLabel = $label; Confirm = $false; Force = $true }
            # FAT32 on 8 GB or more: 32 KB blocks (Windows picks 16 KB), so the stick does fewer, bigger writes.
            if ($fat -and $part.Size -ge 8GB) { $fv.AllocationUnitSize = 32KB }
            $null = Format-Volume @fv
            $letter = Wait-Letter $n $part.PartitionNumber
            if (-not $letter) { throw "The stick was formatted but Windows didn't give it a drive letter. Take it out, put it back and make it again." }
            $dest = "$($letter):\"
            Write-WorkLog "Formatted $($job.FileSystem) '$label' as $dest"
        }
        Test-Cancel

        # Copy in 16 MB pieces, reading the next piece from the image while the stick writes the last one.
        foreach ($dd in $dirs) { [void][IO.Directory]::CreateDirectory((Join-Path $dest $dd.FullName.Substring($src.Length))) }
        Add-CopierType
        $bufA = New-Object byte[] (16MB); $bufB = New-Object byte[] (16MB)
        $done = 0.0; $count = 0
        $tick = [Diagnostics.Stopwatch]::StartNew(); $start = [Diagnostics.Stopwatch]::StartNew()
        $copyEnd = if ($split) { 70 } else { 90 }
        foreach ($f in $files) {
            $count++
            $rel = $f.FullName.Substring($src.Length)
            $to = Join-Path $dest $rel
            $cp = New-Object BumWorker.Copier $f.FullName, $to, $bufA, $bufB
            try {
                while (($r = $cp.Step()) -gt 0) {
                    $done += $r
                    if ($tick.ElapsedMilliseconds -ge 400) {
                        $tick.Restart()
                        Test-Cancel
                        $when = Get-TimeLeft $done $total $start.Elapsed.TotalSeconds
                        Set-WorkStatus 'Copy' (Get-StepPercent 7 $copyEnd $done $total) ('Copying {0} (file {1} of {2})' -f $rel, $count, $files.Count) -Note ('{0} of {1}, {2}' -f (Format-Size $done), (Format-Size $total), $when)
                    }
                }
            } finally { $cp.Dispose() }
        }
        Write-WorkLog ('Copied {0} files, {1} in {2:N0} s ({3:N1} MB/s)' -f $files.Count, (Format-Size $total), $start.Elapsed.TotalSeconds, ($total / 1MB / [Math]::Max(1.0, $start.Elapsed.TotalSeconds)))

        # A Windows install.wim over 4 GB on FAT32: DISM splits it into install.swm, install2.swm ...
        if ($split) {
            Test-Cancel
            $swm = Join-Path $dest 'sources\install.swm'
            $dismLog = Join-Path (Split-Path -Parent $logPath) 'dism-split.log'
            Write-WorkLog "Splitting install.wim ($(Format-Size $layout.WimSize)) into $splitMB MB parts"
            $dism = Join-Path $env:SystemRoot 'System32\dism.exe'
            $psi = New-Object Diagnostics.ProcessStartInfo $dism
            $psi.Arguments = "/Split-Image /ImageFile:`"$wimPath`" /SWMFile:`"$swm`" /FileSize:$splitMB /LogPath:`"$dismLog`""
            $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
            $p = [Diagnostics.Process]::Start($psi)
            while (-not $p.WaitForExit(500)) {
                if (Test-Path -LiteralPath $cancelPath) { try { $p.Kill() } catch { Write-WorkLog 'DISM already gone' }; Test-Cancel }
                $made = [double]((Get-ChildItem -LiteralPath (Join-Path $dest 'sources') -Filter 'install*.swm' -File -ErrorAction SilentlyContinue | Measure-Object -Property Length -Sum).Sum)
                Set-WorkStatus 'Split' (Get-StepPercent 70 90 $made $layout.WimSize) 'Splitting install.wim so it fits on FAT32...' -Note ('{0} of {1}' -f (Format-Size $made), (Format-Size $layout.WimSize))
            }
            if ($p.ExitCode -ne 0) { throw "DISM couldn't split install.wim (code $($p.ExitCode)). Its log is $dismLog. Choose NTFS instead." }
            $parts = @(Get-ChildItem -LiteralPath (Join-Path $dest 'sources') -Filter 'install*.swm' -File)
            Write-WorkLog "Split into $($parts.Count) parts: $(($parts | ForEach-Object Name) -join ', ')"
        }

        # Windows 11 extras
        if ($layout.Kind -eq 'Windows' -and ($job.BypassChecks -or $job.LocalAccount)) {
            Set-WorkStatus 'Extras' 91 'Adding the Windows 11 setup answers (autounattend.xml)...'
            $xml = New-AutoUnattend -BypassChecks ([bool]$job.BypassChecks) -LocalAccount ([bool]$job.LocalAccount)
            [IO.File]::WriteAllText((Join-Path $dest 'autounattend.xml'), $xml, (New-Object Text.UTF8Encoding $false))
            Write-WorkLog "Wrote autounattend.xml (checks skipped: $([bool]$job.BypassChecks), local account: $([bool]$job.LocalAccount))$(if ($layout.HasUnattend) { ', in place of the image''s own' })"
        }
        # Older PCs (MBR): Windows' boot code on the stick, from the image's own bootsect.exe.
        if ($n -ge 0 -and $job.Scheme -eq 'MBR' -and $layout.Kind -eq 'Windows' -and $layout.HasBootsect) {
            if ($testRun) { Write-WorkLog 'TEST: bootsect /nt60 skipped (made-up image)' }
            else {
                Set-WorkStatus 'Boot' 92 'Adding the boot code for older PCs...'
                $bs = Join-Path $src 'boot\bootsect.exe'
                $out = & $bs /nt60 "$($letter):" /force /mbr 2>&1
                Write-WorkLog "bootsect (exit $LASTEXITCODE): $(($out | Out-String).Trim() -replace '\s+', ' ')"
            }
        }
        if ($letter) { Write-VolumeCache -DriveLetter $letter -ErrorAction SilentlyContinue }

        # Check after: every file's size and contents against the image.
        $note = ''
        if ($job.Check) {
            Set-WorkStatus 'Check' 93 'Checking the stick against the image...'
            if ($n -ge 0) {
                # Offline and back online, so the check reads the stick itself and not Windows' memory of it.
                Set-Disk -Number $n -IsOffline $true; Start-Sleep -Milliseconds 800; Set-Disk -Number $n -IsOffline $false
                $p1 = Get-Partition -DiskNumber $n | Where-Object { $_.Type -notin 'Reserved', 'Unknown' } | Select-Object -First 1
                $letter = Wait-Letter $n $p1.PartitionNumber
                if (-not $letter) { throw "The stick didn't come back after the check started. Take it out, put it back and check it again." }
                $dest = "$($letter):\"
            }
            $bad = @(); $checked = 0.0
            $tick.Restart()
            foreach ($f in $files) {
                $rel = $f.FullName.Substring($src.Length)
                $to = Join-Path $dest $rel
                if (-not (Test-Path -LiteralPath $to -PathType Leaf) -or (Get-Item -LiteralPath $to -Force).Length -ne $f.Length) { $bad += $rel; continue }
                if ((Get-FileHash -LiteralPath $to -Algorithm SHA256).Hash -ne (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash) { $bad += $rel }
                $checked += $f.Length
                if ($tick.ElapsedMilliseconds -ge 400) { $tick.Restart(); Test-Cancel; Set-WorkStatus 'Check' (Get-StepPercent 93 99 $checked $total) "Checking $rel" -Note ('{0} of {1}' -f (Format-Size $checked), (Format-Size $total)) }
            }
            if ($split -and -not (Test-Path -LiteralPath (Join-Path $dest 'sources\install.swm'))) { $bad += 'sources\install.swm' }
            if ($bad.Count) {
                Write-WorkLog "Check: $($bad.Count) differ, first $($bad[0])"
                throw "The check found $($bad.Count) file(s) that don't match the image (the first is $($bad[0])). The stick may be failing: try another one."
            }
            $note = "Checked: all $($files.Count) files match the image."
            Write-WorkLog $note
        }
        if ($mountedHere) { Dismount-DiskImage -ImagePath $iso | Out-Null; $mountedHere = $false }
        Write-WorkLog 'Finished'
        Set-WorkStatus 'Done' 100 'The stick is ready.' -Done -Letter $letter -Note $note
    } catch {
        $msg = $_.Exception.Message
        Write-WorkLog "Problem: $msg $($_.InvocationInfo.PositionMessage)"
        if ($mountedHere) { try { Dismount-DiskImage -ImagePath $iso | Out-Null } catch { Write-WorkLog 'ISO left open' } }
        Set-WorkStatus 'Failed' 0 '' -Problem $msg -Done
    }
}

if ($UsbJob) {
    Invoke-UsbWorker -JobPath $UsbJob -TestVhd $TestVhd -TestFolder $TestFolder
    return
}
#endregion WORKER

# ---------------------------------------------------------------------------
#  Where is everything? No exe: this script runs from Source\src\ (while
#  developing) or from a release folder, Builds\Bootable USB Maker v<version>\
#  (or wherever the release zip was unpacked), with assets\ beside it.
# ---------------------------------------------------------------------------
# WPF needs an STA thread. Started any other way, restart in Windows PowerShell with -STA.
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"")
    return
}

# One taskbar button with the tool's own icon (not PowerShell's), and pinning it pins the tool.
try {
    Add-Type -Namespace 'HomeTool' -Name 'Shell' -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SetCurrentProcessExplicitAppUserModelID(string appId);'
    [void][HomeTool.Shell]::SetCurrentProcessExplicitAppUserModelID($script:AppId)
} catch { Write-Verbose "No taskbar ID: $($_.Exception.Message)" }

$script:ProgramDir = Split-Path -Parent $PSCommandPath
$script:AssetsDir  = @((Join-Path $script:ProgramDir 'assets'), (Join-Path (Split-Path -Parent $script:ProgramDir) 'assets')) |
    Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
if (-not $script:AssetsDir) { $script:AssetsDir = Join-Path $script:ProgramDir 'assets' }

function Get-DataDir {
    <# Public tool: %APPDATA%\<App Name>. BUM_DATA_DIR overrides it (for tests). #>
    if ($env:BUM_DATA_DIR) { return $env:BUM_DATA_DIR }
    return (Join-Path $env:APPDATA $script:AppName)
}
$script:DataDir      = Get-DataDir
$script:SettingsPath = Join-Path $script:DataDir 'settings.json'
$script:LogDir       = Join-Path $script:DataDir 'logs'
$script:LogPath      = Join-Path $script:LogDir ((Get-Date).ToString('yyyy-MM-dd') + '.log')
foreach ($d in $script:DataDir, $script:LogDir) { if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Path $d -Force | Out-Null } }

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Xaml

# Folder picker: when this tool needs the user to choose a folder, use
#   $dlg = New-Object HomeTools.FolderDialog; $dlg.Description = '...'; if ($dlg.ShowDialog() -eq 'OK') { $dlg.SelectedPath }
# (Windows' own Explorer-style box), never System.Windows.Forms.FolderBrowserDialog.
# ---------------------------------------------------------------------------
#  Home Tools folder picker (shared helper, v1.00)
#
#  Windows' own Explorer-style "Select Folder" box (IFileOpenDialog with
#  FOS_PICKFOLDERS) in place of the old "Browse For Folder" tree.
#
#  HomeTools.FolderDialog has the same members as
#  System.Windows.Forms.FolderBrowserDialog, so a tool swaps
#      New-Object System.Windows.Forms.FolderBrowserDialog
#  for
#      New-Object HomeTools.FolderDialog
#  and keeps the rest of its code (Description, SelectedPath, ShowDialog,
#  Dispose, the "-eq 'OK'" checks).
#
#  - Description becomes the box's title; SelectedPath is where it opens
#    (or the nearest folder above it that still exists).
#  - ShowDialog() / ShowDialog($owner): $owner can be a WinForms form, a WPF
#    window, a window handle or nothing (then the active window owns it).
#  - Returns [System.Windows.Forms.DialogResult] OK / Cancel when WinForms is
#    loaded, or the text 'OK' / 'Cancel' when it isn't (compares the same).
#  - No generic collections, so it compiles in Windows PowerShell 5.1 and
#    PowerShell 7 alike.
#
#  Canonical copy: E:\Created\_shared\Folder-Picker\Folder-Picker.ps1.
#  Tools are single-file builds, so each tool carries its own copy of this block.
# ---------------------------------------------------------------------------
if (-not ('HomeTools.FolderDialog' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
namespace HomeTools {
    [ComImport, Guid("DC1C5A9C-E88A-4dde-A5A1-60F82A20AEF7")] internal class FileOpenDialogCom { }
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IShellItem {
        void BindToHandler(IntPtr pbc, ref Guid bhid, ref Guid riid, out IntPtr ppv);
        void GetParent(out IShellItem ppsi);
        void GetDisplayName(uint sigdnName, [MarshalAs(UnmanagedType.LPWStr)] out string ppszName);
        void GetAttributes(uint sfgaoMask, out uint psfgaoAttribs);
        void Compare(IShellItem psi, uint hint, out int piOrder);
    }
    [ComImport, Guid("42f85136-db7e-439c-85f1-e4075d135fc8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IFileOpenDialog {
        [PreserveSig] int Show(IntPtr parent);
        void SetFileTypes(uint cFileTypes, IntPtr rgFilterSpec);
        void SetFileTypeIndex(uint iFileType);
        void GetFileTypeIndex(out uint piFileType);
        void Advise(IntPtr pfde, out uint pdwCookie);
        void Unadvise(uint dwCookie);
        void SetOptions(uint fos);
        void GetOptions(out uint pfos);
        void SetDefaultFolder(IShellItem psi);
        void SetFolder(IShellItem psi);
        void GetFolder(out IShellItem ppsi);
        void GetCurrentSelection(out IShellItem ppsi);
        void SetFileName([MarshalAs(UnmanagedType.LPWStr)] string pszName);
        void GetFileName([MarshalAs(UnmanagedType.LPWStr)] out string pszName);
        void SetTitle([MarshalAs(UnmanagedType.LPWStr)] string pszTitle);
        void SetOkButtonLabel([MarshalAs(UnmanagedType.LPWStr)] string pszText);
        void SetFileNameLabel([MarshalAs(UnmanagedType.LPWStr)] string pszLabel);
        void GetResult(out IShellItem ppsi);
    }
    public class FolderDialog : IDisposable {
        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        private static extern void SHCreateItemFromParsingName(string pszPath, IntPtr pbc, ref Guid riid, out IShellItem ppv);
        [DllImport("user32.dll")] private static extern IntPtr GetActiveWindow();

        public string Description = "";
        public string SelectedPath = "";
        public string InitialDirectory = "";
        public string OkButtonLabel = "";
        public bool ShowNewFolderButton = true;      // kept for FolderBrowserDialog code; the new box always has New folder
        public bool UseDescriptionForTitle = true;
        public bool AutoUpgradeEnabled = true;      // kept for FolderBrowserDialog code; always the new box
        public object RootFolder;                    // kept for FolderBrowserDialog code; not used
        public object Tag;

        public object ShowDialog() { return ShowDialog(null); }

        public object ShowDialog(object owner) {
            IFileOpenDialog dlg = (IFileOpenDialog)new FileOpenDialogCom();
            try {
                uint options;
                dlg.GetOptions(out options);
                dlg.SetOptions(options | 0x20 | 0x40 | 0x800);   // pick folders, file system only, must exist
                if (!string.IsNullOrEmpty(Description)) { dlg.SetTitle(Description.Replace("\r", " ").Replace("\n", " ")); }
                if (!string.IsNullOrEmpty(OkButtonLabel)) { dlg.SetOkButtonLabel(OkButtonLabel); }
                string start = NearestFolder(string.IsNullOrEmpty(SelectedPath) ? InitialDirectory : SelectedPath);
                if (start != null) {
                    try { Guid g = typeof(IShellItem).GUID; IShellItem item; SHCreateItemFromParsingName(start, IntPtr.Zero, ref g, out item); dlg.SetFolder(item); }
                    catch (Exception) { }
                }
                if (dlg.Show(OwnerHandle(owner)) != 0) { return Result("Cancel"); }
                IShellItem result;
                dlg.GetResult(out result);
                string path;
                result.GetDisplayName(0x80058000, out path);   // SIGDN_FILESYSPATH
                SelectedPath = path;
                return Result("OK");
            } finally { Marshal.ReleaseComObject(dlg); }
        }

        public void Reset() { Description = ""; SelectedPath = ""; InitialDirectory = ""; OkButtonLabel = ""; }
        public void Dispose() { }

        private static string NearestFolder(string path) {
            try {
                string p = string.IsNullOrEmpty(path) ? null : path.Trim().Trim('"');
                while (!string.IsNullOrEmpty(p)) {
                    if (Directory.Exists(p)) { return p; }
                    p = Path.GetDirectoryName(p);
                }
            } catch (Exception) { }
            return null;
        }

        private static IntPtr OwnerHandle(object owner) {
            try {
                if (owner is IntPtr) { return (IntPtr)owner; }
                if (owner != null) {
                    PropertyInfo h = owner.GetType().GetProperty("Handle");
                    if (h != null && h.PropertyType == typeof(IntPtr)) { return (IntPtr)h.GetValue(owner, null); }
                    Type helper = FindType("System.Windows.Interop.WindowInteropHelper");   // WPF window
                    if (helper != null) {
                        object w = Activator.CreateInstance(helper, new object[] { owner });
                        return (IntPtr)helper.GetProperty("Handle").GetValue(w, null);
                    }
                }
            } catch (Exception) { }
            return GetActiveWindow();
        }

        private static object Result(string name) {
            Type t = FindType("System.Windows.Forms.DialogResult");
            if (t != null) { return Enum.Parse(t, name); }
            return name;
        }

        private static Type FindType(string fullName) {
            foreach (Assembly a in AppDomain.CurrentDomain.GetAssemblies()) {
                Type t = a.GetType(fullName, false);
                if (t != null) { return t; }
            }
            return null;
        }
    }
}
'@
}

# ---------------------------------------------------------------------------
#  Small helpers
# ---------------------------------------------------------------------------
function Write-AppLog {
    param([string]$Message)
    try { Add-Content -LiteralPath $script:LogPath -Value ('{0}  {1}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss'), $Message) -Encoding UTF8 }
    catch { Write-Verbose "Couldn't write the log: $($_.Exception.Message)" }
}

function Get-AssetImage {
    <# A frozen image for a WPF Image or window Icon, or $null if the asset is missing. #>
    param([string]$Name)
    $path = Join-Path $script:AssetsDir $Name
    if (-not (Test-Path -LiteralPath $path)) { return $null }
    if ($Name -like '*.ico') { return [Windows.Media.Imaging.BitmapFrame]::Create((New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))), 'None', 'OnLoad') }
    $img = New-Object Windows.Media.Imaging.BitmapImage
    $img.BeginInit()
    $img.StreamSource = New-Object IO.MemoryStream (, [IO.File]::ReadAllBytes($path))
    $img.CacheOption = 'OnLoad'
    $img.EndInit(); $img.Freeze()
    return $img
}

function Get-AppSetting {
    <# Settings from settings.json in the data folder, with the defaults for anything unset. #>
    $s = [ordered]@{
        Look         = 'System'   # Light, Dark or System (the same as Windows)
        IsoFolder    = ''         # empty until you choose your disc-image folder
        LastIso      = ''
        AllowBig     = 'False'    # True: USB drives bigger than 256 GB are listed too
        Scheme       = 'GPT'      # GPT (UEFI PCs) or MBR (older BIOS PCs as well)
        FileSystem   = 'FAT32'
        BypassChecks = 'False'
        LocalAccount = 'False'
        Check        = 'False'
        IsoTab       = ''         # the disc-image tab last shown ('' = All)
        Removed      = ''         # disc images taken off the list (full paths, | between them); the files are never touched
    }
    if (Test-Path -LiteralPath $script:SettingsPath) {
        try {
            $j = Get-Content -LiteralPath $script:SettingsPath -Raw -Encoding UTF8 | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) { if ($s.Contains($p.Name)) { $s[$p.Name] = [string]$p.Value } }
        } catch { Write-AppLog "settings.json couldn't be read: $($_.Exception.Message)" }
    }
    return $s
}

function Get-RemovedIso {
    <# The full paths of the disc images taken off the list. #>
    return @([string]$script:Settings.Removed -split '\|' | Where-Object { $_ })
}

function Set-RemovedIso([string[]]$Paths) {
    <# Saves the taken-off list (each path once, case ignored). #>
    $seen = @{}; $keep = @()
    foreach ($p in $Paths) { if ($p -and -not $seen.ContainsKey($p.ToLowerInvariant())) { $seen[$p.ToLowerInvariant()] = 1; $keep += $p } }
    $script:Settings.Removed = $keep -join '|'
    Save-AppSetting
}

function Save-AppSetting {
    try { ConvertTo-Json -InputObject ([pscustomobject]$script:Settings) -Depth 3 | Set-Content -LiteralPath $script:SettingsPath -Encoding UTF8 }
    catch { Write-AppLog "settings.json couldn't be saved: $($_.Exception.Message)" }
}

# ---------------------------------------------------------------------------
#  Look: Light, Dark or System (follow Windows), used from the next start.
#  The colour is fixed: it's chosen when the app is built, not in Settings.
# ---------------------------------------------------------------------------
$script:Settings = Get-AppSetting
function Test-DarkLook {
    switch ($script:Settings.Look) {
        'Dark' { return $true }
        'System' {
            try { return ([int](Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction Stop).AppsUseLightTheme -eq 0) }
            catch { return $false }   # no Windows look setting to read: use the light look
        }
        default { return $false }
    }
}
$script:Dark = Test-DarkLook
if ($env:BUM_PREVIEW_LOOK -eq 'Dark') { $script:Dark = $true } elseif ($env:BUM_PREVIEW_LOOK -eq 'Light') { $script:Dark = $false }
$script:AccentColour = '#4A4F57'   # Graphite, picked by Jason 2026-12-20
function Get-Mix([string]$A, [string]$B, [double]$Part) {
    <# Colour A mixed with colour B: Part 0 is all B, 1 is all A. #>
    $ca = [Windows.Media.ColorConverter]::ConvertFromString($A); $cb = [Windows.Media.ColorConverter]::ConvertFromString($B)
    $m = { param($x, $y) [byte][Math]::Round($x * $Part + $y * (1 - $Part)) }
    return '#{0:X2}{1:X2}{2:X2}' -f (& $m $ca.R $cb.R), (& $m $ca.G $cb.G), (& $m $ca.B $cb.B)
}
$tint = if ($script:Dark) {
    @{ Accent = '#C9CED6'; Select = (Get-Mix '#8A919C' '#121418' 0.40); Hover = (Get-Mix '#8A919C' '#121418' 0.18); Band = (Get-Mix '#8A919C' '#121418' 0.14); Button = '#5E6570' }
} else {
    @{ Accent = $script:AccentColour; Select = (Get-Mix $script:AccentColour '#FFFFFF' 0.16); Hover = (Get-Mix $script:AccentColour '#FFFFFF' 0.07); Band = (Get-Mix $script:AccentColour '#FFFFFF' 0.08); Button = $script:AccentColour }
}
$script:Palette = if ($script:Dark) {
    @{ Page = '#121418'; Card = '#1A1D23'; Line = '#2C313A'; ScrollThumb = '#2C313A'; Ink = '#E6E9EF'; Soft = '#9AA2B1'; AccentInk = '#FFFFFF'
       Field = '#101216'; Good = '#4CC38A'; Warn = '#E8A93E'; Bad = '#F07178' }
} else {
    @{ Page = '#F3F4F6'; Card = '#FFFFFF'; Line = '#D8DBE0'; ScrollThumb = '#858A96'; Ink = '#1B1F27'; Soft = '#5A6170'; AccentInk = '#FFFFFF'
       Field = '#FFFFFF'; Good = '#1E8A57'; Warn = '#9A5B00'; Bad = '#B3261E' }
}
foreach ($k in $tint.Keys) { $script:Palette[$k] = $tint[$k] }
$script:BrushConv = New-Object Windows.Media.BrushConverter
function Get-Brush([string]$Key) { return $script:BrushConv.ConvertFromString($script:Palette[$Key]) }

function Set-TitleBar([Windows.Window]$Window) {
    <# A dark title bar in the dark look (Windows 10 20H1 and later; older Windows ignores it). #>
    if (-not $script:Dark) { return }
    try {
        if (-not ('BumDwm' -as [type])) { Add-Type -Namespace '' -Name 'BumDwm' -MemberDefinition '[DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(System.IntPtr h, int a, ref int v, int s);' }
        $h = (New-Object Windows.Interop.WindowInteropHelper $Window).EnsureHandle()
        $on = 1; [void][BumDwm]::DwmSetWindowAttribute($h, 20, [ref]$on, 4)
    } catch { Write-Verbose 'no dark title bar' }
}

function Expand-Xaml([string]$Xaml) {
    <# Puts the look's colours into a window's XAML ({Page}, {Ink} ...) and the shared styles in place of STYLES. #>
    $Xaml = $Xaml.Replace('STYLES', $script:Styles)
    foreach ($k in $script:Palette.Keys) { $Xaml = $Xaml.Replace("{$k}", $script:Palette[$k]) }
    return $Xaml
}

function New-XamlWindow {
    param([Parameter(Mandatory)][string]$Xaml, [Windows.Window]$Owner)
    $w = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml](Expand-Xaml $Xaml))))
    if ($Owner) { $w.Owner = $Owner; $w.Icon = $Owner.Icon }
    elseif ($script:AppIcon) { $w.Icon = $script:AppIcon }
    $w.Add_SourceInitialized({ Set-TitleBar $this })
    return $w
}
$script:AppIcon = Get-AssetImage 'Bootable-USB-Maker.ico'

# The little x inside a type-in box empties it (any TextBox using the ClearBox style).
[Windows.EventManager]::RegisterClassHandler([Windows.Controls.TextBox], [Windows.Controls.Primitives.ButtonBase]::ClickEvent, [Windows.RoutedEventHandler]{
        param($s, $e)
        if ($e.OriginalSource -is [Windows.Controls.Button] -and $e.OriginalSource.Name -eq 'ClearX') { $s.Clear(); [void]$s.Focus(); $e.Handled = $true }
    })

# Shared styles: rounded buttons (normal and accent), slim scroll bars (the Home Launcher's), text boxes
# (ClearBox has its own clear button), tick boxes, drop-down lists, the disc-image list, progress bar and cards.
$script:Styles = @'
    <Style TargetType="Button">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="Padding" Value="14,6"/><Setter Property="Margin" Value="0,0,8,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Background" Value="{Select}"/><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Accent" TargetType="Button" BasedOn="{StaticResource {x:Type Button}}">
      <Setter Property="Background" Value="{Button}"/><Setter Property="Foreground" Value="{AccentInk}"/><Setter Property="BorderBrush" Value="{Button}"/><Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Button">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderThickness="0" CornerRadius="6" Padding="{TemplateBinding Padding}" RenderTransformOrigin="0.5,0.5">
          <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Opacity" Value="0.88"/></Trigger>
          <Trigger Property="IsPressed" Value="True">
            <Setter TargetName="B" Property="Opacity" Value="0.7"/>
            <Setter TargetName="B" Property="RenderTransform"><Setter.Value><ScaleTransform ScaleX="0.96" ScaleY="0.96"/></Setter.Value></Setter>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuThumb" TargetType="Thumb">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="Thumb">
        <Border x:Name="T" CornerRadius="4" Background="{ScrollThumb}"/>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="T" Property="Background" Value="{Soft}"/></Trigger>
          <Trigger Property="IsDragging" Value="True"><Setter TargetName="T" Property="Background" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="BuPage" TargetType="RepeatButton">
      <Setter Property="Focusable" Value="False"/><Setter Property="IsTabStop" Value="False"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="RepeatButton"><Border Background="Transparent"/></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ScrollBar">
      <Setter Property="Background" Value="Transparent"/>
      <Style.Triggers>
        <Trigger Property="Orientation" Value="Vertical">
          <Setter Property="Width" Value="12"/><Setter Property="MinWidth" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" IsDirectionReversed="True" Width="6" HorizontalAlignment="Center" Margin="0,3">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageUpCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageDownCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Width" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
        <Trigger Property="Orientation" Value="Horizontal">
          <Setter Property="Height" Value="12"/><Setter Property="MinHeight" Value="12"/>
          <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ScrollBar">
            <Grid Background="Transparent">
              <Track x:Name="PART_Track" Height="6" VerticalAlignment="Center" Margin="3,0">
                <Track.DecreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageLeftCommand"/></Track.DecreaseRepeatButton>
                <Track.Thumb><Thumb Style="{StaticResource BuThumb}"/></Track.Thumb>
                <Track.IncreaseRepeatButton><RepeatButton Style="{StaticResource BuPage}" Command="ScrollBar.PageRightCommand"/></Track.IncreaseRepeatButton>
              </Track>
            </Grid>
            <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="PART_Track" Property="Height" Value="9"/></Trigger></ControlTemplate.Triggers>
          </ControlTemplate></Setter.Value></Setter>
        </Trigger>
      </Style.Triggers>
    </Style>
    <Style TargetType="TextBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/>
      <Setter Property="CaretBrush" Value="{Ink}"/><Setter Property="Padding" Value="8,0"/><Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="ClearBox" TargetType="TextBox" BasedOn="{StaticResource {x:Type TextBox}}">
      <Setter Property="Height" Value="34"/><Setter Property="Padding" Value="8,0,30,0"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="TextBox">
        <Border x:Name="B" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="1" CornerRadius="6">
          <Grid>
            <TextBlock x:Name="Hint" Text="{TemplateBinding Tag}" Foreground="{Soft}" Margin="11,0,30,0" VerticalAlignment="Center" IsHitTestVisible="False" Visibility="Collapsed"/>
            <ScrollViewer x:Name="PART_ContentHost" Margin="{TemplateBinding Padding}" VerticalAlignment="{TemplateBinding VerticalContentAlignment}"/>
            <Button x:Name="ClearX" Content="&#xE711;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="{Soft}" HorizontalAlignment="Right" VerticalAlignment="Center"
                    Margin="0,0,4,0" Width="22" Height="22" Padding="0" Cursor="Hand" ToolTip="Clear" Focusable="False">
              <Button.Template><ControlTemplate TargetType="Button">
                <Border x:Name="C" Background="Transparent" CornerRadius="4"><ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/></Border>
                <ControlTemplate.Triggers><Trigger Property="IsMouseOver" Value="True"><Setter TargetName="C" Property="Background" Value="{Hover}"/></Trigger></ControlTemplate.Triggers>
              </ControlTemplate></Button.Template>
            </Button>
          </Grid>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="Text" Value=""><Setter TargetName="ClearX" Property="Visibility" Value="Collapsed"/><Setter TargetName="Hint" Property="Visibility" Value="Visible"/></Trigger>
          <Trigger Property="IsReadOnly" Value="True"><Setter TargetName="ClearX" Property="Visibility" Value="Collapsed"/></Trigger>
          <Trigger Property="IsKeyboardFocused" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="B" Property="Opacity" Value="0.5"/><Setter TargetName="ClearX" Property="Visibility" Value="Collapsed"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="CheckBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Margin" Value="0,10,0,0"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="CheckBox">
        <DockPanel Background="Transparent">
          <Border x:Name="Box" DockPanel.Dock="Left" Width="18" Height="18" CornerRadius="4" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" VerticalAlignment="Top" Margin="0,1,0,0">
            <TextBlock x:Name="Tick" Text="&#xE73E;" FontFamily="Segoe MDL2 Assets" FontSize="11" Foreground="{AccentInk}" HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
          </Border>
          <ContentPresenter Margin="10,0,0,0" VerticalAlignment="Center"/>
        </DockPanel>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="Box" Property="BorderBrush" Value="{Accent}"/></Trigger>
          <Trigger Property="IsChecked" Value="True">
            <Setter TargetName="Box" Property="Background" Value="{Button}"/><Setter TargetName="Box" Property="BorderBrush" Value="{Button}"/>
            <Setter TargetName="Tick" Property="Visibility" Value="Visible"/>
          </Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.45"/></Trigger>
        </ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="ComboToggle" TargetType="ToggleButton">
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ToggleButton">
        <Border x:Name="B" Background="{Field}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6">
          <TextBlock Text="&#xE70D;" FontFamily="Segoe MDL2 Assets" FontSize="10" Foreground="{Soft}" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="0,0,12,0"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="BorderBrush" Value="{Accent}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ComboBox">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Height" Value="34"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBox">
        <Grid>
          <ToggleButton Style="{StaticResource ComboToggle}" Focusable="False" ClickMode="Press"
                        IsChecked="{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}"/>
          <ContentPresenter Content="{TemplateBinding SelectionBoxItem}" Margin="10,0,32,0" VerticalAlignment="Center" IsHitTestVisible="False"/>
          <Popup IsOpen="{TemplateBinding IsDropDownOpen}" Placement="Bottom" AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
            <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4" Margin="0,4,0,0"
                    MinWidth="{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}">
              <ScrollViewer MaxHeight="360" VerticalScrollBarVisibility="Auto"><ItemsPresenter/></ScrollViewer>
            </Border>
          </Popup>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
      <Style.Triggers><Trigger Property="IsEnabled" Value="False"><Setter Property="Opacity" Value="0.5"/></Trigger></Style.Triggers>
    </Style>
    <Style TargetType="ComboBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ComboBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="10,7" CornerRadius="4"><ContentPresenter/></Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Foreground" Value="{Soft}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListView">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/><Setter Property="BorderThickness" Value="1"/>
      <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Disabled"/>
    </Style>
    <Style TargetType="ListViewItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListViewItem">
        <Border x:Name="B" Background="Transparent" Padding="0,7" Margin="3,1" CornerRadius="5">
          <GridViewRowPresenter VerticalAlignment="Center"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListBox">
      <Setter Property="Background" Value="{Field}"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="BorderBrush" Value="{Line}"/><Setter Property="BorderThickness" Value="1"/>
      <Setter Property="ScrollViewer.HorizontalScrollBarVisibility" Value="Disabled"/>
      <!-- Own template: Windows' own one turns a switched-off list white, even in the dark look. -->
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBox">
        <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}" Padding="1" SnapsToDevicePixels="True">
          <ScrollViewer Focusable="False" Padding="{TemplateBinding Padding}" CanContentScroll="{TemplateBinding ScrollViewer.CanContentScroll}"
                        HorizontalScrollBarVisibility="{TemplateBinding ScrollViewer.HorizontalScrollBarVisibility}" VerticalScrollBarVisibility="{TemplateBinding ScrollViewer.VerticalScrollBarVisibility}">
            <ItemsPresenter SnapsToDevicePixels="{TemplateBinding SnapsToDevicePixels}"/>
          </ScrollViewer>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsEnabled" Value="False"><Setter TargetName="Bd" Property="Opacity" Value="0.55"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ListBoxItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
        <Border x:Name="B" Background="Transparent" Padding="8,5" Margin="3,1" CornerRadius="5">
          <ContentPresenter/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ContextMenu">
      <Setter Property="Foreground" Value="{Ink}"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ContextMenu">
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="1" CornerRadius="6" Padding="4">
          <StackPanel IsItemsHost="True"/>
        </Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="MenuItem">
      <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="MenuItem">
        <Border x:Name="B" Background="Transparent" CornerRadius="4" Padding="12,7,16,7">
          <ContentPresenter ContentSource="Header" RecognizesAccessKey="True"/>
        </Border>
        <ControlTemplate.Triggers>
          <Trigger Property="IsHighlighted" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
          <Trigger Property="IsEnabled" Value="False"><Setter Property="Foreground" Value="{Soft}"/></Trigger>
        </ControlTemplate.Triggers>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="GridViewColumnHeader">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="GridViewColumnHeader">
        <Border Background="{Card}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="9,8,6,8">
          <ContentPresenter HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}" VerticalAlignment="Center"/>
        </Border>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style TargetType="ProgressBar">
      <Setter Property="Height" Value="8"/><Setter Property="Minimum" Value="0"/><Setter Property="Maximum" Value="100"/>
      <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ProgressBar">
        <Grid>
          <Border x:Name="PART_Track" Background="{Line}" CornerRadius="4"/>
          <Border x:Name="PART_Indicator" Background="{Button}" CornerRadius="4" HorizontalAlignment="Left"/>
        </Grid>
      </ControlTemplate></Setter.Value></Setter>
    </Style>
    <Style x:Key="Section" TargetType="TextBlock">
      <Setter Property="FontSize" Value="13"/><Setter Property="FontWeight" Value="SemiBold"/><Setter Property="Foreground" Value="{Accent}"/><Setter Property="Margin" Value="0,0,0,10"/>
    </Style>
    <Style x:Key="Label" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="Margin" Value="0,12,0,5"/>
    </Style>
    <Style x:Key="Note" TargetType="TextBlock">
      <Setter Property="Foreground" Value="{Soft}"/><Setter Property="FontSize" Value="13"/><Setter Property="TextWrapping" Value="Wrap"/><Setter Property="Margin" Value="0,8,0,0"/>
    </Style>
    <Style x:Key="Card" TargetType="Border">
      <Setter Property="Background" Value="{Card}"/><Setter Property="BorderBrush" Value="{Line}"/><Setter Property="BorderThickness" Value="1"/><Setter Property="CornerRadius" Value="8"/>
      <Setter Property="Padding" Value="20,16"/><Setter Property="Margin" Value="0,0,0,14"/>
    </Style>
'@

#region MESSAGES
# ---------------------------------------------------------------------------
#  Messages and questions in the app's own look (not Windows' grey MessageBox)
# ---------------------------------------------------------------------------
$script:MessageXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="540" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22,18,22,16">
    <TextBlock x:Name="MsgText" TextWrapping="Wrap" LineHeight="21"/>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="MsgYes" Style="{StaticResource Accent}" MinWidth="84" IsDefault="True"/>
      <Button x:Name="MsgNo" MinWidth="84" Margin="0" IsCancel="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@

function Show-AppMessage {
    <# A message, or a question (with -NoText: $true for the first button). #>
    param([Parameter(Mandatory)][string]$Text, [string]$Title = $script:AppName, [string]$YesText = 'OK', [string]$NoText,
          [Windows.Window]$Owner = $script:Window)
    $w = New-XamlWindow $script:MessageXaml $Owner
    if (-not $Owner) { $w.WindowStartupLocation = 'CenterScreen' }
    $w.Title = $Title
    $w.FindName('MsgText').Text = $Text
    $yes = $w.FindName('MsgYes'); $no = $w.FindName('MsgNo')
    $yes.Content = $YesText
    if ($NoText) { $no.Content = $NoText; $yes.IsDefault = $false; $no.IsDefault = $true } else { $no.Visibility = 'Collapsed'; $yes.Margin = '0'; $yes.IsCancel = $true }
    $script:MsgAnswer = $false
    $yes.Add_Click({ $script:MsgAnswer = $true; [Windows.Window]::GetWindow($this).Close() })
    $no.Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
    return $script:MsgAnswer
}

$script:ConfirmXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="560" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="24,20,24,18">
    <DockPanel>
      <TextBlock DockPanel.Dock="Left" Text="&#xE7BA;" FontFamily="Segoe MDL2 Assets" FontSize="26" Foreground="{Warn}" Margin="0,0,14,0" VerticalAlignment="Top"/>
      <StackPanel>
        <TextBlock x:Name="CfHead" FontSize="17" FontWeight="SemiBold" TextWrapping="Wrap"/>
        <TextBlock x:Name="CfText" TextWrapping="Wrap" LineHeight="21" Margin="0,8,0,0"/>
      </StackPanel>
    </DockPanel>
    <Border Background="{Band}" CornerRadius="8" Padding="16,12" Margin="0,16,0,0">
      <StackPanel>
        <TextBlock x:Name="CfAsk" TextWrapping="Wrap"/>
        <TextBox x:Name="CfBox" Style="{StaticResource ClearBox}" Width="150" HorizontalAlignment="Left" Margin="0,8,0,0" FontSize="15" FontWeight="SemiBold" CharacterCasing="Upper" MaxLength="6"/>
      </StackPanel>
    </Border>
    <StackPanel Orientation="Horizontal" HorizontalAlignment="Right" Margin="0,18,0,0">
      <Button x:Name="CfYes" Style="{StaticResource Accent}" Content="Wipe it and make the stick" MinWidth="84" IsEnabled="False"/>
      <Button x:Name="CfNo" Content="Cancel" MinWidth="84" Margin="0" IsCancel="True" IsDefault="True"/>
    </StackPanel>
  </StackPanel>
</Window>
'@

function Get-ConfirmWord($Stick) {
    <# What the user types to say yes: the stick's drive letter, or WIPE when it has none. #>
    if ($Stick.Letters -and @($Stick.Letters).Count) { return ([string]@($Stick.Letters)[0]).TrimEnd(':').ToUpperInvariant() }
    return 'WIPE'
}

function Show-WipeConfirm {
    <# The last question before wiping: names the stick and asks for its drive letter to be typed. $true to go on. #>
    param($Stick, [string]$IsoName, [string]$How)
    $w = New-XamlWindow $script:ConfirmXaml $script:Window
    $w.Title = 'Wipe this USB stick?'
    $word = Get-ConfirmWord $Stick
    $where = if (@($Stick.Letters).Count) { "drive $(@($Stick.Letters) -join ', ')" } else { 'no drive letter' }
    $w.FindName('CfHead').Text = "Wipe $($Stick.Name) ($(Format-Size $Stick.Size), $where)?"
    $w.FindName('CfText').Text = "Everything on this stick will be deleted, and it will become a bootable stick for $IsoName ($How).`n`nCheck it's the right stick: take out any others if you're not sure."
    $w.FindName('CfAsk').Text = if ($word -eq 'WIPE') { 'To go on, type WIPE:' } else { "To go on, type the stick's drive letter, $($word):" }
    $script:ConfirmWord = $word
    $script:ConfirmAnswer = $false
    $box = $w.FindName('CfBox'); $yes = $w.FindName('CfYes')
    $box.Add_TextChanged({ $ok = $this.Text.Trim().TrimEnd(':') -eq $script:ConfirmWord; $btn = [Windows.Window]::GetWindow($this).FindName('CfYes'); $btn.IsEnabled = $ok; $btn.IsDefault = $ok })
    $yes.Add_Click({ $script:ConfirmAnswer = $true; [Windows.Window]::GetWindow($this).Close() })
    $w.FindName('CfNo').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    $w.Add_ContentRendered({ [void]$this.FindName('CfBox').Focus() })
    $script:ConfirmWindow = $w
    [void]$w.ShowDialog()
    $script:ConfirmWindow = $null
    return $script:ConfirmAnswer
}
#endregion MESSAGES

#region ABOUT-BOX
# ---------------------------------------------------------------------------
#  About box (house style): logo, name, version, the one-line description,
#  the copyright and MIT licence, the repo link and where settings live.
# ---------------------------------------------------------------------------
$script:AboutXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="WidthAndHeight" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="13" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="22" MaxWidth="440">
    <StackPanel Orientation="Horizontal">
      <Image x:Name="AboutLogo" Width="64" Height="64" Margin="0,0,16,0" RenderOptions.BitmapScalingMode="HighQuality"/>
      <StackPanel VerticalAlignment="Center">
        <TextBlock x:Name="AboutName" FontSize="20" FontWeight="SemiBold" TextWrapping="Wrap"/>
        <TextBlock x:Name="AboutVersion" Foreground="{Soft}"/>
      </StackPanel>
    </StackPanel>
    <TextBlock x:Name="AboutDescription" TextWrapping="Wrap" Margin="0,14,0,0"/>
    <TextBlock x:Name="AboutData" TextWrapping="Wrap" Margin="0,10,0,0" Foreground="{Soft}"/>
    <TextBlock Margin="0,10,0,0"><Hyperlink x:Name="AboutRepo" Foreground="{Accent}"><Run x:Name="AboutRepoText"/></Hyperlink></TextBlock>
    <TextBlock x:Name="AboutCopyright" Margin="0,4,0,0" Foreground="{Soft}"/>
    <Button x:Name="AboutClose" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,16,0,0" IsDefault="True" IsCancel="True"/>
  </StackPanel>
</Window>
'@

function Show-About {
    param([Windows.Window]$Owner)
    $w = New-XamlWindow $script:AboutXaml $Owner
    $w.Title = "About $script:AppName"
    $w.FindName('AboutLogo').Source       = Get-AssetImage 'Bootable-USB-Maker.png'
    $w.FindName('AboutName').Text         = $script:AppName
    $w.FindName('AboutVersion').Text      = "Version $script:AppVersion"
    $w.FindName('AboutDescription').Text  = $script:Description
    $w.FindName('AboutData').Text         = "Settings and logs: $script:DataDir"
    $w.FindName('AboutRepoText').Text     = $script:RepoUrl
    $w.FindName('AboutRepo').NavigateUri  = [Uri]$script:RepoUrl
    $w.FindName('AboutRepo').Add_RequestNavigate({ param($s, $e) Start-Process $e.Uri.AbsoluteUri; $e.Handled = $true })
    $w.FindName('AboutCopyright').Text    = "$script:Copyright  ·  MIT licence"
    $w.FindName('AboutClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}
#endregion ABOUT-BOX

# ---------------------------------------------------------------------------
#  Help
# ---------------------------------------------------------------------------
$script:HelpText = @'
=== Getting started
## What it does
Bootable USB Maker turns a disc image (an .iso file) into a USB stick a PC can start from: a Windows installer, a Linux live or install image, or a rescue disc. Pick the image on the left, the stick on the right, and press Make USB stick.
## 1. Disc image
The list shows every .iso file in your disc-image folder and the folders inside it, with its size and what it is. Choose the folder in Settings (the first time, the list offers a Choose folder button).
## 2. USB stick
Only USB sticks and USB drives that Windows treats as removable or external are listed. A drive inside the PC, the drive Windows runs from, a drive with the page file on it and (unless Settings allows them) USB drives bigger than 256 GB are never listed: the grey line under the list says how many were left out and why. The list updates by itself when you plug a stick in or take it out; Refresh (F5) looks again.
## 3. Options and 4. Make it
Pick the options (see the Options page), then press Make USB stick (see the Making the stick page).

=== Disc images
## Tabs
Like ISO Library: each folder in your disc-image folder has a tab of its own (a Linux folder gives a Linux tab, with the folders inside it included), and All shows every tab.
- Inside a tab, each folder under the tab's folder gets a heading (the Linux tab shows Arch, Ubuntu and so on), with any images straight in the tab's folder first.
- Images straight in your disc-image folder are under that folder's own name, and ones picked with Browse under Picked with Browse.
- The app remembers the tab you last used.
## Finding one
- Type in the search box to find one: the search looks in every tab, by name or folder.
- Or press Browse to pick an .iso from anywhere else.
- To see where a disc image is, right-click it and choose Show the file in its folder: Explorer opens with the file picked.
## Taking one off the list
To take a disc image off the list, right-click it and choose Remove from list, press Remove from list under the list, or pick it and press Delete. Only the list entry goes: the file isn't deleted or moved, and it stays off the list after F5 and the next start.
Settings shows the ones taken off and puts them back (Browse to one puts it back too): pick one and press Put back on the list, or press Put them all back, then Save.
## What kind it is
When you pick one, the app opens it read only for a moment to see what it is:
- Windows installer: has sources\install.wim (or .esd). Starts UEFI PCs, and older BIOS PCs too with the MBR choice.
- Starts UEFI PCs: has an EFI\BOOT folder, like nearly all Linux images. Copying its files makes a stick that starts UEFI PCs.
- Older PCs only (BIOS): copying its files won't make a stick that starts. If it's a hybrid image, write it as a raw disk image instead.
- Can be written as a raw disk image: the image starts with a partition table (a hybrid image), so it can be written byte for byte.

=== Options
## Starts on
- UEFI PCs (GPT) suits nearly every PC from 2012 on.
- Older PCs too (MBR) starts old BIOS PCs as well as UEFI ones.
## File system
- FAT32 starts every UEFI PC. A Windows install.wim bigger than 4 GB is split into install.swm parts with Windows' own DISM, so it fits; Windows Setup reads the parts by itself.
- NTFS holds files of any size, but most UEFI PCs can't start from an NTFS stick (only older BIOS PCs with MBR, or PCs with UEFI:NTFS), so keep FAT32 unless the app tells you otherwise.
## Name on the stick
What Explorer calls the stick. FAT32 names are 11 capital letters at most.
## Windows 11 extras (Windows images only)
- Skip the TPM, Secure Boot and memory checks lets Windows 11 install on older PCs.
- Allow a local account lets you set Windows up without a Microsoft account.
Both go in an autounattend.xml on the stick; Setup still asks every usual question. Microsoft can change Setup so these stop working.
## Write as a raw disk image (dd mode)
For hybrid images only. The image is written byte for byte; the partition, file system and name choices don't apply. Many Linux images start both BIOS and UEFI PCs this way. Windows then sees only a small part of the stick; make it again (or use Disk Management) to get the whole stick back.
## Check the stick afterwards
Reads every file back from the stick and compares it with the image. It takes a few minutes longer and catches a failing stick.

=== Making the stick
## Making it
1. Press Make USB stick (Ctrl+M).
2. The app names the stick and asks you to type its drive letter, so the wrong stick is never wiped by mistake.
3. Windows then asks for admin once (wiping a stick needs it). The elevated part looks at the stick again before it wipes anything, and stops if it isn't a USB stick that may be wiped.
4. When it's done, press Eject the stick to make it safe to take out.
Cancel stops it part-way; the stick is then only partly made, so make it again before you use it.
## Starting a PC from the stick
Plug the stick in and switch the PC on, pressing its boot menu key (often F12, F11, F9, F8 or Esc). Choose the USB stick, which may say UEFI. Windows and many Linux images start with Secure Boot on.

=== More
## Keys
- Ctrl+M: make the stick.
- F5: look for disc images and USB sticks again.
- Ctrl+F: search the disc images.
- Delete: take the picked disc image off the list (the file stays).
- F1: this help.
## Where your settings are kept
On this PC in %APPDATA%\Bootable USB Maker: settings.json (your disc-image folder, choices and the disc images taken off the list) and a logs folder with a log for each day, which says what was wiped and written. About shows the full path, and Open the logs folder in Settings opens it. Nothing is sent anywhere.
'@

function Show-Help {
    <# Help, one page per topic (buttons along the top). -Topic opens a page, such as More. #>
    param([string]$Topic = 'Getting started', $Owner = $script:Window)
    $x = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1100" Height="880" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14.5" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Margin="24,18,24,16">
    <WrapPanel x:Name="HelpTabs" DockPanel.Dock="Top" Margin="0,0,0,14"/>
    <Button x:Name="HelpClose" DockPanel.Dock="Bottom" Content="Close" HorizontalAlignment="Right" MinWidth="80" Margin="0,14,0,0" IsCancel="True" IsDefault="True"/>
    <Border BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="0,10,0,0">
      <ScrollViewer x:Name="HelpScroll" VerticalScrollBarVisibility="Auto"><StackPanel x:Name="HelpHost" Margin="0,0,14,0" MaxWidth="880" HorizontalAlignment="Left"/></ScrollViewer>
    </Border>
  </DockPanel>
</Window>
'@
    $w = New-XamlWindow $x $Owner
    $w.Title = "$script:AppName Help"
    $pages = [ordered]@{}
    $name = ''
    foreach ($line in ($script:HelpText -split "`r?`n")) {
        if ($line -match '^=== (.+)$') { $name = $Matches[1]; $pages[$name] = New-Object System.Collections.Generic.List[string]; continue }
        if ($name) { $pages[$name].Add($line) }
    }
    $state = @{ Window = $w; Pages = $pages; Host = $w.FindName('HelpHost'); Scroll = $w.FindName('HelpScroll'); Tabs = $w.FindName('HelpTabs'); Buttons = @{} }
    $state.Show = {
        param($st, [string]$Page)
        $hostPanel = $st.Host
        $hostPanel.Children.Clear()
        foreach ($k in $st.Buttons.Keys) {
            $b = $st.Buttons[$k]
            if ($k -eq $Page) { $b.Style = $st.Window.FindResource('Accent') } else { $b.ClearValue([Windows.FrameworkElement]::StyleProperty) }
        }
        $title = New-Object Windows.Controls.TextBlock
        $title.Text = $Page; $title.FontSize = 22; $title.FontWeight = 'SemiBold'; $title.Margin = '0,0,0,4'
        [void]$hostPanel.Children.Add($title)
        foreach ($line in $st.Pages[$Page]) {
            if (-not $line.Trim()) { continue }
            $tb = New-Object Windows.Controls.TextBlock
            $tb.TextWrapping = 'Wrap'; $tb.LineHeight = 22
            if ($line -match '^## (.+)$') {
                $tb.Text = $Matches[1]; $tb.FontWeight = 'SemiBold'; $tb.FontSize = 16; $tb.Foreground = Get-Brush 'Accent'; $tb.Margin = '0,16,0,6'
                [void]$hostPanel.Children.Add($tb); continue
            }
            $mark = ''
            if ($line -match '^(\d+)\. (.+)$') { $mark = "$($Matches[1])."; $line = $Matches[2] }
            elseif ($line -match '^- (.+)$') { $mark = [string][char]0x2022; $line = $Matches[1] }
            if ($mark) {
                $row = New-Object Windows.Controls.DockPanel
                $row.Margin = '6,2,0,4'
                $m = New-Object Windows.Controls.TextBlock
                $m.Text = $mark; $m.Width = 26; $m.Foreground = Get-Brush 'Accent'; $m.FontWeight = 'SemiBold'; $m.LineHeight = 22
                [Windows.Controls.DockPanel]::SetDock($m, 'Left')
                $tb.Text = $line
                [void]$row.Children.Add($m); [void]$row.Children.Add($tb)
                [void]$hostPanel.Children.Add($row); continue
            }
            $tb.Text = $line; $tb.Margin = '0,0,0,6'
            [void]$hostPanel.Children.Add($tb)
        }
        $st.Scroll.ScrollToTop()
    }
    foreach ($p in $pages.Keys) {
        $b = New-Object Windows.Controls.Button
        $b.Content = $p; $b.Margin = '0,0,8,8'; $b.MinWidth = 90; $b.Tag = @{ St = $state; Page = $p }
        $b.Add_Click({ & $this.Tag.St.Show $this.Tag.St $this.Tag.Page })
        $state.Buttons[$p] = $b
        [void]$state.Tabs.Children.Add($b)
    }
    if (-not $pages.Contains($Topic)) { $Topic = @($pages.Keys)[0] }
    & $state.Show $state $Topic
    $w.FindName('HelpClose').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    [void]$w.ShowDialog()
}

# ---------------------------------------------------------------------------
#  Settings: the disc-image folder, bigger USB drives, the look
# ---------------------------------------------------------------------------
$script:SettingsXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        SizeToContent="Height" Width="680" ResizeMode="NoResize" ShowInTaskbar="False" WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" Background="{Card}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <StackPanel Margin="24,20,24,18">
    <TextBlock Text="DISC IMAGES" Style="{StaticResource Section}"/>
    <TextBlock Text="The folder you keep your disc images (.iso) in. Folders inside it are listed too." Style="{StaticResource Note}" Margin="0,0,0,8"/>
    <DockPanel>
      <Button x:Name="SBrowse" DockPanel.Dock="Right" Content="Browse..." Margin="8,0,0,0"/>
      <TextBox x:Name="SFolder" Style="{StaticResource ClearBox}" Tag="No folder chosen"/>
    </DockPanel>
    <TextBlock Text="TAKEN OFF THE LIST" Style="{StaticResource Section}" Margin="0,22,0,6"/>
    <TextBlock x:Name="SRemovedText" Style="{StaticResource Note}" Margin="0,0,0,8"/>
    <ListBox x:Name="SRemovedList" Height="120" SelectionMode="Extended"/>
    <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
      <Button x:Name="SRestore" Content="Put back on the list"/>
      <Button x:Name="SRestoreAll" Content="Put them all back"/>
    </StackPanel>
    <TextBlock Text="USB DRIVES" Style="{StaticResource Section}" Margin="0,22,0,6"/>
    <CheckBox x:Name="SAllowBig" Content="List USB drives bigger than 256 GB too (for example a USB hard drive)"/>
    <TextBlock Text="Leave this off unless you mean to wipe a big USB drive: it keeps backup drives out of the list. Drives inside the PC are never listed." Style="{StaticResource Note}" Margin="28,4,0,0"/>
    <TextBlock Text="LOOK" Style="{StaticResource Section}" Margin="0,22,0,6"/>
    <ComboBox x:Name="SLook" Width="240" HorizontalAlignment="Left">
      <ComboBoxItem Content="Light"/>
      <ComboBoxItem Content="Dark"/>
      <ComboBoxItem Content="The same as Windows"/>
    </ComboBox>
    <TextBlock Text="A new look is used the next time the app starts." Style="{StaticResource Note}"/>
    <DockPanel Margin="0,22,0,0">
      <Button x:Name="SLogs" Content="Open the logs folder" DockPanel.Dock="Left"/>
      <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
        <Button x:Name="SSave" Style="{StaticResource Accent}" Content="Save" MinWidth="84" IsDefault="True"/>
        <Button x:Name="SCancel" Content="Cancel" MinWidth="84" Margin="0" IsCancel="True"/>
      </StackPanel>
    </DockPanel>
  </StackPanel>
</Window>
'@

function Select-IsoFolder {
    <# Windows' own folder picker; the chosen folder, or '' if cancelled. #>
    param([string]$Start, $Owner = $script:Window)
    $dlg = New-Object HomeTools.FolderDialog
    $dlg.Description = 'Choose the folder you keep your disc images in'
    $dlg.SelectedPath = $Start
    if ($dlg.ShowDialog($Owner) -eq 'OK') { return $dlg.SelectedPath }
    return ''
}

function Update-RemovedPanel($win) {
    <# The Settings part for disc images taken off the list. #>
    $n = $script:SettingsRemoved.Count
    $win.FindName('SRemovedText').Text = if ($n) { "$n disc image$(if ($n -ne 1) { 's are' } else { ' is' }) taken off the list. $(if ($n -ne 1) { 'Their files haven''t' } else { 'Its file hasn''t' }) been touched. Pick one and press Put back on the list, then Save." }
                                          else { 'Nothing is taken off the list. To take a disc image off it, right-click it in the list (or pick it and press Delete). The file stays where it is.' }
    $win.FindName('SRemovedList').Visibility = if ($n) { 'Visible' } else { 'Collapsed' }
    $win.FindName('SRestore').IsEnabled = [bool]$win.FindName('SRemovedList').SelectedItems.Count
    $win.FindName('SRestoreAll').IsEnabled = [bool]$n
}

function Show-Settings {
    $w = New-XamlWindow $script:SettingsXaml $script:Window
    $w.Title = "$script:AppName Settings"
    $w.FindName('SFolder').Text = $script:Settings.IsoFolder
    $w.FindName('SAllowBig').IsChecked = $script:Settings.AllowBig -eq 'True'
    $w.FindName('SLook').SelectedIndex = switch ($script:Settings.Look) { 'Light' { 0 } 'Dark' { 1 } default { 2 } }
    $w.FindName('SBrowse').Add_Click({
            $win = [Windows.Window]::GetWindow($this)
            $p = Select-IsoFolder $win.FindName('SFolder').Text $win
            if ($p) { $win.FindName('SFolder').Text = $p }
        })
    # Disc images taken off the list: put back here (kept on Save, like everything else in Settings).
    $script:SettingsRemoved = New-Object Collections.ObjectModel.ObservableCollection[string]
    foreach ($p in Get-RemovedIso) { $script:SettingsRemoved.Add($p) }
    $w.FindName('SRemovedList').ItemsSource = $script:SettingsRemoved
    Update-RemovedPanel $w
    $w.FindName('SRemovedList').Add_SelectionChanged({ $win = [Windows.Window]::GetWindow($this); Update-RemovedPanel $win })
    $w.FindName('SRestore').Add_Click({
            $win = [Windows.Window]::GetWindow($this)
            foreach ($p in @($win.FindName('SRemovedList').SelectedItems)) { [void]$script:SettingsRemoved.Remove($p) }
            Update-RemovedPanel $win
        })
    $w.FindName('SRestoreAll').Add_Click({
            $win = [Windows.Window]::GetWindow($this)
            $script:SettingsRemoved.Clear()
            Update-RemovedPanel $win
        })
    $w.FindName('SLogs').Add_Click({ Start-Process explorer.exe "`"$script:LogDir`"" })
    $w.FindName('SCancel').Add_Click({ [Windows.Window]::GetWindow($this).Close() })
    $w.FindName('SSave').Add_Click({
            $win = [Windows.Window]::GetWindow($this)
            $folder = $win.FindName('SFolder').Text.Trim().Trim('"')
            if ($folder -and -not (Test-Path -LiteralPath $folder -PathType Container)) { [void](Show-AppMessage "There's no folder at $folder." -Owner $win); return }
            $look = @('Light', 'Dark', 'System')[[Math]::Max(0, $win.FindName('SLook').SelectedIndex)]
            $lookChanged = $look -ne $script:Settings.Look
            $folderChanged = $folder -ne $script:Settings.IsoFolder
            $bigChanged = ([string][bool]$win.FindName('SAllowBig').IsChecked) -ne $script:Settings.AllowBig
            $script:Settings.IsoFolder = $folder
            $script:Settings.AllowBig = [string][bool]$win.FindName('SAllowBig').IsChecked
            $script:Settings.Look = $look
            $removedNow = @($script:SettingsRemoved)
            $removedChanged = ($removedNow -join '|') -ne $script:Settings.Removed
            Set-RemovedIso $removedNow
            $win.Close()
            if ($folderChanged -or $removedChanged) { Update-IsoList }
            if ($bigChanged) { Update-UsbList }
            if ($lookChanged) { Set-Status 'The new look is used the next time the app starts.' 'Soft' } else { Set-Status 'Settings saved.' }
        })
    $script:SettingsWindow = $w
    [void]$w.ShowDialog()
    $script:SettingsWindow = $null
}

#region ISO-LIST
# ---------------------------------------------------------------------------
#  Disc images: the .iso files in the chosen folder and the folders inside it.
#  BUM_FAKE_ISOS=1 gives a made-up list (for README pictures).
# ---------------------------------------------------------------------------
if (-not ('BumUi.IsoRow' -as [type])) {
    Add-Type -TypeDefinition @'
namespace BumUi {
    /// <summary>One disc image in the list. Group is its tab, Section its heading inside the tab, Sub any deeper folders.</summary>
    public class IsoRow {
        public string Name { get; set; }
        public string Path { get; set; }
        public string Folder { get; set; }
        public double Size { get; set; }
        public string SizeText { get; set; }
        public string TypeText { get; set; }
        public string Group { get; set; }
        public string Section { get; set; }
        public string Sub { get; set; }
        public string Info {
            get {
                var bits = new System.Collections.Generic.List<string>();
                foreach (var b in new[] { SizeText, TypeText, Sub }) { if (!string.IsNullOrEmpty(b)) bits.Add(b); }
                return string.Join("  \u00B7  ", bits);
            }
        }
    }
}
'@
}

$script:PickedTab = 'Picked with Browse'
function New-IsoRow {
    <# A list row. Folder is the folder under the disc-image folder ('' = straight in it); the first part names the tab
       (straight in the folder: the folder's own name, like ISO Library), the second the heading in the tab. #>
    param([string]$Name, [string]$Path, [string]$Folder, [double]$Size, [string]$TypeText, [string]$RootName)
    $r = New-Object BumUi.IsoRow
    $r.Name = $Name; $r.Path = $Path; $r.Folder = $Folder; $r.Size = $Size; $r.SizeText = Format-Size $Size; $r.TypeText = $TypeText
    $parts = @($Folder -split '\\' | Where-Object { $_ })
    if ($Folder -eq '(picked)') { $r.Group = $script:PickedTab; $r.Section = ''; $r.Sub = Split-Path -Parent $Path }
    elseif (-not $parts.Count) { $r.Group = $(if ($RootName) { $RootName } else { 'Disc images' }); $r.Section = ''; $r.Sub = '' }
    else {
        $r.Group = $parts[0]
        $r.Section = if ($parts.Count -gt 1) { $parts[1] } else { '' }
        $r.Sub = if ($parts.Count -gt 2) { $parts[2..($parts.Count - 1)] -join '\' } else { '' }
    }
    return $r
}

function Get-IsoFiles {
    param([string]$Folder)
    if ($env:BUM_FAKE_ISOS) {
        $fake = @(
            @('Windows 11 Setup (example).iso', 'Windows\Windows 11', 5.9GB, 'Windows installer'), @('Windows 10 Setup (example).iso', 'Windows\Windows 10', 5.1GB, 'Windows installer'),
            @('Example Linux 26.04 Desktop.iso', 'Linux\Example Linux\26.04', 6.1GB, 'Starts UEFI PCs · raw image OK'),
            @('Example Linux 26.04 Server.iso', 'Linux\Example Linux\26.04', 3.1GB, 'Starts UEFI PCs · raw image OK'),
            @('Another Linux 2026.12.iso', 'Linux\Another Linux', 1.1GB, 'Starts UEFI PCs · raw image OK'),
            @('Rescue Disk (example).iso', 'Tools\Rescue', 812MB, 'Starts UEFI PCs'), @('Old Utilities CD (example).iso', 'Tools\Old', 41MB, 'Older PCs only (BIOS)'),
            @('Memory Tester (example).iso', 'Tools', 19MB, 'Starts UEFI PCs · raw image OK'), @('Example BSD 14.iso', 'Other', 1.2GB, ''))
        return @($fake | ForEach-Object { New-IsoRow -Name $_[0] -Path "X:\Disc images\$(if ($_[1]) { $_[1] + '\' })$($_[0])" -Folder $_[1] -Size $_[2] -TypeText $_[3] -RootName 'Disc images' } | Sort-Object Name)
    }
    if (-not $Folder -or -not (Test-Path -LiteralPath $Folder -PathType Container)) { return @() }
    $root = $Folder.TrimEnd('\')
    $found = New-Object Collections.Generic.List[object]
    $stack = New-Object Collections.Generic.Stack[object]
    $stack.Push(@($root, 0))
    while ($stack.Count) {
        $item = $stack.Pop(); $dir = $item[0]; $depth = $item[1]
        try {
            foreach ($f in [IO.Directory]::GetFiles($dir, '*.iso')) {
                $fi = New-Object IO.FileInfo $f
                $sub = if ($dir.Length -gt $root.Length) { $dir.Substring($root.Length + 1) } else { '' }
                $found.Add((New-IsoRow -Name $fi.Name -Path $fi.FullName -Folder $sub -Size $fi.Length -TypeText (Get-CachedTypeText $fi.FullName) -RootName (Split-Path -Leaf $root)))
            }
            if ($depth -lt 8) {
                foreach ($s in [IO.Directory]::GetDirectories($dir)) {
                    $a = [IO.File]::GetAttributes($s)
                    if (($a -band [IO.FileAttributes]::ReparsePoint) -or ($a -band [IO.FileAttributes]::System)) { continue }
                    $stack.Push(@($s, ($depth + 1)))
                }
            }
        } catch { Write-AppLog "Couldn't read $dir : $($_.Exception.Message)" }
    }
    return @($found | Sort-Object Name)
}

$script:IsoInfo = @{}   # path|size|time -> what the image holds (filled in when an image is picked)
function Get-IsoKey([string]$Path) {
    try { $fi = New-Object IO.FileInfo $Path; return "$($fi.FullName)|$($fi.Length)|$($fi.LastWriteTimeUtc.Ticks)" } catch { return $Path }   # the file has gone: its path alone is the key
}
function Get-TypeText($Info) {
    if (-not $Info) { return '' }
    if ($Info.Problem) { return "Couldn't open" }
    $t = switch ($Info.Kind) { 'Windows' { 'Windows installer' } 'Uefi' { 'Starts UEFI PCs' } 'Bios' { 'Older PCs only (BIOS)' } default { 'Data disc' } }
    if ($Info.Hybrid) { $t += ' · raw image OK' }
    return $t
}
function Get-CachedTypeText([string]$Path) { return (Get-TypeText $script:IsoInfo[(Get-IsoKey $Path)]) }

# Opens an image read only in the background, so the window doesn't freeze, and closes it again.
$script:ProbeScript = {
    param($Job, $Path, $LayoutDef, $HybridDef, $SizeDef)
    try {
        # The helpers come in as text: a script block made in the window's runspace must not run in this one.
        ${function:Get-IsoLayout} = [scriptblock]::Create($LayoutDef); ${function:Test-HybridIso} = [scriptblock]::Create($HybridDef); ${function:Format-Size} = [scriptblock]::Create($SizeDef)
        $ErrorActionPreference = 'Stop'
        $Job.Hybrid = Test-HybridIso -Path $Path
        $already = (Get-DiskImage -ImagePath $Path).Attached
        # No drive letter: read through the volume's \\?\Volume{...}\ path, so Explorer and virus checkers stay quiet.
        $img = if ($already) { Get-DiskImage -ImagePath $Path } else { Mount-DiskImage -ImagePath $Path -StorageType ISO -Access ReadOnly -NoDriveLetter -PassThru }
        try {
            $root = $null
            for ($i = 0; $i -lt 40 -and -not $root; $i++) {
                $v = Get-Volume -DiskImage $img -ErrorAction SilentlyContinue | Select-Object -First 1
                if ($v -and $v.DriveLetter) { $root = "$($v.DriveLetter):\" } elseif ($v -and $v.Path) { $root = [string]$v.Path }
                if ($root) { $Job.Label = [string]$v.FileSystemLabel } else { Start-Sleep -Milliseconds 250 }
            }
            if (-not $root) { throw "Windows opened it but it couldn't be read." }
            $Job.Layout = Get-IsoLayout -Root $root
        } finally { if (-not $already) { Dismount-DiskImage -ImagePath $Path | Out-Null } }
    } catch { $Job.Problem = $_.Exception.Message }
    finally { $Job.Done = $true }
}

function Start-IsoProbe([string]$Path) {
    if ($script:Probe -or $env:BUM_FAKE_ISOS) { return }
    $job = [hashtable]::Synchronized(@{ Done = $false; Problem = ''; Layout = $null; Hybrid = $false; Label = ''; Path = $Path; Key = (Get-IsoKey $Path) })
    $rs = [runspacefactory]::CreateRunspace(); $rs.Open()
    $ps = [powershell]::Create(); $ps.Runspace = $rs
    [void]$ps.AddScript([string]$script:ProbeScript).AddArgument($job).AddArgument($Path).AddArgument([string]${function:Get-IsoLayout}).AddArgument([string]${function:Test-HybridIso}).AddArgument([string]${function:Format-Size})
    $script:Probe = @{ Job = $job; PS = $ps; Handle = $ps.BeginInvoke() }
    $script:PollTimer.Start()
}

function Update-Probe {
    $p = $script:Probe
    if (-not $p -or -not $p.Job.Done) { return }
    try { $p.PS.EndInvoke($p.Handle) } catch { Write-AppLog "Probe runspace: $($_.Exception.Message)" }
    $p.PS.Runspace.Dispose(); $p.PS.Dispose()
    $script:Probe = $null
    $j = $p.Job
    $info = if ($j.Problem) { [pscustomobject]@{ Problem = $j.Problem; Kind = ''; Hybrid = $false; Label = '' } }
            else { $l = $j.Layout; $l | Add-Member -NotePropertyName Hybrid -NotePropertyValue ([bool]$j.Hybrid) -Force; $l | Add-Member -NotePropertyName Label -NotePropertyValue $j.Label -Force; $l | Add-Member -NotePropertyName Problem -NotePropertyValue '' -Force; $l }
    $script:IsoInfo[$j.Key] = $info
    Write-AppLog "Looked in $($j.Path): $(if ($j.Problem) { 'problem: ' + $j.Problem } else { "$($info.Kind), $($info.Files) files, $(Format-Size $info.Total), hybrid $($info.Hybrid)" })"
    foreach ($row in @($script:IsoRows | Where-Object { $_.Path -eq $j.Path })) { $row.TypeText = Get-TypeText $info }
    $script:UI.LstIso.Items.Refresh()
    $cur = Get-SelectedIso
    if ($cur -and $cur.Path -ne $j.Path -and -not $script:IsoInfo.ContainsKey((Get-IsoKey $cur.Path))) { Start-IsoProbe $cur.Path }   # picked another while looking
    if ($cur -and $cur.Path -eq $j.Path) { Set-DefaultsFor $info }
    Update-Ready
}
#endregion ISO-LIST

#region WINDOW
# ---------------------------------------------------------------------------
#  The main window: the disc image on the left, the stick and options on the right.
# ---------------------------------------------------------------------------
$mainXaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Width="1320" Height="1000" MinWidth="1080" MinHeight="720" WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="14" Background="{Page}" Foreground="{Ink}">
  <Window.Resources>
STYLES
  </Window.Resources>
  <DockPanel Background="{Page}">
    <Border DockPanel.Dock="Top" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,0,0,1" Padding="22,14">
      <DockPanel>
        <Image x:Name="Logo" Width="44" Height="44" Margin="0,0,14,0" RenderOptions.BitmapScalingMode="HighQuality"/>
        <StackPanel DockPanel.Dock="Right" Orientation="Horizontal" VerticalAlignment="Center">
          <Button x:Name="BtnSettings" Content="Settings" MinWidth="80"/>
          <Button x:Name="BtnHelp" Content="Help" MinWidth="70"/>
          <Button x:Name="BtnAbout" Content="About" MinWidth="70" Margin="0"/>
        </StackPanel>
        <StackPanel VerticalAlignment="Center">
          <TextBlock FontSize="19" FontWeight="SemiBold" Text="Make a bootable USB stick"/>
          <TextBlock Foreground="{Soft}" Margin="0,2,0,0" TextWrapping="Wrap" Text="From a Windows or Linux disc image. Only USB sticks are listed, and nothing is wiped until you type the stick's letter."/>
        </StackPanel>
      </DockPanel>
    </Border>
    <Border DockPanel.Dock="Bottom" Background="{Card}" BorderBrush="{Line}" BorderThickness="0,1,0,0" Padding="22,9">
      <DockPanel>
        <TextBlock DockPanel.Dock="Right" x:Name="TxtKeys" Foreground="{Soft}" VerticalAlignment="Center" FontSize="13" Text="Ctrl+M  Make the stick     F5  Refresh     Ctrl+F  Search     F1  Help"/>
        <TextBlock DockPanel.Dock="Left" x:Name="TxtCounts" Foreground="{Soft}" VerticalAlignment="Center" FontSize="13" Margin="0,0,24,0"/>
        <TextBlock x:Name="TxtStatus" VerticalAlignment="Center" FontSize="13" TextTrimming="CharacterEllipsis" Margin="0,0,16,0"/>
      </DockPanel>
    </Border>
    <Grid Margin="22,16,22,16">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="18"/><ColumnDefinition Width="460"/></Grid.ColumnDefinitions>
      <Border Style="{StaticResource Card}" Margin="0">
        <DockPanel>
          <TextBlock DockPanel.Dock="Top" Text="1   DISC IMAGE (ISO)" Style="{StaticResource Section}"/>
          <DockPanel DockPanel.Dock="Top">
            <Button x:Name="BtnBrowse" DockPanel.Dock="Right" Content="Browse..." Margin="8,0,0,0" ToolTip="Pick an .iso file from anywhere"/>
            <TextBox x:Name="TxtSearch" Style="{StaticResource ClearBox}" Tag="Search disc images" ToolTip="Search by name or folder (Ctrl+F)"/>
          </DockPanel>
          <TextBlock DockPanel.Dock="Top" x:Name="TxtFolder" Style="{StaticResource Note}" Margin="0,8,0,6" TextTrimming="CharacterEllipsis" TextWrapping="NoWrap"/>
          <ListBox x:Name="LstIsoTabs" DockPanel.Dock="Top" BorderThickness="0" Background="Transparent" Margin="0,0,0,8" ScrollViewer.HorizontalScrollBarVisibility="Disabled" ToolTip="A tab for each folder in your disc-image folder">
            <ListBox.ItemsPanel><ItemsPanelTemplate><WrapPanel/></ItemsPanelTemplate></ListBox.ItemsPanel>
            <ListBox.ItemContainerStyle>
              <Style TargetType="ListBoxItem">
                <Setter Property="Cursor" Value="Hand"/><Setter Property="Foreground" Value="{Ink}"/><Setter Property="FontSize" Value="15"/>
                <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
                  <Border x:Name="P" Background="Transparent" CornerRadius="6" Padding="10,5,10,3" Margin="0,0,6,4">
                    <StackPanel>
                      <ContentPresenter Margin="0,0,0,4"/>
                      <Border x:Name="U" Height="3" CornerRadius="2" Background="Transparent"/>
                    </StackPanel>
                  </Border>
                  <ControlTemplate.Triggers>
                    <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="P" Property="Background" Value="{Hover}"/></Trigger>
                    <Trigger Property="IsSelected" Value="True"><Setter Property="FontWeight" Value="SemiBold"/><Setter TargetName="U" Property="Background" Value="{Accent}"/><Setter TargetName="P" Property="Background" Value="{Band}"/></Trigger>
                  </ControlTemplate.Triggers>
                </ControlTemplate></Setter.Value></Setter>
              </Style>
            </ListBox.ItemContainerStyle>
            <ListBox.ItemTemplate><DataTemplate>
              <StackPanel Orientation="Horizontal">
                <TextBlock Text="{Binding Name}"/>
                <TextBlock Text="{Binding Count}" FontSize="12" FontWeight="Normal" Opacity="0.7" VerticalAlignment="Center" Margin="6,1,0,0"/>
              </StackPanel>
            </DataTemplate></ListBox.ItemTemplate>
          </ListBox>
          <Border DockPanel.Dock="Bottom" x:Name="IsoInfoPanel" Background="{Band}" CornerRadius="8" Padding="14,10" Margin="0,12,0,0">
            <StackPanel>
              <DockPanel>
                <Button x:Name="BtnRemoveIso" DockPanel.Dock="Right" Content="Remove from list" Padding="10,3" Margin="10,0,0,0" VerticalAlignment="Top" Visibility="Collapsed"
                        ToolTip="Takes this disc image off the list. The file isn't deleted or moved; Settings can put it back. (Delete key)"/>
                <TextBlock x:Name="TxtIsoHead" FontWeight="SemiBold" TextWrapping="Wrap"/>
              </DockPanel>
              <TextBlock x:Name="TxtIsoInfo" Style="{StaticResource Note}" Margin="0,4,0,0"/>
            </StackPanel>
          </Border>
          <Grid>
            <ListBox x:Name="LstIso" SelectionMode="Single" VirtualizingPanel.IsVirtualizing="True" VirtualizingPanel.IsVirtualizingWhenGrouping="True" VirtualizingPanel.ScrollUnit="Pixel">
              <ListBox.ContextMenu>
                <ContextMenu>
                  <MenuItem Tag="Remove" Header="Remove from list (the file stays where it is)"/>
                  <MenuItem Tag="Show" Header="Show the file in its folder"/>
                </ContextMenu>
              </ListBox.ContextMenu>
              <ListBox.GroupStyle>
                <GroupStyle>
                  <GroupStyle.HeaderTemplate>
                    <DataTemplate>
                      <Border BorderBrush="{Line}" BorderThickness="0,0,0,1" Margin="4,12,4,6" Padding="2,0,0,6">
                        <Border.Style><Style TargetType="Border"><Style.Triggers><DataTrigger Binding="{Binding Name}" Value=""><Setter Property="Visibility" Value="Collapsed"/></DataTrigger></Style.Triggers></Style></Border.Style>
                        <StackPanel Orientation="Horizontal">
                          <TextBlock Text="&#xE8B7;" FontFamily="Segoe MDL2 Assets" FontSize="14" Foreground="{Accent}" VerticalAlignment="Center" Margin="0,0,8,0"/>
                          <TextBlock Text="{Binding Name}" FontWeight="SemiBold" FontSize="15" VerticalAlignment="Center"/>
                          <TextBlock Text="{Binding ItemCount, StringFormat='({0})'}" Opacity="0.7" FontSize="12" VerticalAlignment="Center" Margin="6,1,0,0"/>
                        </StackPanel>
                      </Border>
                    </DataTemplate>
                  </GroupStyle.HeaderTemplate>
                </GroupStyle>
                <GroupStyle>
                  <GroupStyle.HeaderTemplate>
                    <DataTemplate>
                      <Border Margin="14,8,4,2">
                        <Border.Style><Style TargetType="Border"><Style.Triggers><DataTrigger Binding="{Binding Name}" Value=""><Setter Property="Visibility" Value="Collapsed"/></DataTrigger></Style.Triggers></Style></Border.Style>
                        <StackPanel Orientation="Horizontal">
                          <TextBlock Text="{Binding Name}" Foreground="{Accent}" FontWeight="SemiBold" FontSize="13.5" VerticalAlignment="Center"/>
                          <TextBlock Text="{Binding ItemCount, StringFormat='({0})'}" Opacity="0.7" FontSize="12" VerticalAlignment="Center" Margin="6,1,0,0"/>
                        </StackPanel>
                      </Border>
                    </DataTemplate>
                  </GroupStyle.HeaderTemplate>
                </GroupStyle>
              </ListBox.GroupStyle>
              <ListBox.ItemContainerStyle>
                <Style TargetType="ListBoxItem">
                  <Setter Property="Foreground" Value="{Ink}"/><Setter Property="Cursor" Value="Hand"/><Setter Property="HorizontalContentAlignment" Value="Stretch"/>
                  <Setter Property="Template"><Setter.Value><ControlTemplate TargetType="ListBoxItem">
                    <Border x:Name="B" Background="Transparent" Padding="10,7" Margin="3,1" CornerRadius="6"><ContentPresenter/></Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsMouseOver" Value="True"><Setter TargetName="B" Property="Background" Value="{Hover}"/></Trigger>
                      <Trigger Property="IsSelected" Value="True"><Setter TargetName="B" Property="Background" Value="{Select}"/></Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate></Setter.Value></Setter>
                </Style>
              </ListBox.ItemContainerStyle>
              <ListBox.ItemTemplate><DataTemplate>
                <DockPanel>
                  <TextBlock DockPanel.Dock="Left" Text="&#xE958;" FontFamily="Segoe MDL2 Assets" FontSize="20" Foreground="{Accent}" VerticalAlignment="Center" Margin="2,0,12,0"/>
                  <StackPanel>
                    <TextBlock Text="{Binding Name}" FontWeight="SemiBold" TextTrimming="CharacterEllipsis"/>
                    <TextBlock Text="{Binding Info}" Foreground="{Soft}" FontSize="12.5" TextTrimming="CharacterEllipsis" Margin="0,2,0,0"/>
                  </StackPanel>
                </DockPanel>
              </DataTemplate></ListBox.ItemTemplate>
            </ListBox>
            <StackPanel x:Name="EmptyPanel" VerticalAlignment="Center" HorizontalAlignment="Center" MaxWidth="420" Visibility="Collapsed">
              <TextBlock Text="&#xE958;" FontFamily="Segoe MDL2 Assets" FontSize="40" Foreground="{Soft}" HorizontalAlignment="Center"/>
              <TextBlock x:Name="TxtEmpty" TextWrapping="Wrap" TextAlignment="Center" Foreground="{Soft}" Margin="0,12,0,0"/>
              <Button x:Name="BtnChooseFolder" Style="{StaticResource Accent}" Content="Choose folder..." HorizontalAlignment="Center" Margin="0,14,0,0"/>
            </StackPanel>
          </Grid>
        </DockPanel>
      </Border>
      <DockPanel Grid.Column="2">
        <Border DockPanel.Dock="Bottom" Style="{StaticResource Card}" Margin="0,0,16,0">
            <StackPanel>
              <TextBlock Text="4   MAKE THE STICK" Style="{StaticResource Section}"/>
              <StackPanel x:Name="ReadyList"/>
              <Button x:Name="BtnMake" Style="{StaticResource Accent}" Content="Make USB stick..." Padding="14,11" FontSize="15" Margin="0,10,0,0"/>
              <StackPanel x:Name="WorkPanel" Margin="0,16,0,0" Visibility="Collapsed">
                <ProgressBar x:Name="WorkBar"/>
                <TextBlock x:Name="TxtWork" Style="{StaticResource Note}" Foreground="{Ink}" TextTrimming="CharacterEllipsis" TextWrapping="NoWrap"/>
                <TextBlock x:Name="TxtWorkNote" Style="{StaticResource Note}" Margin="0,2,0,0"/>
                <Button x:Name="BtnCancel" Content="Cancel" HorizontalAlignment="Left" Margin="0,10,0,0"/>
              </StackPanel>
              <Border x:Name="DonePanel" Background="{Band}" CornerRadius="8" Padding="16,12" Margin="0,16,0,0" Visibility="Collapsed">
                <StackPanel>
                  <TextBlock x:Name="TxtDoneHead" FontWeight="SemiBold" Foreground="{Good}" TextWrapping="Wrap"/>
                  <TextBlock x:Name="TxtDone" TextWrapping="Wrap" LineHeight="20" Margin="0,6,0,0" FontSize="13.5"/>
                  <Button x:Name="BtnEject" Content="Eject the stick" HorizontalAlignment="Left" Margin="0,10,0,0"/>
                </StackPanel>
              </Border>
            </StackPanel>
        </Border>
        <ScrollViewer VerticalScrollBarVisibility="Visible">
        <StackPanel Margin="0,0,4,0">
          <Border Style="{StaticResource Card}">
            <StackPanel>
              <TextBlock Text="2   USB STICK" Style="{StaticResource Section}"/>
              <DockPanel>
                <Button x:Name="BtnRefresh" DockPanel.Dock="Right" Content="Refresh" Margin="8,0,0,0" ToolTip="Look for USB sticks again (F5)"/>
                <ComboBox x:Name="CmbUsb"/>
              </DockPanel>
              <TextBlock x:Name="TxtUsbInfo" Style="{StaticResource Note}"/>
              <TextBlock x:Name="TxtHidden" Style="{StaticResource Note}" FontSize="12" Opacity="0.85"/>
            </StackPanel>
          </Border>
          <Border Style="{StaticResource Card}">
            <StackPanel>
              <TextBlock Text="3   OPTIONS" Style="{StaticResource Section}"/>
              <StackPanel x:Name="FilesOptions">
                <TextBlock Text="Starts on" Style="{StaticResource Label}" Margin="0,0,0,5"/>
                <ComboBox x:Name="CmbScheme">
                  <ComboBoxItem Content="UEFI PCs (GPT): nearly every PC from 2012 on"/>
                  <ComboBoxItem Content="Older PCs too: BIOS and UEFI (MBR)"/>
                </ComboBox>
                <TextBlock Text="File system" Style="{StaticResource Label}"/>
                <ComboBox x:Name="CmbFs">
                  <ComboBoxItem Content="FAT32: starts every UEFI PC (recommended)"/>
                  <ComboBoxItem Content="NTFS: for files over 4 GB"/>
                </ComboBox>
                <TextBlock Text="Name on the stick" Style="{StaticResource Label}"/>
                <TextBox x:Name="TxtLabel" Style="{StaticResource ClearBox}" MaxLength="32" Tag="BOOT USB"/>
                <TextBlock x:Name="TxtWinHead" Text="WINDOWS 11 EXTRAS" Style="{StaticResource Label}" FontSize="12" FontWeight="SemiBold" Margin="0,16,0,0"/>
                <CheckBox x:Name="ChkBypass" Content="Skip the TPM, Secure Boot and memory checks" Margin="0,6,0,0"/>
                <CheckBox x:Name="ChkLocal" Content="Allow a local account (no Microsoft account needed)"/>
              </StackPanel>
              <CheckBox x:Name="ChkRaw" Content="Write as a raw disk image (dd mode)" Margin="0,16,0,0"/>
              <CheckBox x:Name="ChkCheck" Content="Check the stick afterwards (a few minutes longer)"/>
              <TextBlock x:Name="TxtOptNote" Style="{StaticResource Note}"/>
            </StackPanel>
          </Border>
        </StackPanel>
        </ScrollViewer>
      </DockPanel>
    </Grid>
  </DockPanel>
</Window>
'@

function Set-Status([string]$Text, [string]$Tone = 'Good') {
    $script:UI.TxtStatus.Text = $Text
    $script:UI.TxtStatus.Foreground = Get-Brush $Tone
    $script:StatusTimer.Stop()
    if ($Text -and $Tone -ne 'Bad') { $script:StatusTimer.Start() }
}

function Get-SelectedIso {
    $it = $script:UI.LstIso.SelectedItem
    if ($it) { return $it }
    return $null
}

function Get-IsoDetail($Row) {
    if (-not $Row) { return $null }
    if ($env:BUM_FAKE_ISOS) {
        $k = switch -Wildcard ($Row.TypeText) { 'Windows*' { 'Windows' } 'Starts UEFI*' { 'Uefi' } 'Older*' { 'Bios' } default { 'Data' } }
        return [pscustomobject]@{ Problem = ''; Kind = $k; Arch = '64-bit (x64)'; Wim = $(if ($k -eq 'Windows') { 'sources\install.wim' } else { '' }); WimSize = $(if ($k -eq 'Windows') { 4.6GB } else { 0 })
            BigFiles = @(); Files = 980; Total = $Row.Size; HasBootsect = ($k -eq 'Windows'); HasUnattend = $false; Bios = $true; Hybrid = ($Row.TypeText -like '*raw*'); Label = ($Row.Name -replace '\.iso$', '' -replace '\(example\)', '').Trim()
        }
    }
    return $script:IsoInfo[(Get-IsoKey $Row.Path)]
}

function Get-SelectedStick {
    $it = $script:UI.CmbUsb.SelectedItem
    if ($it -and $it.Tag) { return $it.Tag }
    return $null
}

function Get-Selected {
    <# Everything chosen so far and what it means. #>
    $ui = $script:UI
    $row = Get-SelectedIso
    $info = Get-IsoDetail $row
    $stick = Get-SelectedStick
    $raw = [bool]$ui.ChkRaw.IsChecked -and $info -and $info.Hybrid
    $fs = @('FAT32', 'NTFS')[[Math]::Max(0, $ui.CmbFs.SelectedIndex)]
    $scheme = @('GPT', 'MBR')[[Math]::Max(0, $ui.CmbScheme.SelectedIndex)]
    $need = if (-not $row) { 0 } elseif ($raw) { $row.Size } elseif ($info -and -not $info.Problem) { $info.Total + 64MB } else { $row.Size + 64MB }
    $problem = ''
    $warn = ''
    if ($row -and $info -and -not $info.Problem -and -not $raw) {
        $split = $fs -eq 'FAT32' -and $info.Wim -eq 'sources\install.wim' -and $info.WimSize -gt $script:Fat32FileLimit
        if ($fs -eq 'FAT32' -and @($info.BigFiles).Count) { $problem = "$(@($info.BigFiles)[0]) is bigger than 4 GB, which FAT32 can't hold. Choose NTFS$(if ($info.Hybrid) { ', or write it as a raw disk image' })." }
        elseif ($fs -eq 'FAT32' -and $info.Wim -eq 'sources\install.esd' -and $info.WimSize -gt $script:Fat32FileLimit) { $problem = 'Its install.esd is over 4 GB and can''t be split. Choose NTFS.' }
        elseif ($info.Kind -eq 'Bios') { $problem = if ($info.Hybrid) { 'Copying its files won''t make a stick that starts. Tick Write as a raw disk image.' } else { 'It only starts older PCs from a CD: copying its files won''t make a stick that starts.' } }
        if ($split) { $warn = "install.wim ($(Format-Size $info.WimSize)) is split into parts so it fits on FAT32." }
    }
    $isoOnStick = $false
    if ($row -and $stick) { foreach ($l in @($stick.Letters)) { if ($row.Path -like "$l\*") { $isoOnStick = $true } } }
    return [pscustomobject]@{
        Row = $row; Info = $info; Stick = $stick; Raw = [bool]$raw; FileSystem = $fs; Scheme = $scheme; Need = [double]$need
        IsoOk = [bool]($row -and $info -and -not $info.Problem -and -not $problem); Problem = $problem; Warn = $warn
        StickOk = [bool]($stick -and $stick.Size -ge $need -and -not $isoOnStick); IsoOnStick = $isoOnStick
        Label = Get-SafeLabel $ui.TxtLabel.Text $fs
        Windows = [bool]($info -and $info.Kind -eq 'Windows')
        Bypass = [bool]$ui.ChkBypass.IsChecked; Local = [bool]$ui.ChkLocal.IsChecked; Check = [bool]$ui.ChkCheck.IsChecked
    }
}

function New-ReadyLine([string]$Text, [bool]$Ok) {
    $sp = New-Object Windows.Controls.DockPanel; $sp.Margin = '0,0,0,8'
    $mark = New-Object Windows.Controls.TextBlock
    $mark.FontFamily = 'Segoe MDL2 Assets'; $mark.FontSize = 13; $mark.Width = 24; $mark.VerticalAlignment = 'Top'; $mark.Margin = '0,3,0,0'
    $mark.Text = if ($Ok) { [string][char]0xE73E } else { [string][char]0xE91F }
    $mark.Foreground = if ($Ok) { Get-Brush 'Good' } else { Get-Brush 'Soft' }
    [Windows.Controls.DockPanel]::SetDock($mark, 'Left'); [void]$sp.Children.Add($mark)
    $t = New-Object Windows.Controls.TextBlock; $t.Text = $Text; $t.TextWrapping = 'Wrap'
    if (-not $Ok) { $t.Foreground = Get-Brush 'Soft' }
    [void]$sp.Children.Add($t)
    return $sp
}

function Set-Note($Block, [string]$Text, [string]$Tone = 'Soft') {
    $Block.Text = $Text
    $Block.Foreground = Get-Brush $Tone
    $Block.Visibility = if ($Text) { 'Visible' } else { 'Collapsed' }
}

function Update-Ready {
    <# The notes under each part, the options that apply and whether Make USB stick can be pressed. #>
    $ui = $script:UI
    if (-not $ui -or $script:Updating) { return }
    $script:Updating = $true
    try {
        $s = Get-Selected
        $busy = [bool]$script:Worker
        # Part 1: what the picked image is.
        $ui.BtnRemoveIso.Visibility = if ($s.Row -and -not $busy) { 'Visible' } else { 'Collapsed' }
        if (-not $s.Row) {
            $ui.TxtIsoHead.Text = 'No disc image chosen'
            Set-Note $ui.TxtIsoInfo 'Pick one from the list, or press Browse to choose an .iso from anywhere.'
        } else {
            $ui.TxtIsoHead.Text = "$($s.Row.Name)  ·  $($s.Row.SizeText)"
            if (-not $s.Info) { Set-Note $ui.TxtIsoInfo 'Looking inside it (read only)...' }
            elseif ($s.Info.Problem) { Set-Note $ui.TxtIsoInfo "Windows couldn't open it as a disc image: $($s.Info.Problem)" 'Bad' }
            else {
                $what = switch ($s.Info.Kind) {
                    'Windows' { "Windows installer$(if ($s.Info.Arch) { ', ' + $s.Info.Arch }). $(Split-Path -Leaf $s.Info.Wim) is $(Format-Size $s.Info.WimSize)." }
                    'Uefi' { "Starts UEFI PCs$(if ($s.Info.Arch) { ', ' + $s.Info.Arch }), like most Linux images.$(if ($s.Info.Bios) { ' It has BIOS start-up files too.' })" }
                    'Bios' { 'Starts older PCs (BIOS) only, from a CD.' }
                    default { "Nothing on it starts a PC: it looks like a data disc. The stick will just hold its files." }
                }
                $what += " $($s.Info.Files) files$(if ($s.Info.Label) { ', named ' + $s.Info.Label })."
                if ($s.Info.Hybrid) { $what += ' It can also be written as a raw disk image.' }
                $tone = 'Soft'
                if ($s.Problem) { $what += "`n" + $s.Problem; $tone = 'Bad' }
                elseif ($s.Info.Kind -eq 'Data') { $tone = 'Warn' }
                Set-Note $ui.TxtIsoInfo $what $tone
            }
        }
        # Part 2: the stick.
        $stick = $s.Stick
        if (-not $stick) { Set-Note $ui.TxtUsbInfo 'Plug in a USB stick. The list updates by itself.' }
        elseif ($s.IsoOnStick) { Set-Note $ui.TxtUsbInfo 'The disc image is on this stick. Copy it to the PC first, or choose another stick.' 'Bad' }
        elseif ($s.Need -gt 0 -and $stick.Size -lt $s.Need) { Set-Note $ui.TxtUsbInfo "That stick is too small: this image needs $(Format-Size $s.Need)." 'Bad' }
        else {
            $t = "Everything on $($stick.Name) is wiped."
            if (-not $s.Raw -and $s.FileSystem -eq 'FAT32' -and $stick.Size -gt $script:MaxFat32Part + 16MB) { $t += ' It gets a 32 GB partition (the most Windows can format as FAT32); the rest stays empty.' }
            Set-Note $ui.TxtUsbInfo $t 'Warn'
        }
        # Part 3: which options apply.
        $hybrid = [bool]($s.Info -and $s.Info.Hybrid)
        $ui.ChkRaw.IsEnabled = $hybrid -and -not $busy
        if (-not $hybrid -and $ui.ChkRaw.IsChecked) { $ui.ChkRaw.IsChecked = $false }
        $ui.FilesOptions.IsEnabled = -not $s.Raw -and -not $busy
        $ui.FilesOptions.Opacity = if ($s.Raw) { 0.45 } else { 1 }
        foreach ($c in 'ChkBypass', 'ChkLocal', 'TxtWinHead') { $ui[$c].IsEnabled = $s.Windows }
        $ui.TxtWinHead.Opacity = if ($s.Windows) { 1 } else { 0.5 }
        $ui.ChkCheck.IsEnabled = -not $busy
        $note = ''; $tone = 'Soft'
        if ($s.Raw) { $note = 'The image is written byte for byte, so Starts on, File system and Name don''t apply. Windows will see only a small part of the stick afterwards.' }
        elseif ($s.Warn) { $note = $s.Warn }
        if (-not $s.Raw -and $s.FileSystem -eq 'NTFS') {
            $n2 = if ($s.Scheme -eq 'GPT') { 'Most UEFI PCs can''t start from an NTFS stick. Keep FAT32 unless the image has a file over 4 GB.' }
                  elseif ($s.Windows) { 'NTFS with MBR starts older BIOS PCs; most UEFI PCs can''t start from NTFS.' }
                  else { 'Most PCs can''t start a Linux stick from NTFS. Keep FAT32 unless the image has a file over 4 GB.' }
            $note = (@($note, $n2) | Where-Object { $_ }) -join ' '; $tone = 'Warn'
        } elseif (-not $s.Raw -and $s.Scheme -eq 'MBR' -and $s.Info -and $s.Info.Kind -eq 'Uefi' -and -not $s.Windows) {
            $note = (@($note, 'A Linux stick made by copying files starts UEFI PCs only, even with MBR.' + $(if ($hybrid) { ' For older BIOS PCs, write it as a raw disk image.' } else { '' })) | Where-Object { $_ }) -join ' '
        }
        if ($s.Windows -and -not $s.Raw -and ($s.Bypass -or $s.Local) -and $s.Info.HasUnattend) { $note = (@($note, 'The image has its own autounattend.xml: the app''s replaces it.') | Where-Object { $_ }) -join ' '; $tone = 'Warn' }
        Set-Note $ui.TxtOptNote $note $tone
        # Part 4: the checklist and the button.
        $ui.ReadyList.Children.Clear()
        $isoLine = if ($s.IsoOk) { "$($s.Row.Name)" } elseif ($s.Row -and -not $s.Info) { 'Looking inside the disc image...' } else { 'A disc image that can be made into a stick' }
        [void]$ui.ReadyList.Children.Add((New-ReadyLine $isoLine $s.IsoOk))
        [void]$ui.ReadyList.Children.Add((New-ReadyLine $(if ($s.StickOk) { "$($stick.Name), $(Format-Size $stick.Size)$(if (@($stick.Letters).Count) { ' (' + (@($stick.Letters) -join ', ') + ')' })" } else { 'A USB stick big enough for it' }) $s.StickOk))
        $how = if ($s.Raw) { 'Raw disk image' } else { "$(if ($s.Scheme -eq 'GPT') { 'UEFI (GPT)' } else { 'BIOS and UEFI (MBR)' }), $($s.FileSystem), named $($s.Label)" }
        [void]$ui.ReadyList.Children.Add((New-ReadyLine $how ($s.IsoOk -and $s.StickOk)))
        $ui.BtnMake.IsEnabled = $s.IsoOk -and $s.StickOk -and -not $busy
        foreach ($c in 'BtnBrowse', 'LstIso', 'LstIsoTabs', 'CmbUsb', 'BtnRefresh', 'TxtSearch', 'BtnSettings') { $ui[$c].IsEnabled = -not $busy }
        Update-Counts
    } finally { $script:Updating = $false }
}

function Update-Counts {
    $ui = $script:UI
    $n = @($script:IsoRows).Count
    $shown = $ui.LstIso.Items.Count
    $parts = @()
    $parts += if ($ui.TxtSearch.Text.Trim()) { "$shown of $n disc images match (every tab)" }
              elseif ($script:Settings.IsoTab) { "$shown in $($script:Settings.IsoTab), $n disc images in all" }
              else { "$n disc image$(if ($n -ne 1) { 's' })" }
    if ($script:RemovedHere) { $parts += "$script:RemovedHere taken off the list" }
    $k = @($script:Sticks).Count
    $parts += "$k USB stick$(if ($k -ne 1) { 's' })"
    if ($script:HiddenCount) { $parts += "$script:HiddenCount other drive$(if ($script:HiddenCount -ne 1) { 's' }) hidden" }
    $ui.TxtCounts.Text = $parts -join '  ·  '
}

function Set-DefaultsFor($Info) {
    <# Sensible choices for a newly picked image: its own name on the stick, and the raw image tick off unless it's the only way. #>
    $ui = $script:UI
    if (-not $Info -or $Info.Problem) { return }
    $name = if ($Info.Label) { $Info.Label } else { [IO.Path]::GetFileNameWithoutExtension((Get-SelectedIso).Name) }
    $ui.TxtLabel.Text = Get-SafeLabel $name (@('FAT32', 'NTFS')[[Math]::Max(0, $ui.CmbFs.SelectedIndex)])
    if ($Info.Kind -eq 'Bios' -and $Info.Hybrid) { $ui.ChkRaw.IsChecked = $true }
    elseif ($Info.Kind -ne 'Bios') { $ui.ChkRaw.IsChecked = $false }
    if ($Info.Kind -ne 'Windows') { $ui.ChkBypass.IsChecked = $false; $ui.ChkLocal.IsChecked = $false }
    else { $ui.ChkBypass.IsChecked = $script:Settings.BypassChecks -eq 'True'; $ui.ChkLocal.IsChecked = $script:Settings.LocalAccount -eq 'True' }
}

function Update-IsoTabs {
    <# The tab strip, like ISO Library: All, then a tab for each folder the disc images are in. #>
    $ui = $script:UI
    $tabs = @([pscustomobject]@{ Key = ''; Name = 'All'; Count = @($script:IsoRows).Count })
    foreach ($g in @($script:IsoRows | Group-Object Group | Sort-Object Name)) { $tabs += [pscustomobject]@{ Key = $g.Name; Name = $g.Name; Count = $g.Count } }
    if (-not @($tabs | Where-Object { $_.Key -eq $script:Settings.IsoTab }).Count) { $script:Settings.IsoTab = '' }
    $script:TabsLoading = $true
    try {
        $ui.LstIsoTabs.ItemsSource = $tabs
        $ui.LstIsoTabs.SelectedItem = @($tabs | Where-Object { $_.Key -eq $script:Settings.IsoTab })[0]
        $ui.LstIsoTabs.Visibility = if (@($script:IsoRows).Count) { 'Visible' } else { 'Collapsed' }
    } finally { $script:TabsLoading = $false }
}

function Set-IsoTab([string]$Key) {
    <# Shows a tab ('' = All) and remembers it for next time. #>
    $script:Settings.IsoTab = $Key
    Update-IsoFilter
}

function Update-IsoFilter {
    <# Fills the list: the tab's disc images, under a heading for each folder in the tab (All: under each tab's name
       first). A search looks in every tab. #>
    $ui = $script:UI
    $q = $ui.TxtSearch.Text.Trim()
    $words = @($q -split '\s+' | Where-Object { $_ })
    $keep = Get-SelectedIso
    Update-IsoTabs
    $tab = [string]$script:Settings.IsoTab
    $everyTab = $words.Count -gt 0 -or -not $tab
    $list = New-Object Collections.ObjectModel.ObservableCollection[object]
    foreach ($r in $script:IsoRows) {
        if (-not $words.Count -and $tab -and $r.Group -ne $tab) { continue }
        $hay = "$($r.Name) $($r.Folder) $($r.Group)"
        $ok = $true
        foreach ($w in $words) { if ($hay.IndexOf($w, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $ok = $false; break } }
        if ($ok) { $list.Add($r) }
    }
    $view = [Windows.Data.CollectionViewSource]::GetDefaultView($list)
    if ($everyTab) {
        $view.GroupDescriptions.Add((New-Object Windows.Data.PropertyGroupDescription 'Group'))
        $view.SortDescriptions.Add((New-Object ComponentModel.SortDescription 'Group', 'Ascending'))
    }
    # Disc images straight in the tab's folder come first, with no heading.
    $view.GroupDescriptions.Add((New-Object Windows.Data.PropertyGroupDescription 'Section'))
    $view.SortDescriptions.Add((New-Object ComponentModel.SortDescription 'Section', 'Ascending'))
    $view.SortDescriptions.Add((New-Object ComponentModel.SortDescription 'Name', 'Ascending'))
    $ui.LstIso.ItemsSource = $list
    if ($keep -and $ui.LstIso.Items.Contains($keep)) { $ui.LstIso.SelectedItem = $keep }
    $hasFolder = $script:Settings.IsoFolder -and (Test-Path -LiteralPath $script:Settings.IsoFolder -PathType Container)
    if ($env:BUM_FAKE_ISOS) { $hasFolder = $true }
    $ui.EmptyPanel.Visibility = if ($ui.LstIso.Items.Count) { 'Collapsed' } else { 'Visible' }
    $ui.BtnChooseFolder.Visibility = if ($hasFolder) { 'Collapsed' } else { 'Visible' }
    $ui.TxtEmpty.Text = if (-not $hasFolder) { 'Choose the folder you keep your disc images (.iso files) in. You can change it any time in Settings, or press Browse to pick a single .iso.' }
                        elseif (@($script:IsoRows).Count) { "No disc image matches `"$q`"." }
                        else { 'There are no .iso files in that folder or the folders inside it.' }
    Update-Counts
}

function Update-IsoList {
    $ui = $script:UI
    $folder = $script:Settings.IsoFolder
    $rows = @(Get-IsoFiles $folder)
    if ($script:PickedRow -and -not ($rows | Where-Object { $_.Path -eq $script:PickedRow.Path })) { $rows = @($script:PickedRow) + $rows }
    # Disc images taken off the list stay off it (only the list entry: the file is never touched).
    $gone = @{}; foreach ($p in Get-RemovedIso) { $gone[$p.ToLowerInvariant()] = 1 }
    $script:RemovedHere = @($rows | Where-Object { $gone.ContainsKey($_.Path.ToLowerInvariant()) }).Count
    $script:IsoRows = @($rows | Where-Object { -not $gone.ContainsKey($_.Path.ToLowerInvariant()) })
    $ui.TxtFolder.Text = if ($env:BUM_FAKE_ISOS) { 'From X:\Disc images and the folders inside it' }
                         elseif ($folder) { "From $folder and the folders inside it" } else { 'No disc-image folder chosen yet' }
    $ui.TxtFolder.ToolTip = $folder
    $keepPath = if (Get-SelectedIso) { (Get-SelectedIso).Path } else { $script:Settings.LastIso }
    Update-IsoFilter
    if ($keepPath) { foreach ($r in $ui.LstIso.Items) { if ($r.Path -eq $keepPath) { $ui.LstIso.SelectedItem = $r; $ui.LstIso.ScrollIntoView($r); break } } }
    Update-Ready
}

function Invoke-BrowseIso {
    $dlg = New-Object Microsoft.Win32.OpenFileDialog
    $dlg.Title = 'Choose a disc image'
    $dlg.Filter = 'Disc images (*.iso)|*.iso'
    if ($script:Settings.IsoFolder -and (Test-Path -LiteralPath $script:Settings.IsoFolder)) { $dlg.InitialDirectory = $script:Settings.IsoFolder }
    if (-not $dlg.ShowDialog($script:Window)) { return }
    Select-IsoPath $dlg.FileName
}

function Remove-IsoFromList {
    <# Takes the chosen disc image off the list and remembers that in Settings. Only the list entry goes: the file is never deleted or moved. #>
    $ui = $script:UI
    $row = Get-SelectedIso
    if (-not $row -or $script:Worker) { return }
    $at = $ui.LstIso.SelectedIndex
    Set-RemovedIso (@(Get-RemovedIso) + $row.Path)
    if ($script:PickedRow -and $script:PickedRow.Path -eq $row.Path) { $script:PickedRow = $null }
    $script:IsoRows = @($script:IsoRows | Where-Object { $_.Path -ne $row.Path })
    $script:RemovedHere = [int]$script:RemovedHere + 1
    if ($script:Settings.LastIso -eq $row.Path) { $script:Settings.LastIso = ''; Save-AppSetting }
    Write-AppLog "Taken off the list (file left alone): $($row.Path)"
    $ui.LstIso.SelectedItem = $null
    Update-IsoFilter
    if ($ui.LstIso.Items.Count) { $ui.LstIso.SelectedIndex = [Math]::Min([Math]::Max(0, $at), $ui.LstIso.Items.Count - 1); [void]$ui.LstIso.Focus() }
    Update-Ready
    Set-Status "$($row.Name) is off the list. The file is still where it was; Settings can put it back."
}

function Restore-IsoToList([string[]]$Paths) {
    <# Puts disc images back on the list (no paths: all of them). #>
    $keep = if ($Paths) { $back = @{}; foreach ($p in $Paths) { $back[$p.ToLowerInvariant()] = 1 }; @(Get-RemovedIso | Where-Object { -not $back.ContainsKey($_.ToLowerInvariant()) }) } else { @() }
    Set-RemovedIso $keep
    Update-IsoList
}

function Select-IsoPath([string]$Path) {
    <# Picks an .iso by path, adding it to the top of the list if it isn't in the folder. Picking one that was taken off the list puts it back. #>
    $ui = $script:UI
    if (@(Get-RemovedIso | Where-Object { $_ -eq $Path }).Count) { Restore-IsoToList @($Path) }
    $row = @($script:IsoRows | Where-Object { $_.Path -eq $Path })[0]
    if (-not $row) {
        $fi = New-Object IO.FileInfo $Path
        $row = New-IsoRow -Name $fi.Name -Path $fi.FullName -Folder '(picked)' -Size $fi.Length -TypeText (Get-CachedTypeText $fi.FullName)
        $script:PickedRow = $row
        $script:IsoRows = @($row) + @($script:IsoRows)
    }
    $ui.TxtSearch.Text = ''
    if ($script:Settings.IsoTab -and $script:Settings.IsoTab -ne $row.Group) { $script:Settings.IsoTab = $row.Group }   # show the tab it's in
    Update-IsoFilter
    $ui.LstIso.SelectedItem = $row
    $ui.LstIso.ScrollIntoView($row)
}

function Invoke-IsoPicked {
    $row = Get-SelectedIso
    if ($row) {
        $script:Settings.LastIso = $row.Path; Save-AppSetting
        $info = Get-IsoDetail $row
        if ($info) { Set-DefaultsFor $info } elseif (Test-Path -LiteralPath $row.Path) { Start-IsoProbe $row.Path }
    }
    Update-Ready
}

function Update-UsbList {
    $ui = $script:UI
    $keep = if (Get-SelectedStick) { (Get-SelectedStick).UniqueId } else { '' }
    $max = if ($script:Settings.AllowBig -eq 'True') { 0 } else { $script:SafeLimit }
    $all = @(Get-DiskList)
    $sticks = @(); $hidden = @{}
    foreach ($d in $all) {
        $why = Get-DiskRefusal -Disk $d -MaxBytes $max
        if ($why) { $hidden[$why] = 1 + [int]$hidden[$why] } else { $sticks += $d }
    }
    $script:Sticks = $sticks
    $script:HiddenCount = $all.Count - $sticks.Count
    $script:DiskSignature = Get-DiskSignature
    $ui.CmbUsb.Items.Clear()
    if (-not $sticks.Count) {
        $it = New-Object Windows.Controls.ComboBoxItem; $it.Content = 'No USB stick found'; $it.IsEnabled = $false
        [void]$ui.CmbUsb.Items.Add($it); $ui.CmbUsb.SelectedIndex = -1
    } else {
        foreach ($d in $sticks) {
            $it = New-Object Windows.Controls.ComboBoxItem
            $where = if (@($d.Letters).Count) { "$(@($d.Letters) -join ', ')  " } else { '' }
            $it.Content = "$where$($d.Name)  ·  $(Format-Size $d.Size)"
            $it.Tag = $d
            [void]$ui.CmbUsb.Items.Add($it)
            if ($d.UniqueId -eq $keep) { $ui.CmbUsb.SelectedItem = $it }
        }
        if ($ui.CmbUsb.SelectedIndex -lt 0 -and $sticks.Count -eq 1) { $ui.CmbUsb.SelectedIndex = 0 }
    }
    $words = @()
    $names = [ordered]@{ Internal = 'inside the PC'; System = 'used by Windows'; Fixed = 'USB drive Windows treats as a fixed disk'; Empty = 'card reader with no card'; TooBig = 'USB drive over 256 GB (Settings can allow it)' }
    foreach ($k in $names.Keys) { if ($hidden[$k]) { $words += "$($hidden[$k]) $($names[$k])" } }
    $ui.TxtHidden.Text = if ($words.Count) { "Not listed, so they can't be wiped: $($words -join ', ')." } else { '' }
    $ui.TxtHidden.Visibility = if ($words.Count) { 'Visible' } else { 'Collapsed' }
    Update-Ready
}

function Get-DiskSignature {
    <# A cheap fingerprint of the disks and drive letters, to notice a stick going in or out. #>
    if ($env:BUM_FAKE_DISKS) { return 'fake' }
    $c = try { [string](Get-ItemProperty 'HKLM:\SYSTEM\CurrentControlSet\Services\disk\Enum' -Name Count -ErrorAction Stop).Count } catch { '?' }   # no disk count: the drive letters still show a change
    return "$c|$([Environment]::GetLogicalDrives() -join '')"
}

function Start-MakeUsb {
    $s = Get-Selected
    if (-not ($s.IsoOk -and $s.StickOk) -or $script:Worker) { return }
    $how = if ($s.Raw) { 'written as a raw disk image' } else { "$($s.FileSystem), $(if ($s.Scheme -eq 'GPT') { 'for UEFI PCs' } else { 'for BIOS and UEFI PCs' })" }
    if (-not (Show-WipeConfirm -Stick $s.Stick -IsoName $s.Row.Name -How $how)) { Set-Status 'Nothing was wiped.' 'Soft'; return }
    # A fresh look at the stick, in case it was swapped since the list was made.
    $max = if ($script:Settings.AllowBig -eq 'True') { 0 } else { $script:SafeLimit }
    $now = @(Get-DiskList | Where-Object { $_.UniqueId -eq $s.Stick.UniqueId -and $_.Number -eq $s.Stick.Number -and -not (Get-DiskRefusal -Disk $_ -MaxBytes $max) })
    if (-not $now.Count) { [void](Show-AppMessage "That stick isn't there any more (or has changed). Nothing was wiped. Choose it again."); Update-UsbList; return }
    if ($env:BUM_FAKE_DISKS -and -not $script:TestLaunch) { [void](Show-AppMessage 'That is a made-up stick (preview mode). Nothing was wiped.'); return }
    $script:Settings.Scheme = $s.Scheme; $script:Settings.FileSystem = $s.FileSystem; $script:Settings.Check = [string]$s.Check
    if ($s.Windows) { $script:Settings.BypassChecks = [string]$s.Bypass; $script:Settings.LocalAccount = [string]$s.Local }
    Save-AppSetting
    $work = Join-Path $script:DataDir 'Work'
    if (-not (Test-Path -LiteralPath $work)) { New-Item -ItemType Directory -Path $work -Force | Out-Null }
    $jobPath = Join-Path $work 'job.json'; $statusPath = Join-Path $work 'status.json'; $cancelPath = Join-Path $work 'stop'
    foreach ($p in $statusPath, $cancelPath) { if (Test-Path -LiteralPath $p) { Remove-Item -LiteralPath $p -Force } }
    $job = [ordered]@{
        Mode = $(if ($s.Raw) { 'Raw' } else { 'Files' }); DiskNumber = $s.Stick.Number; DiskId = $s.Stick.UniqueId; MaxBytes = [double]$max
        IsoPath = $s.Row.Path; Scheme = $s.Scheme; FileSystem = $s.FileSystem; Label = $s.Label
        BypassChecks = ($s.Windows -and $s.Bypass); LocalAccount = ($s.Windows -and $s.Local); Check = $s.Check
        StatusPath = $statusPath; CancelPath = $cancelPath; LogPath = $script:LogPath
    }
    [IO.File]::WriteAllText($jobPath, (ConvertTo-Json -InputObject $job -Depth 4), (New-Object Text.UTF8Encoding $false))
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"", '-UsbJob', "`"$jobPath`"")
    Write-AppLog "Making a stick: disk $($s.Stick.Number) ($($s.Stick.Name), $(Format-Size $s.Stick.Size)), $($job.Mode), $($s.Scheme) $($s.FileSystem) '$($s.Label)', ISO $($s.Row.Path), extras $($job.BypassChecks)/$($job.LocalAccount), check $($s.Check)"
    try {
        $proc = if ($script:TestLaunch) { & $script:TestLaunch $argList } else { Start-Process -FilePath $ps -ArgumentList $argList -Verb RunAs -PassThru -WindowStyle Hidden }
    } catch {
        Remove-Item -LiteralPath $jobPath -Force -ErrorAction SilentlyContinue
        Write-AppLog "Admin refused: $($_.Exception.Message)"
        Set-Status 'Nothing was changed: Windows didn''t give admin, which wiping a stick needs.' 'Warn'
        return
    }
    $script:Worker = @{ Process = $proc; JobPath = $jobPath; StatusPath = $statusPath; CancelPath = $cancelPath; Stick = $s.Stick; Iso = $s.Row.Name; Raw = $s.Raw; Windows = $s.Windows }
    $ui = $script:UI
    $ui.DonePanel.Visibility = 'Collapsed'
    $ui.WorkPanel.Visibility = 'Visible'; $ui.WorkBar.Value = 0; $ui.TxtWork.Text = 'Waiting for admin...'; $ui.TxtWorkNote.Text = ''
    $ui.BtnCancel.IsEnabled = $true
    Update-Ready
    $script:PollTimer.Start()
}

function Update-Worker {
    $w = $script:Worker
    if (-not $w) { return }
    $ui = $script:UI
    $st = $null
    if (Test-Path -LiteralPath $w.StatusPath) {
        try { $st = Read-StatusFile $w.StatusPath | ConvertFrom-Json } catch { $st = $null }   # the status file is being written: read again on the next tick
    }
    if ($st -and -not $st.Done) { $ui.WorkBar.Value = [double]$st.Percent; $ui.TxtWork.Text = $st.Text; $ui.TxtWork.ToolTip = $st.Text; $ui.TxtWorkNote.Text = $st.Note; return }
    $ended = try { $w.Process.HasExited } catch { $false }   # not ready to say yet: asked again on the next tick
    if (-not $st -and -not $ended) { return }
    # Finished (or the worker ended without saying why).
    $script:Worker = $null
    Remove-Item -LiteralPath $w.JobPath -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $w.CancelPath -Force -ErrorAction SilentlyContinue
    $ui.WorkPanel.Visibility = 'Collapsed'
    if ($st -and $st.Step -eq 'Done') {
        $script:DoneLetter = [string]$st.Letter
        $ui.TxtDoneHead.Text = "$($w.Stick.Name)$(if ($st.Letter) { ' (' + $st.Letter + ':)' }) is ready."
        $lines = @("It now starts a PC from $($w.Iso).")
        if ($st.Note) { $lines += $st.Note }
        $lines += 'Plug it into the PC, switch on and press the boot menu key (often F12, F11, F9, F8 or Esc), then choose the USB stick.'
        if ($w.Raw) { $lines += 'Windows sees only a small part of it now: make it again to get the whole stick back.' }
        $ui.TxtDone.Text = $lines -join "`n"
        $ui.BtnEject.Visibility = if ($st.Letter) { 'Visible' } else { 'Collapsed' }
        $ui.BtnEject.IsEnabled = $true
        $ui.DonePanel.Visibility = 'Visible'
        Set-Status 'The stick is ready.'
    } else {
        $why = if ($st -and $st.Problem) { $st.Problem } else { "It stopped without saying why. The log is in $script:LogDir" }
        Write-AppLog "Not made: $why"
        [void](Show-AppMessage "The stick wasn't made:`n`n$why")
        Set-Status 'The stick wasn''t made.' 'Bad'
    }
    Update-UsbList
}

function Stop-Work {
    if (-not $script:Worker) { return }
    if (-not (Show-AppMessage 'Cancel making the stick? It will be only partly made, so make it again before you use it.' -YesText 'Cancel it' -NoText 'Keep going')) { return }
    [IO.File]::WriteAllText($script:Worker.CancelPath, 'stop')
    $script:UI.BtnCancel.IsEnabled = $false
    $script:UI.TxtWork.Text = 'Stopping...'
}

function Invoke-Eject {
    $l = $script:DoneLetter
    if (-not $l) { return }
    try {
        $item = (New-Object -ComObject Shell.Application).Namespace(17).ParseName("$($l):")
        if (-not $item) { throw 'it isn''t there any more' }
        $item.InvokeVerb('Eject')
        Write-AppLog "Ejected $($l):"
        $script:UI.BtnEject.IsEnabled = $false
        Set-Status "You can take the stick out now."
    } catch { Set-Status "Couldn't eject $($l): ($($_.Exception.Message)). Use Safely Remove in the taskbar." 'Warn' }
    $t = New-Object Windows.Threading.DispatcherTimer
    $t.Interval = [TimeSpan]::FromSeconds(2)
    $t.Add_Tick({ $this.Stop(); Invoke-Safely { Update-UsbList } })
    $t.Start()
}

function Invoke-Safely([scriptblock]$Action) {
    try { & $Action }
    catch { Write-AppLog "Error: $($_.Exception.Message) $($_.InvocationInfo.PositionMessage) $($_.ScriptStackTrace)"; [void](Show-AppMessage "Something went wrong:`n`n$($_.Exception.Message)") }
}
#endregion WINDOW

# ---------------------------------------------------------------------------
#  Start
# ---------------------------------------------------------------------------
try {
    $window = New-XamlWindow $mainXaml
    $script:Window = $window
    $window.Title = "$script:AppName v$script:AppVersion"
    $window.Icon = $script:AppIcon
    Set-TitleBar $window
    $ui = @{}
    foreach ($n in 'Logo', 'BtnSettings', 'BtnHelp', 'BtnAbout', 'TxtKeys', 'TxtCounts', 'TxtStatus', 'BtnBrowse', 'TxtSearch', 'TxtFolder', 'IsoInfoPanel', 'TxtIsoHead', 'TxtIsoInfo',
        'LstIso', 'EmptyPanel', 'TxtEmpty', 'BtnChooseFolder', 'BtnRefresh', 'CmbUsb', 'TxtUsbInfo', 'TxtHidden', 'FilesOptions', 'CmbScheme', 'CmbFs', 'TxtLabel', 'TxtWinHead',
        'ChkBypass', 'ChkLocal', 'ChkRaw', 'ChkCheck', 'TxtOptNote', 'ReadyList', 'BtnMake', 'WorkPanel', 'WorkBar', 'TxtWork', 'TxtWorkNote', 'BtnCancel', 'DonePanel',
        'TxtDoneHead', 'TxtDone', 'BtnEject', 'BtnRemoveIso', 'LstIsoTabs') { $ui[$n] = $window.FindName($n) }
    $script:UI = $ui
    $script:Worker = $null; $script:Probe = $null; $script:IsoRows = @(); $script:Sticks = @(); $script:HiddenCount = 0; $script:PickedRow = $null; $script:RemovedHere = 0
    $script:StatusTimer = New-Object Windows.Threading.DispatcherTimer
    $script:StatusTimer.Interval = [TimeSpan]::FromSeconds(10)
    $script:StatusTimer.Add_Tick({ $script:StatusTimer.Stop(); $script:UI.TxtStatus.Text = '' })
    $script:PollTimer = New-Object Windows.Threading.DispatcherTimer
    $script:PollTimer.Interval = [TimeSpan]::FromMilliseconds(400)
    $script:PollTimer.Add_Tick({
            Invoke-Safely { Update-Probe; Update-Worker }
            if (-not $script:Worker -and -not $script:Probe) { $script:PollTimer.Stop() }
        })
    # Plug in or take out a stick: the list updates by itself (a cheap look every 2 seconds).
    $script:PlugTimer = New-Object Windows.Threading.DispatcherTimer
    $script:PlugTimer.Interval = [TimeSpan]::FromSeconds(2)
    $script:PlugTimer.Add_Tick({
            if ($script:Worker) { return }
            $sig = Get-DiskSignature
            if ($sig -ne $script:DiskSignature) {
                if ($script:PendingSig -ne $sig) { $script:PendingSig = $sig; return }   # wait one more look, so Windows has finished with it
                $script:PendingSig = $null
                Invoke-Safely { Update-UsbList; Set-Status 'The USB stick list was updated.' 'Soft' }
            }
        })
    $ui.Logo.Source = Get-AssetImage 'Bootable-USB-Maker.png'
    # Fit the window to the screen.
    $wa = [Windows.SystemParameters]::WorkArea
    if ($window.Height -gt $wa.Height - 20) { $window.Height = $wa.Height - 20 }
    if ($window.Width -gt $wa.Width - 20) { $window.Width = $wa.Width - 20 }
    $ui.LstIsoTabs.Add_SelectionChanged({ if ($script:TabsLoading -or -not $script:UI.LstIsoTabs.SelectedItem) { return }; Invoke-Safely { Set-IsoTab $script:UI.LstIsoTabs.SelectedItem.Key; Save-AppSetting } })
    # Saved choices
    $ui.CmbScheme.SelectedIndex = if ($script:Settings.Scheme -eq 'MBR') { 1 } else { 0 }
    $ui.CmbFs.SelectedIndex = if ($script:Settings.FileSystem -eq 'NTFS') { 1 } else { 0 }
    $ui.ChkCheck.IsChecked = $script:Settings.Check -eq 'True'
    $ui.ChkBypass.IsChecked = $script:Settings.BypassChecks -eq 'True'
    $ui.ChkLocal.IsChecked = $script:Settings.LocalAccount -eq 'True'

    $ui.BtnBrowse.Add_Click({ Invoke-Safely { Invoke-BrowseIso } })
    $ui.BtnChooseFolder.Add_Click({ Invoke-Safely { $p = Select-IsoFolder $script:Settings.IsoFolder; if ($p) { $script:Settings.IsoFolder = $p; Save-AppSetting; Update-IsoList; Set-Status "Disc images from $p." } } })
    $ui.TxtSearch.Add_TextChanged({ Update-IsoFilter })
    $ui.LstIso.Add_SelectionChanged({ Invoke-Safely { Invoke-IsoPicked } })
    $ui.BtnRemoveIso.Add_Click({ Invoke-Safely { Remove-IsoFromList } })
    $ui.LstIso.Add_KeyDown({ param($s, $e) if ($e.Key -eq 'Delete') { $e.Handled = $true; Invoke-Safely { Remove-IsoFromList } } })
    # Right-click: select the row under the mouse first, then the menu acts on it.
    $ui.LstIso.Add_PreviewMouseRightButtonDown({
            param($s, $e)
            $d = $e.OriginalSource -as [Windows.DependencyObject]
            while ($d -and -not ($d -is [Windows.Controls.ListBoxItem])) {
                $d = if ($d -is [Windows.Media.Visual]) { [Windows.Media.VisualTreeHelper]::GetParent($d) } else { [Windows.LogicalTreeHelper]::GetParent($d) }
            }
            if ($d) { $d.IsSelected = $true; [void]$d.Focus() }
        })
    $ui.LstIso.ContextMenu.Add_Opened({
            $has = [bool](Get-SelectedIso) -and -not $script:Worker
            foreach ($m in $this.Items) { $m.IsEnabled = $has }
        })
    foreach ($m in $ui.LstIso.ContextMenu.Items) {
        $m.Add_Click({
                $row = Get-SelectedIso
                if (-not $row) { return }
                if ($this.Tag -eq 'Remove') { Invoke-Safely { Remove-IsoFromList } }
                elseif (Test-Path -LiteralPath $row.Path) { Start-Process explorer.exe "/select,`"$($row.Path)`"" }
                else { Set-Status "$($row.Name) isn't there any more." 'Warn' }
            })
    }
    $ui.LstIso.Add_MouseDoubleClick({ if ((Get-Selected).IsoOk -and (Get-Selected).StickOk) { Invoke-Safely { Start-MakeUsb } } })
    $ui.CmbUsb.Add_SelectionChanged({ Update-Ready })
    $ui.BtnRefresh.Add_Click({ Invoke-Safely { Update-UsbList; Set-Status 'Looked for USB sticks again.' 'Soft' } })
    $ui.CmbScheme.Add_SelectionChanged({ Update-Ready })
    $ui.CmbFs.Add_SelectionChanged({ $script:UI.TxtLabel.Text = Get-SafeLabel $script:UI.TxtLabel.Text (@('FAT32', 'NTFS')[[Math]::Max(0, $script:UI.CmbFs.SelectedIndex)]); Update-Ready })
    $ui.TxtLabel.Add_TextChanged({ Update-Ready })
    foreach ($c in 'ChkBypass', 'ChkLocal', 'ChkRaw', 'ChkCheck') { $ui[$c].Add_Click({ Update-Ready }) }
    $ui.BtnMake.Add_Click({ Invoke-Safely { Start-MakeUsb } })
    $ui.BtnCancel.Add_Click({ Invoke-Safely { Stop-Work } })
    $ui.BtnEject.Add_Click({ Invoke-Safely { Invoke-Eject } })
    $ui.BtnSettings.Add_Click({ Invoke-Safely { Show-Settings } })
    $ui.BtnHelp.Add_Click({ Show-Help })
    $ui.BtnAbout.Add_Click({ Show-About $window })
    $window.Add_PreviewKeyDown({
            param($s, $e)
            $ctrl = [Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control
            if ($e.Key -eq 'F1') { $e.Handled = $true; Show-Help }
            elseif ($e.Key -eq 'F5' -and -not $script:Worker) { $e.Handled = $true; Invoke-Safely { Update-IsoList; Update-UsbList; Set-Status 'Looked for disc images and USB sticks again.' 'Soft' } }
            elseif ($ctrl -and $e.Key -eq 'M') { $e.Handled = $true; if ($script:UI.BtnMake.IsEnabled) { Invoke-Safely { Start-MakeUsb } } }
            elseif ($ctrl -and $e.Key -eq 'F') { $e.Handled = $true; [void]$script:UI.TxtSearch.Focus(); $script:UI.TxtSearch.SelectAll() }
        })
    $window.Add_Closing({
            param($s, $e)
            if ($script:Worker) {
                if (-not (Show-AppMessage 'The stick is still being made. Close anyway? It will be only partly made.' -YesText 'Cancel it and close' -NoText 'Keep going')) { $e.Cancel = $true; return }
                [IO.File]::WriteAllText($script:Worker.CancelPath, 'stop')
            }
            $script:PlugTimer.Stop()
            Save-AppSetting
        })
    $window.Add_ContentRendered({
            Invoke-Safely { Update-IsoList; Update-UsbList }
            $script:PlugTimer.Start()
            if ($env:BUM_TEST_HOOK) { Invoke-Safely { . $env:BUM_TEST_HOOK } }
        })
    Write-AppLog "Started v$script:AppVersion from $script:ProgramDir"
    [void]$window.ShowDialog()
} catch {
    $inner = $_.Exception.InnerException
    $where = if ($inner -and $inner.ErrorRecord) { $inner.ErrorRecord.InvocationInfo.PositionMessage + ' ' + $inner.ErrorRecord.ScriptStackTrace } else { $_.InvocationInfo.PositionMessage }
    Write-AppLog "Error: $($_.Exception.Message) $where"
    [void][Windows.MessageBox]::Show("$script:AppName couldn't start:`n`n$($_.Exception.Message)`n`nDetails are in $script:LogDir", $script:AppName, 'OK', 'Error')
    exit 1
}
