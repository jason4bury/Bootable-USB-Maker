<#
.SYNOPSIS
    Makes small made-up disc images (ISO) for testing Bootable USB Maker. Not part of the release.

.DESCRIPTION
    Builds ISO files with Windows' own IMAPI2 image maker (no extra tools needed):
      - Test Linux.iso        a Linux-style layout: EFI\BOOT\BOOTX64.EFI, boot\grub, casper\filesystem.squashfs
      - Test Windows.iso      a Windows-installer layout: bootmgr, efi\boot\bootx64.efi, boot\bootsect.exe (a stand-in),
                              sources\install.wim (any file given with -WimPath, else made-up bytes)
      - Test BIOS only.iso    isolinux\isolinux.bin and nothing for UEFI
      - Test Hybrid.iso       the Linux layout with a made-up MBR partition table at the start (a "hybrid" image)
    Every file is made-up content. Nothing here is a real operating system.

.EXAMPLE
    .\tools\New-TestIso.ps1 -OutDir "$env:TEMP\BUM-Test\ISOs"

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    [Parameter(Mandatory)][string]$OutDir,
    [string]$WimPath = '',      # a real (small) WIM to put in as sources\install.wim
    [int]$WimFillMB = 3         # made-up install.wim size when there's no -WimPath
)

$ErrorActionPreference = 'Stop'
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

if (-not ('BumTest.IsoWriter' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
namespace BumTest {
    public static class IsoWriter {
        public static void Save(object stream, string path) {
            IStream s = (IStream)stream;
            IntPtr got = Marshal.AllocHGlobal(4);
            try {
                byte[] buf = new byte[1048576];
                using (FileStream f = File.Create(path)) {
                    while (true) {
                        s.Read(buf, buf.Length, got);
                        int n = Marshal.ReadInt32(got);
                        if (n <= 0) { break; }
                        f.Write(buf, 0, n);
                    }
                }
            } finally { Marshal.FreeHGlobal(got); }
        }
    }
}
'@
}

function New-FakeFile([string]$Path, [int]$Bytes, [int]$Seed) {
    $dir = Split-Path -Parent $Path
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $rnd = New-Object Random $Seed
    $b = New-Object byte[] $Bytes
    $rnd.NextBytes($b)
    [IO.File]::WriteAllBytes($Path, $b)
}

function New-Iso([string]$Folder, [string]$Label, [string]$IsoPath) {
    $fsi = New-Object -ComObject IMAPI2FS.MsftFileSystemImage
    $fsi.FileSystemsToCreate = 7          # ISO9660 + Joliet + UDF
    $fsi.FreeMediaBlocks = 0              # no size limit
    $fsi.VolumeName = $Label
    $fsi.Root.AddTree($Folder, $false)
    $res = $fsi.CreateResultImage()
    [BumTest.IsoWriter]::Save($res.ImageStream, $IsoPath)
    [void][Runtime.InteropServices.Marshal]::ReleaseComObject($fsi)
    Write-Output $IsoPath
}

$work = Join-Path $OutDir '_layouts'
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }

# Linux-style (UEFI)
$lin = Join-Path $work 'linux'
New-FakeFile (Join-Path $lin 'EFI\BOOT\BOOTX64.EFI') 40000 1
New-FakeFile (Join-Path $lin 'boot\grub\grub.cfg') 900 2
New-FakeFile (Join-Path $lin 'casper\filesystem.squashfs') (2MB) 3
New-FakeFile (Join-Path $lin 'casper\vmlinuz') 300000 4
New-FakeFile (Join-Path $lin '.disk\info') 60 5
New-Iso $lin 'TEST_LINUX' (Join-Path $OutDir 'Test Linux.iso')

# Windows-installer style
$win = Join-Path $work 'windows'
New-FakeFile (Join-Path $win 'bootmgr') 400000 11
New-FakeFile (Join-Path $win 'bootmgr.efi') 1000000 12
New-FakeFile (Join-Path $win 'efi\boot\bootx64.efi') 1500000 13
New-FakeFile (Join-Path $win 'boot\bcd') 16384 14
New-FakeFile (Join-Path $win 'boot\bootsect.exe') 1000 15
New-FakeFile (Join-Path $win 'sources\boot.wim') 600000 16
New-FakeFile (Join-Path $win 'setup.exe') 80000 17
if ($WimPath) { Copy-Item -LiteralPath $WimPath -Destination (Join-Path $win 'sources\install.wim') -Force }
else { New-FakeFile (Join-Path $win 'sources\install.wim') ($WimFillMB * 1MB) 18 }
New-Iso $win 'TEST_WIN' (Join-Path $OutDir 'Test Windows.iso')

# BIOS only
$bios = Join-Path $work 'bios'
New-FakeFile (Join-Path $bios 'isolinux\isolinux.bin') 40000 21
New-FakeFile (Join-Path $bios 'isolinux\isolinux.cfg') 500 22
New-FakeFile (Join-Path $bios 'live\filesystem.squashfs') 500000 23
New-Iso $bios 'TEST_BIOS' (Join-Path $OutDir 'Test BIOS only.iso')

# Hybrid: the Linux layout with a made-up MBR at the start (the ISO's first 32 KB are unused by ISO 9660).
$hyb = Join-Path $OutDir 'Test Hybrid.iso'
Copy-Item -LiteralPath (Join-Path $OutDir 'Test Linux.iso') -Destination $hyb -Force
$fs = [IO.File]::Open($hyb, 'Open', 'ReadWrite')
try {
    $sectors = [uint32]([Math]::Ceiling($fs.Length / 512.0))
    $mbr = New-Object byte[] 512
    # One partition entry: active, type 0x17 (hidden NTFS/IFS, as many hybrid images use 0x00/0x17), from sector 0.
    $mbr[446] = 0x80; $mbr[450] = 0x17
    [BitConverter]::GetBytes([uint32]0).CopyTo($mbr, 454)
    [BitConverter]::GetBytes($sectors).CopyTo($mbr, 458)
    $mbr[510] = 0x55; $mbr[511] = 0xAA
    $fs.Position = 0; $fs.Write($mbr, 0, 512)
} finally { $fs.Dispose() }
Write-Output $hyb

Remove-Item -LiteralPath $work -Recurse -Force
