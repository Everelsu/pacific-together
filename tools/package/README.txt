Pacific Together 0.9.7 - co-op for Pacific Drive
================================================

Play Pacific Drive with a friend: one drives, one rides shotgun, both scavenge.
Development tree: protocol 11. Both players need the same development build.
Early access: fully playable, still being polished. If something breaks mid-run, press F9 for the rescue menu.

Both players need this same mod version (0.9.7, protocol 11) and the supported Pacific Drive build, v1.15.0 (build 21896301), on Windows.

Features
- One car, two players: the host drives, the guest rides in the passenger seat and can start the engine or shift gears.
  Fuel, battery, damage, parts and storage are shared; both can repair, refuel and swap parts.
- Scavenge together: containers, pickups, abandoned cars and garage storage are shared; items keep their condition.
- The same Zone for both: storms, instability, gateways and most anomalies.
- One run, start to finish: junctions and the way back to the garage together. Missions, radio, research, upgrades and
  the journal are shared; the guest can use garage stations.
- See each other: a hooded body with a glowing face (different for host and guest), held tools, a name tag with health,
  and middle-mouse pings.
- Your own health and backpack: the guest takes their own damage and radiation; on death their items wait in a crate
  and they respawn at the car. The host keeps the guest's backpack for next time.
- Join through Steam invites or by IP address. The host owns the world and save; the guest's own saves are protected.

Install
1. Close the game. Extract PacificTogether-<version>.zip to a folder (right-click, Extract All) and open
   PacificTogether.exe inside it. Check the game folder it found. The Nexus Mods download has no PacificTogether.exe:
   use install.cmd instead (see "Command line" below).
2. Click Install. When it finishes, start Pacific Drive through Steam.
   Windows may warn about an unknown publisher: More info, Run anyway.

Play with a friend
- The host opens Multiplayer below Play, sets the player limit and visibility, then chooses Create lobby and selects a save.
- The guest opens Multiplayer, enters a nickname and selects the host under Local games or enters the host's IP address.
- To use Steam, both players launch through Steam and the host leaves Steam enabled in the lobby settings. The guest accepts
  the host's invite or picks Join game in the Steam friends list.
Run install.cmd from the extracted folder to install without the launcher. Then start Pacific Drive and open Multiplayer.

Controls
- E on the passenger door: get in (guest). X: get out.
- E on the key, the shifter or the radio from the passenger seat: engine on/off, P/D, radio on/off.
- H while looking at your friend up close: patch them up (40% health, once every 3 minutes each).
- F9 menu, item 5: performance mode on/off (for a CPU-limited PC: the car mirror and rain cameras redraw 10 times a second instead of every frame, shorter view and shadow distance, thinner foliage, no volumetric fog; the resolution stays; remembered).
- F9 menu, item 6: performance check (10 s): FPS as set and at half resolution, so you know whether the GPU or the CPU limits; the result is on screen and in the log.
- Middle mouse (or G): ping a spot for your friend.
- F9: rescue menu (teleport to your friend, resync, unstick controls, complete a stuck story task).
- End or F8: unstick the guest's controls. Host Esc pauses both games.

Known issues
- Only the host drives and plans the route. Detailing and quirk hints are host-only; the Chrono Dilator is off in co-op.
- An anchor picked up by the guest can sometimes be deposited twice.
- A few anomalies are not visible to the guest; weather or time of day can differ between the players.
- Tutorial steps done by the guest alone do not count for the host. Mixed DLC between players is untested.

When something breaks
Attach UE4SS.log from both PCs and describe what you were doing at https://github.com/ikeepcalm/pacific-together/issues.
The log is in PenDriverPro\Binaries\Win64\ue4ss. More help is in GUIDE.md. Release notes are in CHANGELOG.md.

Uninstall
Close Pacific Drive and click Uninstall in the installer, or run install.cmd -Uninstall.
This removes Pacific Together's mod folders and both paks. Saves, shared UE4SS files and other mods are kept.
Every first install of a build backs up your saves to Documents\PacificDrive-saves-backup-<date>.zip; to restore, close
the game and extract it over %LOCALAPPDATA%\PenDriverPro\.

Support the mod: https://www.patreon.com/cw/ikeepcalm
Built on UE4SS. A fan project, not affiliated with Ironwood Studios. Contains no game files.
