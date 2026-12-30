# Playtester Guide

Release **0.9.8.5**, network protocol **14**. All players need the same mod build and *Pacific Drive*
**v1.15.0** (Steam, Windows). The host owns the world and saves.

## Install and Connect

Close the game, extract `PacificTogether-<version>.zip`, and run `PacificTogether.exe` (or run
`install.cmd` for a headless install). Verify the game folder and click **Install**, then launch
*Pacific Drive* through Steam.

In the game, open **Multiplayer** below **Play**. Enter a nickname, set the player limit (2–4) and
visibility, then choose **Create lobby** and pick a save.

- **Steam (recommended):** Launch both copies through Steam with **Steam** enabled in lobby settings.
  Guests accept the Steam invite or use **Join game** in Steam Friends.
- **LAN or Direct IP:** Guests select the host under **Local games** (UDP 37779) or enter the host's
  IPv4 address (default game port: UDP 7777). Allow the game through Windows Firewall.

> **Nexus Mods / Vortex package:** The clean Nexus zip excludes executables, scripts, and bundled
> UE4SS proxy DLLs. Install UE4SS separately, then drop the zip into Vortex or extract `PenDriverPro`
> into your game root folder.

## Custom Music

Select custom music on the host as usual: the current MP3, WAV, or OGG file is shared automatically
with guests. Identical local files are reused; different files with the same name stay separate
(cache limit: 256 MB / 64 songs, max 64 MB per file). Playback position adjusts automatically for
network latency.

## Controls

- **E** on the driver or passenger door: enter / exit either seat (both host and guest can drive).
- **E** on the ignition key, shifter, dome light, wipers, headlights, or radio: operate car controls
  from the driver or passenger seat.
- **Mouse4 / Mouse5**: Smart Ping — outlines items, containers, or stations in color with their
  localized name, or marks a world location.
- **H** *(looking at a teammate up close)*: patch them up (+40% HP, 3 min cooldown).
- **New game (Prologue):** press **E** to vote to skip the opening credits together.
- **End** or **F8**: reset stuck guest controls (exits the car if seated).
- **F9**: Rescue & session menu:
  - Teleport to teammate, resync with host, reset controls, complete a stuck story task,
    toggle performance mode, run a 10 s performance check, or manage the lobby.
- **Host Esc** pauses for all players; **Guest Esc** opens only the guest's menu.

## Report a Problem

Open an issue at <https://github.com/Everelsu/pacific-together/issues> with roles, mod version,
steps to reproduce, and logs from **both** PCs. Use **Collect logs** in `PacificTogether.exe` to
pack everything into a single zip on your Desktop:

- Main log: `PenDriverPro\Binaries\Win64\ue4ss\UE4SS.log` (per-run copies: `Mods\PacificTogether\run-NN.log`).
- Crash marker: `%LOCALAPPDATA%\PenDriverPro\Saved\Crashes\<crash folder>\PacificTogether-crash.txt`.

## Backups and Uninstall

The first install of each new build backs up your saves to `Documents\PacificDrive-saves-backup-<date>.zip`.
To restore, close the game and extract it over `%LOCALAPPDATA%\PenDriverPro\`.
**Uninstall** (via `PacificTogether.exe` or `install.cmd -Uninstall`) removes only Pacific Together
(`Mods\PacificTogether`, `Mods\PacificTogetherNative`, and `PacificTogether.pak` plus older `.pak` files) — your saves, UE4SS, and other mods are left untouched.
