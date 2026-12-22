# Future work

Deferred technical items outside the active chunk. Major feature work is tracked in [GitHub Issues](https://github.com/littledog-inds/stagecam/issues); remove items here once merged.

| # | Item | Found in | Owner / Issue |
|---|---|---|---|
| 1 | Add remaining Info.plist usage strings for iPhone camera mode: `NSBonjourServices` for LAN discovery, `NSCameraUsageDescription`, and `NSMicrophoneUsageDescription`. (DJI BLE, Local Network, and opt-in `NSLocationWhenInUseUsageDescription` are shipped.) | 1-1 | `#27` (`v0.3.0`) |
| 2 | Bundle third-party LICENSE and NOTICE files into an in-app Licenses screen before TestFlight or external binary distribution. | 1-1 | `#34` (`v0.4.0`) |
| 3 | Add AppIcon artwork (the AppIcon asset set is empty; Xcode emits a warning). | 1-1 | `#34` (`v0.4.0`) |
| 4 | Add `scripts/bump-opencine.sh` to update `Package.swift` and `OpenCinePin.swift` together, re-resolve, build, and test. | 1-1 | `#34` (`v0.4.0`) |
| 5 | Allow overriding the device role in Settings (for example, running an iPhone as controller or an older iPad as a camera). | 1-1 | `#27` (`v0.3.0`) |
| 6 | Verify iPhone camera mode offline LAN, DHCP change, and manual IP fallback alongside Keychain-stored credentials. | Plan review | `#27` (`v0.3.0`) |
| 7 | Measure physical iPad mini 5 (A12, 3 GB RAM) memory, thermal state, and command latency across a sustained 4-camera live HEVC Woodstock soak (`PreviewThermalPolicy` shipped in PR `#13`). | Plan review | `#14` (`v0.2.0`) |
| 8 | Zoom BTA-1 Bluetooth recorder/camera driver for Zoom H4 and Zoom Q8n-4K: capture BLE ATT/GATT service UUIDs and transport opcodes via macOS PacketLogger or Android HCI snoop and build `ZoomBLEDriver` behind `CameraSessionController`. | Hardware feedback | `#32` (`v0.4.0`) |
| 9 | Wireless clip and `.LRF` proxy offload from cameras to iPad Photos, Files/iCloud Drive, or USB-C SSD via OpenCine `DjiAppleMediaService` / `MediaHTTP.Route`. | Hardware feedback | `#11` (`v0.2.0`) |
| 10 | Pre-roll frame rate mismatch warning, one-tap FPS alignment, and explicit intentional override (for example, 60 fps slow-motion B-cam). | Hardware feedback | `#21` (`v0.2.0`) |
| 11 | Controls polish, labeled view switcher, Woodstock direct gestures, custom preset CRUD, Auditorium Dim Mode, expanded OpenCine DJI controls, camera tally LED / beep mute, and multi-lens selector. | UX & hardware review | `#15` to `#20`, `#30` (`v0.4.0`) |
