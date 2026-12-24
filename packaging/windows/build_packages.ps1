param(
  [string]$Root = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
)
$ErrorActionPreference = "Stop"

$pubspec = Get-Content (Join-Path $Root "pubspec.yaml") -Raw
$m = [regex]::Match($pubspec, '(?m)^version:\s*([0-9]+\.[0-9]+\.[0-9]+)')
$version = if ($m.Success) { $m.Groups[1].Value } else { "0.1.0" }
$packageVersion = $version
if ($env:DISPLAY_VERSION) {
  $packageVersion = $env:DISPLAY_VERSION
  if ($packageVersion.StartsWith("v")) { $packageVersion = $packageVersion.Substring(1) }
}

$bundle = Join-Path $Root "build\windows\x64\runner\Release"
if (-not (Test-Path (Join-Path $bundle "hyperconnect_flutter.exe"))) {
  throw "Windows release bundle not found: $bundle"
}

$dist = Join-Path $Root "dist\windows"
if (Test-Path $dist) { Remove-Item -Recurse -Force $dist }
New-Item -ItemType Directory -Force -Path (Join-Path $dist "portable") | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $dist "installer") | Out-Null

# ---------- Portable zip ----------
$tmp = Join-Path $env:TEMP ("hc-portable-" + [guid]::NewGuid())
$portableDir = Join-Path $tmp "hyperconnect_flutter-$packageVersion-windows-x64"
New-Item -ItemType Directory -Force -Path $portableDir | Out-Null
Copy-Item -Path (Join-Path $bundle "*") -Destination $portableDir -Recurse -Force
$zip = Join-Path $dist "portable\hyperconnect_flutter-$packageVersion-windows-x64-portable.zip"
Compress-Archive -Path $portableDir -DestinationPath $zip -Force
Remove-Item -Recurse -Force $tmp
Write-Host "Built portable: $zip"

# ---------- Inno Setup installer ----------
$iscc = $null
$cmd = Get-Command iscc.exe -ErrorAction SilentlyContinue
if ($cmd) { $iscc = $cmd.Source }
if (-not $iscc) {
  $candidates = @(
    "${env:ProgramFiles(x86)}\Inno Setup 6\ISCC.exe",
    "$env:ProgramFiles\Inno Setup 6\ISCC.exe"
  )
  foreach ($c in $candidates) { if (Test-Path $c) { $iscc = $c; break } }
}
if (-not $iscc) {
  throw "Inno Setup (ISCC.exe) not found. Install with: choco install innosetup -y"
}
& $iscc "/DMyRoot=$Root" "/DMyVersion=$packageVersion" (Join-Path $Root "packaging\windows\installer.iss")
if ($LASTEXITCODE -ne 0) { throw "Inno Setup failed with exit code $LASTEXITCODE" }
$setup = Join-Path $dist "installer\hyperconnect_flutter-$packageVersion-windows-x64-setup.exe"
if (-not (Test-Path $setup)) { throw "Installer was not produced: $setup" }
Write-Host "Built installer: $setup"
Get-ChildItem -Recurse $dist | Select-Object FullName, Length
