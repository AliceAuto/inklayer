param(
  [string]$Token = $env:INKLAYER_TOKEN,
  [string]$DataDir = $env:INKLAYER_DATA_DIR,
  [string]$WatchRoot = $env:INKLAYER_WATCH_ROOTS,
  [string]$ReleasesDir = $env:INKLAYER_RELEASES_DIR,
  [string]$Bind = "",
  [switch]$NoClient,
  [switch]$Build,
  [switch]$Stop
)

$ErrorActionPreference = "Stop"
$root = Split-Path -Parent $PSScriptRoot
$runDir = Join-Path $env:LOCALAPPDATA "VesselPDF\run"
New-Item -ItemType Directory -Force -Path $runDir | Out-Null
$pidFile = Join-Path $runDir "server.pid"
$portFile = Join-Path $runDir "port.txt"
$outLog = Join-Path $runDir "server.out.log"
$errLog = Join-Path $runDir "server.err.log"

$port = 7801
if ($Bind -match ':(\d+)$') {
  $port = [int]$Matches[1]
} elseif (Test-Path $portFile) {
  $saved = (Get-Content $portFile -Raw).Trim()
  if ($saved -match '^\d+$') { $port = [int]$saved }
}

function Test-Health {
  try {
    $response = Invoke-RestMethod -Uri "http://127.0.0.1:$port/api/v1/health" -TimeoutSec 2
    return $response.status -eq "ok"
  } catch {
    return $false
  }
}

function Test-PortFree([int]$candidate) {
  try {
    $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Any, $candidate)
    $listener.Start()
    $listener.Stop()
    return $true
  } catch {
    return $false
  }
}

function Get-ClientServerUrl {
  $files = @(
    (Join-Path $env:APPDATA "app.inklayer\Vessel PDF\shared_preferences.json"),
    (Join-Path $env:APPDATA "app.inklayer\InkLayer\shared_preferences.json")
  )
  foreach ($file in $files) {
    if (-not (Test-Path $file)) { continue }
    try {
      $json = Get-Content $file -Raw | ConvertFrom-Json
      $value = $json.'flutter.inklayer:config:url'
      if ($value) { return [string]$value }
    } catch {
      # Try the next profile.
    }
  }
  return $null
}

function Set-ClientServerUrl([string]$url) {
  $changed = $false
  $files = @(
    (Join-Path $env:APPDATA "app.inklayer\Vessel PDF\shared_preferences.json"),
    (Join-Path $env:APPDATA "app.inklayer\InkLayer\shared_preferences.json")
  )
  foreach ($file in $files) {
    if (-not (Test-Path $file)) { continue }
    try {
      $json = Get-Content $file -Raw | ConvertFrom-Json
      if ($json.PSObject.Properties.Name -notcontains 'flutter.inklayer:config:url') { continue }
      if ($json.'flutter.inklayer:config:url' -eq $url) { continue }
      $json.'flutter.inklayer:config:url' = $url
      $text = $json | ConvertTo-Json -Depth 20
      [IO.File]::WriteAllText($file, $text, [Text.UTF8Encoding]::new($false))
      $changed = $true
    } catch {
      # Try the next profile.
    }
  }
  return $changed
}

function Start-WindowsClient {
  if (Get-Process inklayer_flutter -ErrorAction SilentlyContinue) {
    Write-Host "Windows client already running."
    return
  }
  $candidates = @(
    (Join-Path $root "client_flutter\build\windows\x64\runner\Release\inklayer_flutter.exe"),
    (Join-Path $env:LOCALAPPDATA "Programs\InkLayer\inklayer_flutter.exe")
  ) | Where-Object { Test-Path $_ } | Sort-Object { (Get-Item $_).LastWriteTime } -Descending
  if ($candidates.Count -eq 0) {
    Write-Host "Windows client not built. Run: cd client_flutter; flutter build windows --release"
    return
  }
  $exe = $candidates[0]
  Start-Process -FilePath $exe -WorkingDirectory (Split-Path -Parent $exe)
  Write-Host "Windows client: $exe"
}

if ($Stop) {
  $stopped = $false
  if (Test-Path $pidFile) {
    $serverPid = [int](Get-Content $pidFile -Raw)
    if (Get-Process -Id $serverPid -ErrorAction SilentlyContinue) {
      Stop-Process -Id $serverPid -Force
      $stopped = $true
    }
    Remove-Item $pidFile -Force -ErrorAction SilentlyContinue
  }
  if ($stopped) { Write-Host "Vessel server stopped." }
  else { Write-Host "No Vessel server PID recorded." }
  return
}

if (-not $DataDir) {
  foreach ($relative in @(".demo\data", "data")) {
    $candidate = Join-Path $root $relative
    if (Test-Path (Join-Path $candidate "index.db")) {
      $DataDir = $candidate
      break
    }
  }
}
if (-not $DataDir) { $DataDir = Join-Path $root "data" }

if (-not $WatchRoot) {
  $roots = @()
  foreach ($relative in @(".demo\vault", ".demo\obsidian-vault", "vault")) {
    $candidate = Join-Path $root $relative
    if (Test-Path $candidate) { $roots += $candidate }
  }
  $WatchRoot = ($roots | Select-Object -Unique) -join ";"
}

if (-not $ReleasesDir) {
  $candidate = Join-Path $root "releases"
  if (Test-Path (Join-Path $candidate "latest-flutter.json")) { $ReleasesDir = $candidate }
}

if (-not $Token) {
  Add-Type -AssemblyName System.Security
  $datFiles = @(
    (Join-Path $env:APPDATA "app.inklayer\Vessel PDF\flutter_secure_storage.dat"),
    (Join-Path $env:APPDATA "app.inklayer\InkLayer\flutter_secure_storage.dat")
  )
  foreach ($dat in $datFiles) {
    if (-not (Test-Path $dat)) { continue }
    try {
      $bytes = [IO.File]::ReadAllBytes($dat)
      $plain = [Security.Cryptography.ProtectedData]::Unprotect(
        $bytes, $null, [Security.Cryptography.DataProtectionScope]::CurrentUser)
      $json = [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
      $Token = $json.'inklayer:config:token'
      if ($Token) { break }
    } catch {
      # Try the next client profile.
    }
  }
}
if (-not $Token) {
  throw "No token found. Pass -Token <token>, set INKLAYER_TOKEN, or connect the Windows client once."
}

if (Test-Health) {
  Write-Host "Vessel server already running on port $port."
} else {
  if (-not (Test-PortFree $port)) {
    $fallback = @(8600, 8601, 8700, 8790, 9000, 9001, 10080) |
      Where-Object { Test-PortFree $_ } |
      Select-Object -First 1
    if (-not $fallback) { throw "No free TCP port found for the server." }
    Write-Host "Port $port is reserved by Windows (Hyper-V/WSL); using $fallback instead."
    $port = [int]$fallback
    $Bind = "0.0.0.0:$port"
  } elseif (-not $Bind) {
    $Bind = "0.0.0.0:$port"
  }

  $servers = @(
    (Join-Path $root "target\release\inklayer-server.exe"),
    (Join-Path $root "target\debug\inklayer-server.exe")
  ) | Where-Object { Test-Path $_ } | Sort-Object { (Get-Item $_).LastWriteTime } -Descending

  if ($Build -or $servers.Count -eq 0) {
    Push-Location $root
    try {
      & cargo build -p inklayer-server
      if ($LASTEXITCODE -ne 0) { throw "cargo build failed with exit code $LASTEXITCODE" }
    } finally {
      Pop-Location
    }
    $servers = @(
      (Join-Path $root "target\release\inklayer-server.exe"),
      (Join-Path $root "target\debug\inklayer-server.exe")
    ) | Where-Object { Test-Path $_ } | Sort-Object { (Get-Item $_).LastWriteTime } -Descending
  }
  if ($servers.Count -eq 0) { throw "inklayer-server.exe not found. Install Rust and run cargo build." }

  $server = $servers[0]
  $env:INKLAYER_TOKEN = $Token
  $env:INKLAYER_BIND = $Bind
  $env:INKLAYER_DATA_DIR = $DataDir
  if ($WatchRoot) { $env:INKLAYER_WATCH_ROOTS = $WatchRoot }
  if ($ReleasesDir) { $env:INKLAYER_RELEASES_DIR = $ReleasesDir }
  $pdfium = Join-Path $root "pdfium\bin"
  if (Test-Path $pdfium) { $env:INKLAYER_PDFIUM_PATH = $pdfium }
  if (-not $env:RUST_LOG) { $env:RUST_LOG = "info,inklayer_server=info" }

  Write-Host "Server:  $server"
  Write-Host "Data:    $DataDir"
  if ($WatchRoot) { Write-Host "Watch:   $WatchRoot" }
  if ($ReleasesDir) { Write-Host "Releases:$ReleasesDir" }

  $process = Start-Process -FilePath $server -WorkingDirectory $root -PassThru `
    -WindowStyle Hidden -RedirectStandardOutput $outLog -RedirectStandardError $errLog
  $process.Id | Set-Content -Path $pidFile

  $healthy = $false
  for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Milliseconds 500
    if (Test-Health) { $healthy = $true; break }
  }
  if (-not $healthy) {
    Write-Host "Server log: $outLog"
    Write-Host "Error log:  $errLog"
    throw "Vessel server did not become healthy on port $port."
  }
  $port | Set-Content -Path $portFile
  Write-Host "Vessel server started (PID $($process.Id)) on $Bind."
}

$clientUrl = "http://127.0.0.1:$port"
$currentUrl = Get-ClientServerUrl
if ($currentUrl -and $currentUrl -ne $clientUrl) {
  Get-Process inklayer_flutter -ErrorAction SilentlyContinue | Stop-Process -Force
  if (Set-ClientServerUrl $clientUrl) {
    Write-Host "Windows client server URL updated to $clientUrl."
  }
}

$addresses = Get-NetIPAddress -AddressFamily IPv4 |
  Where-Object { $_.IPAddress -notlike "127.*" -and $_.IPAddress -notlike "169.254.*" } |
  Select-Object -ExpandProperty IPAddress -Unique
foreach ($address in $addresses) {
  Write-Host "Client URL: http://${address}:$port"
}
Write-Host "Health:    http://127.0.0.1:$port/api/v1/health"

if (-not $NoClient) { Start-WindowsClient }
