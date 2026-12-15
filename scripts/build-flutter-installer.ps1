param(
  [string]$Version = "0.4.52",
  [string]$ReleaseDir = "$PSScriptRoot\..\client_flutter\build\windows\x64\runner\Release",
  [string]$StageDir = "$env:TEMP\VesselPDFInstaller",
  [string]$Nsis = "$env:LOCALAPPDATA\tauri\NSIS-3.13\makensis.exe"
)

$ErrorActionPreference = "Stop"
$root = Resolve-Path "$PSScriptRoot\.."
$artifactDir = Join-Path $root "artifacts"
$icon = Join-Path $root "client_flutter\windows\runner\resources\app_icon.ico"
$script = Join-Path $PSScriptRoot "installer-flutter.nsi"

if (-not (Test-Path $ReleaseDir)) {
  throw "Windows release directory not found: $ReleaseDir. Run 'flutter build windows --release' first."
}
if (-not (Test-Path $Nsis)) {
  $command = Get-Command makensis -ErrorAction SilentlyContinue
  if ($null -eq $command) { throw "makensis.exe not found. Install NSIS or set -Nsis." }
  $Nsis = $command.Source
}

if (Test-Path $StageDir) { Remove-Item $StageDir -Recurse -Force }
New-Item -ItemType Directory -Path (Join-Path $StageDir "stage") -Force | Out-Null
Copy-Item (Join-Path $ReleaseDir "*") (Join-Path $StageDir "stage") -Recurse -Force
Copy-Item $icon (Join-Path $StageDir "app.ico") -Force

$out = Join-Path $StageDir "VesselPDF_${Version}_x64-setup.exe"
& $Nsis /V2 "/DAPP_VERSION=$Version" "/DSOURCE_DIR=$(Join-Path $StageDir 'stage')" "/DOUT_FILE=$out" "/DICON_FILE=$(Join-Path $StageDir 'app.ico')" $script
if ($LASTEXITCODE -ne 0) { throw "makensis failed with exit code $LASTEXITCODE" }

New-Item -ItemType Directory -Path $artifactDir -Force | Out-Null
$target = Join-Path $artifactDir "VesselPDF_${Version}_x64-setup.exe"
Copy-Item $out $target -Force
Write-Host "Installer: $target"
