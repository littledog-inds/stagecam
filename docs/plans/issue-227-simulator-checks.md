# Simulator checks for camera controls (#227)

## Goal

Check wake reply order and alert access on busy simulators. The first
[CI run for #223](https://github.com/littledog-inds/stagecam/actions/runs/53197657021/attempts/1)
observed zero buffered replies and a Pocket 3 badge that existed but was not hittable.

## Decisions and acceptance criteria

- In `DJIPocket4ProWakeTests.swift`, have the simulated router acknowledge the
  early frames after it handles them. A main queue callback does not establish
  that an asynchronous stream consumer ran first.
- Keep the zero-write, buffered count, exact drain order and post-pairing assertions.
- Check the iPhone alert badge in the simulator. Keep the touch target, visibility
  and overlap assertions. Do not change camera behavior.

## UI evidence

The iPhone screenshot before the scroll shows only the Pocket 4 Pro card between
the critical banners and the fixed transport. The Pocket 3 badge passed the
existence check. The screenshot cannot prove where the drag ended.
The previous helper dragged upward by 36% of the screen on every attempt.
Once it moved past a card it could not return. In `StageCamUITestSupport.swift`,
move by 25% at low speed, hold before release and reverse if the target
is above the center of the drag. Keep the eight-drag limit and every assertion.

## Out of scope

No changes to production Bluetooth, thermal policy, alert rendering or camera commands.
No physical camera result follows from these tests.

## Review

Claude reviewed the staged changes and flagged the shorter total scroll distance.
A source search found one caller, the alert test. It checks consecutive camera
headers. Each drag starts from the position reached for the previous header.
The eight-drag limit applies to each badge separately.

Xcode 27.3 (27C47) built both the simulator and unsigned device targets.
All 11 wake tests passed on macOS. The ordering test passed 20 more runs.
The iPhone 18 Pro simulator passed the alert test before and after the change.
The original CI failure did not reproduce locally. The new helper can correct
an overshoot, but the original screenshot does not establish its cause.
