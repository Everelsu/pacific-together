# Car reset effects and junction route map

The work starts from `543b28f` and the local teleport and route-map changes. The tested executable matches the pinned v1.15.0 hash. The two isolated copies are under `D:/PacificTogetherTest`; the zone fixture is `local/sync-fixtures/zone`.

## Observed

- The draft used the shared-message registration function to send updates. It also tried to parse the player prefix in the callback, even though the shared-message dispatcher already passes the sender separately.
- Route opening used the transition channel, which bypasses the progression queue. A first live trial also received the request during guest loading and dropped it.
- Runtime reflection showed route and leg whiteboards are present, `HasTombstone` is a function, `DestinationRoute` belongs to the leg and points to a route profile, and `BaseLegState:ApplyModifier` requires a modifier plus a force boolean.
- In the live probe the reset director's `Start` hooked the actual destination Blueprint, and both origin and destination actors appeared on the partner. `Stop` also called the destination's closing effect. That callback alone cannot identify a successful reset.

## Changes

- Use the existing shared-message event path for windup movement and completion. Both players receive visual-only origin and destination mirrors. The director's success event selects the successful ending. Cancellation and stale updates clean up the mirror. Car position still follows the existing driver authority path.
- Apply the host's route data before opening the guest's read-only map. An open received during loading waits for the screen to clear. Close and map travel clear pending opens. Use verified route fields and the native modifier signature.
- Both additions are negotiated. The working tree's protocol 10 and legacy map-open path remain in use.

## Evidence

- `20261201-004022-PacificTogetherTest-tunnel-routemap`: 27/27 at 150 ms lag and 2% loss. The host changed the current leg's anchor requirement. The guest already had the value 37 when its menu first opened, and its menu closed with the host's.
- `20261201-004234-PacificTogetherTest-tunnel-carteleport`: 29/29 at 150 ms lag and 2% loss. The guest received the host's origin and destination effects and saw cancellation. The host received the guest's windup and the successful completion event. The bot invokes the reset director and its success callback directly. A manual check of the rendered effect and normal input remains open.
- `20261201-004416-PacificTogetherTest-tunnel-routemap-noroutestate`: the legacy menu still opened and closed, but `client_has_host_route_state_at_open` failed with extended route state disabled.
- `20261201-004834-PacificTogetherTest-tunnel-carteleport-nocarteleport`: with effect sync disabled, both windup assertions and the guest's direct effect assertion failed. The runner collected the failures at its time limit and reported no crash.
- Lua syntax and `git diff --check` pass. The early loading trial was aborted after the host failed to observe the open; its archive is `20261201-003855-PacificTogetherTest-tunnel-routemap`.
