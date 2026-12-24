<!-- StageCam original design document (Dec 20, 2026); see ROADMAP.md and docs/plans/README.md for current shipped implementation status. -->

# StageCam — design

Dec 20, 2026

> **Implementation note:** This document preserves the original pre-build architecture plan. For current shipped status (including pure-Swift LTC with zero GPL/LGPL dependencies, DJI station-mode live preview on Osmo Action 6 and Osmo Nano, Zoom BTA-1 clean-room driver, Stage Plot, Venue Sound Check, and verified QuickTime `.mov` stamping), see [README.md](../README.md), [ROADMAP.md](../ROADMAP.md), and [docs/plans/README.md](plans/README.md).

## Goals and scope

One iPad controls multiple cameras from different vendors during live shoots: start and stop all of them together, see each camera’s status, and get footage that lines up by timecode in the edit. Early work focused on validating a reliable live show kit first, then building the custom multi-vendor app in gated phases.

**Cameras on hand:** DJI Osmo Pocket 3, DJI Osmo Pocket 4P, DJI Osmo Action 6, DJI Osmo Nano, Insta360 GO 3S, Insta360 X6, iPhone 18 Pro Max. Each show uses a subset, saved as a show kit. Other DJI and Insta360 models are added later through the add-a-camera flow.

**First show (existing free apps, no new code):**

- OpenPocketCine on the iPad runs Pocket 4P, Pocket 3 and Osmo Nano over the Mudi 7 `SHOW` network (channel 149) — no Split View or second remote app needed
- iPhone 18 Pro Max records in its own Camera app (GO 3S kept only as an optional manual / Action Pod angle after Multicam proved unreliable on 2026-12-21)
- A timecode chirp before the first piece and after the bows (plus native audio matching in Final Cut Pro; no clap slate at a live venue)
- Every camera can be started by hand if an app fails

**After the first show:**

- Core app: one app for all four cameras, with the gear inventory, Record All, status and the chirp
- AI editor on the Mac: reads the chirp, writes common timecode, picks angles, exports a Final Cut Pro multicam edit
- Live previews over the show network
- In-camera timecode set by the app where a camera allows it
- Add-a-camera support for more DJI and Insta360 models

**Before later shows:**

- Live AI director that changes framing on cue, within fixed guardrails

**Out of scope:** live streaming, GoPro and other brands (the base app may already support them; we will not test them), App Store release.

## Why "Woodstock" mode?

StageCam's multi-angle split-screen monitor is named **Woodstock** after Michael Wadleigh's 1970 documentary *Woodstock* (edited by Thelma Schoonmaker and Martin Scorsese). The film pioneered asymmetric multi-panel split-screen storytelling for live music—displaying multiple camera vantage points of the same performance on screen at once, all locked to one synchronized audio track. StageCam brings that same visual model to the iPad live monitor and pairs it with timecode/LTC/waveform alignment in post.

## Decisions so far

| Decision | Choice | Why |
| --- | --- | --- |
| Controller device | Reference iPad mini (5th generation, 2019, A12 chip, iPadOS 26 is its last version) as the baseline proof-of-concept controller | Frees the iPhone to be a camera; room for status tiles and previews |
| App type | One universal iPhone/iPad app | Same code runs as the controller on iPad and as a camera on iPhone |
| Starting point | Build on OpenCine (DJI driver, multicam engine) and port Multicam’s Bluetooth code for the GO 3S, X6 and Action 6 | OpenCine already controls both Pockets; Multicam has the only GO 3S control code found |
| Control link | Bluetooth for commands where the camera allows it | Several cameras at once, low power |
| Video and DJI Pocket link | One shared 5 GHz WPA2 show network (reference router: GL.iNet Mudi 7; router- and SSID-agnostic) | An iPad can join only one Wi-Fi network at a time |
| Camera support model | One driver per camera family, with a capability list per model | Lets new DJI and Insta360 models be added without changing the rest of the app |
| Timecode | Three layers: in-camera timecode, the LTC chirp, then audio matching | The GO 3S has no timecode, so the chirp covers it |
| AI | AI editor after the show first; live director later, with guardrails | A bad live move loses the moment; a bad edit is undone |
| Build tools | Xcode 26 or later on Apple Silicon macOS with a paid Apple Developer Program account for device builds | No 7-day expiry; full device entitlements available; CLI `xcodebuild` builds and tests cleanly |
| Process | Plan, chunk, build, adversarial review per chunk | Keeps quality high and catches safety regressions early |

## Existing tools and what to reuse

Two open-source projects already cover most of the camera control, so the app is built on them rather than from scratch. Neither one covers all target cameras: OpenCine handles DJI station-mode cameras, Multicam handles the GO 3S, and the iPhone side is new. Research was done by cloning and reading each repository on 2026-12-20.

| Project | License | What it covers for target cameras | Status | Role in this app |
| --- | --- | --- | --- | --- |
| [OpenPocketCine](https://github.com/erik-sutton95/OpenPocketCine) app | Apache 2.0 | Pocket 4P (its primary test camera), Pocket 4, Pocket 3: live view, record, settings, gimbal. Experimental Multiview: up to 4 Osmo cameras on one screen with group record, over a shared Wi-Fi or hotspot | Free TestFlight beta; iPhone and iPad | Use as-is for the first show (no code); reference implementation |
| [OpenCine](https://github.com/erik-sutton95/OpenCine) platform | Apache 2.0 | The shared Swift package behind OpenPocketCine: DJI integration (Pocket 3/4/4P model IDs, Bluetooth pairing, station join), a brand-neutral multicam engine (group record plan, per-camera results), a timecode-jam engine | Source candidate; about 246k lines; parts not hardware-qualified | Dependency for the new app: DJI driver and multicam engine |
| [Multicam: Action Cam Remote](https://github.com/dstrat28/action-multicam-remote) | MIT | GO 3S through Insta360 GPS Remote emulation: start/stop toggle, recording state from timer packets. Marks Pocket 3 unsupported; no Pocket 4P | On the App Store; GO 3S listed experimental, not hardware-tested in the repo | Use for the GO 3S at the first show; port its GPS Remote code as the GO driver |
| [Kaze for DJI](https://github.com/brianmerchant/Kaze-for-DJI) | MIT | Pocket 3 only, over the camera’s own Wi-Fi; detailed protocol notes | Alpha, hardware-tested on Pocket 3 | Protocol reference only |
| [osmo-pocket-mac](https://github.com/jgalea/osmo-pocket-mac) | Apache 2.0 | Pocket 4 from a Mac: joins the camera to home Wi-Fi, then record, status, mode, gimbal over the network | Tested on Pocket 4 | Evidence that station mode works; reference only |
| [Cam Control for DJI Osmo](https://github.com/prwhite/djibt) | MIT | DJI Action and 360 over Bluetooth, many cameras at once; Pocket cameras not supported | TestFlight beta | Not needed |

What no existing tool does: control four or more cameras from multiple vendors on one screen, record on an iPhone as part of the group, generate the timecode chirp, and drive a local Mac edit. Those are the parts this project writes.

**Licensing:** Apache 2.0 and MIT both allow building on the code; keep each project’s license and notice files. The Insta360 SDK is a separate, privately licensed download that Insta360 must approve; Multicam keeps it out of its public repository for that reason.

## System architecture

One iPad is the hub. The Pockets and the iPhone sit on the Mudi 7’s show network, the GO 3S hangs off the iPad by Bluetooth, and the Mac only enters after the show.

```mermaid
flowchart TB
  iPad["iPad · controller app<br/>Record All, status, level meters<br/>timecode chirp; live director later"]
  Mudi["GL.iNet Mudi 7 · show network, 5 GHz"]
  iPhone["iPhone 18 Pro Max<br/>camera mode of the app<br/>records with timecode"]
  P4P["Pocket 4P<br/>record, status, preview<br/>over the network"]
  P3["Pocket 3<br/>record, status, preview<br/>over the network"]
  GO["Insta360 GO 3S<br/>start/stop toggle only<br/>no preview, no timecode"]
  Mics["DJI Mic transmitters<br/>performer + room mic"]
  Zoom["Zoom recorder<br/>master audio, Zoom app"]
  Mac["Mac Studio<br/>AI editor, after the show"]
  iPad -- Wi-Fi --> Mudi
  Mudi --> iPhone
  Mudi --> P4P
  Mudi --> P3
  iPad -. "Bluetooth (GPS Remote)" .-> GO
  Mics -. "Bluetooth audio" .-> P4P
  GO -- "all clips" --> Mac
  Zoom --> Mac
```
*Diagram (from the design doc): the iPad runs the show; the Mudi 7 network carries video and Pocket control. Dashed = Bluetooth, solid = Wi-Fi or file copy. X6, Action 6 and Nano (Bluetooth) sit beside the GO 3S and are not drawn.*

- **Pockets:** paired once over Bluetooth, then told to join the show network; from then on control, status and preview run over Wi-Fi. OpenPocketCine’s research found that every Pocket answers at the same address on its own access point, so the shared network is what lets one iPad reach several at once.
- **iPhone:** runs the same app in camera mode and finds the iPad on the show network.
- **GO 3S:** Bluetooth only, through GPS Remote emulation. The X6, the Action 6 and the Nano are also controlled over Bluetooth, each through its own protocol, and sit beside the GO 3S (not drawn above). Only the Nano can also join the network, for previews.
- **If the iPad drops out,** every camera keeps recording; the app never sends stop when a link is lost.
- **Audio:** DJI transmitters feed the Pocket 4P directly; a Zoom recorder, if used, runs on its own and its file goes to the Mac.

## Camera drivers and capabilities

Each camera family gets one driver that reports what a given model can do; the rest of the app reads those capabilities, never model names. Both Pockets are well covered by OpenCine and the X6 has a reasonable Bluetooth route; the GO 3S is the weak link, with start/stop only and no battery, storage or preview.

**Reference test cameras**

| Camera | Driver source | How the iPad reaches it | Start/Stop all | Status shown | Live preview | Timecode | Confidence |
| --- | --- | --- | --- | --- | --- | --- | --- |
| Pocket 4P | OpenCine DJI | Bluetooth pairing, then joins the show network; control over the network | Yes | Recording, battery, storage, timecode | Yes | Camera reports it; app cannot set it yet | High: OpenPocketCine’s primary test camera |
| Pocket 3 | OpenCine DJI | Same as Pocket 4P | Yes | Recording, battery, storage, timecode | Yes | Camera reports it; app cannot set it yet | Medium: works, but OpenPocketCine says its firmware matrix still needs testing |
| Osmo Action 6 | Multicam DJI Bluetooth (DJI R SDK protocol, MIT), ported | Bluetooth, the iPad connects to the camera | Yes | Recording, battery, remaining capacity | Not over Bluetooth; OpenPocketCine’s network driver for it is unverified | Not confirmed for Action 6; chirp | High: hardware-tested in Multicam |
| Osmo Nano | Multicam DJI Bluetooth by default; OpenCine DJI for previews | Bluetooth (can wake it from sleep); optionally joins the show network | Yes | Recording, battery, internal free space | Only on the show network | OpenCine marks Nano timecode unsupported; chirp | High: hardware-tested in Multicam and supported by OpenPocketCine |
| X6 | Multicam direct Bluetooth (MIT), ported; Insta360 SDK if approved | Bluetooth, the iPad connects to the camera | Yes (explicit start and stop) | Recording and elapsed time, battery, internal and SD storage | No | Not confirmed for X6; chirp | Medium-low: built from a community capture on X6 firmware 1.1.7; Multicam has not tested it on a camera |
| GO 3S | Multicam GPS Remote (MIT), ported | Camera connects to the iPad over Bluetooth as if to an Insta360 GPS Remote | Yes (a start/stop toggle) | Recording inferred from timer packets; can show unknown | No | None; chirp only | Low: experimental, not hardware-tested by Multicam |
| iPhone 18 Pro Max | New code (this project) | Same app in camera mode, on the show network | Yes | Everything | Yes | System-clock timecode via iOS 26 API (not genlocked across devices) | Medium: Apple APIs, unproven end-to-end integration |

**GO 3S details that shape the design** (from Multicam’s camera-support notes and Insta360 specs):

- The camera must have Insta360 GPS Remote selected in its Bluetooth remote settings, and the controlling app must stay foregrounded and awake (`isIdleTimerDisabled = true`, because iOS restricts background peripheral advertising).
- Start and stop use the same shutter toggle, so the app must never send a second toggle when it is unsure of the state; an unknown state is shown as unknown, not as stopped, and allows manual control.
- **Thermal & battery limit:** Insta360’s overheating tests rate a standalone GO 3S at **~29 minutes** at 4K30 in still air (25 °C) versus **~110 minutes** docked in the Action Pod. For a full recital, plan on keeping it in the Action Pod, using a lower format, or recording per piece.
- **BLE role concurrency:** the iPad acts as a CoreBluetooth **peripheral** for the GO 3S while acting as a **central** for DJI BLE pairing and other BLE cameras (X6, Action 6, Nano), alongside Wi-Fi control. This combination must be hardware-tested early.
- No battery, storage, settings, preview or media transfer through this route.
- The official Insta360 SDK lists the GO 3S, but it is a private download that Insta360 must approve, and Multicam keeps GO models on GPS Remote even in SDK builds. Applying for the SDK is an open question.

**Group record control rules (Start All / Stop All):**

- **Do not use OpenCine’s default `RecordAll` toggle helper directly:** in pinned OpenCine (`RecordAll.swift`), `RecordAll` selects **Stop** if *any* requested camera is already recording, and its strict policy can block the whole group if one camera’s state is unknown.
- Build on OpenCine’s lower-level `RecordPlan.make` API with **separate Start All and Stop All buttons** (Stop All guarded by a confirmation or hold gesture).
- Skip cameras already in the target state, isolate unknown or failed cameras so they never block healthy cameras, surface partial failures clearly, and never auto-retry an uncertain toggle.

**Show-night resilience and networking (iPad, iPhone, Mudi 7):**

- **Keep awake:** disable screen auto-lock (`isIdleTimerDisabled = true`) on both controller (iPad) and camera (iPhone) while armed or recording; plan a power bank for the iPad mini 5.
- **iPhone camera mode:** record fragmented QuickTime files (`movieFragmentInterval`, e.g. 10 s) so a crash, thermal shutdown, or dead battery never corrupts an unfinalized take; handle interruptions (calls, alarms, low storage), keep recording across controller disconnects/restarts, and report true state on reconnect.
- **Mudi 7 show network:** disable AP/client isolation, test offline (no internet), tolerate DHCP address changes, keep a manual IP or QR fallback if Bonjour fails, and store show-network Wi-Fi credentials in Keychain.
- **iPad mini 5 (A12, 3 GB RAM):** start with status tiles only; add live previews one low-resolution stream at a time in Phase 3 with automatic preview degradation so recording control always stays responsive.

**X6 details that shape the design:**

- **Control:** Multicam’s X6 route sends explicit start and stop commands, then confirms the state by reading status; it never repeats a start. It is adapted from the open-source X6 Watch Remote project, which tested on X6 firmware 1.1.7, and reports reply gaps of 12 seconds or more after a stop.
- **Battery:** Insta360 rates the X6 at about 140 minutes of 8K30 recording, enough for a recital.
- **360 footage needs reframing:** a 360 clip has to be reframed into a flat view before it can be a multicam angle. Insta360 Studio does this today; the AI editor could later pick reframes itself, turning one X6 into several virtual angles.
- **Or record flat:** the X6 also has flat video modes, which give a normal angle straight away.

**Later models, by family** (support status from each project’s own tables)

| Family | Models | Source | Status |
| --- | --- | --- | --- |
| DJI Pocket and Nano | Pocket 4, Nano | OpenCine | Supported by OpenPocketCine |
| DJI Action and 360 | Action 4, Action 5 Pro, Action 6, Osmo 360 | Multicam (DJI R SDK protocol over Bluetooth) | Hardware-tested in Multicam except Action 4 |
| Insta360 X, Ace, GO | X3 to X6, Ace, Ace Pro, Ace Pro 2, GO 3, GO Ultra, ONE RS | Multicam (GPS Remote or direct Bluetooth) | Experimental |
| Insta360 Luna | Luna Ultra, Luna Pro | OpenCine | Luna Ultra hardware-qualified |

**Capabilities every driver reports**, each as confirmed, not working, or unknown: discover, pair, join show network, start/stop recording, recording state, battery, storage, live preview, switch lens or zoom, built-in tracking, gimbal moves, read timecode, set timecode.

## Add-a-camera flow

A camera is added once at home and remembered; at the venue the app reconnects to saved cameras with one tap. Each step records what it proved, so the camera’s capability list is built from evidence, not from its model name.

1. **Prepare:** close DJI Mimo and the Insta360 app on every phone, because each camera accepts only one controller at a time. For the GO 3S, select Insta360 GPS Remote in its Bluetooth remote settings.
2. **Scan:** the app lists nearby cameras by brand and model, using each family’s Bluetooth signature. The Pocket 3 often sends no maker data, so OpenCine falls back to its Bluetooth name.
3. **Pair:** confirm on the camera’s screen when it asks. An unanswered DJI prompt times out and asks again next time.
4. **Join the show network** (DJI and iPhone only): the app sends the Mudi 7’s network name and password to the camera over Bluetooth and waits until the camera answers on that network.
5. **Test:** a 3-second test recording, then a read-back of recording state, battery, storage, preview and timecode. Each capability is marked confirmed, not working, or unknown.
6. **Name and role:** for example Wide, Close-up, Piano cam. The role tells the AI editor and the live director what the camera is for.
7. **Save:** the camera, its network setup and its tested capabilities are stored on the iPad.

**Undo and cleanup:** removing a camera returns a DJI camera to its own access point, as OpenPocketCine does, so DJI Mimo still works with it afterwards.

**Support labels:** a model is shown as supported only after step 5 passes on a real camera; otherwise it is labelled experimental and only its confirmed capabilities are offered.

## Device catalog and gear inventory

The app keeps two lists: a catalog of every DJI, Insta360 and Zoom model it knows, and the operator’s own gear inventory. The catalog is data, not code, so a new model is added by editing a file; the inventory is what the add-a-camera flow fills in.

### Catalog (known models)

| Brand | Type | Models | How the app reaches it | Status |
| --- | --- | --- | --- | --- |
| DJI | Gimbal cameras | Pocket 3, Pocket 4, Pocket 4P | Bluetooth pairing, then the show network | Supported (OpenCine) |
| DJI | Small cameras | Osmo Nano | Bluetooth pairing, then the show network | Supported (OpenCine) |
| DJI | Action and 360 | Action 4, Action 5 Pro, Action 6, Osmo 360 | Bluetooth (DJI R SDK protocol) | Supported (Multicam); Action 4 untested |
| DJI | Microphones | Mic 2, Mic Mini, Mic Mini 2S, Mic 3 | Not controlled; linked to a camera | Inventory and checklist only |
| DJI | Remotes | Osmo FrameTap | Not controlled; conflicts with app control of the same camera | Inventory only |
| Insta360 | Thumb cameras | GO 3, GO 3S, GO Ultra | Bluetooth GPS Remote | Experimental |
| Insta360 | Action cameras | Ace, Ace Pro, Ace Pro 2 | Bluetooth GPS Remote | Experimental |
| Insta360 | 360 cameras | X3, X4, X4 Air, X5, X6, ONE RS | Bluetooth direct or GPS Remote; SDK if approved | Experimental |
| Insta360 | Gimbal cameras | Luna Ultra, Luna Pro | Show network (OpenCine) | Luna Ultra supported; Luna Pro untested |
| Insta360 | Microphones | Mic Air, Mic Pro | Not controlled; linked to a camera | Inventory and checklist only |
| Zoom | Handy recorders | H2essential, H4essential, H6essential, H5studio, H6studio | Zoom’s own app through a BTA-1 | Inventory and checklist only |
| Zoom | Field recorders | F3, F6 | Zoom’s own app through a BTA-1 | Inventory and checklist only |
| Zoom | Adapters | BTA-1 | Fitted to a recorder | Inventory only |

Each catalog entry holds: brand, model, how to recognize it over Bluetooth (DJI model ID or name pattern), the driver to use, its expected capabilities, which mics or remotes it accepts, and its support label. A model moves from experimental to supported only after a real unit passes the add-a-camera test.

### My gear (owned units)

- **Per unit:** nickname, model, serial number, firmware version, the tested capability list with its test date, and notes.
- **Links between units:** which mic transmitter pairs with which camera, which BTA-1 sits on which Zoom, which FrameTap belongs to which Pocket.
- **Firmware watch:** the app records the firmware each unit was tested on and flags a unit whose firmware changed since, because DJI updates can break reverse-engineered control.
- **Show kits:** a saved set of units with roles and the show network, for example Recital kit: Pocket 4P close-up, Pocket 3 wide, GO 3S piano cam, iPhone handheld, two DJI Mic transmitters.
- **Pre-show check:** runs over the kit: each unit found, firmware unchanged, battery and storage where the device reports them, and manual tick-boxes for what it cannot read (mic batteries, internal recording on).

## Timecode and sync

Every clip ends up with matching time-of-day timecode in the Final Cut Pro export, from whichever of three layers works for that camera. The chirp is the layer that covers all four cameras and is ready for the first show; in-camera timecode is added per camera as it is proven.

| Layer | How it works | Covers | When |
| --- | --- | --- | --- |
| 1. In-camera timecode | iPhone: the iOS 26 timecode API stamps time of day from the clock. DJI: the camera already records timecode and OpenCine reads it; setting it to time of day (as DJI Mimo does) is not implemented anywhere yet | iPhone now; Pockets after a protocol capture | iPhone in the core app; DJI after the show |
| 2. LTC chirp | The iPad plays 2 seconds of LTC timecode audio before the first piece and after the bows; the Mac app decodes it from each clip’s audio and stamps that clip | All four cameras, including the GO 3S | Playback before the show; decoding after it |
| 3. Audio matching | Lines clips up by their sound, as Final Cut Pro’s multicam sync does | Everything with a microphone | Always available as the last resort |

**Chirp design and acoustic realities**

- **Encoder on the iPad:** a small LTC generator written for this app (biphase-mark audio, frame rate set to match the cameras). Writing it avoids statically linking the LGPL-licensed libltc into an iOS app.
- **Decoder on the Mac:** [libltc](https://x42.github.io/libltc/) (LGPL 3+), linked dynamically, reads the chirp from each clip.
- **Start and end chirps:** two known points per continuous recording let the editor measure and correct drift. DJI rates the Pocket 4’s built-in timecode at under one frame of drift over 8 hours, so drift mainly matters for cameras that only have the chirp.
- **Acoustic and file-split limits:** sound travels at ~343 m/s, so 10–20 m from iPad to stage adds 29–58 ms (~1–2 frames at 30 fps) before reverb, camera AGC/noise reduction, or Bluetooth speaker latency. **Audible does not mean decodable by libltc.** Cameras that split long takes (e.g. Pocket 3 at ~16 GB) also produce intermediate files with no chirp at either end.
- **Validation first:** during Phase 0 rehearsal, test actual `libltc` decoding of a test chirp alongside Final Cut Pro native audio matching (no clap slate at a live venue) at start, middle and end (including across file splits), and verify whether linking a DJI Mic transmitter replaces or preserves the camera’s built-in mic track.
- **Etiquette:** the chirp is a short buzz, so it plays only while nobody is performing.

**Timecode jam for DJI, later:** OpenCine already has a multicam timecode-jam engine that writes one start time to every ready camera and checks each camera’s running timecode. It needs a DJI target that can set timecode, which requires capturing the command DJI Mimo sends.

## Microphones and audio

The finished video should use one good microphone near the performer as its sound, recorded inside the microphone itself as a backup; camera audio is kept for syncing. DJI wireless mics fit best because both Pockets accept DJI transmitters directly over Bluetooth, with no receiver. The GO 3S cannot take any external microphone.

**Which mic works with which camera**

| Device | DJI Mic 2 / Mic Mini transmitter | DJI Mic 3 transmitter | Insta360 mics | Other mics | Source |
| --- | --- | --- | --- | --- | --- |
| Pocket 3 | Direct Bluetooth, up to 2 transmitters | Direct Bluetooth | Not listed | Through a receiver | [DJI Mic 2 transmitter](https://store.dji.com/product/dji-mic-2-tx-white), [DJI Mic 3 FAQ](https://www.dji.com/mic-3/faq) |
| Pocket 4P | Direct Bluetooth (Mic 2, Mic Mini) | Direct Bluetooth; two Mic 3 transmitters at once reported by owners | Not listed | Through a receiver | CineD Pocket 4 launch report; DroneXL firmware report |
| Osmo Action 6 | Mic 2: direct Bluetooth, up to 2 transmitters | Not listed by DJI | Not listed | Through a receiver | [DJI Mic 2 transmitter](https://store.dji.com/product/dji-mic-2-tx-white), [DJI Mic 3 FAQ](https://www.dji.com/mic-3/faq) |
| Osmo Nano | Mic 2: direct Bluetooth, up to 2 transmitters | Not listed by DJI | Not listed | Not confirmed | [DJI Mic 2 transmitter](https://store.dji.com/product/dji-mic-2-tx-white) |
| X6 | Not confirmed | Not confirmed | Mic Air, Mic, Mic Pro over Bluetooth; two transmitters at once | Not confirmed | [Insta360 Mic compatibility](https://onlinemanual.insta360.com/micair/en-us/operation-tutorial/connection-pairing/camera); Newsshooter, Insta360 Mic launch |
| GO 3S | Not supported | Not supported | Not supported | Not supported | [Insta360 GO 3S FAQ](https://onlinemanual.insta360.com/go3s/en-us/faq/compatibility/external) |
| iPhone | Direct Bluetooth or a receiver on USB-C | Direct Bluetooth or a receiver on USB-C | Bluetooth or receiver | Any USB-C mic | DJI and Insta360 mic pages |

**DJI Mic 3 features that matter here** ([DJI Mic 3 support](https://www.dji.com/support/product/mic-3)): 32-bit float internal recording on each transmitter (up to 43 hours in single-file mode), built-in timecode, up to four transmitters and eight receivers working together, and a receiver that can act on its own as a timecode generator.

**Recommended live-event audio setup**

1. **Performer mic:** a transmitter on or near the instrument or music stand, linked directly to the Pocket 4P, with internal 32-bit float recording on. That internal file becomes the master track in the edit, safe from wireless dropouts and clipping.
2. **Room mic:** a second transmitter near the front row for audience reaction and applause, linked to the Pocket 4P as its second channel or to the Pocket 3.
3. **Every camera keeps its own microphone recording too** (verify on hardware whether linking a DJI wireless transmitter replaces the Pocket’s internal mic track unless dual-track/internal backup is configured), for the chirp and for audio matching. The GO 3S only ever has its built-in microphone.

**In the app**

- **Level meters per camera:** OpenCine already reads live audio levels from DJI cameras in dBFS, so each Pocket tile can show its meter and warn on silence or clipping. The iPhone reports its own levels.
- **Pre-show checklist:** mic batteries charged, internal recording on, each transmitter linked to the right camera. The app cannot read or control the transmitters directly; no open protocol for that was found.
- **AI editor:** uses the master mic file as program audio, stamped with timecode from the mic itself where it has it, or from the chirp; camera audio is used only to line things up.

**Zoom recorders**

A Zoom recorder near the stage is a strong master-audio source, but Zoom keeps its remote control inside its own apps, so in this app it joins as a timecoded audio device rather than a controlled one, at least at first.

- **Remote control:** compatible Zoom recorders need Zoom’s BTA-1 Bluetooth adapter, and are then driven by Zoom’s own apps. Zoom Handy Control & Sync runs up to 10 recorders from one iPhone or iPad and writes synchronized timecode into their files; it supports the H2essential, H4essential, H6essential, H5studio and H6studio ([Zoom](https://zoomcorp.com/en/us/software-product-page/software-sub-cat/handy-control-sync/)). F3 and F6 have their own control apps.
- **No open protocol:** no published SDK or community reverse-engineering of the BTA-1 link turned up. Controlling a Zoom from this app would mean capturing that protocol, the same kind of work the DJI projects did.
- **Timecode:** with a BTA-1, the H4essential, H6essential, H5studio, H6studio, F3 and F6 can take wireless timecode from Atomos UltraSync BLUE ([Zoom BTA-1](https://zoomcorp.com/en/us/accessories/power-accessories/BTA-1)). Without it, the chirp lands on the recorder’s audio like on every camera.
- **Range:** Zoom quotes about 10 m for the BTA-1 indoors, so the iPad must sit fairly close to the recorder.
- **Plan:** use Zoom’s app in Split View for the first shows; add a Zoom driver later only if capturing the BTA-1 protocol proves practical. The AI editor treats the Zoom file as master audio either way.

**Open audio integration note:** DJI Mic models (Mic 2, Mic 3, Mic Mini) and Zoom BTA-1 adapters (such as Zoom H4 and Q8n-4K) remain future integration targets tracked in `docs/future-work.md`.

## AI features

The AI editor comes first because it works on footage after the fact, where a bad choice is undone with a click; the live director comes later and can only make moves that cannot lose a shot.

### AI editor (Mac, after the show)

1. **Ingest:** copy clips from each camera, decode the chirps, stamp common timecode, and fall back to audio matching where a chirp is unreadable.
2. **Analyse locally on the Mac Studio:** per second and per camera, compute faces and people in frame, sharpness, motion and obstruction (Apple’s Vision framework), and from the audio, loudness, onsets, silence and applause (Apple’s SoundAnalysis framework).
3. **Decide:** a model receives the compact per-second timeline, the recital program and a few still frames per piece, and returns a cut list with a reason for each cut. Fixed rules then enforce minimum and maximum shot lengths and never cut to an out-of-focus or blocked angle.
4. **Export:** an FCPXML file that opens in Final Cut Pro as a multicam clip with every angle kept, plus the AI’s cut as editable angle switches.
5. **Extras:** a 60-second highlight reel, a vertical cut, and title cards from the show program.

**Cost and privacy:** runs **100% locally on Apple Silicon macOS** (Apple Vision/SoundAnalysis + a local VLM/LLM). Live performance footage may include minors, so video and still frames never leave the machine.

### Live director (iPad, before later shows)

- **What it may do:** switch the Pocket 4P between its 1x and 3x lenses, choose built-in tracking modes, and follow a shot plan drafted from the program and approved before the show. OpenCine’s DJI integration already includes program zoom, a tracking box and gimbal targets to build on.
- **Guardrails, fixed in code:** it can never stop a recording; one camera, the Pocket 3 by default, stays locked on the wide shot; it only uses capabilities the add-a-camera test confirmed; the operator can pause it with one tap.
- **Known conflict:** a DJI camera takes one controller at a time, so the app and DJI’s FrameTap remote cannot both drive the Pocket 4P.

## Risks and proof test

The first show runs on existing free apps, so the proof test is a home rehearsal of that kit rather than new code; it also answers the questions the custom app depends on.

### Show kit to test (no new code)

- **iPad:** OpenPocketCine (TestFlight) in Multiview on the 5 GHz show network (channel 149), controlling Pocket 4P, Pocket 3 and Osmo Nano. The reference iPad mini 5 meets the iOS 17 minimum and held all three previews stably on 2026-12-21.
- **GO 3S (set aside for first show):** Multicam failed to connect cleanly to the GO 3S on 2026-12-21 and was deemed unreliable for the first show; swapping in the Osmo Nano removed the need for Multicam and Split View. If the GO 3S is ever used in Phase 0, start it manually / via its Action Pod (~5 m range).
- **iPhone:** the Camera app, started by hand.
- **Sync:** an LTC timecode chirp played before the first piece and after the bows, backed by Final Cut Pro audio matching (no clap slate at a live venue).

### Proof-test checklist

- [x] Pocket 4P, Pocket 3 and Osmo Nano all join the Mudi 7 `SHOW` network (channel 149, client isolation off, 802.11k/v off, no internet required) from OpenPocketCine and show stable live previews together *(Pockets verified 2026-12-20; Osmo Nano added and all 3 DJI cameras verified stable together on iPad mini 5 on 2026-12-21)*
- [ ] Group record starts and stops all three DJI cameras (Pocket 4P, Pocket 3, Osmo Nano); check each camera body, not just the app *(2026-12-20: Pocket 4P starts/stops cleanly alone and via Multiview `…` menu; Pocket 3 Multiview `…` → Record was intermittent — 1 timeout with `"No confirmation · check camera"` and body stopped, followed by 2/2 successes; bottom Multiview button consistently stops both simultaneously once rolling, but does not start recording—workaround for Phase 0 is starting per-tile or on-body; still need 3-camera record test including Nano; investigate in Phase 1a Chunk 2)*
- [ ] ~~Multicam pairs the GO 3S through GPS Remote and starts and stops it reliably 10 times in a row~~ *(2026-12-21: **failed** — Multicam did not connect cleanly to GO 3S and was judged unreliable for the first show; swapped GO 3S for Osmo Nano in OpenPocketCine, eliminating Multicam and Split View for Phase 0; GO 3S driver still needs hardware investigation in Phase 1a Chunk 3)*
- [ ] ~~OpenPocketCine and Multicam both stay connected while side by side in Split View~~ *(N/A for Phase 0 after swapping GO 3S for Osmo Nano; all 3 DJI cams run inside OpenPocketCine alone)*
- [ ] A 60-minute run (Pocket 4P, Pocket 3, Osmo Nano, iPhone 18 Pro Max): batteries, heat (especially Osmo Nano bare vs Vision Dock), storage, file splits and connection drops on every camera
- [ ] Check whether linking a DJI Mic transmitter replaces the Pocket’s internal audio track
- [ ] Measured sync test: play a test LTC chirp before and after; verify actual `libltc` decoding and Final Cut Pro multicam audio alignment at start, middle and end across all four angles (including across split files)

### Risks

| Risk | Effect | Mitigation |
| --- | --- | --- |
| Reverse-engineered DJI control breaks after a DJI firmware update | Pockets stop responding to the app | Hold camera firmware at a tested version before a show; check bodies before trusting the app |
| GO 3S start/stop is a toggle with uncertain state | It can end up stopped while others record | Treat unknown as unknown; check its light; start it by hand if in doubt |
| Two apps in Split View lose Bluetooth or Wi-Fi when one is in the background | A camera drops mid-show | Rehearsal test; fallback is starting that camera by hand |
| Crowded Wi-Fi in the venue | Previews stutter or controls lag | Use 5 GHz on the Mudi 7, on a channel from 149 to 165: the Nano’s 5 GHz Wi-Fi only covers 5.725 to 5.850 GHz. Record never depends on preview |
| ~~Free Apple developer account~~ | Resolved 2026-12-20: paid developer account active | Development builds last up to a year (provisioning profile) |
| OpenCine is large and still a source candidate | Upgrades may break the custom app | Pin a tested commit; upgrade only between shows |

## Build plan

The first show is filmed with existing free apps, so no custom code has to be ready in two weeks; the custom app is then built in four gated phases, starting right after the show.

| Phase | When | Contents | Gate |
|---|---|---|---|
| **0. Show kit, no code** | now to the show | OpenPocketCine on iPad; Multicam for the GO 3S; Mudi 7 network setup; full home rehearsal; start Mac sync/FCPXML experiment on rehearsal clips | Checklist passes before the show |
| **1a. Core 4-camera app** | right after the show | App built on OpenCine; DJI Pockets, GO 3S and iPhone drivers; separate Start All / Stop All and recovery; LTC chirp & pre-show checklist | One app runs the 4 recital cameras (Pocket 4P, Pocket 3, GO 3S, iPhone) through **two** consecutive full-length rehearsals with deliberate disconnects |
| **1b. Extra cameras & inventory** | after Phase 1a gate | Action 6, Nano and X6 BLE drivers (each qualified independently); full data-driven catalog, owned units, accessory links and firmware watch | Extra cameras qualified per driver; inventory and firmware watch working |
| **2a. Sync & FCPXML (Mac)** | starting with Phase 0 footage | Measured sync (chirp decode + audio matching), drift across file splits, deterministic FCPXML multicam export | Final Cut Pro imports an editable 4-angle multicam timeline synced to master audio at start, middle and end |
| **2b. AI editor (Mac)** | on synced footage | 100% local on Apple Silicon macOS: Vision/SoundAnalysis + local VLM/LLM cut list with guardrails; highlights, vertical cut | Editable AI angle switches added to the FCPXML timeline that the editor keeps after review |
| **3. Later shows** | before the next recital | Live previews (one low-res stream at a time with degradation on A12); DJI timecode jam; Zoom control research; live director | Rehearsal passes with guardrails |

*Every chunk inside a phase: plan, build, adversarial review, fix; out-of-scope findings are filed as future work.*

**Phase 1a chunks, in order** (hardware feasibility first for the 4 recital cameras; each planned, built, reviewed adversarially and fixed before the next starts):

1. **Project skeleton:** an Xcode app that depends on a pinned OpenCine commit and builds for iPhone and iPad, plus an early macOS CI job running `scripts/check-pin.sh --strict`, `scripts/build.sh`, and `scripts/test.sh` on PRs once `Package.resolved` is committed.
2. **DJI Pockets on Mudi 7:** OpenCine’s DJI session wrapped behind the driver interface, station-mode join on Mudi 7 (one Pocket, then both), reconnect recovery, and a minimal single-kit config (no full catalog yet).
3. **GO 3S Bluetooth driver:** Multicam’s GPS Remote peripheral code ported (MIT), tested concurrently with both Pockets on the iPad mini 5, enforcing the strict unknown-state rule and foreground/awake behavior.
4. **Start All / Stop All, status and recovery:** OpenCine’s `RecordPlan.make` (not `RecordAll`’s toggle default) with separate Start All and confirmed Stop All, partial-failure isolation, dark low-brightness UI, keep-awake, disconnect recovery, and Pocket level meters.
5. **iPhone camera mode:** split into three verified steps — continuous fragmented recording (`movieFragmentInterval`, thermal/interruption handling), remote control & reconnect over Mudi 7 (with manual IP fallback), and iOS 26 time-of-day timecode + drift check in FCP.
6. **Chirp and pre-show check:** custom iOS LTC chirp generator (shaped by Phase 0 `libltc` decode and FCP audio-sync results; no clap slate at a live venue) plus the pre-show kit checklist.
7. **Home rehearsals (Phase 1a gate):** **two** consecutive full-length runs of the 4-camera kit including deliberate controller disconnects, kills, and restarts.

**Phase 1b chunks** (after Phase 1a passes its gate):

- **Extra BLE cameras:** port Action 6, Nano, and X6 drivers as independent sub-tasks.
- **Full catalog and gear inventory:** expand the minimal kit into the data-driven catalog, owned units, accessory links, and firmware watch.

**Effort:** the app reuses most of the hard camera code, so the bulk of the new work is the GO and iPhone drivers, the inventory, the chirp, and the review passes on each chunk.

## Open design questions

Each question has a default, so work can continue if it stays open.

| Question | Why it matters | Default if unanswered |
| --- | --- | --- |
| Venue seating distance and line of sight | Affects Bluetooth range and chirp loudness | Seat within a few rows of the tripods |
| Stage camera and mic placement | Decides where compact cameras and performer mics sit | Coordinate with venue; otherwise tripods at front edge |
| Audio recorder and wireless mic inventory | Shapes audio setup and whether timecode comes from the mic | Plan around DJI transmitters on the Pockets plus the chirp |
| Baseline controller iPad | Screen size for four tiles plus previews | Settled: iPad mini 5 (A12) as baseline target |
| One shared recording format for all cameras? | Cleaner multicam edit | 4K at 30 fps everywhere |
| Apply for the Insta360 SDK? | Could give the GO 3S better control than GPS Remote, if Insta360 approves | Not now; revisit after the first show |
| Which model powers the AI editor: local on-device, or cloud API? | Cost, quality and privacy (footage contains minors) | Settled: 100% local on M4 Max Mac Studio (Vision/SoundAnalysis + local VLM/LLM) |
| Final Cut Pro, DaVinci Resolve, or both? | Export format | Final Cut Pro (FCPXML) |
| Contribute the GO and iPhone drivers back to OpenCine and Multicam? | Shared maintenance, public code | Keep private until it works, then decide |
| Paid Apple developer account now or later? | Free builds expire after 7 days | Settled: paid account active since 2026-12-20 |

## Sources

Repositories cloned and read on 2026-12-20:

- [OpenCine](https://github.com/erik-sutton95/OpenCine): DJI integration, multicam engine and timecode-jam docs
- [OpenPocketCine](https://github.com/erik-sutton95/OpenPocketCine): supported cameras, Multiview, multicam networking research
- [OpenInstaCine](https://github.com/erik-sutton95/OpenInstaCine): Insta360 Luna support only
- [Multicam: Action Cam Remote](https://github.com/dstrat28/action-multicam-remote): camera-support matrix, GO 3S limits, Insta360 SDK notes
- [Kaze for DJI](https://github.com/brianmerchant/Kaze-for-DJI): Pocket 3 protocol reference
- [osmo-pocket-mac](https://github.com/jgalea/osmo-pocket-mac): Pocket 4 station-mode control
- [Cam Control for DJI Osmo](https://github.com/prwhite/djibt): DJI Action multi-camera control

Vendor and reference pages:

- [Apple AVCaptureTimecodeGenerator](https://developer.apple.com/documentation/avfoundation/avcapturetimecodegenerator)
- [libltc](https://x42.github.io/libltc/)
- [DJI Mic 3 support](https://www.dji.com/support/product/mic-3) and [DJI Mic 2 transmitter](https://store.dji.com/product/dji-mic-2-tx-white)
- [Insta360 GO 3S external devices FAQ](https://onlinemanual.insta360.com/go3s/en-us/faq/compatibility/external)
- [Zoom Handy Control & Sync](https://zoomcorp.com/en/us/software-product-page/software-sub-cat/handy-control-sync/) and [Zoom BTA-1](https://zoomcorp.com/en/us/accessories/power-accessories/BTA-1)
- [GL.iNet Mudi 7](https://www.gl-inet.com/en-us/collections/travel-routers/products/gl-e5800)
