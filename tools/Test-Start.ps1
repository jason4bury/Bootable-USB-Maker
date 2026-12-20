<#
    Start test (not in the release). Never touches a disk: the USB list is made up and nothing is launched.
    Make the made-up disc images first, then run the app with this test:
        .\tools\New-TestIso.ps1 -OutDir "$env:TEMP\BUM-Test\ISOs"
        .\tools\Run-StartTest.ps1           (sets BUM_DATA_DIR, BUM_FAKE_DISKS and BUM_TEST_HOOK, then starts the app)
    Dot-sourced by the app once its window shows. Checks the drive filter with made-up disks (a system NVMe drive,
    an internal SATA drive, a 2 TB USB hard drive, USB sticks of every kind, a test VHD), the worker's last check,
    stick names, the Windows 11 answer file, what each made-up disc image is (opened read only), the options,
    the search, the wipe question (typing the letter), the job the Make button writes (with launching swapped
    for a stand-in), the progress and finish panels, then opens every window and saves pictures of them.
    TEST PASS / FAIL lines go to the log and to test-results.txt in the data folder. BUM_TEST_KEEP=1 leaves it open.
#>
$script:TestStep = 0
$script:TestFails = 0
$script:TestPasses = 0
$script:TestResults = Join-Path $script:DataDir 'test-results.txt'
Set-Content -LiteralPath $script:TestResults -Value "Bootable USB Maker start test $(Get-Date -Format s)" -Encoding UTF8

function script:Test-Check([string]$What, [bool]$Ok, [string]$Detail = '') {
    if ($Ok) { $script:TestPasses++ } else { $script:TestFails++ }
    $line = 'TEST {0}: {1}{2}' -f $(if ($Ok) { 'PASS' } else { 'FAIL' }), $What, $(if ($Detail) { " ($Detail)" } else { '' })
    Write-AppLog $line
    Add-Content -LiteralPath $script:TestResults -Value $line -Encoding UTF8
}
function script:Save-TestShot([string]$Name, $Visual = $script:Window.Content) {
    $Visual.UpdateLayout()
    $m = $Visual.Margin; $w = [int]($Visual.ActualWidth + $m.Left + $m.Right); $h = [int]($Visual.ActualHeight + $m.Top + $m.Bottom)
    $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap ($w * 2), ($h * 2), 192, 192, ([Windows.Media.PixelFormats]::Pbgra32)
    $rtb.Render($Visual)
    $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder
    $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
    $fs = [IO.File]::Create((Join-Path $script:DataDir $Name)); $enc.Save($fs); $fs.Close()
}
function script:New-FakeDisk([int]$Number, [string]$Bus, [double]$Size, [string]$Media, [switch]$System, [switch]$Boot, [switch]$Page, [string]$Id = '') {
    return [pscustomobject]@{ Number = $Number; UniqueId = $(if ($Id) { $Id } else { "ID$Number" }); Name = "Disk $Number"; BusType = $Bus; Size = $Size
        IsSystem = [bool]$System; IsBoot = [bool]$Boot; IsOffline = $false; IsWindowsDisk = [bool]$System; HasPageFile = [bool]$Page; MediaType = $Media; Letters = @(); PartitionStyle = 'MBR' }
}
function script:Show-TestDialog([scriptblock]$Open, [string]$Shot, [scriptblock]$While) {
    <# Opens a dialog, runs $While on it a moment later, saves a picture and closes it. #>
    $script:TestDlg = @{ Shot = $Shot; While = $While }
    $dt = New-Object Windows.Threading.DispatcherTimer
    $dt.Interval = [TimeSpan]::FromMilliseconds(900)
    $dt.Add_Tick({
            $this.Stop()
            try {
                $w = @($script:Window.OwnedWindows)[-1]
                if ($script:TestDlg.While) { & $script:TestDlg.While $w }
                if ($script:TestDlg.Shot) { Save-TestShot $script:TestDlg.Shot $w.Content }
                Test-Check "Window opens: $($w.Title)" $true
                if ($w.IsVisible) { $w.Close() }
            } catch { Test-Check "Window: $($script:TestDlg.Shot)" $false $_.Exception.Message; try { @($script:Window.OwnedWindows)[-1].Close() } catch { Write-Verbose 'none' } }
        })
    $dt.Start()
    & $Open
}
function script:Select-TestIso([string]$Name) {
    $ui = $script:UI
    foreach ($r in $ui.LstIso.Items) { if ($r.Name -eq $Name) { $ui.LstIso.SelectedItem = $r; return $true } }
    return $false
}

# ---------------------------------------------------------------------------
#  No window needed: the drive filter, the worker's last check, names and the answer file
# ---------------------------------------------------------------------------
$sys = New-FakeDisk 0 'NVMe' 2TB 'Fixed hard disk media' -System -Boot -Page
$sata = New-FakeDisk 1 'SATA' 4TB 'Fixed hard disk media'
$usbHdd = New-FakeDisk 5 'USB' 2TB 'External hard disk media'
$usbSsd = New-FakeDisk 6 'USB' 500GB 'External hard disk media'
$stick = New-FakeDisk 7 'USB' 32GB 'Removable Media'
$fixedStick = New-FakeDisk 8 'USB' 64GB 'Fixed hard disk media'
$reader = New-FakeDisk 9 'USB' 0 'Removable Media'
$pageStick = New-FakeDisk 10 'USB' 16GB 'Removable Media' -Page
$bootUsb = New-FakeDisk 11 'USB' 128GB 'External hard disk media' -Boot
$vhd = New-FakeDisk 12 'File Backed Virtual' 300MB 'Fixed hard disk media'
$sas = New-FakeDisk 13 'SAS' 1TB 'Fixed hard disk media'
$all = @($sys, $sata, $usbHdd, $usbSsd, $stick, $fixedStick, $reader, $pageStick, $bootUsb, $vhd, $sas)
$passed = @($all | Where-Object { -not (Get-DiskRefusal -Disk $_ -MaxBytes 256GB) })
Test-Check 'Filter: only the USB stick passes (256 GB limit)' ($passed.Count -eq 1 -and $passed[0].Number -eq 7) (($passed | ForEach-Object Number) -join ',')
Test-Check 'Filter: system NVMe refused' ((Get-DiskRefusal $sys 256GB) -eq 'Internal') (Get-DiskRefusal $sys 256GB)
Test-Check 'Filter: internal SATA refused' ((Get-DiskRefusal $sata 256GB) -eq 'Internal')
Test-Check 'Filter: SAS refused' ((Get-DiskRefusal $sas 0) -eq 'Internal')
Test-Check 'Filter: 2 TB USB hard drive refused (too big)' ((Get-DiskRefusal $usbHdd 256GB) -eq 'TooBig')
Test-Check 'Filter: 500 GB USB SSD refused (too big)' ((Get-DiskRefusal $usbSsd 256GB) -eq 'TooBig')
Test-Check 'Filter: USB stick Windows calls fixed refused' ((Get-DiskRefusal $fixedStick 256GB) -eq 'Fixed')
Test-Check 'Filter: empty card reader refused' ((Get-DiskRefusal $reader 256GB) -eq 'Empty')
Test-Check 'Filter: USB stick with the page file refused' ((Get-DiskRefusal $pageStick 256GB) -eq 'System')
Test-Check 'Filter: USB drive Windows starts from refused' ((Get-DiskRefusal $bootUsb 0) -eq 'System')
Test-Check 'Filter: test VHD refused by the app' ((Get-DiskRefusal $vhd 0) -eq 'Internal')
$passedBig = @($all | Where-Object { -not (Get-DiskRefusal -Disk $_ -MaxBytes 0) })
Test-Check 'Filter: allowing big drives adds only the USB hard drive and SSD' (($passedBig | ForEach-Object Number) -join ',' -eq '5,6,7') (($passedBig | ForEach-Object Number) -join ',')
Test-Check 'Worker: the chosen stick is accepted' ((Get-WorkerRefusal -Disk $stick -ChosenId 'ID7' -MaxBytes 256GB) -eq '')
Test-Check 'Worker: a swapped stick is refused' ((Get-WorkerRefusal -Disk $stick -ChosenId 'OTHER' -MaxBytes 256GB) -like '*changed*')
Test-Check 'Worker: a VHD is refused in a normal run' ((Get-WorkerRefusal -Disk $vhd -ChosenId 'ID12' -MaxBytes 0) -like '*virtual disk*')
Test-Check 'Worker: the system disk is refused' ((Get-WorkerRefusal -Disk $sys -ChosenId 'ID0' -MaxBytes 0) -ne '')
Test-Check 'Worker: SATA refused' ((Get-WorkerRefusal -Disk $sata -ChosenId 'ID1' -MaxBytes 0) -ne '')
Test-Check 'Worker test run: the test VHD is accepted' ((Get-WorkerRefusal -Disk $vhd -TestVhdNumber 12) -eq '')
Test-Check 'Worker test run: a USB stick is refused' ((Get-WorkerRefusal -Disk $stick -TestVhdNumber 7) -like '*refused a USB*')
Test-Check 'Worker test run: SATA is refused' ((Get-WorkerRefusal -Disk $sata -TestVhdNumber 1) -like '*refused a SATA*')
Test-Check 'Worker test run: NVMe is refused' ((Get-WorkerRefusal -Disk $sys -TestVhdNumber 0) -like '*refused a NVMe*')
Test-Check 'Worker test run: another VHD is refused' ((Get-WorkerRefusal -Disk $vhd -TestVhdNumber 3) -like '*not the test VHD*')
$bigVhd = New-FakeDisk 12 'File Backed Virtual' 10GB 'Fixed hard disk media'
Test-Check 'Worker test run: a big VHD is refused' ((Get-WorkerRefusal -Disk $bigVhd -TestVhdNumber 12) -like '*4 GB or smaller*')

Test-Check 'Label: FAT32 capitals, 11 at most' ((Get-SafeLabel 'Example Linux 26.04 amd64' 'FAT32') -eq 'EXAMPLE LIN') (Get-SafeLabel 'Example Linux 26.04 amd64' 'FAT32')
Test-Check 'Label: NTFS keeps case' ((Get-SafeLabel 'Rescue: disc*' 'NTFS') -eq 'Rescue disc') (Get-SafeLabel 'Rescue: disc*' 'NTFS')
Test-Check 'Label: no scrap of a cut word' ((Get-SafeLabel 'Ubuntu 26.04.1 L' 'FAT32') -eq 'UBUNTU 26') (Get-SafeLabel 'Ubuntu 26.04.1 L' 'FAT32')
Test-Check 'Label: empty becomes BOOT USB' ((Get-SafeLabel '' 'FAT32') -eq 'BOOT USB')
Test-Check 'Label: accents dropped on FAT32' ((Get-SafeLabel 'Café' 'FAT32') -eq 'CAF') (Get-SafeLabel 'Café' 'FAT32')

$x = [xml](New-AutoUnattend -BypassChecks $true -LocalAccount $true)
$ns = New-Object Xml.XmlNamespaceManager $x.NameTable; $ns.AddNamespace('u', 'urn:schemas-microsoft-com:unattend')
$pe = @($x.SelectNodes("//u:settings[@pass='windowsPE']//u:Path", $ns) | ForEach-Object InnerText)
Test-Check 'Answer file: LabConfig keys in windowsPE' (($pe -match 'BypassTPMCheck').Count -eq 2 -and ($pe -match 'BypassSecureBootCheck').Count -eq 2 -and ($pe -match 'BypassRAMCheck').Count -eq 2) "$($pe.Count) commands"
Test-Check 'Answer file: BypassNRO in specialize' (@($x.SelectNodes("//u:settings[@pass='specialize']//u:Path", $ns) | Where-Object { $_.InnerText -match 'BypassNRO' }).Count -eq 2)
Test-Check 'Answer file: no online-account screens in oobeSystem' (@($x.SelectNodes("//u:settings[@pass='oobeSystem']//u:HideOnlineAccountScreens", $ns)).Count -eq 2)
Test-Check 'Answer file: answers nothing else (no disk, key, account or language)' (@($x.SelectNodes('//u:DiskConfiguration|//u:ProductKey|//u:LocalAccounts|//u:UILanguage|//u:ImageInstall', $ns)).Count -eq 0)
$x2 = New-AutoUnattend -BypassChecks $true -LocalAccount $false
Test-Check 'Answer file: only what is ticked' (([regex]::Matches($x2, '<settings ')).Count -eq 1 -and $x2 -notmatch 'BypassNRO' -and ([xml]$x2))

$r1 = New-IsoRow -Name 'a.iso' -Path 'X:\Discs\a.iso' -Folder '' -Size 1MB -TypeText 'Starts UEFI PCs' -RootName 'Discs'
Test-Check 'Tabs: straight in the folder goes under its name' ($r1.Group -eq 'Discs' -and $r1.Section -eq '' -and $r1.Info -eq '1 MB  ·  Starts UEFI PCs') "$($r1.Group) [$($r1.Info)]"
$r2 = New-IsoRow -Name 'b.iso' -Path 'X:\Discs\Linux\Example\Server\26.04\b.iso' -Folder 'Linux\Example\Server\26.04' -Size 2GB -TypeText '' -RootName 'Discs'
Test-Check 'Tabs: tab, heading and deeper folders' ($r2.Group -eq 'Linux' -and $r2.Section -eq 'Example' -and $r2.Sub -eq 'Server\26.04') "$($r2.Group) / $($r2.Section) / $($r2.Sub)"
$r3 = New-IsoRow -Name 'c.iso' -Path 'Y:\Other\c.iso' -Folder '(picked)' -Size 1MB -TypeText ''
Test-Check 'Tabs: Browse-picked image has its own tab' ($r3.Group -eq 'Picked with Browse') $r3.Group

# Sizes past 2 GB (the 6.0 GB Ubuntu image that stopped the first real run, and 20 GB) through the progress maths.
foreach ($big in 6474467613, 20GB) {
    $pc = Get-StepPercent 7 90 ($big / 2) $big
    Test-Check "Progress: half of $(Format-Size $big) is half way" ([Math]::Abs($pc - 48.5) -lt 0.01) "$pc"
    Test-Check "Progress: all of $(Format-Size $big) ends the step" ((Get-StepPercent 7 90 $big $big) -eq 90)
    Test-Check "Progress: raw write of $(Format-Size $big)" ([Math]::Abs((Get-StepPercent 5 85 ($big * 0.25) $big) - 25) -lt 0.01)
    Test-Check "Time left for $(Format-Size $big)" ((Get-TimeLeft ($big / 4) $big 60) -eq 'about 3 minutes left') (Get-TimeLeft ($big / 4) $big 60)
}
Test-Check 'Progress: nothing to copy' ((Get-StepPercent 7 90 0 0) -eq 7)
Test-Check 'Size text past 4 GB' ((Format-Size 6474467613) -eq '6.0 GB') (Format-Size 6474467613)

# Disc images are opened without a drive letter, so Explorer and virus checkers don't announce a new drive.
$probeIso = (Get-Item -LiteralPath (Join-Path $script:Settings.IsoFolder 'Test Linux.iso')).FullName
$root = Open-IsoRoot $probeIso
try {
    $vol = Get-Volume -DiskImage (Get-DiskImage -ImagePath $probeIso) | Select-Object -First 1
    Test-Check 'Image opened without a drive letter' ($root -like '\\?\Volume*' -and -not $vol.DriveLetter) $root
    Test-Check 'Image readable without a letter' ((Get-IsoLayout -Root $root).Kind -eq 'Uefi')
} finally { if ($script:IsoMountedHere) { Dismount-DiskImage -ImagePath $probeIso | Out-Null } }
Test-Check 'Image closed again' (-not (Get-DiskImage -ImagePath $probeIso).Attached)

# The progress file: the worker swaps in a new one while the window may be reading it (the 10:50 failure on a real stick).
$sp = Join-Path $script:DataDir 'status-test.json'
[void](Write-StatusFile -Path $sp -Json '{"Step":"One"}')
$rd = New-Object IO.FileStream $sp, ([IO.FileMode]::Open), ([IO.FileAccess]::Read), ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete)
if (-not ('BumTest.Later' -as [type])) { Add-Type -TypeDefinition 'namespace BumTest { public static class Later { public static void Close(System.IDisposable d, int ms) { new System.Threading.Thread(() => { System.Threading.Thread.Sleep(ms); d.Dispose(); }).Start(); } } }' }
[BumTest.Later]::Close($rd, 100)   # the window finishes reading after 0.1 s
Test-Check 'Status: swapped in once the window has read it' ((Write-StatusFile -Path $sp -Json '{"Step":"Two"}') -and (Read-StatusFile $sp) -like '*Two*') (Read-StatusFile $sp)
$rd.Dispose()
$lock = [IO.File]::Open($sp, 'Open', 'Read', 'Read')   # how the old window read it: blocks the swap
try {
    $threw = $false; $ok = $null
    try { $ok = Write-StatusFile -Path $sp -Json '{"Step":"Three"}' } catch { $threw = $true }
    Test-Check 'Status: a blocked progress update is skipped, not fatal' (-not $threw -and $ok -eq $false)
} finally { $lock.Dispose() }
$lock = [IO.File]::Open($sp, 'Open', 'Read', 'Read')
[BumTest.Later]::Close($lock, 400)   # let go after 0.4 s
$threw = $false
try { [void](Write-StatusFile -Path $sp -Json '{"Step":"Done"}' -MustWrite) } catch { $threw = $true }
Test-Check 'Status: the last update waits until it can be written' (-not $threw -and (Read-StatusFile $sp) -like '*Done*') (Read-StatusFile $sp)
Remove-Item -LiteralPath $sp, "$sp.tmp" -Force -ErrorAction SilentlyContinue

$isoDir = $script:Settings.IsoFolder
Test-Check 'Hybrid image found' (Test-HybridIso (Join-Path $isoDir 'Test Hybrid.iso'))
Test-Check 'Plain image is not hybrid' (-not (Test-HybridIso (Join-Path $isoDir 'Test Linux.iso')))

# ---------------------------------------------------------------------------
#  With the window: a step every 400 ms
# ---------------------------------------------------------------------------
$t = New-Object Windows.Threading.DispatcherTimer
$t.Interval = [TimeSpan]::FromMilliseconds(400)
$t.Add_Tick({
        $script:TestStep++
        $ui = $script:UI
        try {
            switch ($script:TestStep) {
                2 {
                    Test-Check 'Disc images listed' (@($script:IsoRows).Count -eq 4 -and $ui.LstIso.Items.Count -eq 4) "$(@($script:IsoRows).Count)"
                    Test-Check 'Only the made-up stick is listed' (@($script:Sticks).Count -eq 1 -and $script:Sticks[0].Name -eq 'Example USB stick') "$(@($script:Sticks).Count)"
                    Test-Check 'Hidden drives line' ($ui.TxtHidden.Text -like '*2 inside the PC*' -and $ui.TxtHidden.Text -like '*1 USB drive over 256 GB*') $ui.TxtHidden.Text
                    Test-Check 'Status bar counts' ($ui.TxtCounts.Text -eq '4 disc images  ·  1 USB stick  ·  3 other drives hidden') $ui.TxtCounts.Text
                    Test-Check 'Stick picked by itself' ($null -ne (Get-SelectedStick))
                    Test-Check 'Make is off with no image' (-not $ui.BtnMake.IsEnabled)
                    $ui.TxtSearch.Text = 'hybrid'
                }
                3 {
                    Test-Check 'Search' ($ui.LstIso.Items.Count -eq 1) "$($ui.LstIso.Items.Count)"
                    Test-Check 'Counts follow the search' ($ui.TxtCounts.Text -like '1 of 4 disc images*') $ui.TxtCounts.Text
                    $ui.TxtSearch.Clear()
                    Test-Check 'Clear search' ($ui.LstIso.Items.Count -eq 4)
                    [void](Select-TestIso 'Test Windows.iso')
                    $script:TestWait = 0
                }
                4 {
                    if ($script:Probe -and $script:TestWait++ -lt 60) { $script:TestStep--; return }
                    $s = Get-Selected
                    Test-Check 'Windows image: kind' ($s.Info.Kind -eq 'Windows' -and $s.Info.Arch -eq '64-bit (x64)') "$($s.Info.Kind) $($s.Info.Arch) $($s.Info.Problem)"
                    Test-Check 'Windows image: install.wim found' ($s.Info.Wim -eq 'sources\install.wim' -and $s.Info.HasBootsect) "$($s.Info.Wim) $(Format-Size $s.Info.WimSize)"
                    Test-Check 'Windows image: opened read only and closed again' (-not (Get-DiskImage -ImagePath (Join-Path $script:Settings.IsoFolder 'Test Windows.iso')).Attached)
                    Test-Check 'List shows what it is' ((Get-SelectedIso).TypeText -eq 'Windows installer') (Get-SelectedIso).TypeText
                    Test-Check 'Name on the stick from the image' ($ui.TxtLabel.Text -eq 'TEST_WIN') $ui.TxtLabel.Text
                    Test-Check 'Windows 11 extras on' ($ui.ChkBypass.IsEnabled -and $ui.ChkLocal.IsEnabled)
                    Test-Check 'Raw image off (not hybrid)' (-not $ui.ChkRaw.IsEnabled)
                    Test-Check 'Make is ready' ($ui.BtnMake.IsEnabled)
                    $ui.ChkBypass.IsChecked = $true; $ui.ChkLocal.IsChecked = $true; $ui.ChkCheck.IsChecked = $true; Update-Ready
                    Save-TestShot 'test-windows.png'
                    [void](Select-TestIso 'Test BIOS only.iso'); $script:TestWait = 0
                }
                5 {
                    if ($script:Probe -and $script:TestWait++ -lt 60) { $script:TestStep--; return }
                    $s = Get-Selected
                    Test-Check 'BIOS-only image: kind' ($s.Info.Kind -eq 'Bios') $s.Info.Kind
                    Test-Check 'BIOS-only image can''t be made by copying' (-not $ui.BtnMake.IsEnabled -and $s.Problem -like '*won''t make a stick*') $s.Problem
                    Test-Check 'Windows extras off for other images' (-not $ui.ChkBypass.IsEnabled -and -not $ui.ChkBypass.IsChecked)
                    [void](Select-TestIso 'Test Hybrid.iso'); $script:TestWait = 0
                }
                6 {
                    if ($script:Probe -and $script:TestWait++ -lt 60) { $script:TestStep--; return }
                    $s = Get-Selected
                    Test-Check 'Hybrid image: kind and raw option' ($s.Info.Kind -eq 'Uefi' -and $s.Info.Hybrid -and $ui.ChkRaw.IsEnabled) "$($s.Info.Kind) $($s.Info.Hybrid)"
                    $ui.ChkRaw.IsChecked = $true; Update-Ready
                    $s = Get-Selected
                    Test-Check 'Raw mode greys the file options' ($s.Raw -and -not $ui.FilesOptions.IsEnabled -and $ui.TxtOptNote.Text -like '*byte for byte*') $ui.TxtOptNote.Text
                    Test-Check 'Raw mode needs the image size only' ($s.Need -eq $s.Row.Size)
                    $ui.ChkRaw.IsChecked = $false
                    [void](Select-TestIso 'Test Linux.iso'); $script:TestWait = 0
                }
                7 {
                    if ($script:Probe -and $script:TestWait++ -lt 60) { $script:TestStep--; return }
                    $s = Get-Selected
                    Test-Check 'Linux image: kind' ($s.Info.Kind -eq 'Uefi' -and -not $s.Info.Hybrid) $s.Info.Kind
                    $ui.CmbFs.SelectedIndex = 1; Update-Ready
                    Test-Check 'NTFS warns about UEFI' ($ui.TxtOptNote.Text -like '*NTFS*' -and $ui.TxtOptNote.Foreground.ToString() -eq (Get-Brush 'Warn').ToString()) $ui.TxtOptNote.Text
                    $ui.CmbFs.SelectedIndex = 0; $ui.CmbScheme.SelectedIndex = 1; Update-Ready
                    Test-Check 'MBR Linux note' ($ui.TxtOptNote.Text -like '*UEFI PCs only*') $ui.TxtOptNote.Text
                    $ui.CmbScheme.SelectedIndex = 0; Update-Ready
                    # The wipe question: the right letter has to be typed.
                    Show-TestDialog { [void](Show-WipeConfirm -Stick $script:Sticks[0] -IsoName 'Test Linux.iso' -How 'FAT32, for UEFI PCs') } 'test-confirm.png' {
                        param($w)
                        $box = $w.FindName('CfBox'); $yes = $w.FindName('CfYes')
                        Test-Check 'Wipe question names the stick' ($w.FindName('CfHead').Text -like '*Example USB stick*F:*') $w.FindName('CfHead').Text
                        Test-Check 'Wipe button off at first' (-not $yes.IsEnabled)
                        $box.Text = 'G'; Test-Check 'Wrong letter keeps it off' (-not $yes.IsEnabled)
                        $box.Text = 'f'; Test-Check 'Typing F turns it on' ($yes.IsEnabled) $box.Text
                        $box.Text = 'F'
                    }
                }
                9 {
                    Test-Check 'Closing the question says no' (-not $script:ConfirmAnswer)
                    # Make the stick, with the question answered and launching swapped for a stand-in.
                    function script:Show-WipeConfirm { param($Stick, $IsoName, $How) return $true }
                    $script:TestLaunched = $null
                    $script:TestLaunch = { param($a) $script:TestLaunched = $a; return [pscustomobject]@{ HasExited = $false } }
                    $ui.ChkCheck.IsChecked = $true; Update-Ready
                    Start-MakeUsb
                    $job = Get-Content -LiteralPath (Join-Path $script:DataDir 'Work\job.json') -Raw | ConvertFrom-Json
                    Test-Check 'Make: worker started with -UsbJob' ($script:TestLaunched -contains '-UsbJob' -and -not ($script:TestLaunched -contains '-TestVhd')) ($script:TestLaunched -join ' ')
                    Test-Check 'Make: job names the stick' ($job.DiskNumber -eq 7 -and $job.DiskId -eq 'FAKE-STICK' -and $job.MaxBytes -eq 256GB) "$($job.DiskNumber) $($job.DiskId)"
                    Test-Check 'Make: job options' ($job.Mode -eq 'Files' -and $job.Scheme -eq 'GPT' -and $job.FileSystem -eq 'FAT32' -and $job.Label -eq 'TEST_LINUX' -and $job.Check -and -not $job.BypassChecks) "$($job.Mode) $($job.Scheme) $($job.FileSystem) $($job.Label)"
                    $bd = $ui.LstIso.Template.FindName('Bd', $ui.LstIso)
                    Test-Check 'Switched-off list keeps its colour (no white)' (-not $ui.LstIso.IsEnabled -and $bd.Background.ToString() -eq (Get-Brush 'Field').ToString() -and $bd.Opacity -lt 1) "$($bd.Background) $($bd.Opacity)"
                    Test-Check 'Make: buttons off while working' (-not $ui.BtnMake.IsEnabled -and -not $ui.CmbUsb.IsEnabled -and $ui.WorkPanel.Visibility -eq 'Visible')
                    $o = @{ Step = 'Copy'; Percent = 42.5; Text = 'Copying casper\filesystem.squashfs (file 3 of 5)'; Note = '1.2 MB of 2.4 MB'; Done = $false; Problem = ''; Letter = '' }
                    [IO.File]::WriteAllText((Join-Path $script:DataDir 'Work\status.json'), (ConvertTo-Json $o))
                }
                11 {
                    Test-Check 'Progress shown' ($ui.WorkBar.Value -eq 42.5 -and $ui.TxtWork.Text -like 'Copying casper*') "$($ui.WorkBar.Value) $($ui.TxtWork.Text)"
                    Save-TestShot 'test-working.png'
                    $o = @{ Step = 'Done'; Percent = 100; Text = 'The stick is ready.'; Note = 'Checked: all 5 files match the image.'; Done = $true; Problem = ''; Letter = 'F' }
                    [IO.File]::WriteAllText((Join-Path $script:DataDir 'Work\status.json'), (ConvertTo-Json $o))
                }
                13 {
                    Test-Check 'Finish panel' ($ui.DonePanel.Visibility -eq 'Visible' -and $ui.TxtDoneHead.Text -like '*(F:) is ready*' -and $ui.BtnEject.Visibility -eq 'Visible' -and $ui.TxtDone.Text -like '*Checked*') $ui.TxtDoneHead.Text
                    Test-Check 'Buttons back on' ($ui.BtnMake.IsEnabled -and $ui.CmbUsb.IsEnabled)
                    Test-Check 'Job file removed' (-not (Test-Path -LiteralPath (Join-Path $script:DataDir 'Work\job.json')))
                    Save-TestShot 'test-done.png'
                    $script:TestLaunch = $null
                    # Failed run
                    $script:TestLaunch = { param($a) return [pscustomobject]@{ HasExited = $true } }
                    $script:TestOrigMsg = ${function:Show-AppMessage}
                    function script:Show-AppMessage { param($Text, $Title, $YesText, $NoText, $Owner) $script:TestLastMessage = $Text; return $false }
                    Start-MakeUsb
                    $o = @{ Step = 'Failed'; Percent = 0; Text = ''; Note = ''; Done = $true; Problem = 'Test problem'; Letter = '' }
                    [IO.File]::WriteAllText((Join-Path $script:DataDir 'Work\status.json'), (ConvertTo-Json $o))
                }
                15 {
                    Test-Check 'A failed run says why' ($script:TestLastMessage -like '*Test problem*' -and $ui.TxtStatus.Text -like '*wasn''t made*') $script:TestLastMessage
                    $script:TestLaunch = $null
                    ${function:script:Show-AppMessage} = $script:TestOrigMsg
                    Show-TestDialog { Show-Settings } 'test-settings.png' {
                        param($w)
                        Test-Check 'Settings shows the folder' ($w.FindName('SFolder').Text -eq $script:Settings.IsoFolder)
                    }
                }
                18 { Show-TestDialog { Show-Help } 'test-help.png' $null }
                21 { Show-TestDialog { Show-About $script:Window } 'test-about.png' { param($w) Test-Check 'About: version and repo' ($w.FindName('AboutVersion').Text -eq "Version $script:AppVersion" -and $w.FindName('AboutRepoText').Text -like '*Bootable-USB-Maker') } }
                24 {
                    # Take a disc image off the list: only the entry goes, never the file.
                    $script:TestBiosPath = @($script:IsoRows | Where-Object Name -EQ 'Test BIOS only.iso')[0].Path
                    $script:TestHybridPath = @($script:IsoRows | Where-Object Name -EQ 'Test Hybrid.iso')[0].Path
                    $ui.TxtSearch.Clear()
                    [void](Select-TestIso 'Test BIOS only.iso')
                    Test-Check 'Remove from list button shows for a picked image' ($ui.BtnRemoveIso.Visibility -eq 'Visible')
                    Test-Check 'Right-click menu has Remove from list' (@($ui.LstIso.ContextMenu.Items | Where-Object { $_.Tag -eq 'Remove' }).Count -eq 1)
                    $ui.BtnRemoveIso.RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                    Test-Check 'Remove: gone from the list' (@($script:IsoRows).Count -eq 3 -and -not (@($ui.LstIso.Items) | Where-Object { $_.Path -eq $script:TestBiosPath })) "$(@($script:IsoRows).Count)"
                    Test-Check 'Remove: the file is still there' (Test-Path -LiteralPath $script:TestBiosPath)
                    Test-Check 'Remove: remembered in settings.json' ((Get-Content -LiteralPath $script:SettingsPath -Raw) -like '*Test BIOS only.iso*')
                    Test-Check 'Remove: counts say so' ($ui.TxtCounts.Text -like '3 disc images  ·  1 taken off the list*') $ui.TxtCounts.Text
                    Test-Check 'Remove: the next image is picked' ($null -ne (Get-SelectedIso) -and (Get-SelectedIso).Path -ne $script:TestBiosPath)
                    # The Delete key on the list does the same.
                    [void](Select-TestIso 'Test Hybrid.iso'); [void]$ui.LstIso.Focus()
                    $src = [Windows.PresentationSource]::FromVisual($ui.LstIso)
                    $ka = New-Object Windows.Input.KeyEventArgs ([Windows.Input.Keyboard]::PrimaryDevice), $src, 0, ([Windows.Input.Key]::Delete)
                    $ka.RoutedEvent = [Windows.UIElement]::KeyDownEvent
                    $ui.LstIso.RaiseEvent($ka)
                    Test-Check 'Delete key takes it off the list' (@($script:IsoRows).Count -eq 2 -and (Test-Path -LiteralPath $script:TestHybridPath)) "$(@($script:IsoRows).Count)"
                    # F5 and the next start keep them off.
                    Update-IsoList
                    Test-Check 'Still off after F5' (@($script:IsoRows).Count -eq 2 -and $ui.TxtCounts.Text -like '*2 taken off the list*') $ui.TxtCounts.Text
                    $again = Get-AppSetting
                    Test-Check 'Still off after a restart (settings read again)' (@($again.Removed -split '\|').Count -eq 2) $again.Removed
                    $ui.TxtSearch.Text = 'hybrid'
                    Test-Check 'Search does not bring it back' ($ui.LstIso.Items.Count -eq 0) "$($ui.LstIso.Items.Count)"
                    $ui.TxtSearch.Clear()
                }
                26 {
                    # Settings lists them and puts one back on Save.
                    Show-TestDialog { Show-Settings } 'test-settings-removed.png' {
                        param($w)
                        $lst = $w.FindName('SRemovedList')
                        Test-Check 'Settings lists the ones taken off' ($lst.Items.Count -eq 2 -and $w.FindName('SRemovedText').Text -like '2 disc images are taken off*') $w.FindName('SRemovedText').Text
                        Test-Check 'Put back is off until one is picked' (-not $w.FindName('SRestore').IsEnabled -and $w.FindName('SRestoreAll').IsEnabled)
                        $lst.SelectedItem = $script:TestBiosPath
                        Test-Check 'Put back is on once one is picked' ($w.FindName('SRestore').IsEnabled) "sel $($lst.SelectedItems.Count) [$script:TestBiosPath] [$($lst.Items[0])]"
                        $w.FindName('SRestore').RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                        Test-Check 'Put back takes it off the Settings list' ($lst.Items.Count -eq 1)
                        Save-TestShot 'test-settings-removed.png' $w.Content
                        $script:TestDlg.Shot = $null
                        $w.FindName('SSave').RaiseEvent((New-Object Windows.RoutedEventArgs ([Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
                    }
                }
                28 {
                    Test-Check 'Save puts it back on the list' (@($script:IsoRows).Count -eq 3 -and (@($script:IsoRows) | Where-Object { $_.Path -eq $script:TestBiosPath }) -and $script:Settings.Removed -eq $script:TestHybridPath) $script:Settings.Removed
                    # Browsing to one that was taken off puts it back too.
                    Select-IsoPath $script:TestHybridPath
                    Test-Check 'Browse to it puts it back' (@($script:IsoRows).Count -eq 4 -and -not $script:Settings.Removed -and (Get-SelectedIso).Path -eq $script:TestHybridPath -and $ui.TxtCounts.Text -notlike '*taken off*') "$(@($script:IsoRows).Count) [$($script:Settings.Removed)]"
                    # A disc image picked with Browse from outside the folder can be taken off as well.
                    $script:TestOutside = Join-Path (Split-Path $script:Settings.IsoFolder) 'Outside test.iso'
                    Copy-Item -LiteralPath (Join-Path $script:Settings.IsoFolder 'Test Linux.iso') -Destination $script:TestOutside -Force
                    Select-IsoPath $script:TestOutside
                    Test-Check 'Browse-picked image is on the list' ((Get-SelectedIso).Folder -eq '(picked)')
                    Remove-IsoFromList
                    Test-Check 'Browse-picked image can be taken off' (@($script:IsoRows).Count -eq 4 -and -not $script:PickedRow -and (Test-Path -LiteralPath $script:TestOutside)) "$(@($script:IsoRows).Count)"
                    Restore-IsoToList
                    Test-Check 'Put them all back' (-not $script:Settings.Removed -and @($script:IsoRows).Count -eq 4)
                    Remove-Item -LiteralPath $script:TestOutside -Force
                }
                30 {
                    # Tabs and headings, like ISO Library: copies of made-up images in folders inside the disc-image folder.
                    $script:TestSubLinux = Join-Path $script:Settings.IsoFolder 'Linux\Example Linux\26.04'
                    $script:TestSubWin = Join-Path $script:Settings.IsoFolder 'Windows'
                    New-Item -ItemType Directory -Path $script:TestSubLinux, $script:TestSubWin -Force | Out-Null
                    Copy-Item -LiteralPath (Join-Path $script:Settings.IsoFolder 'Test Linux.iso') -Destination (Join-Path $script:TestSubLinux 'Example Linux copy.iso') -Force
                    Copy-Item -LiteralPath (Join-Path $script:Settings.IsoFolder 'Test Hybrid.iso') -Destination (Join-Path $script:Settings.IsoFolder 'Linux\Loose Linux copy.iso') -Force
                    Copy-Item -LiteralPath (Join-Path $script:Settings.IsoFolder 'Test Windows.iso') -Destination (Join-Path $script:TestSubWin 'Windows copy.iso') -Force
                    Update-IsoList
                    $names = @($ui.LstIsoTabs.Items | ForEach-Object Name)
                    Test-Check 'Tabs: All, then a tab for each folder' (($names -join ',') -eq 'All,ISOs,Linux,Windows') ($names -join ',')
                    Test-Check 'Tabs: counts' ((@($ui.LstIsoTabs.Items | ForEach-Object Count) -join ',') -eq '7,4,2,1') (@($ui.LstIsoTabs.Items | ForEach-Object Count) -join ',')
                    Test-Check 'All: every image, grouped by tab' ($ui.LstIso.Items.Count -eq 7 -and $ui.LstIso.Items.Groups.Count -eq 3) "$($ui.LstIso.Items.Count) in $($ui.LstIso.Items.Groups.Count) groups"
                    $ui.LstIsoTabs.SelectedItem = @($ui.LstIsoTabs.Items | Where-Object Name -EQ 'Linux')[0]
                    $secs = @($ui.LstIso.Items.Groups | ForEach-Object Name)
                    Test-Check 'Linux tab: only its images' ($ui.LstIso.Items.Count -eq 2 -and @($ui.LstIso.Items | Where-Object Group -NE 'Linux').Count -eq 0) "$($ui.LstIso.Items.Count)"
                    Test-Check 'Linux tab: loose image first, then a heading per folder' (($secs -join '|') -eq '|Example Linux') ($secs -join '|')
                    Test-Check 'Deeper folders shown on the row' (@($ui.LstIso.Items | Where-Object Name -EQ 'Example Linux copy.iso')[0].Info -like '*26.04') @($ui.LstIso.Items | Where-Object Name -EQ 'Example Linux copy.iso')[0].Info
                    Test-Check 'Tab remembered' ((Get-AppSetting).IsoTab -eq 'Linux') (Get-AppSetting).IsoTab
                    Test-Check 'Counts name the tab' ($ui.TxtCounts.Text -like '2 in Linux, 7 disc images in all*') $ui.TxtCounts.Text
                    Save-TestShot 'test-tab.png'
                    $ui.TxtSearch.Text = 'windows'
                    Test-Check 'Search looks in every tab' ($ui.LstIso.Items.Count -eq 2 -and $ui.TxtCounts.Text -like '2 of 7 disc images match*') "$($ui.LstIso.Items.Count) $($ui.TxtCounts.Text)"
                    $ui.TxtSearch.Clear()
                    Test-Check 'Clearing the search goes back to the tab' ($ui.LstIso.Items.Count -eq 2)
                    # Browse to an image in another tab: its tab is shown.
                    Select-IsoPath (@($script:IsoRows | Where-Object Name -EQ 'Windows copy.iso')[0]).Path   # the path as the folder walk gives it (Browse gives the long form too)
                    Test-Check 'Browse shows the image''s tab' ($script:Settings.IsoTab -eq 'Windows' -and (Get-SelectedIso).Name -eq 'Windows copy.iso') "$($script:Settings.IsoTab) [$(Join-Path $script:TestSubWin 'Windows copy.iso')] [$((@($script:IsoRows | Where-Object Name -EQ 'Windows copy.iso')[0]).Path)]"
                    # A Remove that empties a tab takes the tab away and goes back to All.
                    Remove-IsoFromList
                    Test-Check 'Emptied tab goes, back to All' (-not $script:Settings.IsoTab -and -not (@($ui.LstIsoTabs.Items | ForEach-Object Name) -contains 'Windows')) (@($ui.LstIsoTabs.Items | ForEach-Object Name) -join ',')
                    Restore-IsoToList
                    Remove-Item -LiteralPath (Join-Path $script:Settings.IsoFolder 'Linux'), $script:TestSubWin -Recurse -Force
                    $script:Settings.IsoTab = ''
                    Update-IsoList
                    Test-Check 'Back to the four images' (@($script:IsoRows).Count -eq 4 -and $ui.LstIsoTabs.Items.Count -eq 2) "$(@($script:IsoRows).Count)"
                }
                32 {
                    [void](Select-TestIso 'Test Linux.iso')
                    Save-TestShot 'test-main.png'
                    Test-Check 'Title shows the version' ($script:Window.Title -eq "Bootable USB Maker v$script:AppVersion") $script:Window.Title
                    Test-Check 'Log written' (Test-Path -LiteralPath $script:LogPath) $script:LogPath
                    $line = "TEST DONE: $script:TestPasses passed, $script:TestFails failed"
                    Write-AppLog $line; Add-Content -LiteralPath $script:TestResults -Value $line -Encoding UTF8
                    $this.Stop()
                    if (-not $env:BUM_TEST_KEEP) { $script:Window.Close() }
                }
            }
        } catch {
            Test-Check "Step $script:TestStep" $false "$($_.Exception.Message) $($_.InvocationInfo.ScriptLineNumber)"
        }
    })
$t.Start()

