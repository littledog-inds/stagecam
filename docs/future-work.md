# Future work

Findings that are real but outside the chunk that found them. Each names the chunk that should
own it. Move an item into that chunk's plan when the chunk starts; delete it here when done.

| # | Item | Found in | Owner |
|---|---|---|---|
| 1 | Add Info.plist usage strings when the code first uses each API: `NSBluetoothAlwaysUsageDescription`, `NSLocalNetworkUsageDescription` (+ `NSBonjourServices` for iPhone discovery), and location-when-in-use if we read the current Wi-Fi name. OpenCineDJIApple is already linked, so any call into its Bluetooth or Wi-Fi code before these keys exist will crash. | 1-1 | 1-3 (DJI), 1-5 (iPhone) |
| 2 | Decide whether to enable **Hotspot Configuration** (and Access Wi-Fi Information) on the App ID and add the entitlements, if OpenCine's DJI Wi-Fi joiner (`DjiAppleWiFiJoiner`, NEHotspotConfiguration) is used. Needs the paid account, which Jim now has. | 1-1 | 1-3 |
| 3 | Bundle third-party LICENSE/NOTICE files into the app (a Licenses screen) before any distribution, even TestFlight. | 1-1 | Before first TestFlight |
| 4 | App icon artwork (the AppIcon set is empty; Xcode warns). | 1-1 | Any time |
| 5 | A `scripts/bump-opencine.sh` that updates Package.swift and OpenCinePin together, re-resolves and runs build + tests. | 1-1 | Before the first OpenCine upgrade |
| 6 | CI build: the org workflows lint and scan but do not build. Add a macOS job (or Xcode Cloud) running `scripts/check-pin.sh --strict`, `build.sh` and `test.sh` on PRs; preferably as an org reusable workflow. | 1-1 | Optional, after Phase 1 |
| 7 | Let the user override the device role (e.g. an iPhone as controller, an old iPad as a camera). | 1-1 | 1-5 or 1-6 |
| 8 | Controller UI is dark and usable at low screen brightness (dark auditorium; don't disturb the audience). Applies to every show-time screen. | design chat | 1-6 (Record All and status) |
