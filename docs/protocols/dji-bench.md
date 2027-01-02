# DJI and iPad bench checks

[Issue #107](https://github.com/littledog-inds/stagecam/issues/107) has six open checks. Only warm station reuse passed on the [December 24 bench](../project-notes.md). These steps record no new hardware results.

## Before each check

1. Use a test kit away from a live shoot. Record the build, iPad model, OS, camera model, firmware and UTC time.
2. Check that every camera is idle and reports stopped before settings or network changes. Use expendable test clips.
3. For station traffic, enable **Preferences > Diagnostics > Protocol Inspector (Live Wire)** before the action. Pause Live Wire promptly. Its buffer holds 400 frames.
4. Record the expected and observed results for each device. Review exports for private data before sharing. Omit credentials, coordinates and device identifiers.

Stop the check if telemetry becomes unknown, recording starts unexpectedly or the link fails. Leave recording untouched. Mark missing evidence as pending. Never send raw commands from this guide.

## 1. Action 6 Voice Control (#88)

1. Connect the stopped Action 6 (`0x0018`) to `SHOW`. Enable Voice Control on the camera.
2. Open **Preferences > Pre-Show Checklist & LTC Chirp**. Tap **Check**, then disable Voice Control on that camera.
3. Check `02/8E` PID `000A` SET value `00`, a single-byte `00` acknowledgment and GET value `00`. Check Off on the camera.

## 2. Pocket 4 Pro wake (#90)

1. Start with the Pocket 4 Pro (`0x0022`) folded and asleep. Leave space for the gimbal. Use Bluetooth station setup.
2. Check that the camera wakes and raises the gimbal. Match the `session.log` wake sequence to a Bluetooth capture.
3. Check `00/2B` request flags `40` and reply flags `C0`, receiver `F0`, matching sequence and payload `04 00`.
4. Repeat Bluetooth setup with Action 6. Check the full trace for zero outgoing `00/2B` replies.

Live Wire on the station link does not cover Bluetooth setup. A warm LAN reconnect skips this test. A log line alone cannot prove delivery.

## 3. Wall clock and highlight (#91)

**Blocked in the app.** StageCamKit provides the clock service, mirror coordinator and readback client. The app has no calls to these services or Bluetooth mirror target. Local cues and timecode jam do not test them.

After reviewed integration, collect both results on an isolated bench.

- With confirmed stops, check Action 6 `00/6A` and Pocket 3 `00/4A` to `04` then `28`. Check each camera clock and `00/4B` against the host within five seconds.
- Check zero mirror transmissions while stopped. During a confirmed Action 6 test recording, check R SDK `00/11` payload `02 01 00 00` and the in-camera highlight. After the operator stops the test take, wait for confirmed stopped. Check `02/FF` for that clip and compare the millisecond timestamp.

## 4. Activity Log (#96, updated by #122 and #123)

[Operator feedback](https://github.com/littledog-inds/stagecam/issues/122) supersedes the warning-pin requirement in #107. Only critical alerts pin.

1. Test **Preferences > Main-Screen Notification Lifespan** at Off, 3s, 5s, 10s and Stay on Controls and Woodstock.
2. Trigger an info notice with a successful Connect All on Controls or a pane swap in Woodstock. Keep the Woodstock controls visible. They can hide after five seconds independently of the notice.
3. Check that Off logs only. Time each timed notice. For Stay, check persistence until dismissal or replacement.
4. Tap a visible notice. Check that Activity Log opens and scrolls. Check video and Start All / Stop All remain clear.
5. Check that a partial Connect All warning updates the unread badge and log. Check a critical alert stays pinned until acknowledged or resolved. Use safe test events only.

## 5. Direct Camera Wi-Fi (#94)

iOS lists only networks that StageCam configured. It cannot show StageCam every profile saved in Settings. Use manual join for known saved networks. Check Settings before and after each run. Record any state you cannot observe as pending.

1. For each of Action 6 and Pocket 3, open **Wi-Fi > Direct Camera Wi-Fi (SoftAP)**. Use **One-Tap BLE Auto-Join** on a fresh camera network.
2. Copy a known `.LRF` and `.MP4`. Check both files against the originals. Disconnect and check that only the new temporary configuration left the iPad.
3. Join the camera in Settings > Wi-Fi. Use **Connect Manual DJI SoftAP (192.168.2.1)**. Repeat the transfers and disconnect. Check that the saved network remains.
4. Cancel a fresh join and retry. Check that existing networks remain. For an inactive profile that StageCam configured, check the refusal and manual join guidance. Use manual join for Settings profiles. Check that each profile remains after disconnect.
5. Rejoin `SHOW` with the saved kit. Check its default and access without entering a new password.

## 6. Bring All Cameras to Current Wi-Fi (#95)

1. Use a separate test network with one camera already on its subnet and one offline camera available over Bluetooth.
2. Open **Wi-Fi > Bring All Cameras to Current Wi-Fi**. Check automatic detection of the test network name. Manual entry does not prove detection.
3. Leave **Also update saved SHOW default** off. Check the first-use password prompt and subsequent Keychain reuse.
4. Check the report and logs. The warm camera skips Bluetooth setup. The other camera joins and responds on the test network.
5. Return to `SHOW`. Check that the saved default and access still work without entering a new password.
