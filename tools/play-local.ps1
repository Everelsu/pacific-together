# 2-4 games on this PC, played by hand (no test bots): client1 = host, client2..4 = guests, windowed side by side or 2x2 grid.
# Guests join by themselves (PT_JOIN, like real players) and keep retrying until the host listens.
# If client3/client4 do not exist yet under -Root, they are automatically hardlinked from client1 on first launch.
# Without -Fixture all stop at the main menu: load or start a game on the host yourself (the host mod listens by itself).
# Waits until all games are closed, then restores the host copy's saves; Ctrl+C does the same and closes the games.
param(
    [string]$Root = "C:\PacificTogetherTest",
    [string]$Fixture = "",
    [string]$FixturesDir = "",
    [ValidateRange(2, 4)][int]$Players = 2,
    [int]$Port = 7777,
    [int]$ResX = 0,
    [int]$ResY = 0
)
$ErrorActionPreference = "Stop"
# 2 players: side by side; 3-4 players: compact 2x2 grid so every window fits on the primary screen
Add-Type -AssemblyName System.Windows.Forms
$wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
if (-not $ResX) { $ResX = [int]($wa.Width / 2) - 16 }
if (-not $ResY) {
    $ResY = if ($Players -gt 2) { [int]($wa.Height / 2) - 36 } else { [int]($ResX * 9 / 16) }
}
$Repo = (Resolve-Path "$PSScriptRoot\..").Path
$BinRel = "PenDriverPro\Binaries\Win64"
$c1 = Join-Path $Root "client1"
$c2 = Join-Path $Root "client2"

# Auto-provision client3 / client4 via hardlinks from client1 + Binaries/UE4SS from client2 when -Players > 2
function Ensure-ExtraClient([int]$idx) {
    $cx = Join-Path $Root "client$idx"
    $bin = Join-Path $cx $BinRel
    if (Test-Path -LiteralPath (Join-Path $bin "PenDriverPro-Win64-Shipping.exe") -PathType Leaf) { return }
    if (-not (Test-Path $c1)) { throw "Missing $c1 — run setup-test.ps1 first." }
    Write-Host "Provisioning client$idx via NTFS hardlinks from client1 (minimal disk space)..."
    Get-ChildItem $c1 -Recurse -File | Where-Object {
        $_.FullName -notlike "$c1\$BinRel\*" -and $_.FullName -notlike "$c1\PenDriverPro\Saved\*"
    } | ForEach-Object {
        $target = $cx + $_.FullName.Substring($c1.Length)
        if (-not (Test-Path $target)) {
            New-Item -ItemType Directory -Force (Split-Path $target) | Out-Null
            New-Item -ItemType HardLink -Path $target -Target $_.FullName | Out-Null
        }
    }
    $srcBin = if (Test-Path (Join-Path $c2 $BinRel)) { Join-Path $c2 $BinRel } else { Join-Path $c1 $BinRel }
    robocopy $srcBin $bin /E /NFL /NDL /NJH /NP /R:1 /W:1 /XD "$srcBin\ue4ss\Mods\PacificTogether" "$srcBin\ue4ss\Mods\PacificTogetherNative" "$srcBin\ue4ss\Mods\PacificTogetherTest" /XF "UE4SS.log" | Out-Null
    if ($LASTEXITCODE -ge 8) { throw "robocopy Binaries for client$idx failed ($LASTEXITCODE)" }
    Set-Content -Path "$bin\steam_appid.txt" -Value "1458140" -Encoding ascii -NoNewline
    foreach ($m in @(@{n = "PacificTogether"; s = "$Repo\mod\PacificTogether"}, @{n = "PacificTogetherNative"; s = "$Repo\mod\PacificTogetherNative"}, @{n = "PacificTogetherTest"; s = "$Repo\test\PacificTogetherTest"})) {
        $link = "$bin\ue4ss\Mods\$($m.n)"
        if ((Test-Path $m.s) -and -not (Test-Path $link)) { New-Item -ItemType Junction -Path $link -Target $m.s | Out-Null }
    }
    Write-Host "Provisioned $cx"
}

$sides = @()
for ($i = 1; $i -le $Players; $i++) {
    if ($i -gt 2) { Ensure-ExtraClient $i }
    $sides += @{ Role = $(if ($i -eq 1) { "host" } else { "client$i" }); IsHost = ($i -eq 1); Index = ($i - 1); Dir = (Join-Path $Root "client$i") }
}
foreach ($s in $sides) {
    $s.Bin = Join-Path $s.Dir $BinRel
    $s.Log = Join-Path $s.Bin "ue4ss\UE4SS.log"
    foreach ($file in @('PacificTogether\enabled.txt', 'PacificTogether\Scripts\main.lua', 'PacificTogetherNative\enabled.txt', 'PacificTogetherNative\dlls\main.dll')) {
        $required = Join-Path "$($s.Bin)\ue4ss\Mods" $file
        if (-not (Test-Path -LiteralPath $required -PathType Leaf)) {
            throw "Missing mod file: $required. Check the mod junction targets: their source worktree may have been removed."
        }
    }
}
$running = @(Get-Process -Name "PenDriverPro-Win64-Shipping", "PenDriverPro" -ErrorAction SilentlyContinue | Where-Object { $_.Path -and $_.Path.StartsWith("$Root\", "OrdinalIgnoreCase") })
if ($running) { Write-Host "A game from $Root is already running (PID $($running.Id -join ', ')). Close it first."; exit 2 }

$saveDir = Join-Path $sides[0].Dir "PenDriverPro\Saved\SaveGames"
$procs = @()
try {
    # same save swap as run-test.ps1: a leftover .ptbak from a killed run is restored first
    if (Test-Path "$saveDir.ptbak") { Remove-Item $saveDir -Recurse -Force -ErrorAction SilentlyContinue; Rename-Item "$saveDir.ptbak" (Split-Path $saveDir -Leaf) }
    if ($Fixture) {
        if (-not $FixturesDir) { $FixturesDir = Join-Path $Repo "local\fixtures" }
        $fx = Join-Path $FixturesDir $Fixture
        if (-not (Get-ChildItem $fx -Filter *.sav -ErrorAction SilentlyContinue)) { throw "no fixture saves in $fx" }
        if (Test-Path $saveDir) { Rename-Item $saveDir "$(Split-Path $saveDir -Leaf).ptbak" }
        New-Item -ItemType Directory $saveDir | Out-Null
        Copy-Item "$fx\*.sav" $saveDir
        if (Test-Path "$fx\fixture.json") { $j = Get-Content "$fx\fixture.json" -Raw | ConvertFrom-Json; $env:PT_FIXTURE_SPEC = "$Fixture=$($j.slot):$($j.map)" }
        Write-Host "fixture $Fixture -> $saveDir (restored on exit)"
    }
    foreach ($s in $sides) {
        Remove-Item $s.Log -ErrorAction SilentlyContinue
        if ($procs) { Start-Sleep 6 }
        $host_ = $s.IsHost
        # no PT_SCENARIO = the test mod stays inert (main.lua returns at once)
        if ($host_ -and $Fixture) { $env:PT_SCENARIO = "repl"; $env:PT_ROLE = "host"; $env:PT_FIXTURE = $Fixture }
        $env:PT_JOIN = if ($host_) { "" } else { "127.0.0.1:$Port" }
        $previousLocalPlayers = $env:PT_LOCAL_PLAYERS
        try {
            $env:PT_LOCAL_PLAYERS = "$Players"
            $col = $s.Index % 2
            $row = [math]::Floor($s.Index / 2)
            $winX = $col * [int]($wa.Width / 2)
            $winY = $row * [int]($wa.Height / 2)
            $gameArgs = "-NotInstalled", "-windowed", "-ResX=$ResX", "-ResY=$ResY", "-WinX=$winX", "-WinY=$winY", "-log", "-port=$Port"
            $p = Start-Process (Join-Path $s.Bin "PenDriverPro-Win64-Shipping.exe") -ArgumentList $gameArgs -WorkingDirectory $s.Bin -PassThru
        } finally {
            $env:PT_LOCAL_PLAYERS = $previousLocalPlayers
            Remove-Item Env:PT_SCENARIO, Env:PT_ROLE, Env:PT_FIXTURE, Env:PT_JOIN -ErrorAction SilentlyContinue
        }
        $procs += $p
        Write-Host "started $($s.Role) PID $($p.Id)  log: $($s.Log)"
    }
    Write-Host "Playing ($Players players). Close all game windows (or Ctrl+C here) to finish."
    while ($procs | Where-Object { -not $_.HasExited }) { Start-Sleep 3 }
} finally {
    $procs | Where-Object { -not $_.HasExited } | Stop-Process -Force
    $procs | ForEach-Object { $_.WaitForExit(15000) | Out-Null }
    Remove-Item Env:PT_FIXTURE_SPEC -ErrorAction SilentlyContinue
    if ($Fixture) {
        if (Test-Path $saveDir) { Remove-Item $saveDir -Recurse -Force }
        if (Test-Path "$saveDir.ptbak") { Rename-Item "$saveDir.ptbak" (Split-Path $saveDir -Leaf) }
    }
    Write-Host "closed; host saves restored."
}
