<#
.SYNOPSIS
    Runs the start test (tools\Test-Start.ps1) in a fresh data folder under %TEMP%. Not part of the release.

.DESCRIPTION
    Makes the made-up disc images if they aren't there, points a throwaway data folder at them, shows
    made-up USB drives (BUM_FAKE_DISKS), starts the app with the test hook and waits for it to close.
    Prints the TEST lines. Nothing is launched elevated and no disk is touched.
    -Shots makes the README pictures instead (made-up disc images and stick, light and dark).

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>
[CmdletBinding()]
param([switch]$Shots)

$ErrorActionPreference = 'Stop'
$repo = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
$root = Join-Path $env:TEMP 'BUM-Test'
$isos = Join-Path $root 'ISOs'
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$env:PSModulePath = $null
if (-not (Test-Path -LiteralPath (Join-Path $isos 'Test Hybrid.iso'))) { & $ps -NoProfile -ExecutionPolicy Bypass -File (Join-Path $repo 'tools\New-TestIso.ps1') -OutDir $isos | Out-Null }

function Start-App([string]$Data, [hashtable]$Env, [string]$IsoFolder = '') {
    if (Test-Path -LiteralPath $Data) { Remove-Item -LiteralPath $Data -Recurse -Force }
    New-Item -ItemType Directory -Path $Data -Force | Out-Null
    if ($IsoFolder) { ConvertTo-Json @{ IsoFolder = $IsoFolder; Look = 'Light' } | Set-Content -LiteralPath (Join-Path $Data 'settings.json') -Encoding UTF8 }
    foreach ($k in $Env.Keys) { Set-Item -Path "env:$k" -Value $Env[$k] }
    $p = Start-Process -FilePath $ps -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-STA', '-File', "`"$(Join-Path $repo 'src\Bootable-USB-Maker.ps1')`"") -PassThru
    if (-not $p.WaitForExit(240000)) { $p.Kill(); Write-Warning 'The app did not close in 4 minutes.' }
    foreach ($k in $Env.Keys) { Remove-Item -Path "env:$k" -ErrorAction SilentlyContinue }
}

if ($Shots) {
    $hook = Join-Path $root 'shot-hook.ps1'
    Set-Content -LiteralPath $hook -Encoding UTF8 -Value @'
$t = New-Object Windows.Threading.DispatcherTimer
$t.Interval = [TimeSpan]::FromMilliseconds(700)
$t.Add_Tick({
        $this.Stop()
        foreach ($r in $script:UI.LstIso.Items) { if ($r.Name -like 'Example Linux 26.04 Desktop*') { $script:UI.LstIso.SelectedItem = $r } }
        $script:UI.ChkCheck.IsChecked = $true
        Update-Ready
        $script:UI.TxtStatus.Text = ''
        $v = $script:Window.Content; $v.UpdateLayout()
        $rtb = New-Object Windows.Media.Imaging.RenderTargetBitmap ([int]$v.ActualWidth * 2), ([int]$v.ActualHeight * 2), 192, 192, ([Windows.Media.PixelFormats]::Pbgra32)
        $rtb.Render($v)
        $enc = New-Object Windows.Media.Imaging.PngBitmapEncoder; $enc.Frames.Add([Windows.Media.Imaging.BitmapFrame]::Create($rtb))
        $fs = [IO.File]::Create($env:BUM_SHOT); $enc.Save($fs); $fs.Close()
        $script:Window.Close()
    })
$t.Start()
'@
    $out = Join-Path $repo 'docs\screenshots'
    foreach ($look in 'Light', 'Dark') {
        $name = if ($look -eq 'Light') { 'main-window.png' } else { 'main-window-dark.png' }
        Start-App (Join-Path $root "ShotData$look") @{ BUM_DATA_DIR = (Join-Path $root "ShotData$look"); BUM_FAKE_DISKS = '1'; BUM_FAKE_ISOS = '1'; BUM_PREVIEW_LOOK = $look; BUM_TEST_HOOK = $hook; BUM_SHOT = (Join-Path $out $name) }
        Write-Output "Saved $name"
    }
    return
}

$data = Join-Path $root 'Data'
Start-App $data @{ BUM_DATA_DIR = $data; BUM_FAKE_DISKS = '1'; BUM_TEST_HOOK = (Join-Path $repo 'tools\Test-Start.ps1') } $isos
Get-Content -LiteralPath (Join-Path $data 'test-results.txt')
