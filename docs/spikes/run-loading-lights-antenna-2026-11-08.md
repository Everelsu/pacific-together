# Run loading, carried lights and antenna — 2026-11-08

## Scope

Keep the two players behind loading screens until the guest's initial world state is ready; synchronize burning flares and the crude flashlight in hands and on the ground; keep the guest's antenna on the car.

Protocol remains 7. New item light state and antenna motion are negotiated as `item-light` and `antenna-motion`; older peers do not receive the new item suffix or antenna stream.

## Observations

- Owner report: the host can already play while the guest still waits behind loading; the partner's flare/crude flashlight consumes durability without visible fire/light; antenna physics drifts away from the car.
- Existing transition code released the host after 60 seconds regardless of baseline completion and could miss readiness arriving before the host's level-ready callback. A deferred guest task could reopen a screen after `go`.
- The initial visual baseline used the same conservative budgets as normal gameplay: 4 ms scan, 8 ms apply, one 2500-byte batch per 500 ms.
- Cooked Blueprint inspection and isolated-game reflection identify `IP_ToggleableLight.LightOn` as the item state. Flare hands use `Is Lit`, rather than `IsOn`. Native flare/flashlight components provide the lights, flame material and Niagara effects.
- Antenna uses `AntenaeDummyActor`, `PhysicsConstraint_Antenae` with bone `Chassis`, and `UpdateAntennaPhysics` to deform the visible material. It was missing from the existing key/bobblehead/ornament motion stream.
- Driving exposed an existing car health callback error, also present in the previous rendered carsync logs: the shared hook discarded its native arguments. Forwarding them fixes the nil `self` without changing the health logic.

## Changes and derived behavior

- Transition readiness is polled while the host holds the screen; the existing clock barrier and `g.trans=go` release both players. A load generation prevents stale deferred tasks from reopening the guest screen. A 150-second timeout warns and releases rather than trapping a disconnected player indefinitely.
- Initial visual scan/apply budgets are 8/16 ms, with up to four batches each 250 ms through the existing reliable flow window. Normal gameplay retains the previous budgets.
- Item specs carry boolean `:l0/:l1`. Native light state and effects are refreshed on ground copies. Remote ground copies do not independently consume durability or run flare gameplay ticks. Own held tools retain their normal ticking.
- Remote hand mirrors use the game's visual components and beam settings; their effects are destroyed with the existing mirror actor. No duplicate gameplay item is spawned. Flare pivots and colors come from the game's templates/defaults.
- Antenna reuses the host-timed cosmetic stream. Guest physics is disabled once host samples are available, and the material offset is refreshed after applying the dummy pose.

## Validation

Both test executables match the supported SHA-256 `568bb63476c6de5fc2b1878572a655dd631dd25bb44fe304e3d96a51f6b98f7e`. All games and save changes use isolated `D:/PTLanes/a` and `D:/PTLanes/sync-fixes` copies.

- Offline checks: transition ordering, timeout/disconnect and stale tasks; initial vs runtime visual throughput; item light state, own-hand ticking and remote isolation; negotiated item wire format and invalid/duplicate fields; car motion and native callback arguments.
- `20261108-205135-sync-fixes-tunnel-transition`: **36/36**, 150 ms / 2% loss. Host baseline precedes release; OS-monotonic screen-release skew **0.248 s**. The host held for 34.4 seconds while the guest finished its world.
- `20261108-205943-a-lightsync`: **78/78**, rendered, both directions. Flare and crude flashlight unlit/lit hand mirrors, native burning effects and beam settings, lit drops and host-authoritative burnout all pass with no errors or crash. Its long startup overlapped an aborted parallel run; subsequent validation uses one pair at a time.
- `20261108-210229-sync-fixes-carsync`: **40/40**, rendered, `PT_VARIANT=antenna`. Requires an equipped antenna and verifies host/guest sway, a bounded offset, no independent guest antenna simulation while driving, passenger camera and settled car pose.
- `20261108-210439-sync-fixes-carsync-noantennamotion`: expected failure, **38/40**. Both `cosmetics_remain_on_car` and `guest_antenna_follows_host_physics` fail; guest maximum antenna offset is **967.564 uu**, against host **105.062 uu**. Other checks pass, with no error or crash.
- `20261108-210749-sync-fixes-lightsync-noitemlight`: expected failure, **28/31**. The remote hand burning-effect and lit-drop checks fail, and the owner does not receive a successful drop observation. No error or crash. This control uses one flare direction; the positive scenario covers both tools and both directions.
- `20261108-213027-sync-fixes-transition-notransition`: expected failure, **24/30**. Host hold, baseline-before-release, coordinated release and the guest screen assertions fail when transition synchronization is disabled. No error or crash.
- Rendered inspection of the guest's burning ground flare: `D:/PTLanes/a/client2/PenDriverPro/Saved/Screenshots/WindowsNoEditor/HighresScreenshot00058.png`; red illumination and sparks are visible.

Earlier attempts are retained under `local/test-results`: an unsuitable full carsync fixture lacked a fuel component; the new light scenario initially returned message strings where the harness requires boolean `true`, then retained a pooled drop reference; Niagara activity checks were unsuitable under `-nullrhi`. These are not successful gameplay runs. A later visual-color call crashed because Niagara `SetVariableLinearColor` requires an `FName`; live function reflection identified the signature and the calls now use `FName`.

The first safety smoke run was stopped after its test helper refused to initiate a connection: the menu reported `net=client` while its actual `World.NetDriver` was invalid. The shared test `join` retry now requires a live driver/server connection before treating that state as an existing connection. `tools/test-join-retry.lua` covers the stale menu, retry interval and preservation of a live connection. Its game logs also show the guest's temporary own game took port 7833, moving the real host to 7834; safety now disables guest autolisten before that temporary own game, as the existing `guestsave` scenario already does. The safety scenario is rerun after these harness fixes; shipping connection logic is unchanged.

Integration smoke results:

| Scenario | Result | Result folder under `local/test-results` |
|---|---|---|
| session | 40/40 | `20261108-211118-sync-fixes-session` |
| travel | 23/23 | `20261108-211341-sync-fixes-travel` |
| body | 20/20 | `20261108-211651-sync-fixes-body` |
| sessionrejoin | 36/36 | `20261108-211954-sync-fixes-sessionrejoin` |
| zonejoin | 14/14 | `20261108-212236-sync-fixes-zonejoin` |
| safety | 30/30 | `20261108-213804-sync-fixes-safety` |

All six integration smoke scenarios pass: **163/163**. Safety confirms the guest's save data remains unchanged after the writer attempts; the runner separately reports and tolerates `GameUserSettings.ini` being rewritten. The positive focused scenarios total **154/154**. All three disabled-feature controls fail their intended assertions without crashes. Final offline checks and Lua syntax checks pass. No installer, release package or remote changes were made.

## Limits

Screen timing checks prove widget state, not rendered frame-perfect presentation. The timeout path deliberately sacrifices synchronization to avoid an indefinite screen. Two-account Steam, Internet play, a full release suite and long-session coverage remain outside this focused validation.

## Local build follow-up

At the owner's request the current working tree was packaged as `dist/PacificTogether-0.9.0-local-20261108-3c1bb828d9c6.exe` (16,401,408 bytes, protocol 7). Native DLL was rebuilt with matching 0.9.0 runtime/UE4SS metadata. The original clean-tree release guard is retained; a private build-script copy gives this uncommitted build a content fingerprint and embeds `BUILD-INFO.json` with source revision and individual file hashes. No source commits or remote publication were made.

The package includes the common repository `LICENSE`. Package validation found the launcher's extraction check treated ZIP directory entries ending in Windows `\` as missing files; both directory separators are now recognized. This failure was reproduced by the existing embedded-package test before the fix.

- `20261108-224624-a-boot`: **11/11**, newly rebuilt DLL loads in both isolated games.
- `tools/test-launcher-package.ps1`: all checks pass, including partial/deleted/truncated cache repair, full extraction, selected-copy launch, isolated installation and same-version repair. Test output root: `local/launcher-package-c807ac725c9046c5beb5625c09d1e55e`.
- Source Lua files and native DLL match their packaged copies byte-for-byte; licenses and build manifest are present; no test bot or game executable is bundled.
- SHA-256: `64b7d2340859e76cfd07731e731217fbc3a5361e7c48ac5c0092152dfa43f722`.

### Superseding build after provenance review

The motion helpers were compared with the saved architectural example: their buffers, time calculation and wheel-phase handling are independently implemented. Incorrect third-party ownership labels and separate-notice references were removed; the repository license retains the project's original copyright. Research documents distinguish architectural examples from copied code.

Current installer: `dist/PacificTogether-0.9.0-local-20261108-14dd8e63d760.exe`. The previous installer is archived under `local/superseded-build-3c1bb828d9c6`. Package contents were searched for the removed filenames and attribution; none remain. Embedded-package installation/repair checks pass again (`local/launcher-package-fe0fcbe95f2d4aa19234e5af84a5c79a`). Game logic is unchanged; no repeated game run was needed for this comment/documentation/packaging change.

Current SHA-256: `c687e7cbbed91ace50294cc76edcff8253bba3a15969cc9c5f25b5ee9330b534`.
