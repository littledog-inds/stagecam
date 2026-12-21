# Reference repositories

Open-source projects the design builds on (details and roles: `design.md` › "Existing tools and
what to reuse"). Clone them **outside** this repo when you need to read them, e.g.
`~/src/ref/<name>`; never vendor them in. Commits below are the ones read during design and
chunk 1 (2026-12-20).

| Project | License | Role | Commit read |
|---|---|---|---|
| [OpenCine](https://github.com/erik-sutton95/OpenCine) | Apache 2.0 | Dependency (pinned): DJI driver, multicam engine, timecode jam | `936570cc` (pinned); main was `61b04db4` |
| [OpenPocketCine](https://github.com/erik-sutton95/OpenPocketCine) | Apache 2.0 | Reference app over OpenCine; show-kit app for the first show | `8348c1cc` |
| [Multicam: Action Cam Remote](https://github.com/dstrat28/action-multicam-remote) | MIT | Port its GO 3S (GPS Remote), X6 and DJI Action Bluetooth code (chunk 4) | — |
| [Kaze for DJI](https://github.com/brianmerchant/Kaze-for-DJI) | MIT | Pocket 3 protocol notes only | — |
| [osmo-pocket-mac](https://github.com/jgalea/osmo-pocket-mac) | Apache 2.0 | Evidence that station mode works | — |
| [OpenInstaCine](https://github.com/erik-sutton95/OpenInstaCine) | Apache 2.0 | Insta360 Luna only; not needed | — |

## Useful places in OpenCine (at the pin)

- `Package.swift` header: import rules between modules. Respect them.
- `docs/dji/README.md`: `DJICameraSessionAdapter`, `DJIControlPort`, Apple transport
  (`OpenCineDJIApple`: Bluetooth discovery, Wi-Fi join, datalink), hardware status.
- `docs/multicam/README.md`: `MulticamGroup`, `RecordPlan`, `RecordAll`, `TimecodeJam`.
- `Sources/OpenCineDJI/DJIIntegration.swift`: `DJISighting`, `DJISetup`, `DJIConnection`.

## How OpenPocketCine consumes OpenCine (for comparison)

It uses XcodeGen (`ios/project.yml`) with OpenCine as a sibling checkout pinned in
`opencine-pins.txt`, Swift 5 language mode for its app shell, `TARGETED_DEVICE_FAMILY 1,2`, and
Info.plist keys for Bluetooth, local network, camera, location (Wi-Fi name) and microphone. Its
App ID has the Hotspot Configuration capability enabled. We instead pin by SwiftPM revision and
add each Info.plist key and capability in the chunk that first needs it.
