# Privacy

StageCam runs offline on your local show network. It collects no usage analytics, includes no ad or crash SDKs, and transmits no data to external servers.

## What stays on your device

StageCam stores four items locally inside its iOS app sandbox:

1. Show kit and preferences (`Library/Application Support/StageCam/show-kit.json`): saved camera nicknames, roles, model names, Bluetooth identifiers, verified LAN IPs, tested capability flags, non-secret show Wi-Fi SSID, saved camera presets, and UI preferences (battery alert thresholds, keep-awake, mosaic layout, optional show title, and the opt-in location tagging toggle, which defaults to off).
2. Show Wi-Fi password (iOS Keychain): stored under service `com.littledoginds.stagecam.secrets` with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so it never syncs to iCloud or unencrypted backups and never appears in JSON files or logs.
3. Rolling diagnostic log (`Library/Application Support/StageCam/session.log`, capped at 256 KB): timestamps, connection phases, command latencies, and recovery events for troubleshooting camera links. StageCam never logs Wi-Fi passwords or GPS coordinates. You decide if and when to export `session.log` through the system share sheet in Preferences.
4. Per-take metadata sidecars (`Library/Application Support/StageCam/Takes/`): show title, UTC start/stop timestamps, camera nicknames, roles, models, firmware, timecode, and live tapped cue markers (`show-take.json` and `take.fcpxml`). GPS coordinates (`track.gpx` and `startLocation`) are recorded only when you turn on `Tag Takes with GPS Location` in Preferences (off by default).

## Permissions StageCam requests

- Bluetooth (`NSBluetoothAlwaysUsageDescription`): scans for compatible cameras, pairs with them, sends your configured show Wi-Fi credentials, and restores a camera's access point when removed.
- Local Network (`NSLocalNetworkUsageDescription`) & Bonjour (`NSBonjourServices` `_stagecam._tcp`): opens direct TCP/UDP control, telemetry, and live-preview links with your cameras and discovers iPhone Camera Nodes on your local show Wi-Fi network.
- Camera (`NSCameraUsageDescription`, iPhone Camera Node mode only): captures local on-device video recordings (`Documents/StageCamRecordings/`) and optional low-bitrate LAN viewfinder previews to your local StageCam controller. Footage is never uploaded to external servers.
- Microphone (`NSMicrophoneUsageDescription`, iPhone Camera Node mode only): records local audio alongside video on-device in Camera Node mode and reports live dBFS audio levels to your local controller.
- Location When In Use (`NSLocationWhenInUseUsageDescription`, strictly opt-in): never requested unless you turn on `Tag Takes with GPS Location` in Preferences. When enabled, coordinates stay inside your local take sidecars (`show-take.json`, `track.gpx`) and files you explicitly export. StageCam never sends location data to any server.
- Photos Library Add-Only (`NSPhotoLibraryAddUsageDescription`, on-demand): requested only when you tap Save to Photos during wireless clip offload. StageCam writes only the clips or proxies you explicitly export and never reads your existing Photos library.

## Video footage and future Mac editing (Phase 2)

Cameras record video directly to their own memory cards. When you use Wireless Clip Offload, StageCam streams selected clips or `.LRF` proxies over your local show Wi-Fi directly into temporary files inside the app sandbox until you export them to Apple Photos (which queues automatic iCloud Photos sync once you rejoin the internet), Files / iCloud Drive, or an attached USB-C SSD, or clear the local cache. When Phase 2 adds Mac post-production sync and local AI editing, all analysis will run on-device on macOS so live-event and performance footage never leaves your machine or uploads to cloud APIs.

## Removing local data

- To clear the stored show Wi-Fi password, open `Preferences > Wi-Fi Credentials`, leave the password blank, and save.
- To remove all StageCam configuration, take sidecars, logs, and Keychain items, delete StageCam from your iPad or iPhone.
