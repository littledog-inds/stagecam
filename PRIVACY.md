# Privacy

StageCam is designed to operate completely offline on your local show network. It collects no usage analytics, runs no ad or crash SDKs, and sends no data to external servers.

## What stays on your device

StageCam stores three items locally inside its iOS app sandbox:

1. **Show kit and preferences** (`Library/Application Support/StageCam/show-kit.json`): saved camera nicknames, roles, model names, Bluetooth identifiers, verified LAN IPs, tested capability flags, non-secret show Wi-Fi SSID, and UI preferences (battery alert thresholds, keep-awake, mosaic layout).
2. **Show Wi-Fi password** (iOS Keychain): stored under service `com.littledoginds.stagecam.secrets` with `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly` so it never syncs to iCloud or unencrypted backups and never appears in JSON files or logs.
3. **Rolling diagnostic log** (`Library/Application Support/StageCam/session.log`, capped at 256 KB): timestamps, connection phases, command latencies, and recovery events for troubleshooting camera links. StageCam never logs Wi-Fi passwords. You choose if and when to export `session.log` using the system share sheet in Preferences.

## Permissions StageCam requests

- **Bluetooth (`NSBluetoothAlwaysUsageDescription`):** used only to scan for compatible cameras, pair with them, send your configured show Wi-Fi credentials, and restore a camera's access point when removed.
- **Local Network (`NSLocalNetworkUsageDescription`):** used only to open direct TCP/UDP control and telemetry links with your cameras on your local show Wi-Fi network.

## Video footage and future Mac editing (Phase 2)

Cameras record video directly to their own local memory cards. When Phase 2 adds Mac post-production sync and local AI editing, analysis will run 100% on-device on macOS so live-event and performance footage never leaves your machine or gets uploaded to cloud APIs.

## Removing local data

- To clear the stored show Wi-Fi password: open **Preferences > Wi-Fi Credentials**, leave the password blank, and save.
- To remove all StageCam configuration, logs, and Keychain items: delete the StageCam app from your iPad or iPhone.
