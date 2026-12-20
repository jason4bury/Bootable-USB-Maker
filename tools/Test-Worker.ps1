<#
.SYNOPSIS
    Tests Bootable USB Maker's worker (the part that wipes and writes) without ever touching a real disk. Not part of the release.

.DESCRIPTION
    -Part Folder (no admin): the worker copies made-up disc images into folders under %TEMP% (-TestFolder), with the
    answer file and the check after. No disk is touched.

    -Part Vhd (run as admin): makes a 300 MB virtual disk (VHDX) in %TEMP% with diskpart and attaches it. It shows up
    as a "File Backed Virtual" disk. The worker is started with -TestVhd <that file>, so it accepts ONLY that disk:
    it refuses USB, SATA, NVMe and anything else, and the normal app (no -TestVhd) refuses the VHD. Then:
      1. a Linux-style image, GPT + FAT32, checked afterwards;
      2. a Windows-style image with a real (small) install.wim, MBR + FAT32 with the split size lowered so it is
         split into .swm parts by DISM, the Windows 11 answer file, checked afterwards;
      3. the Windows-style image on NTFS (install.wim copied whole);
      4. the hybrid image written raw (dd mode) and read back;
      5. a normal run (no -TestVhd) aimed at the VHD: must be refused;
      6. a test run with a different VHD path: must be refused.
    The VHD is detached and deleted at the end. Results go to test-worker-results.txt in the test folder.

.EXAMPLE
    .\tools\Test-Worker.ps1 -Part Folder
    Start-Process powershell -Verb RunAs -ArgumentList '-NoProfile -ExecutionPolicy Bypass -File "<repo>\tools\Test-Worker.ps1" -Part Vhd'

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>
[CmdletBinding()]
param([ValidateSet('Folder', 'Vhd')][string]$Part = 'Folder')

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$app = Join-Path $repo 'src\Bootable-USB-Maker.ps1'
$root = Join-Path (Get-Item -LiteralPath $env:TEMP).FullName 'BUM-Test'
$work = Join-Path $root "Worker-$Part"
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$env:PSModulePath = $null
$env:BUM_FAKE_DISKS = $null
if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
New-Item -ItemType Directory -Path $work -Force | Out-Null
$results = Join-Path $work 'test-worker-results.txt'
$log = Join-Path $work 'worker.log'
$script:Fails = 0; $script:Passes = 0
function Test-Check([string]$What, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:Passes++ } else { $script:Fails++ }
    $line = 'TEST {0}: {1}{2}' -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $What, $(if ($Detail) { " ($Detail)" } else { '' })
    Add-Content -LiteralPath $results -Value $line -Encoding UTF8
    Write-Output $line
}
function Invoke-Worker([hashtable]$Job, [string[]]$Extra) {
    $jobPath = Join-Path $work 'job.json'
    $status = Join-Path $work 'status.json'
    if (Test-Path -LiteralPath $status) { Remove-Item -LiteralPath $status -Force }
    $j = [ordered]@{ Mode = 'Files'; DiskNumber = -1; DiskId = ''; MaxBytes = 256GB; Scheme = 'GPT'; FileSystem = 'FAT32'; Label = 'TEST'; BypassChecks = $false; LocalAccount = $false; Check = $true
        StatusPath = $status; CancelPath = (Join-Path $work 'stop'); LogPath = $log }
    foreach ($k in $Job.Keys) { $j[$k] = $Job[$k] }
    [IO.File]::WriteAllText($jobPath, (ConvertTo-Json -InputObject $j), (New-Object Text.UTF8Encoding $false))
    & $ps -NoProfile -ExecutionPolicy Bypass -File $app -UsbJob $jobPath @Extra | Out-Null
    return (Get-Content -LiteralPath $status -Raw | ConvertFrom-Json)
}
function Get-TreeHash([string]$Dir, [string[]]$Skip = @()) {
    $base = (Get-Item -LiteralPath $Dir -Force).FullName.TrimEnd('\')
    $h = [ordered]@{}
    foreach ($f in Get-ChildItem -LiteralPath $Dir -Recurse -File -Force | Where-Object { $_.FullName -notmatch '\\System Volume Information\\' } | Sort-Object FullName) {
        $rel = $f.FullName.Substring($base.Length + 1).ToLowerInvariant()
        if ($Skip -contains $rel) { continue }
        $h[$rel] = (Get-FileHash -LiteralPath $f.FullName -Algorithm SHA256).Hash
    }
    return $h
}
function Compare-Iso([string]$Iso, [string]$Dest, [string[]]$Skip = @()) {
    $img = Mount-DiskImage -ImagePath $Iso -StorageType ISO -Access ReadOnly -PassThru
    try {
        Start-Sleep -Milliseconds 500
        $src = "$(($img | Get-Volume).DriveLetter):\"
        $a = Get-TreeHash $src $Skip; $b = Get-TreeHash $Dest ($Skip + 'autounattend.xml')
        $b2 = [ordered]@{}; foreach ($k in $b.Keys) { if ($k -notlike 'sources\install*.swm') { $b2[$k] = $b[$k] } }
        $diff = @($a.Keys | Where-Object { $b2[$_] -ne $a[$_] }) + @($b2.Keys | Where-Object { -not $a.Contains($_) })
        return $diff
    } finally { Dismount-DiskImage -ImagePath $Iso | Out-Null }
}

Set-Content -LiteralPath $results -Value "Bootable USB Maker worker test ($Part) $(Get-Date -Format s)" -Encoding UTF8
$isos = Join-Path $root 'ISOs'

try {
    if ($Part -eq 'Folder') {
        if (-not (Test-Path -LiteralPath (Join-Path $isos 'Test Linux.iso'))) { & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\New-TestIso.ps1') -OutDir $isos | Out-Null }
        $d1 = Join-Path $work 'out-linux'
        $st = Invoke-Worker @{ IsoPath = (Join-Path $isos 'Test Linux.iso') } @('-TestFolder', $d1)
        Test-Check 'Folder: Linux image copied and checked' ($st.Step -eq 'Done' -and $st.Note -like 'Checked: all 5 files*') "$($st.Step) $($st.Problem) $($st.Note)"
        $diff = Compare-Iso (Join-Path $isos 'Test Linux.iso') $d1
        Test-Check 'Folder: every file matches the image' ($diff.Count -eq 0) ($diff -join ', ')
        Test-Check 'Folder: image closed again' (-not (Get-DiskImage -ImagePath (Join-Path $isos 'Test Linux.iso')).Attached)
        $d2 = Join-Path $work 'out-windows'
        $st = Invoke-Worker @{ IsoPath = (Join-Path $isos 'Test Windows.iso'); BypassChecks = $true; LocalAccount = $true } @('-TestFolder', $d2)
        Test-Check 'Folder: Windows image copied' ($st.Step -eq 'Done') "$($st.Step) $($st.Problem)"
        $ua = Join-Path $d2 'autounattend.xml'
        Test-Check 'Folder: autounattend.xml written and valid' ((Test-Path -LiteralPath $ua) -and ([xml](Get-Content -LiteralPath $ua -Raw)).unattend.settings.Count -eq 3)
        Test-Check 'Folder: install.wim kept whole (under 4 GB)' (Test-Path -LiteralPath (Join-Path $d2 'sources\install.wim'))
        $big = Join-Path $work 'out-big'
        $st = Invoke-Worker @{ IsoPath = (Join-Path $isos 'Test Linux.iso'); TestFat32Limit = 1MB } @('-TestFolder', $big)
        Test-Check 'Folder: a file too big for FAT32 stops it before anything is written' ($st.Step -eq 'Failed' -and $st.Problem -like '*bigger than 4 GB*' -and -not (Test-Path -LiteralPath $big)) "$($st.Problem)"
        $st = Invoke-Worker @{ IsoPath = (Join-Path $isos 'Test Linux.iso') } @('-TestFolder', 'C:\NotTemp\BUM')
        Test-Check 'Folder: a test folder outside %TEMP% is refused' ($st.Step -eq 'Failed' -and $st.Problem -like '*inside %TEMP%*') $st.Problem
        $st = Invoke-Worker @{ Mode = 'Raw'; IsoPath = (Join-Path $isos 'Test Hybrid.iso') } @('-TestFolder', (Join-Path $work 'out-raw'))
        Test-Check 'Folder: raw mode refuses a folder' ($st.Step -eq 'Failed' -and $st.Problem -like '*needs the test VHD*') $st.Problem
    } else {
        # ---------------------------------------------------------------- VHD part (admin)
        $admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
        if (-not $admin) { throw 'The VHD part needs admin.' }
        # A real (small) install.wim, so DISM can split it: random files that don't compress.
        $wimDir = Join-Path $work 'wimsrc'; New-Item -ItemType Directory -Path $wimDir -Force | Out-Null
        $rnd = New-Object Random 7
        for ($i = 1; $i -le 6; $i++) { $b = New-Object byte[] (1300KB); $rnd.NextBytes($b); [IO.File]::WriteAllBytes((Join-Path $wimDir "part$i.bin"), $b) }
        $wim = Join-Path $work 'install.wim'
        $null = & dism.exe /Capture-Image /ImageFile:"$wim" /CaptureDir:"$wimDir" /Name:Test /Compress:none /LogPath:"$work\dism-capture.log" 2>&1
        Test-Check 'Made a small real install.wim' ((Test-Path -LiteralPath $wim) -and $LASTEXITCODE -eq 0) "$((Get-Item -LiteralPath $wim -ErrorAction SilentlyContinue).Length) bytes"
        $visos = Join-Path $work 'ISOs'
        & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\New-TestIso.ps1') -OutDir $visos -WimPath $wim | Out-Null
        [GC]::Collect(); [GC]::WaitForPendingFinalizers()

        $vhd = Join-Path $work 'bum-test.vhdx'
        $dp = Join-Path $work 'dp.txt'
        Set-Content -LiteralPath $dp -Encoding ASCII -Value "create vdisk file=`"$vhd`" maximum=300 type=expandable`r`nselect vdisk file=`"$vhd`"`r`nattach vdisk"
        & diskpart.exe /s $dp | Out-Null
        Start-Sleep -Seconds 2
        $img = Get-DiskImage -ImagePath $vhd
        $n = [int]$img.Number
        $disk = Get-Disk -Number $n
        Test-Check 'Test VHD attached as a file-backed virtual disk' ($img.Attached -and $disk.BusType -eq 'File Backed Virtual' -and $disk.Size -le 300MB) "disk $n, $($disk.BusType), $($disk.Size)"
        if ($disk.BusType -ne 'File Backed Virtual' -or $disk.Size -gt 300MB) { throw 'Stopped: the test disk is not the VHD.' }
        $jobBase = @{ DiskNumber = $n; DiskId = [string]$disk.UniqueId; MaxBytes = 0 }

        # 1. Linux, GPT, FAT32, check after
        $j = $jobBase.Clone(); $j.IsoPath = (Join-Path $visos 'Test Linux.iso'); $j.Label = 'LINUX TEST'
        $st = Invoke-Worker $j @('-TestVhd', $vhd)
        Test-Check 'VHD 1: Linux image, GPT FAT32, checked' ($st.Step -eq 'Done' -and $st.Letter -and $st.Note -like 'Checked*') "$($st.Step) $($st.Problem) $($st.Letter):"
        if ($st.Letter) {
            $v = Get-Volume -DriveLetter $st.Letter
            Test-Check 'VHD 1: GPT, FAT32, name' ((Get-Disk -Number $n).PartitionStyle -eq 'GPT' -and $v.FileSystem -eq 'FAT32' -and $v.FileSystemLabel -eq 'LINUX TEST') "$((Get-Disk -Number $n).PartitionStyle) $($v.FileSystem) $($v.FileSystemLabel)"
            $diff = Compare-Iso $j.IsoPath "$($st.Letter):\"
            Test-Check 'VHD 1: every file matches' ($diff.Count -eq 0) ($diff -join ', ')
        }
        # 2. Windows, MBR, FAT32, install.wim split, answer file, check after
        $j = $jobBase.Clone(); $j.IsoPath = (Join-Path $visos 'Test Windows.iso'); $j.Scheme = 'MBR'; $j.Label = 'WIN SETUP'; $j.BypassChecks = $true; $j.LocalAccount = $true; $j.TestFat32Limit = 2MB; $j.TestSplitMB = 2
        $st = Invoke-Worker $j @('-TestVhd', $vhd)
        Test-Check 'VHD 2: Windows image, MBR FAT32, split, checked' ($st.Step -eq 'Done' -and $st.Note -like 'Checked*') "$($st.Step) $($st.Problem)"
        if ($st.Letter) {
            $r = "$($st.Letter):\"
            $parts = @(Get-ChildItem -LiteralPath (Join-Path $r 'sources') -Filter 'install*.swm')
            Test-Check 'VHD 2: install.wim split into .swm parts' ($parts.Count -ge 2 -and -not (Test-Path -LiteralPath (Join-Path $r 'sources\install.wim'))) (($parts | ForEach-Object { "$($_.Name)=$($_.Length)" }) -join ', ')
            $info = & dism.exe /Get-WimInfo /WimFile:"$(Join-Path $r 'sources\install.swm')" 2>&1
            Test-Check 'VHD 2: DISM reads the split image' ($LASTEXITCODE -eq 0 -and ($info -match 'Name : Test')) "exit $LASTEXITCODE"
            Test-Check 'VHD 2: answer file on the stick' ((Test-Path -LiteralPath (Join-Path $r 'autounattend.xml')) -and (Get-Content -LiteralPath (Join-Path $r 'autounattend.xml') -Raw) -match 'BypassTPMCheck')
            $p = Get-Partition -DiskNumber $n | Where-Object DriveLetter
            Test-Check 'VHD 2: MBR with an active partition' ((Get-Disk -Number $n).PartitionStyle -eq 'MBR' -and $p.IsActive) "$((Get-Disk -Number $n).PartitionStyle) active=$($p.IsActive)"
            $diff = Compare-Iso $j.IsoPath $r @('sources\install.wim')
            Test-Check 'VHD 2: every other file matches' ($diff.Count -eq 0) ($diff -join ', ')
        }
        # 3. Windows on NTFS: install.wim copied whole
        $j = $jobBase.Clone(); $j.IsoPath = (Join-Path $visos 'Test Windows.iso'); $j.FileSystem = 'NTFS'; $j.Label = 'Windows Setup NTFS'; $j.TestFat32Limit = 2MB
        $st = Invoke-Worker $j @('-TestVhd', $vhd)
        Test-Check 'VHD 3: Windows image on NTFS' ($st.Step -eq 'Done') "$($st.Step) $($st.Problem)"
        if ($st.Letter) {
            $v = Get-Volume -DriveLetter $st.Letter
            Test-Check 'VHD 3: NTFS, whole install.wim, long name' ($v.FileSystem -eq 'NTFS' -and (Test-Path -LiteralPath "$($st.Letter):\sources\install.wim") -and $v.FileSystemLabel -eq 'Windows Setup NTFS') "$($v.FileSystem) $($v.FileSystemLabel)"
        }
        # 4. Hybrid image written raw and read back
        $hyb = Join-Path $visos 'Test Hybrid.iso'
        $j = $jobBase.Clone(); $j.Mode = 'Raw'; $j.IsoPath = $hyb
        $st = Invoke-Worker $j @('-TestVhd', $vhd)
        Test-Check 'VHD 4: raw write, checked' ($st.Step -eq 'Done' -and $st.Note -like '*byte for byte*') "$($st.Step) $($st.Problem)"
        Add-Type -TypeDefinition 'using System; using System.IO; using System.Runtime.InteropServices; using Microsoft.Win32.SafeHandles; public static class BumTestRaw { [DllImport("kernel32.dll", SetLastError=true, CharSet=CharSet.Unicode)] static extern SafeFileHandle CreateFile(string n, uint a, uint s, IntPtr sa, uint d, uint f, IntPtr t); public static byte[] Read(int disk, int len) { using (var fs = new FileStream(CreateFile(@"\\.\PhysicalDrive" + disk, 0x80000000u, 3u, IntPtr.Zero, 3u, 0u, IntPtr.Zero), FileAccess.Read)) { var b = new byte[len]; int got = 0; while (got < len) { int r = fs.Read(b, got, len - got); if (r <= 0) break; got += r; } return b; } } }'
        $isoBytes = [IO.File]::ReadAllBytes($hyb)
        $diskBytes = [BumTestRaw]::Read($n, [int]([Math]::Ceiling($isoBytes.Length / 512.0) * 512))
        $sha = [Security.Cryptography.SHA256]::Create()
        $same = [BitConverter]::ToString($sha.ComputeHash($isoBytes)) -eq [BitConverter]::ToString($sha.ComputeHash($diskBytes, 0, $isoBytes.Length))
        Test-Check 'VHD 4: the disk starts with the image, byte for byte (read by the test itself)' $same
        # 5. A normal run (no -TestVhd) aimed at the VHD is refused
        $j = $jobBase.Clone(); $j.IsoPath = (Join-Path $visos 'Test Linux.iso'); $j.MaxBytes = 256GB
        $before = (Get-Disk -Number $n).PartitionStyle
        $st = Invoke-Worker $j @()
        Test-Check 'VHD 5: the normal app refuses the VHD' ($st.Step -eq 'Failed' -and $st.Problem -like '*virtual disk*') $st.Problem
        Test-Check 'VHD 5: and nothing was changed' ((Get-Disk -Number $n).PartitionStyle -eq $before) "$before"
        # 6. A test run naming another VHD is refused
        $st = Invoke-Worker $j @('-TestVhd', (Join-Path $work 'other.vhdx'))
        Test-Check 'VHD 6: a different test VHD path is refused' ($st.Step -eq 'Failed') $st.Problem
    }
} catch {
    Test-Check "Stopped: $($_.Exception.Message)" $false "$($_.InvocationInfo.ScriptLineNumber)"
} finally {
    if ($Part -eq 'Vhd' -and $vhd -and (Test-Path -LiteralPath $vhd)) {
        Set-Content -LiteralPath $dp -Encoding ASCII -Value "select vdisk file=`"$vhd`"`r`ndetach vdisk"
        & diskpart.exe /s $dp | Out-Null
        Start-Sleep -Seconds 1
        Remove-Item -LiteralPath $vhd -Force -ErrorAction SilentlyContinue
        Add-Content -LiteralPath $results -Value "VHD detached and deleted: $(-not (Test-Path -LiteralPath $vhd))" -Encoding UTF8
    }
    Add-Content -LiteralPath $results -Value "TEST DONE: $script:Passes passed, $script:Fails failed" -Encoding UTF8
}
