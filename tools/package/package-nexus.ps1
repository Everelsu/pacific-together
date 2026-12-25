# Builds a clean Nexus Mods / Vortex-ready zip:
#   dist\PacificTogether-<version>-<commit>-nexus-vortex.zip
# Contains the UE4SS mod, the cooked menu and vehicle packages, and docs.
# Zero .exe, zero .cmd/.ps1 scripts, zero bundled UE4SS proxy DLLs (dwmapi.dll), zero nested zips.
# Users install UE4SS separately (listed under Requirements on Nexus) and drop this zip into Vortex or the game folder.
param(
    [switch]$AllowDirty
)
$ErrorActionPreference = "Stop"
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path
$mod = Join-Path $Repo "mod\PacificTogether"
$native = Join-Path $Repo "mod\PacificTogetherNative"

if (-not (Test-Path "$Repo\native\build\build.ninja")) {
    throw "native\build not found; run tools\build-native.cmd first"
}
if (-not $AllowDirty -and (git -C $Repo status --porcelain -- mod native)) {
    throw "mod/ or native/ has uncommitted changes; commit first or pass -AllowDirty"
}

$version = [regex]::Match((Get-Content "$mod\Scripts\common.lua" -Raw), 'MOD_VERSION = "([^"]+)"').Groups[1].Value
$commit = git -C $Repo rev-parse --short HEAD
$name = "PacificTogether-$version-$commit-nexus-vortex"
$stage = Join-Path $Repo "dist\$name"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue

$modsRoot = New-Item -ItemType Directory -Force "$stage\PenDriverPro\Binaries\Win64\ue4ss\Mods"
$paks = New-Item -ItemType Directory -Force "$stage\PenDriverPro\Content\Paks\~mods"
Copy-Item "$Repo\local\pak_patch\PT_Coop_P.pak", "$Repo\local\menu-pak\PT_Multiplayer_P.pak" $paks
$dst = New-Item -ItemType Directory -Force "$modsRoot\PacificTogether"
Copy-Item "$mod\enabled.txt", "$mod\Scripts" $dst -Recurse
Copy-Item "$Repo\LICENSE" $dst
Set-Content "$dst\version.txt" $name -Encoding ascii

$ndst = New-Item -ItemType Directory -Force "$modsRoot\PacificTogetherNative"
Copy-Item "$native\enabled.txt" $ndst
New-Item -ItemType Directory -Force "$ndst\dlls" | Out-Null

# Build public main.dll (PT_PUBLIC: strips test-only natives)
& powershell -NoProfile -File "$Repo\tools\build-mod-fast.ps1" -Public -MainBuild "$Repo\native\build" -Root $Repo -Out "$ndst\dlls\main.dll"
if ($LASTEXITCODE) { throw "public native build failed ($LASTEXITCODE)" }
if ([IO.File]::ReadAllText("$ndst\dlls\main.dll", [Text.Encoding]::ASCII) -match 'PTNative_Test|PTNative_ReloadLua') {
    throw "public main.dll still contains test natives"
}

$readmeNexus = @"
Pacific Together ($version, $commit) - Nexus Mods / Vortex Package
==================================================================

Requirements:
  - Pacific Drive (Steam)
  - UE4SS (install UE4SS into Pacific Drive\PenDriverPro\Binaries\Win64 first)

Install:
  - Vortex / Mod Manager: install this zip directly into the Pacific Drive game folder.
  - Manual: extract the 'PenDriverPro' folder into your Pacific Drive root folder
    (so 'ue4ss\Mods\PacificTogether' and 'ue4ss\Mods\PacificTogetherNative' land inside
    'PenDriverPro\Binaries\Win64\ue4ss\Mods\').

Note:
  This Nexus package intentionally excludes executables, batch/PowerShell scripts and
  bundled UE4SS proxy DLLs to stay compatible with Vortex and automated security scanners.
  For the full standalone installer/launcher, see GitHub Releases.
"@
Set-Content "$stage\README-NEXUS.txt" $readmeNexus -Encoding utf8
Copy-Item "$Repo\CHANGELOG.md", "$Repo\LICENSE" $stage

# Sanity check: ensure no banned file types leaked into the Nexus archive
$banned = Get-ChildItem $stage -Recurse -File | Where-Object { $_.Extension -in @(".exe", ".cmd", ".bat", ".ps1", ".zip", ".7z", ".rar") -or $_.Name -ieq "dwmapi.dll" }
if ($banned) {
    throw "Refusing to package Nexus archive with flagged files: $($banned.FullName -join ', ')"
}

$zip = "$Repo\dist\$name.zip"
Remove-Item $zip -Force -ErrorAction SilentlyContinue
# Archive contents from inside $stage so Vortex sees PenDriverPro/ at archive root
tar -a -c -f $zip -C $stage .
if ($LASTEXITCODE) { throw "tar failed ($LASTEXITCODE)" }

$hash = (Get-FileHash $zip).Hash.ToLower()
"$hash  $(Split-Path $zip -Leaf)" | Set-Content "$Repo\dist\SHA256SUMS-nexus.txt" -Encoding ascii
Write-Host "Built Nexus/Vortex package: $zip ($([math]::Round((Get-Item $zip).Length / 1MB, 2)) MB)"
Write-Host "SHA256: $hash"
