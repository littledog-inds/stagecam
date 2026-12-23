# Privacy

StageCam runs offline on your local show network. It collects no usage analytics, includes no ad or crash SDKs, and transmits no data to external servers.

## What stays on your device

StageCam stores five items locally inside its iOS app sandbox:

1. Show kit and preferences (`Library/Application Support/StageCam/show-kit.json`): saved camera nicknames, roles, model names, Bluetooth identifiers, verified LAN IPs, tested capability flags, non-secret show Wi-Fi SSID, saved camera presets, and UI preferences (battery alert thresholds, keep-awake, controls layout, Auditorium Dim Mode, notification toast lifespan, optional show title, and the opt-in location tagging toggle, which defaults to off).
2. Owned gear inventory (`Library/Application Support/StageCam/gear-inventory.json`): per-unit catalog records and operator-entered hardware metadata, including optional serial numbers, MAC addresses, Bluetooth identifiers, firmware versions, and notes.
3. Wi-Fi passwords (iOS Keychain): both your default Show Wi-Fi password and any per-SSID passphrases saved by Bring All Cameras to Current Wi-Fi (keyed by SHA-256 of the exact SSID) are stored under service `com.littledoginds.stagecam.secrets` with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so they never sync to iCloud or unencrypted backups and never appear in JSON files or logs.
4. Rolling diagnostic log (`Library/Application Support/StageCam/session.log`, capped at 256 KB): timestamps, connection phases, structured LAN discovery summaries, command latencies, and recovery events viewable in-app through the scrollable Activity Log sheet. StageCam redacts Wi-Fi passwords, raw station identities, and GPS coordinates before writing to the log. You decide if and when to export `session.log` through the system share sheet.
5. Per-take metadata sidecars (`Library/Application Support/StageCam/Takes/`): show title, UTC start/stop timestamps, camera nicknames, roles, models, firmware, timecode, live tapped cue markers, and Virtual Live Switcher cuts (`show-take.json` and `take.fcpxml`). GPS coordinates (`track.gpx` and `startLocation`) are recorded only when you turn on `Tag Takes with GPS Location` in Preferences (off by default).

## Permissions and entitlements StageCam requests

- Bluetooth (`NSBluetoothAlwaysUsageDescription`): scans for compatible cameras, pairs with them, reads temporary SoftAP credentials in Direct mode, sends Wi-Fi commissioning credentials, and restores a camera's access point when removed.
- Local Network (`NSLocalNetworkUsageDescription`) & Bonjour (`NSBonjourServices` `_stagecam._tcp`): opens direct TCP/UDP control, telemetry, and live-preview links with your cameras and discovers iPhone and Android Camera Nodes on your local network.
- Hotspot Configuration (`com.apple.developer.networking.HotspotConfiguration`, on-demand): used only when you choose BLE Auto-Join in Direct Camera Wi-Fi (SoftAP) mode to join a single camera's Wi-Fi temporarily (`joinOnce`); disconnecting removes the temporary configuration.
- Access WiFi Information (`com.apple.developer.networking.wifi-info`) & Location When In Use (`NSLocationWhenInUseUsageDescription`): requested on demand in two cases: (1) to read the current Wi-Fi SSID via `NEHotspotNetwork.fetchCurrent()` when you open Bring All Cameras to Current Wi-Fi (no GPS coordinates are recorded or stored), or (2) when you explicitly turn on `Tag Takes with GPS Location` in Preferences, where coordinates stay inside your local take sidecars (`show-take.json`, `track.gpx`) and files you export. StageCam never sends location data to any server.
- Camera (`NSCameraUsageDescription`, iPhone Camera Node mode only): captures local on-device video recordings (`Documents/StageCamRecordings/`) and optional low-bitrate LAN viewfinder previews to your local StageCam controller. Footage is never uploaded to external servers.
- Microphone (`NSMicrophoneUsageDescription`, iPhone Camera Node mode only): records local audio alongside video on-device in Camera Node mode and reports live dBFS audio levels to your local controller.
- Photos Library Add-Only (`NSPhotoLibraryAddUsageDescription`, on-demand): requested only when you tap Save to Photos during wireless clip offload. StageCam writes only the clips or proxies you explicitly export and never reads your existing Photos library.

## Video footage and local Mac post-production

Cameras record video directly to their own memory cards (or local device storage in iPhone and Android Camera Node modes). When you use Wireless Clip Offload, StageCam streams selected clips or `.LRF` proxies over your local show Wi-Fi into temporary files inside the app sandbox until you export them to Apple Photos (which queues automatic iCloud Photos sync once you rejoin the internet), Files / iCloud Drive, or an attached USB-C SSD, or clear the local cache.

The macOS post-production CLIs (`StageCamSync` and `StageCamAI`) run 100% locally on your Mac using Apple `Accelerate`, `AVFoundation`, `Vision`, and `SoundAnalysis`. Live-event and performance footage never leaves your machine or uploads to cloud APIs, and `StageCamAI` rejects remote URLs at runtime.

## Removing local data

- To clear the stored Show Wi-Fi password, open `Preferences > Wi-Fi Credentials`, leave the password blank, and save.
- To forget a per-SSID password saved by Bring All Cameras to Current Wi-Fi, open the Current Wi-Fi sheet while on that network and clear the saved password.
- To remove all StageCam configuration, take sidecars, logs, and Keychain items, delete StageCam from your iPad or iPhone.
