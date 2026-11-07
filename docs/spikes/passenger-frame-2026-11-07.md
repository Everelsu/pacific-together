# Passenger frame and zone motion, 2026-11-07

The camera and transition implementation below is superseded by [native passenger reuse](native-passenger-2026-11-07.md). Zero cabin displacement proved rigid alignment, not native camera inertia. Native driver entry can retain the character pawn while changing the view target to the car; it does not always possess the car.

## Observed causes

- `seat` and `seatMe` discarded pitch and roll before a keep-world attachment. Native attachment updates could subsequently restore a walking rotation; the old seat guard checked position only.
- The passenger camera used world-space control rotation and carried yaw only. Its walking spring arm also continued to move the camera inside the cabin. Early rendered drive checks measured 99–142 uu of cabin displacement.
- The motion receiver retained only the newest snapshot before the render tick, discarding intermediate samples received in a burst. Changing interpolation delay directly moved the sampling clock backwards.
- Player characters did not explicitly remain always relevant after the host possessed the car. This was a possible cause of the reported disappearance, not a reproduced disappearance in this session.

## Implementation

The shipped PDP_MainCharacter Blueprint was inspected with the local pak reader and Kismet disassembler. Its driver entry uses ALS mode 5, car-local camera presentation, global player-controller/view-target operations and car possession. The passenger reuses the native animation mode and existing first-person camera, without invoking those global possession operations.

While seated, the existing camera is attached to the car and look input is interpreted in the cabin frame. Exit restores its original parent, socket, relative transform and control-rotation setting. The body keeps a zero rotation relative to the car on both host and guest. Entry and exit retain the predicted passenger route through the right door's native entry point and the existing safe-exit traces; this is not a duplicated driver Blueprint.

Car rotation uses quaternion interpolation. A bounded queue retains incoming motion samples, and a monotonic presentation clock adjusts its rate as the jitter buffer changes. Player characters on the listening host are made always relevant. Protocol and payloads are unchanged.

An entry requested during the initial baseline now waits for readiness before sending or predicting the action. It cancels on travel, pawn replacement, moving away or expiry. Negotiated peers require the host's seat confirmation; a locally predicted attachment is not treated as that confirmation.

## Evidence

Supported executable SHA-256 verified on the isolated test copy:
`568bb63476c6de5fc2b1878572a655dd631dd25bb44fe304e3d96a51f6b98f7e`.
No real install or saves were changed.

- `local/music-tests/lua.exe tools/test-car-motion.lua`: burst retention, ordered sample times, stale/invalid rejection and travel reset passed.
- `local/music-tests/lua.exe tools/test-passenger-entry.lua`: entry deferral, duplicate suppression and stale/distant/expired/travel cancellation passed.
- `passengerroll -Fixture zone -FixturesDir local/sync-fixtures -Headless -Tunnel "udp lag=150 loss=2"`: **37/37**, results `local/test-results/20261107-173519-vehicle-proxy-tunnel-passengerroll`. Four roll/pitch poses, local look, body orientation, visible remote body and camera restoration passed. The driver was possessed by the test helper; this does not prove the native driver's entry interaction.
- `passengerroll -Fixture garage -Headless -Mutate nocarlook`: expected failure of all four `camera_and_body_follow_roll_*` checks; no crash or mod errors. Results `local/test-results/20261107-173959-vehicle-proxy-passengerroll-nocarlook`.
- Rendered `PT_VARIANT=motion carsync -Fixture zone -FixturesDir local/sync-fixtures -Tunnel "udp lag=150 loss=2"`: **49/49**, results `local/test-results/20261107-175641-vehicle-proxy-tunnel-carsync`. Actual driving: 408 sampled frames, 8043 uu travelled, zero stalls, maximum step 61.5 uu, tilt difference p95 3.3 degrees. Cabin camera displacement rounded to 0.0 uu; view/camera mismatch p95 0.00 uu across 322 moving frames. Tunnel-carried and lag checks passed on both sides.
- `carexit -Fixture garage -Headless`: **32/32**, results `local/test-results/20261107-181341-vehicle-proxy-carexit`. The passenger uses the door interaction, waits for the baseline, exits on the passenger side, walks on both peers and restores walking animation and the camera's original parent. Before entry deferral, the same scenario exposed an unconfirmed predicted seat and failed walking afterwards (`20261107-180408-vehicle-proxy-carexit`).

The scenarios wait for the shipping baseline before attempting input. The zone fixture has an ignition key but no hanging ornament or bobblehead; cosmetic assertions require the parts installed on the host rather than assuming the garage fixture's equipment.

## Limits

These are isolated two-process checks, including one rendered drive, not a two-account Internet/Steam playtest or a full run. The complete configured regression suite and release gates were not run. The reported intermittent disappearance was not reproduced; always-relevant characters address distance culling, not every possible visibility failure.
