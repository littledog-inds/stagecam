# DJI microphone gain bench capture (#150)

**Keep gain manual.** No verified Osmo gain command exists in StageCam.
Live Wire sees StageCam traffic. Capture DJI Mimo traffic separately on an isolated bench.

## Prepare one camera

1. Test Pocket 3, Pocket 4 Pro, Nano and Action 6 in separate sessions.
2. Record the model ID, firmware, Mimo version, input source, audio mode and original gain.
3. Use a dedicated iOS device with no VPN. Close StageCam and connect Mimo to the camera.
4. Check that the camera is stopped. Stop the test if recording starts or its state becomes unknown.
5. Find the camera input gain slider in dB. If absent, record that result for this setup and stop.

Exclude headphone volume, transmitter gain and level meters. A missing slider says nothing about other firmware or input sources.
The [DJI Pocket 3 FAQ](https://www.dji.com/osmo-pocket-3/faq) lists automatic gain for internal audio.
For adjustable gain on that model, use a compatible third-party external audio device. Mimo control remains unverified.

## Capture only the camera link

Keep raw captures outside the repository and all synced folders. They can contain credentials, device IDs, GPS and media.
Use a new local directory with permissions `700` for each run. Exclude it from backups.
Connect the iOS device by USB.
Set the shell variables `UDID` and `CAMERA_IP` to the iOS device ID and camera IP.

1. Run `/Library/Apple/usr/bin/rvictl -s "$UDID"`. Set `RVI` to the new interface name.
2. Start the capture in the private directory.

   ```sh
   sudo tcpdump -i "$RVI" -s 0 -w gain.pcap "udp port 9004 and host $CAMERA_IP"
   ```

3. Wait 10 seconds for an idle baseline.

## Change only camera input gain in Mimo

Log each change in UTC. Wait at least five seconds at each value.
Check the camera display. Reopen the setting to look for a new readback.

1. Select −12, −6, 0, +6 and +12 dB in order. Skip unavailable or unchanged values.
2. Return through the available values in reverse order. Skip the current value.
3. Restore the original gain while stopped.
4. Check the restored value on the camera and in Mimo.
5. Press Control-C to stop the capture. Run `/Library/Apple/usr/bin/rvictl -x "$UDID"` to detach the interface.

If the test fails, stop the capture and detach the interface immediately.
Remove the raw capture and extracts if you abandon the run.
Wait until the camera is known to be stopped before you restore and check the original gain.

## Check each change offline

Use a local packet analyzer to extract one row per UDP datagram from `gain.pcap`.
Keep the timestamp, source, destination and raw UDP payload. Never join payloads across datagrams.
Supply these rows to a local Swift harness that calls the scanner below. StageCam does not import captures.

| UTC offset from baseline | Requested dB | Camera dB | Request and sequence | Reply status | Fresh camera readback |
| --- | --- | --- | --- | --- | --- |
| | | | | | |

1. Scan each UDP payload separately with OpenCine `eb302d29` [DumlTransport.scanFrames](https://github.com/erik-sutton95/OpenCine/blob/eb302d290a2f49c6a878e988350ad5c50cf1c9a8/Sources/OpenCineDJI/DumlTransport.swift#L208). Keep the packet times and direction.
2. Match each request and reply by reversed endpoints, command set, command ID and sequence. Record reply flags and payload.
3. Compare the idle baseline and both sweeps. Record the parameter ID if present, byte offsets, width, signedness and byte order.
4. Require a successful reply and a later camera GET reply or property push that matches the requested and displayed gain.
5. Keep ambiguous, missing or conflicting results unverified. A slider echo or acknowledgment alone cannot prove a change.

The scanner checks both [DUML checksums](dji-stealth-duml.md#frame-envelope-app--camera). Count valid frames and datagrams without valid frames.
No valid frames means an inconclusive capture. This filter misses BLE and other ports.

## Evidence limits and cleanup

The [#150 observations](https://github.com/littledog-inds/stagecam/issues/150) report `00 00 F4 FF 0C 00` at offsets 29–34
of the 114-byte `cam_audio_status_v2` **value** returned by `SubscribePush.parse`.
These bytes fit 0, −12 and +12 as signed little-endian 16-bit integers. One fixed sample cannot establish their meaning.
Live Wire labels `0x02/0xA0` GET and `0x02/0x9F` SET as audio DSP operations.
The GET reply starts with a status byte. The following DSP blob has 26 bytes on Nano and Action 6,
or 27 bytes on Pocket 3 and Pocket 4 Pro. StageCam changes only zero-based blob offset 2 for wind reduction and direction.
Neither label proves gain support.

Share only a manually checked summary with relative times and the minimum relevant, sanitized bytes.
Omit captures, unique device IDs, addresses, credentials, locations and media. Never replay packets or enable writes from this worksheet.
Remove the raw capture and temporary extracts after you check the summary.
