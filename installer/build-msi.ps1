# Builds the Windows x64 installer (.msi).
# Prerequisites: .NET SDK 8+, `dotnet tool install -g wix --version 5.0.2`,
#                `wix extension add -g WixToolset.UI.wixext/5.0.2`,
#                and windows\tools\yt-dlp.exe (bundled into the app).
# Usage: powershell -File installer\build-msi.ps1
$ErrorActionPreference = 'Stop'
Set-Location (Split-Path -Parent $PSScriptRoot)

$version = (Select-String -Path pubspec.yaml -Pattern '^version:\s*([0-9]+\.[0-9]+\.[0-9]+)').Matches[0].Groups[1].Value
if (-not (Test-Path windows\tools\yt-dlp.exe)) {
  throw 'windows\tools\yt-dlp.exe is missing - download it from https://github.com/yt-dlp/yt-dlp/releases/latest first.'
}

flutter build windows --release
if ($LASTEXITCODE -ne 0) { throw 'flutter build failed' }
if (-not (Test-Path build\windows\x64\runner\Release\yt-dlp.exe)) { throw 'yt-dlp.exe was not bundled into the build' }

New-Item -ItemType Directory -Force installer-out | Out-Null
$out = "installer-out\offmusic-$version-windows-x64.msi"
wix build -arch x64 -ext WixToolset.UI.wixext -d "Version=$version" -o $out installer\offmusic.wxs
if ($LASTEXITCODE -ne 0) { throw 'wix build failed' }
Write-Host "Built $out"
