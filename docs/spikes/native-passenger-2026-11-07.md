# Native passenger camera and transitions, 2026-11-07

## Observed game behavior

The shipped PDP_MainCharacter, BP_PlayerCarNew, BP_CarPart_Door_Base and BP_CarManager Blueprints were inspected under `local/passenger-research/`. The supported isolated executable matches SHA-256 `568bb63476c6de5fc2b1878572a655dd631dd25bb44fe304e3d96a51f6b98f7e`.

- The native driver changes the view target to the car's FirstPersonCamera. The car applies vertical spring-arm displacement and rotational lag; retaining the character pawn is normal.
- EnterCarTimeline and ExitCarTimeline contain the native movement curves and camera/door notification times. Their original callbacks also operate global driver/controller state, so invoking the full driver flow for a passenger is unsafe.
- A guest door's OnConstraintBroken_Event_0 calls BreakEvent and PopOffPartFromCar. This creates a real local item while the host retains its installed door. The dropped-item synchronization then adopts the extra item on the host.

## Implementation

The passenger uses the existing car camera, mirrored to the right seat, with local free look fed into the native camera pipeline. The walking camera remains on its original socket. Leaving restores the character view target. No additional camera actor or synthetic acceleration spring is created.

Transitions sample the shipped timeline tracks without firing global callbacks. Native notification times control the view blend and door closure. The native safe-exit trace rig is temporarily mirrored and restored after the synchronous call, including errors. Inverted/safety exits use a fade. The existing interior exit handle is mirrored; native interact bindings work for keyboard and controller.

The host owns door breakage. Guest replica hinge callbacks cannot create loose parts. Native part transfer is denied before item creation during initial synchronization, transitions and seating. Outside removal and installation remain enabled. Actor/controller leases cancel stale transitions. Client character refresh retains the native-driver-entry mute between car ticks.

Protocol remains 7. The additional exit-start notice is negotiated through the optional `native-passenger` capability; the existing final exit payload is unchanged.

## Evidence

All paths below are under `local/test-results/`. No real install or saves were changed.

| Check | Result | Evidence directory |
| --- | --- | --- |
| Rendered native passenger, 150 ms lag / 2% loss | 69/69 | `20261107-220153-vehicle-proxy-tunnel-passengernative` |
| Native door interaction and walking after exit | 32/32 | `20261107-220455-vehicle-proxy-carexit` |
| Rendered zone driving, 150 ms lag / 2% loss | 49/49 | `20261107-214837-vehicle-proxy-tunnel-carsync` |
| Hinge protection disabled | Expected 3 hinge-item failures; actual duplicate drops adopted as W14–W16 | `20261107-214153-vehicle-proxy-passengernative-localdoorbreak` |
| Native transfer guard disabled | Expected entry-transfer failures, followed by conservation failures | `20261107-215606-vehicle-proxy-passengernative-noswapguard` |

The passenger test repeats entry/exit at 0, 35 and 115 degrees roll, injects the native hinge-break event, checks installed-item conservation on both peers, and removes/reinstalls one door outside. Controlled vertical motion produced 20 uu of native camera travel on both host and guest, with zero measured range difference. Ordinary zone driving produced 1.36 uu of native camera movement. Both tests enter the host through native driver interaction rather than forcing possession.

Unit checks cover native timeline/property mapping, callback-free sampling, native entry interpolation, mirrored trace restoration on success/error, entry readiness and persistent passenger isolation. The transfer-guard mutation also causes downstream scenario errors after it removes the expected door; it is a negative control, not a clean positive run.

Integration smoke checks on the final source:

| Scenario | Result | Evidence directory |
| --- | --- | --- |
| session | 40/40 | `20261107-221800-vehicle-proxy-session` |
| travel | 23/23 | `20261107-222011-vehicle-proxy-travel` |
| body | 20/20 | `20261107-222243-vehicle-proxy-body` |
| sessionrejoin | 36/36 | `20261107-222515-vehicle-proxy-sessionrejoin` |
| zonejoin | 14/14 | `20261107-222751-vehicle-proxy-zonejoin` |
| safety | 30/30 | `20261107-223300-vehicle-proxy-safety` |

## Limits

These checks use two isolated processes. The complete release suite, a two-account Internet playtest and every collision/camera-shake effect were not checked. Death during a transition has lease guards but no dedicated live regression here. No installer was rebuilt.
