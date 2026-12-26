param(
    [string]$Engine = 'D:/UnrealEngine/UE_4.27',
    [switch]$SkipCompile,
    [switch]$SkipGenerate
)
$ErrorActionPreference = 'Stop'
$work = (New-Item -ItemType Directory -Force "$PSScriptRoot/../../local/menu-pak").FullName
$project = Join-Path $work 'PacificMenu.uproject'
$content = Join-Path $work 'Content/PacificTogether/Multiplayer'
$bin = Join-Path $Engine 'Engine/Binaries/Win64'
New-Item -ItemType Directory -Force $content | Out-Null
Copy-Item "$PSScriptRoot/PacificMenu.uproject" $project -Force
Copy-Item "$PSScriptRoot/Source" $work -Recurse -Force
if (-not $SkipCompile) {
    & "$Engine/Engine/Build/BatchFiles/Build.bat" PacificMenuEditor Win64 Development "-Project=$project" -NoHotReload
    if ($LASTEXITCODE) { throw 'Menu generator compilation failed' }
}
$flags = @('-unattended', '-nullrhi', '-nosound', '-nop4', '-UTF8Output')
if (-not $SkipGenerate) {
    & "$bin/UE4Editor-Cmd.exe" $project -run=BuildLobbyWidgets @flags
    if ($LASTEXITCODE) { throw 'Menu widget generation failed' }
}
$assets = 'WBP_Multiplayer', 'WBP_MultiplayerEntry', 'WBP_LobbyRow', 'WBP_SaveCoopPanel'
$packages = ($assets | ForEach-Object { "/Game/PacificTogether/Multiplayer/$_" }) -join '+'
& "$bin/UE4Editor-Cmd.exe" $project -run=Cook -SkipGlobalShaders -CookSinglePackage -TargetPlatform=WindowsNoEditor "-MAP=$packages" @flags
if ($LASTEXITCODE) { throw 'Menu widget cooking failed' }
$cooked = Join-Path $work 'Saved/Cooked/WindowsNoEditor/PacificMenu/Content/PacificTogether/Multiplayer'
$response = Join-Path $work 'files.txt'
$entries = foreach ($name in $assets) {
    foreach ($extension in '.uasset', '.uexp') {
        $file = "$name$extension"
        $source = Join-Path $cooked $file
        if (!(Test-Path -LiteralPath $source)) { throw "Missing cooked file $source" }
        '"{0}" "../../../PenDriverPro/Content/PacificTogether/Multiplayer/{1}"' -f $source, $file
    }
}
Set-Content -LiteralPath $response -Encoding ascii -Value $entries
$pak = Join-Path $work 'PT_Multiplayer_P.pak'
& "$bin/UnrealPak.exe" $pak "-Create=$response"
if ($LASTEXITCODE) { throw 'Menu pak creation failed' }
& "$bin/UnrealPak.exe" $pak -Test
if ($LASTEXITCODE) { throw 'Menu pak verification failed' }

$dest = New-Item -ItemType Directory -Force "$PSScriptRoot/cooked/PacificTogether/Multiplayer"
foreach ($name in $assets) {
    Copy-Item "$cooked/$name.uasset", "$cooked/$name.uexp" -Destination $dest.FullName -Force
}
