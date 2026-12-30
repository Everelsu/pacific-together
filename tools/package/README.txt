Pacific Together 0.9.8.5 - co-op for Pacific Drive
==================================================

2-4 player co-op for Pacific Drive: share the station wagon, swap the driver's seat,
scavenge the Olympic Exclusion Zone together, and play the full campaign from the Prologue
to the Deep Zone.

Release 0.9.8.5 (network protocol 14).
All players need the same mod version (0.9.8.5) and Pacific Drive v1.15.0 (Steam, Windows).
If something breaks mid-run, press F9 for the rescue & session menu.

Features
- One car, 2-4 players: both host and guest can drive with smooth local vehicle physics,
  boost/abilities, native camera, wipers, headlights, dome light, ignition, shifter, horn
  and radio. Fuel, battery, damage, parts, quirks, paint/decals and storage are shared.
- Simultaneous looting: open and edit any container, trunk, rack, wall mount, pneumatic tube
  or fallen Remnant Tombstone at the same time with built-in anti-dupe protection. Full DLC
  item and cosmetic support.
- Garage stations & live 3D animations: Battery Charger, Matter Regenerator, Matter
  Deconstructor (including throwing parts into the T2 hoop), Fabrication Station, Fax Machine,
  Z.E.T.I. / Route Tuner, Transfer Tube & InOutBox, Garage Breaker Switch, Cosmetic Printer,
  Detailing Station, Wall Mounts and World Friendly Dumpsters.
- Live 3D tools & crafting: Scrapper, Thermal Vacuum, Impact Hammer, Blowtorch, Prybar,
  Flashlights/BioLantern, Spray Paint & Decals (matching paint color), Gas Pump nozzles with
  stretching hoses, plus 3D crafting bench audio and sparks.
- Shared Zone, story & progression: Prologue (including intro car radio and skip vote),
  Outer/Mid/Deep Zone story mechanisms, Route Planner (shared reveals, scanning, rerolling
  and monitor hover without stealing cameras), bidirectional LogBook, weather, storms,
  anomalies, radiation, and synced radio with automatic custom music sharing.
- Teammates & QoL: custom hooded survivor models, head/aim look, name tags, health bars,
  downed/revive, close-up patching (H), colored smart pings (Mouse4/Mouse5), isolated guest
  saves, and native Multiplayer menu (Steam invites, LAN discovery, or direct IPv4).

Install / Update
1. Close Pacific Drive. Extract PacificTogether-<version>.zip to a folder and run
   PacificTogether.exe (or run install.cmd without the GUI; for the Nexus archive without
   PacificTogether.exe, follow README-NEXUS.txt inside it).
2. Verify the game folder and click Install. The installer automatically backs up your saves
   on first install of a new build, updates the mod cleanly, installs PacificTogether.pak into
   ~mods, and removes older .pak files.
   Windows may warn about an unknown publisher: click More info -> Run anyway.
3. Launch Pacific Drive through Steam and open Multiplayer below Play.

Play with a friend
- Steam (easiest, no port forwarding): Host opens Multiplayer -> Create lobby with Steam
  enabled and loads a save. Guests accept the Steam invite or use Steam Friends -> Join game.
- LAN / Direct IP: Host creates a lobby (forward UDP 7777 for internet play without a VPN;
  LAN discovery uses UDP 37779). Guests pick the host under Local games or enter the host's IP.

Controls
- E on car door: enter / exit the driver, passenger, or rear seats (open rear door first).
- E on key, shifter, dome light, wipers, headlights, radio: operate car controls from seat.
- Mouse4 / Mouse5: smart ping (outlines interactables in color with name, or marks a spot).
- H (looking at teammate up close): patch up teammate (+40% HP, 3 min cooldown).
- F9: rescue & session menu (teleport, resync, unstick controls, complete stuck story task,
  performance mode/check, lobby management).
- End or F8: unstick guest controls (exits car if seated).
- Esc (host): pauses the game for all players.

Known limitations
- Chrono Dilator is disabled in co-op.
- Mixed DLC between host and guest in DLC-only zones has not been fully verified (the host
  sees a warning on join if installed Steam DLCs differ).
- Shopping List / Pinned Recipes remain local per player.

Reporting bugs
Open an issue at https://github.com/Everelsu/pacific-together/issues and attach the logs
created via "Collect logs" in PacificTogether.exe from BOTH PCs.
More details: GUIDE.md and CHANGELOG.md.

Uninstall
Close Pacific Drive and click Uninstall in PacificTogether.exe (or run install.cmd -Uninstall).
This removes only Pacific Together's mod folders and PacificTogether.pak (plus older .pak files).
Saves, UE4SS and other mods are kept intact. Save backups are in Documents\PacificDrive-saves-backup-<date>.zip.

Credits
Built on RE-UE4SS. PacificTogether.pak contains modified Pacific Drive assets.
Unofficial fan project, not affiliated with Ironwood Studios.
