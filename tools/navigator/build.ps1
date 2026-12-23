param(
    [Parameter(Mandatory)][string]$Study,
    [string]$Engine = 'D:/UnrealEngine/UE_4.27/Engine/Binaries/Win64',
    [string]$Blender = 'C:/Program Files (x86)/Steam/steamapps/common/Blender/blender.exe',
    [string]$Python = "$HOME/AppData/Local/Python/pythoncore-3.15-64/python.exe"
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot/../..").Path
$work = "$root/local/navbuild"
New-Item -ItemType Directory -Force "$work/Content/PacificTogether", "$work/Config" | Out-Null
$project = "$work/Nav.uproject"
'{"FileVersion":3,"Plugins":[{"Name":"PythonScriptPlugin","Enabled":true},{"Name":"EditorScriptingUtilities","Enabled":true}]}' | Set-Content -Encoding ascii $project
& $Blender -b $Study --python-exit-code 1 -P "$PSScriptRoot/export.py" -- "$work/PT_Navigator.fbx"
if ($LASTEXITCODE) {throw 'Blender export failed'}
$flags = @('-unattended','-nullrhi','-nosound','-nop4','-UTF8Output')
& "$Engine/UE4Editor-Cmd.exe" $project -run=pythonscript "-script=$PSScriptRoot/import_mesh.py" @flags
if ($LASTEXITCODE) {throw 'UE import failed'}
& "$Engine/UE4Editor-Cmd.exe" $project -run=Cook -SkipGlobalShaders -CookSinglePackage -map=/Game/PacificTogether/PT_Navigator -TargetPlatform=WindowsNoEditor "-CookDir=$work/Content/PacificTogether" @flags
if ($LASTEXITCODE) {throw 'UE cook failed'}
& $Python "$PSScriptRoot/pack.py" "$Engine/UnrealPak.exe"
if ($LASTEXITCODE) {throw 'Pak build failed'}

