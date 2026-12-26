# Builds the full standalone release zip (GitHub / friends):
#   dist\PacificTogether-<version>-<commit>-full.zip
# Bundles pinned UE4SS + PacificTogether (Lua + public native DLL) + PacificTogether.exe launcher + install scripts.
param(
    [string]$UE4SSZip = "$PSScriptRoot\..\..\local\cache\ue4ss\zDEV-UE4SS_v3.0.1-1181-g83330635.zip",
    [switch]$AllowDirty
)
$ErrorActionPreference = "Stop"
$Repo = (Resolve-Path "$PSScriptRoot\..\..").Path

if (-not (Test-Path $UE4SSZip)) {
    throw "UE4SS zip not found at $UE4SSZip"
}
if ((Get-FileHash $UE4SSZip).Hash -ne "82378CD7F679D055026286F11347355AC67C712F21EB892060C902BB0184B907") {
    throw "UE4SS zip hash mismatch: $UE4SSZip"
}
$mod = Join-Path $Repo "mod\PacificTogether"
$native = Join-Path $Repo "mod\PacificTogetherNative"
if (-not (Test-Path "$Repo\native\build\build.ninja")) {
    throw "native\build not found; run tools\build-native.cmd first"
}
if (-not $AllowDirty -and (git -C $Repo status --porcelain -- mod native)) {
    throw "mod/ or native/ has uncommitted changes; commit first or pass -AllowDirty"
}

$version = [regex]::Match((Get-Content "$mod\Scripts\core\common.lua" -Raw), 'MOD_VERSION = "([^"]+)"').Groups[1].Value
$commit = git -C $Repo rev-parse --short HEAD
$name = "PacificTogether-$version-$commit-full"
$stage = Join-Path $Repo "dist\$name"
Remove-Item $stage -Recurse -Force -ErrorAction SilentlyContinue
$game = New-Item -ItemType Directory -Force "$stage\game"

Expand-Archive $UE4SSZip $game
Remove-Item "$game\ue4ss\UE4SS.pdb", "$game\ue4ss\Docs", "$game\ue4ss\Changelog.md", "$game\ue4ss\README.md" -Recurse -Force -ErrorAction SilentlyContinue
$ini = "$game\ue4ss\UE4SS-settings.ini"
(Get-Content $ini) -replace '^(ConsoleEnabled|GuiConsoleEnabled|GuiConsoleVisible) = 1', '$1 = 0' | Set-Content $ini -Encoding ascii

$dst = New-Item -ItemType Directory -Force "$game\ue4ss\Mods\PacificTogether"
Copy-Item "$mod\enabled.txt", "$mod\Scripts" $dst -Recurse
Copy-Item "$Repo\LICENSE" $dst
Set-Content "$dst\version.txt" $name -Encoding ascii

$ndst = New-Item -ItemType Directory -Force "$game\ue4ss\Mods\PacificTogetherNative"
Copy-Item "$native\enabled.txt" $ndst
New-Item -ItemType Directory -Force "$ndst\dlls" | Out-Null

# Build public main.dll (PT_PUBLIC: strips test-only natives)
& powershell -NoProfile -File "$Repo\tools\build-mod-fast.ps1" -Public -MainBuild "$Repo\native\build" -Root $Repo -Out "$ndst\dlls\main.dll"
if ($LASTEXITCODE) { throw "public native build failed ($LASTEXITCODE)" }
if ([IO.File]::ReadAllText("$ndst\dlls\main.dll", [Text.Encoding]::ASCII) -match 'PTNative_Test|PTNative_ReloadLua') {
    throw "public main.dll still contains test natives"
}

Copy-Item "$PSScriptRoot\install.ps1", "$PSScriptRoot\install.cmd", "$PSScriptRoot\README.txt", "$PSScriptRoot\GUIDE.md", "$Repo\CHANGELOG.md", "$Repo\LICENSE" $stage
$coopPak = Join-Path $Repo "local\pak_patch\PT_Coop_P.pak"
if (-not (Test-Path -LiteralPath $coopPak -PathType Leaf)) {
    & python "$Repo\tools\pak-patch\build_coop_pak.py" --build-only
    if ($LASTEXITCODE -or -not (Test-Path -LiteralPath $coopPak -PathType Leaf)) {
        throw "Failed to build unified PT_Coop_P.pak"
    }
}
$paks = New-Item -ItemType Directory -Force "$stage\paks"
Copy-Item $coopPak $paks -Force
& "$PSScriptRoot\build-app.ps1" -Out "$stage\PacificTogether.exe"

$zip = "$Repo\dist\$name.zip"
Remove-Item $zip -Force -ErrorAction SilentlyContinue
tar -a -c -f $zip -C (Split-Path $stage) $name
if ($LASTEXITCODE) { throw "tar failed ($LASTEXITCODE)" }

$hash = (Get-FileHash $zip).Hash.ToLower()
"$hash  $(Split-Path $zip -Leaf)" | Set-Content "$Repo\dist\SHA256SUMS-full.txt" -Encoding ascii
Write-Host "Built full standalone package: $zip ($([math]::Round((Get-Item $zip).Length / 1MB, 2)) MB)"
Write-Host "SHA256: $hash"
