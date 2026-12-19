# ADS-B Radar Panel - local helper server
#
#  - Serves the panel at http://localhost:8090
#  - Starts / stops / restarts dump1090.exe
#  - Validates receiver settings coming from the panel and writes them to dump1090\adsb.cfg
#  - Proxies dump1090's /data/*.json feed to the panel
#  - Hosts the aircraft / route / navaid lookup service (lookup.cs)
#
# Only reachable from this computer (localhost).
# This file is intentionally ASCII-only for Windows PowerShell 5.1 compatibility.

param(
  [int]$Port = 8090,
  [switch]$OpenBrowser
)

$ErrorActionPreference = 'Stop'
$PanelDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$BaseDir  = Split-Path -Parent $PanelDir
$DumpDir  = Join-Path $BaseDir 'dump1090'
$Exe      = Join-Path $DumpDir 'dump1090.exe'
$Cfg      = Join-Path $DumpDir 'adsb.cfg'
$CacheDir = Join-Path $PanelDir 'cache'
$ErrLog   = Join-Path $env:TEMP 'adsb-radar-panel-dump1090.log'
$Utf8     = New-Object System.Text.UTF8Encoding $false
$DumpUrl  = 'http://localhost:8080'
$Origin   = "http://localhost:$Port"

$script:StartedAt = $null
$script:Quit = $false
$script:Wanted = $false        # true while the user wants the receiver running
$script:LastWatch = Get-Date

# Keys the panel may change, and the value format each one accepts
$Allowed = [ordered]@{
  'gain'             = '^\d{1,2}(\.\d)?$'
  'agc'              = '^(true|false)$'
  'bias-t'           = '^(true|false)$'
  'rtlsdr-calibrate' = '^(true|false)$'
  'rtlsdr-ppm'       = '^-?\d{1,3}$'
  'samplerate'       = '^(2M|2\.4M)$'
  'location'         = '^(yes|no)$'
  'homepos'          = '^-?\d{1,2}(\.\d{1,6})?,-?\d{1,3}(\.\d{1,6})?$'
}

function Test-Value([string]$key, [string]$val) {
  if (-not $Allowed.Contains($key)) { return $false }
  if ($val -notmatch $Allowed[$key]) { return $false }
  $inv = [Globalization.CultureInfo]::InvariantCulture
  switch ($key) {
    'gain'       { $g = [double]::Parse($val, $inv); return ($g -ge 0 -and $g -le 60) }
    'rtlsdr-ppm' { return ([math]::Abs([int]$val) -le 200) }
    'homepos'    {
      $p = $val.Split(',')
      $lat = [double]::Parse($p[0], $inv); $lon = [double]::Parse($p[1], $inv)
      return ($lat -ge -90 -and $lat -le 90 -and $lon -ge -180 -and $lon -le 180)
    }
  }
  return $true
}

function Read-Config {
  $result = [ordered]@{}
  foreach ($line in [IO.File]::ReadAllLines($Cfg, $Utf8)) {
    $m = [regex]::Match($line, '^\s*([A-Za-z0-9\-]+)\s*=\s*([^#]*?)\s*(#.*)?$')
    if ($m.Success) {
      $k = $m.Groups[1].Value.ToLowerInvariant()
      if ($Allowed.Contains($k) -and -not $result.Contains($k)) { $result[$k] = $m.Groups[2].Value }
    }
  }
  return $result
}

# Replaces values in place, keeping the file's comments and alignment.
function Write-Config($changes) {
  $lines = [IO.File]::ReadAllLines($Cfg, $Utf8)
  $done = @{}
  for ($i = 0; $i -lt $lines.Length; $i++) {
    foreach ($k in @($changes.Keys)) {
      if ($done.ContainsKey($k)) { continue }
      $rx = '^(\s*' + [regex]::Escape($k) + '\s*=\s*)([^#]*?)(\s*)(#.*)?$'
      $m = [regex]::Match($lines[$i], $rx, 'IgnoreCase')
      if ($m.Success) {
        $val = [string]$changes[$k]
        if ($m.Groups[4].Success) {
          $width = $m.Groups[2].Value.Length + $m.Groups[3].Value.Length
          $pad = [math]::Max(1, $width - $val.Length)
          $lines[$i] = $m.Groups[1].Value + $val + (' ' * $pad) + $m.Groups[4].Value
        } else {
          $lines[$i] = $m.Groups[1].Value + $val
        }
        $done[$k] = $true
      }
    }
  }
  $missing = @($changes.Keys | Where-Object { -not $done.ContainsKey($_) })
  $out = New-Object System.Collections.Generic.List[string]
  $out.AddRange([string[]]$lines)
  foreach ($k in $missing) { $out.Add("$k = $($changes[$k])") }
  Copy-Item $Cfg "$Cfg.bak" -Force
  [IO.File]::WriteAllText($Cfg, ([string]::Join("`r`n", $out) + "`r`n"), $Utf8)
}

function Get-CfgValue([string]$key) {
  foreach ($line in [IO.File]::ReadAllLines($Cfg, $Utf8)) {
    $m = [regex]::Match($line, '^\s*' + [regex]::Escape($key) + '\s*=\s*([^#]*?)\s*(#.*)?$', 'IgnoreCase')
    if ($m.Success) { return $m.Groups[1].Value }
  }
  return $null
}

# Asks the Windows Location service for the current position.
# Returns @{ loc = GeoCoordinate or $null; reason = 'ok' | 'denied' | 'unavailable' }
function Get-WindowsLocation([int]$TimeoutMs = 8000) {
  try {
    Add-Type -AssemblyName System.Device
    $w = New-Object System.Device.Location.GeoCoordinateWatcher([System.Device.Location.GeoPositionAccuracy]::High)
    $w.Start()
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($w.Status -ne 'Ready' -and $w.Permission -ne 'Denied' -and $sw.ElapsedMilliseconds -lt $TimeoutMs) { Start-Sleep -Milliseconds 250 }
    $loc = $w.Position.Location
    $denied = $w.Permission -eq 'Denied'
    $w.Stop()
    if ($loc -and -not $loc.IsUnknown) { return @{ loc = $loc; reason = 'ok' } }
    if ($denied) { return @{ loc = $null; reason = 'denied' } }
  } catch {}
  return @{ loc = $null; reason = 'unavailable' }
}

function Read-LatLon($req) {
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $lat = 0.0; $lon = 0.0
  if (-not [double]::TryParse([string]$req.QueryString['lat'], [Globalization.NumberStyles]::Float, $inv, [ref]$lat) -or
      -not [double]::TryParse([string]$req.QueryString['lon'], [Globalization.NumberStyles]::Float, $inv, [ref]$lon) -or
      [math]::Abs($lat) -gt 90 -or [math]::Abs($lon) -gt 180) { return $null }
  return @($lat, $lon)
}

# dump1090 quits by itself when every aircraft fails its distance check against "homepos"
# (it assumes homepos is wrong). That happens on a fresh install where no position is set yet,
# and also with "location = yes", because the check uses homepos, not the Windows location.
# So before every start:
#   - with Windows location enabled and no homepos, copy the Windows location into homepos;
#   - with still no homepos, disable the distance check (max-distance = 0) instead of letting dump1090 quit;
#   - once a homepos exists, restore the default distance check.
function Sync-Home {
  $inv = [Globalization.CultureInfo]::InvariantCulture
  $hp = Get-CfgValue 'homepos'
  $unset = (-not $hp) -or ($hp -match '^\s*-1(\.0+)?\s*,\s*-1(\.0+)?\s*$') -or ($hp -match '^\s*0(\.0+)?\s*,\s*0(\.0+)?\s*$')
  $changes = [ordered]@{}
  if ($unset -and (Get-CfgValue 'location') -match '^(yes|true)$') {
    $loc = (Get-WindowsLocation).loc
    if ($loc) {
      $changes['homepos'] = $loc.Latitude.ToString('0.0000', $inv) + ',' + $loc.Longitude.ToString('0.0000', $inv)
      $unset = $false
      Write-Host 'Receiver position taken from the Windows location service.'
    }
  }
  $md = Get-CfgValue 'max-distance'
  if ($unset -and $md -ne '0') { $changes['max-distance'] = '0' }
  elseif (-not $unset -and $md -eq '0') { $changes['max-distance'] = '500000' }
  if ($changes.Count -gt 0) { Write-Config $changes }
}

function Get-Dump {
  @(Get-Process dump1090 -ErrorAction SilentlyContinue | Where-Object { $_.Path -and ($_.Path -ieq $Exe) })
}

function Stop-Dump {
  foreach ($p in Get-Dump) { try { Stop-Process -Id $p.Id -Force } catch {} }
  for ($i = 0; $i -lt 25 -and (Get-Dump).Count -gt 0; $i++) { Start-Sleep -Milliseconds 200 }
  $script:StartedAt = $null
}

function Start-Dump {
  Stop-Dump
  $script:Wanted = $true
  try { Sync-Home } catch { Write-Host ("Could not check the receiver position: " + $_.Exception.Message) }
  Start-Sleep -Milliseconds 500   # give the USB device time to be released
  if (Test-Path $ErrLog) { Remove-Item $ErrLog -Force -ErrorAction SilentlyContinue }
  # stdout (every decoded message) is discarded; stderr is kept for error reporting
  $cmdArgs = '/c ""' + $Exe + '" --config "' + $Cfg + '" --net >NUL 2>"' + $ErrLog + '""'
  Start-Process -FilePath $env:ComSpec -ArgumentList $cmdArgs -WorkingDirectory $DumpDir -WindowStyle Hidden | Out-Null
  $script:StartedAt = Get-Date
  # If the device cannot be opened, dump1090 exits within the first few seconds
  for ($i = 0; $i -lt 15; $i++) {
    Start-Sleep -Milliseconds 200
    if ((Get-Dump).Count -gt 0) { break }
  }
  Start-Sleep -Milliseconds 1500
}

function Get-Status {
  $procs = Get-Dump
  $err = ''
  if (Test-Path $ErrLog) {
    try { $err = ((Get-Content $ErrLog -Tail 12 -Encoding Oem -ErrorAction Stop) -join "`n") } catch {}
  }
  $busy = ($procs.Count -eq 0) -and ($err -match 'RTLSDR device|No supported devices|usb_claim')
  $started = $null
  if ($script:StartedAt) { $started = $script:StartedAt.ToString('o') }
  return [ordered]@{
    running    = ($procs.Count -gt 0)
    pid        = $(if ($procs.Count -gt 0) { $procs[0].Id } else { $null })
    startedAt  = $started
    deviceBusy = $busy
    stderr     = $err
    config     = (Read-Config)
  }
}

function Send-Bytes($ctx, [int]$code, [byte[]]$bytes, [string]$ctype) {
  $r = $ctx.Response
  $r.StatusCode = $code
  $r.ContentType = $ctype
  $r.Headers['Cache-Control'] = 'no-store'
  $r.Headers['X-Content-Type-Options'] = 'nosniff'
  $r.ContentLength64 = $bytes.Length
  $r.OutputStream.Write($bytes, 0, $bytes.Length)
  $r.OutputStream.Close()
}

function Send-Json($ctx, [int]$code, $obj) {
  Send-Bytes $ctx $code ($Utf8.GetBytes(($obj | ConvertTo-Json -Depth 6 -Compress))) 'application/json; charset=utf-8'
}

function Get-Upstream([string]$path) {
  $req = [Net.HttpWebRequest]::Create($DumpUrl + $path)
  $req.Timeout = 2000
  $req.ReadWriteTimeout = 2000
  $resp = $req.GetResponse()
  try {
    $ms = New-Object IO.MemoryStream
    $resp.GetResponseStream().CopyTo($ms)
    return $ms.ToArray()
  } finally { $resp.Close() }
}

# Blocks other websites from sending commands to this server (CSRF):
# a cross-site page cannot add a custom header without a CORS preflight, which we never answer.
function Test-Trusted($req) {
  if ($req.Headers['X-ADSB-Panel'] -ne '1') { return $false }
  $o = $req.Headers['Origin']
  if ($o -and $o -ne $Origin) { return $false }
  return $true
}

function Invoke-Request($ctx) {
  $req = $ctx.Request
  $path = $req.Url.AbsolutePath
  $method = $req.HttpMethod

  if ($method -eq 'GET') {
    switch ($path) {
      { $_ -in '/', '/index.html' } {
        Send-Bytes $ctx 200 ([IO.File]::ReadAllBytes((Join-Path $PanelDir 'index.html'))) 'text/html; charset=utf-8'; return
      }
      { $_ -in '/data/aircraft.json', '/data/receiver.json' } {
        try { Send-Bytes $ctx 200 (Get-Upstream $path) 'application/json; charset=utf-8' }
        catch { Send-Json $ctx 503 @{ error = 'dump1090-unreachable' } }
        return
      }
      '/api/status' { Send-Json $ctx 200 (Get-Status); return }
      '/api/navdata' {
        $p = Read-LatLon $req
        if (-not $p) { Send-Json $ctx 400 @{ error = 'bad-position' }; return }
        Send-Bytes $ctx 200 ($Utf8.GetBytes([AdsbLookup]::NavData($p[0], $p[1], 450))) 'application/json; charset=utf-8'; return
      }
      '/api/place' {
        $p = Read-LatLon $req
        if (-not $p) { Send-Json $ctx 400 @{ error = 'bad-position' }; return }
        Send-Bytes $ctx 200 ($Utf8.GetBytes([AdsbLookup]::Place($p[0], $p[1]))) 'application/json; charset=utf-8'; return
      }
    }
    Send-Json $ctx 404 @{ error = 'not-found' }; return
  }

  if ($method -eq 'POST') {
    if (-not (Test-Trusted $req)) { Send-Json $ctx 403 @{ error = 'forbidden' }; return }
    switch ($path) {
      '/api/config' {
        $body = (New-Object IO.StreamReader($req.InputStream, $Utf8)).ReadToEnd()
        try { $obj = $body | ConvertFrom-Json } catch { Send-Json $ctx 400 @{ error = 'bad-json' }; return }
        $changes = [ordered]@{}
        foreach ($prop in $obj.PSObject.Properties) {
          $k = [string]$prop.Name; $v = ([string]$prop.Value).Trim()
          if (-not (Test-Value $k $v)) { Send-Json $ctx 400 @{ error = 'invalid'; field = $k }; return }
          $changes[$k] = $v
        }
        if ($changes.Count -eq 0) { Send-Json $ctx 400 @{ error = 'empty' }; return }
        Write-Config $changes
        Write-Host ("[{0:HH:mm:ss}] Settings updated: {1}" -f (Get-Date), (($changes.Keys | ForEach-Object { if ($_ -eq 'homepos') { 'homepos=(hidden)' } else { "$_=$($changes[$_])" } }) -join ', '))
        Start-Dump
        Send-Json $ctx 200 (Get-Status); return
      }
      '/api/lookup' {
        $body = (New-Object IO.StreamReader($req.InputStream, $Utf8)).ReadToEnd()
        if ($body.Length -gt 65536) { Send-Json $ctx 413 @{ error = 'too-large' }; return }
        try { $out = [AdsbLookup]::Lookup($body) } catch { Send-Json $ctx 400 @{ error = 'bad-request' }; return }
        Send-Bytes $ctx 200 ($Utf8.GetBytes($out)) 'application/json; charset=utf-8'; return
      }
      '/api/locate' {
        # Take the position from the Windows Location service and save it as the receiver position
        $r = Get-WindowsLocation 10000
        if (-not $r.loc) { Send-Json $ctx 200 @{ ok = $false; reason = $r.reason }; return }
        $inv = [Globalization.CultureInfo]::InvariantCulture
        Write-Config ([ordered]@{
          'homepos'  = $r.loc.Latitude.ToString('0.0000', $inv) + ',' + $r.loc.Longitude.ToString('0.0000', $inv)
          'location' = 'yes'
        })
        Write-Host ("[{0:HH:mm:ss}] Receiver position set from the Windows location service." -f (Get-Date))
        Start-Dump
        $acc = $null
        if (-not [double]::IsNaN($r.loc.HorizontalAccuracy)) { $acc = [math]::Round($r.loc.HorizontalAccuracy) }
        Send-Json $ctx 200 @{ ok = $true; accuracy = $acc; status = (Get-Status) }; return
      }
      '/api/restart' { Start-Dump; Send-Json $ctx 200 (Get-Status); return }
      '/api/start'   { Start-Dump; Send-Json $ctx 200 (Get-Status); return }
      '/api/stop'    { $script:Wanted = $false; Stop-Dump;  Send-Json $ctx 200 (Get-Status); return }
      '/api/shutdown' {
        $script:Wanted = $false
        Stop-Dump
        Send-Json $ctx 200 @{ ok = $true }
        $script:Quit = $true
        return
      }
    }
    Send-Json $ctx 404 @{ error = 'not-found' }; return
  }

  Send-Json $ctx 405 @{ error = 'method-not-allowed' }
}

# --- Main ---
if (-not (Test-Path $Exe) -or -not (Test-Path $Cfg)) {
  Write-Host 'dump1090 is not installed yet. Run setup.ps1 (or Start-ADSB-Radar.bat) first.'
  exit 1
}

# Aircraft / route / airline / navaid lookup service (local database + adsbdb.com + OurAirports, cached)
Add-Type -Path (Join-Path $PanelDir 'lookup.cs') -ReferencedAssemblies System.Web.Extensions, System.IO.Compression, System.IO.Compression.FileSystem
[AdsbLookup]::Start((Join-Path $DumpDir 'aircraft-database.csv'), (Join-Path $CacheDir 'lookup-cache.tsv'))
[AdsbLookup]::StartNav($CacheDir)

$listener = New-Object System.Net.HttpListener
$listener.Prefixes.Add("http://localhost:$Port/")
try { $listener.Start() } catch {
  Write-Host "Port $Port is already in use. The panel may already be running: http://localhost:$Port"
  if ($OpenBrowser) { Start-Process "http://localhost:$Port" }
  exit 1
}

Write-Host ''
Write-Host '  ADS-B Radar Panel'
Write-Host "  Panel        : http://localhost:$Port"
Write-Host '  dump1090 map : http://localhost:8080'
Write-Host '  To quit      : press Ctrl+C here, or use "Shut down panel" in the panel settings'
Write-Host ''
Write-Host 'Starting dump1090...'
Start-Dump
if ((Get-Dump).Count -gt 0) { Write-Host 'dump1090 is running.' } else { Write-Host 'dump1090 could not start; see the panel for details.' }
if ($OpenBrowser) { Start-Process "http://localhost:$Port" }

try {
  while (-not $script:Quit) {
    $ar = $listener.BeginGetContext($null, $null)
    while (-not $ar.AsyncWaitHandle.WaitOne(300)) {
      # Watchdog: restart dump1090 if it exits unexpectedly (at most once a minute)
      if (((Get-Date) - $script:LastWatch).TotalSeconds -ge 10) {
        $script:LastWatch = Get-Date
        if ($script:Wanted -and (Get-Dump).Count -eq 0 -and $script:StartedAt -and ((Get-Date) - $script:StartedAt).TotalSeconds -ge 60) {
          Write-Host ("[{0:HH:mm:ss}] dump1090 stopped unexpectedly; restarting it." -f (Get-Date))
          Start-Dump
        }
      }
    }
    $ctx = $listener.EndGetContext($ar)
    try { Invoke-Request $ctx }
    catch {
      Write-Host ("Request error: " + $_.Exception.Message)
      try { Send-Json $ctx 500 @{ error = 'server' } } catch {}
    }
  }
} finally {
  Write-Host 'Shutting down: stopping dump1090...'
  Stop-Dump
  try { [AdsbLookup]::Save() } catch {}
  $listener.Stop()
  $listener.Close()
}
