# ADS-B Radar Panel - one-time setup
#
#  1. Downloads Dump1090 for Windows (github.com/gvanem/Dump1090) into .\dump1090
#  2. Creates dump1090\adsb.cfg with sensible defaults (your settings are kept on re-runs)
#  3. Downloads the aircraft database used for registrations / types
#  4. Checks that your RTL-SDR dongle has the WinUSB driver
#  5. Optionally creates a desktop shortcut
#
# Safe to run again at any time. Use -Force to re-download dump1090 and reset adsb.cfg.
# This file is intentionally ASCII-only for Windows PowerShell 5.1 compatibility.

param(
  [switch]$Force,
  [switch]$NoShortcut,
  [switch]$Shortcut
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'   # makes Invoke-WebRequest much faster on PowerShell 5.1
$Root    = Split-Path -Parent $MyInvocation.MyCommand.Path
$DumpDir = Join-Path $Root 'dump1090'
$Exe     = Join-Path $DumpDir 'dump1090.exe'
$Cfg     = Join-Path $DumpDir 'adsb.cfg'
$Utf8    = New-Object System.Text.UTF8Encoding $false
$FallbackVersion = 'v1.0.1'

try { [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12 } catch {}

function Write-Step($text) { Write-Host ''; Write-Host "==> $text" -ForegroundColor Cyan }
function Write-Ok($text)   { Write-Host "    [ok] $text" -ForegroundColor Green }
function Write-Warn2($text){ Write-Host "    [!]  $text" -ForegroundColor Yellow }
function Write-Info($text) { Write-Host "         $text" }

Write-Host ''
Write-Host '  ADS-B Radar Panel - setup' -ForegroundColor White
Write-Host '  -------------------------'

# ---------------------------------------------------------------- 1. dump1090
Write-Step 'Dump1090 for Windows'
if ((Test-Path $Exe) -and -not $Force) {
  Write-Ok "Already installed ($DumpDir)"
} else {
  $arch = if ([Environment]::Is64BitOperatingSystem) { 'x64' } else { 'x86' }
  $url = $null; $tag = $null
  try {
    $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/gvanem/Dump1090/releases/latest' -Headers @{ 'User-Agent' = 'adsb-radar-panel-setup' }
    $asset = $rel.assets | Where-Object { $_.name -match "-$arch\.zip$" } | Select-Object -First 1
    if ($asset) { $url = $asset.browser_download_url; $tag = $rel.tag_name }
  } catch { Write-Warn2 "Could not query the latest release ($($_.Exception.Message)); using $FallbackVersion." }
  if (-not $url) {
    $tag = $FallbackVersion
    $url = "https://github.com/gvanem/Dump1090/releases/download/$FallbackVersion/Dump1090-for-Windows-$($FallbackVersion.TrimStart('v'))-$arch.zip"
  }
  Write-Info "Downloading Dump1090 $tag ($arch)..."
  $tmp = Join-Path $env:TEMP ("adsb-radar-panel-" + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $tmp | Out-Null
  try {
    $zip = Join-Path $tmp 'dump1090.zip'
    Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing -Headers @{ 'User-Agent' = 'adsb-radar-panel-setup' }
    $x = Join-Path $tmp 'x'
    Expand-Archive -Path $zip -DestinationPath $x -Force
    $found = Get-ChildItem -Path $x -Recurse -Filter 'dump1090.exe' | Select-Object -First 1
    if (-not $found) { throw 'dump1090.exe was not found in the downloaded archive.' }
    $srcDir = $found.DirectoryName
    New-Item -ItemType Directory -Path $DumpDir -Force | Out-Null
    Copy-Item -Path (Join-Path $srcDir '*') -Destination $DumpDir -Recurse -Force
    Get-ChildItem -Path $DumpDir -Recurse -File | Unblock-File -ErrorAction SilentlyContinue
    Write-Ok "Installed to $DumpDir"
  } finally {
    Remove-Item -Path $tmp -Recurse -Force -ErrorAction SilentlyContinue
  }
}

# ---------------------------------------------------------------- 2. adsb.cfg
Write-Step 'Receiver configuration'
if ((Test-Path $Cfg) -and -not $Force) {
  Write-Ok 'adsb.cfg already exists; your settings were kept.'
} else {
  $base = Join-Path $DumpDir 'dump1090.cfg'
  if (-not (Test-Path $base)) { throw "dump1090.cfg not found in $DumpDir" }
  $text = [IO.File]::ReadAllText($base, $Utf8)
  $set = [ordered]@{
    'homepos'  = '-1,-1          # Your receiver position "lat,lon". Filled in from Windows location or the panel.'
    'location' = 'yes            # Try the Windows Location service first; the panel asks for coordinates if it is unavailable.'
    'gain'     = '40.2           # Tuner gain in dB. Adjust from the panel; the panel suggests a value.'
  }
  foreach ($k in $set.Keys) {
    $rx = '(?m)^(\s*' + [regex]::Escape($k) + '\s*=\s*)[^\r\n]*'
    if ($text -match $rx) { $text = [regex]::Replace($text, $rx, ('${1}' + $set[$k]), 1) }
    else { $text += "`r`n$k = $($set[$k])`r`n" }
  }
  $header = "#`r`n# ADS-B Radar Panel receiver settings (created by setup.ps1).`r`n# Most values here can be changed from the panel's Settings drawer.`r`n#`r`n"
  [IO.File]::WriteAllText($Cfg, $header + $text, $Utf8)
  Write-Ok 'Created dump1090\adsb.cfg'
}

# ---------------------------------------------------------------- 3. aircraft database
Write-Step 'Aircraft database (registrations and types, about 95 MB)'
$db = Join-Path $DumpDir 'aircraft-database.csv'
if ((Test-Path $db) -and -not $Force) {
  Write-Ok 'Already downloaded. dump1090 refreshes it automatically when it gets old.'
} else {
  Write-Info 'Downloading... this can take a minute.'
  try {
    $p = Start-Process -FilePath $Exe -ArgumentList '--config', "`"$Cfg`"", '--update' -WorkingDirectory $DumpDir -WindowStyle Hidden -PassThru
    if (-not $p.WaitForExit(600000)) { try { $p.Kill() } catch {}; throw 'timed out' }
    if (Test-Path $db) { Write-Ok 'Aircraft database ready.' }
    else { Write-Warn2 'The database was not created. dump1090 will try again on its first start.' }
  } catch {
    Write-Warn2 "Download failed ($($_.Exception.Message)). dump1090 will try again on its first start."
  }
}

# ---------------------------------------------------------------- 4. driver check
Write-Step 'RTL-SDR dongle and driver'
$ids = 'VID_0BDA&PID_2838|VID_0BDA&PID_2832'
$devs = @(Get-PnpDevice -PresentOnly -ErrorAction SilentlyContinue | Where-Object { $_.InstanceId -match $ids })
if ($devs.Count -eq 0) {
  Write-Warn2 'No RTL-SDR dongle found. Plug it in, then run this setup again to check the driver.'
  Write-Info  'To preview the panel without hardware, open panel\index.html in your browser and add ?demo to the address.'
} else {
  $winusb = $devs | Where-Object { $_.Service -eq 'WinUSB' -or $_.Service -eq 'libusbK' -or $_.Service -eq 'libusb0' }
  if ($winusb) {
    Write-Ok 'RTL-SDR dongle found with a WinUSB-compatible driver.'
  } else {
    Write-Warn2 'RTL-SDR dongle found, but it still uses the Windows TV-tuner driver.'
    Write-Info  'Install the WinUSB driver once with Zadig:'
    Write-Info  '  1. Download Zadig from https://zadig.akeo.ie and run it'
    Write-Info  '  2. Options > List All Devices'
    Write-Info  '  3. Select "Bulk-In, Interface (Interface 0)" (or "RTL2838UHIDIR")'
    Write-Info  '  4. Choose WinUSB as the target driver and click Replace Driver / Install Driver'
    Write-Info  'Details: see "Installing the driver" in README.md'
  }
}

# ---------------------------------------------------------------- 5. shortcut
Write-Step 'Desktop shortcut'
$create = $false
if ($Shortcut) { $create = $true }
elseif (-not $NoShortcut) {
  try { $ans = Read-Host '    Create a desktop shortcut "ADS-B Radar"? [Y/n]' } catch { $ans = 'n' }
  $create = ($ans -eq '' -or $ans -match '^(y|yes)$')
}
if ($create) {
  $desk = [Environment]::GetFolderPath('Desktop')
  $lnk = Join-Path $desk 'ADS-B Radar.lnk'
  $ws = New-Object -ComObject WScript.Shell
  $s = $ws.CreateShortcut($lnk)
  $s.TargetPath = Join-Path $Root 'Start-ADSB-Radar.bat'
  $s.WorkingDirectory = $Root
  $s.IconLocation = "$Exe,0"
  $s.Description = 'Start the ADS-B Radar Panel'
  $s.WindowStyle = 7   # start minimized; the panel opens in your browser
  $s.Save()
  Write-Ok "Created $lnk"
} else {
  Write-Info 'Skipped.'
}

Write-Host ''
Write-Host '  Setup complete. Start the panel with Start-ADSB-Radar.bat (or the desktop shortcut).' -ForegroundColor Green
Write-Host '  On first start the panel uses your Windows location, or asks you for your coordinates.'
Write-Host ''
