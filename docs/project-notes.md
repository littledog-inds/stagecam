# Project notes — history, requirements and context

What we worked out in conversation that isn't a design decision as such, so it isn't lost when
the chats are. `design.md` stays the source of truth for the design; this file holds the
background, the working agreements and the session log. Last updated 2026-12-20.

## Where this came from

Jim wants to film his daughter's live music performances (recitals) with several cameras at
once. The question started as "how do I control more than one camera?"; the answer for the
first show was "start them all, record everything, sync in the edit", and the app grew from
"can we build one?".

Conversations (claude.ai, Jim's account):
- Design: "Multi-camera live capture" (2026-12-20) —
  https://claude.ai/chat/5efc92b9-6bb1-3af9-8685-51883063ebaa (produced the design doc)
- Phase 1 chunk 1 and repo setup: the follow-on chat on the Mac (2026-12-20)
- Original design doc (Claude Doc, rev 47): https://claude.ai/artifact/J8FzR16UdDA3rphDRP82em —
  superseded by `docs/design.md`

## Requirements in Jim's words (as raised, in order)

1. Control several cameras at once: start/stop all, per-camera status.
2. A sync beep / slate; timecode across all devices.
3. Live video previews.
4. A separate controller: iPad (mini) rather than the iPhone, so the iPhone is a camera.
5. Onboard other cameras later, mainly DJI and Insta360 families.
6. AI features that "get creative with camera control" (became: AI editor first, live director
   with guardrails later).
7. Microphones (DJI, Insta360), possibly Zoom recorders.
8. An inventory of his Insta360, DJI and Zoom products.
9. Don't reinvent the wheel: check existing apps and GitHub first.

## Working agreements

- **Process:** plan → chunk → build → adversarial review per chunk → fix in-scope findings →
  file out-of-scope as future work (`development.md`). Cheap unreviewed AI code is "AI slop, not
  useful tested software"; token spend should reflect the process.
- **Research first, don't waste tokens:** Jim likes brainstorming, answering questions and having
  Claude do the research; check for existing tools before building anything.
- **Builds happen in Claude Code on the Mac** (decided 2026-12-20). A claude.ai chat linked to
  the Mac runs commands in an isolated Linux VM with only the project folder mounted: it can
  write files but cannot run Xcode, Swift or the iOS SDK, so it can't verify a build.
- **Models:** Opus for routine chunks. Fable (the stronger, pricier model) was suggested for the
  hard protocol-porting chunks (3–4) and for adversarial reviews, so the reviewer is genuinely
  independent of the author. Jim hasn't decided; ask before switching.
- **Agent entry file:** Jim uses `AGENTS.md` (current Claude Code reads it), local-only by his
  org's `.gitignore` policy; everything durable lives in `docs/`.
- **GitHub:** repo `littledog-inds/multicam`, with the org's default workflows (PR lifecycle
  gate, acceptance-criteria checkoff, milestone sync, triage, secret scan). Push, PRs and issues
  only with Jim's go-ahead. Open question: whether each chunk becomes a GitHub issue with its
  acceptance criteria and each phase a milestone (fits the org workflows; not set up yet).

## Hardware details

- **Controller:** iPad mini 5th generation, part MUQY2LL/A (Early 2019, 64 GB, Wi-Fi, gold), A12,
  iPadOS 26 is its last release. A newer iPad mini (Wi-Fi model from $699, N1 chip with Wi-Fi 7
  and Bluetooth 6) only if the app proves useful. An "iPhone Duo" was considered and rejected as
  a dedicated controller.
- **Mac:** Mac Studio (M4 Max) with Xcode; paid Apple Developer Program account since
  2026-12-20.
- **Show network:** GL.iNet Mudi 7 travel router (`192.168.8.1`), SSID **`SHOW`** (5 GHz only, channel 149, 80 MHz `802.11ax`, pure `WPA2-Personal`, `random_bssid` off, **802.11k/v fast roaming off** (`ieee80211k=0`, `bss_transition=0`), AP/LAN isolation off, `br-lan` multicast snooping off, 12h DHCP leases). Re-apply or verify anytime with `scripts/configure-mudi7.sh` (`--verify`, `--keep-key`, or interactive passphrase; no passwords stored in git).
- **Cameras on hand** (a subset per show): DJI Osmo Pocket 3, Osmo Pocket 4P, Osmo Action 6,
  Osmo Nano; Insta360 GO 3S, X6; iPhone 18 Pro Max. GO 3S has its Action Pod.
- Still unknown: which mics and Zoom recorders Jim owns (design › Open questions).

## Practical notes for shows (from the design conversation)

Not app requirements, but they matter on the night and some become pre-show checklist items:

- **Roles that worked on paper:** Pocket 4P on a tripod for the close-up (60 mm f/1.8 tele;
  Spotlight Follow on a registered subject; FrameTap can aim it from the seat but conflicts with
  app control); Pocket 3 on a tripod for the wide (the fallback angle); GO 3S clipped somewhere
  unusual, e.g. near the piano or a music stand (ask the venue); iPhone handheld.
- **Same frame rate everywhere** (default 4K30). **Lock exposure** on tripod cameras: stage
  spotlights fool auto exposure.
- **Power:** tripod Pockets on power banks (the Pocket 3 records while powered). Test the GO 3S
  battery on a full-length run; it's the smallest.
- **Long takes:** the Pocket 3 splits files at about 16 GB with no loss; several clips is normal.
- **Audio:** one source for the whole video (the closest camera or the mic), not switching.
- **Only one controller per camera:** fully close DJI Mimo and the Insta360 app on *every* nearby phone/iPad.
- **Pocket 4P stuck BLE / station-mode recovery:** if Pocket 4P stops advertising on Bluetooth and neither a normal power-cycle nor *Settings → Wireless Connection → Reset Connection* restores it, **hold the physical Record button on the Pocket 4P for 10 seconds** for a deeper reboot.
- **Mudi 7 802.11k/v fast roaming must stay OFF (`ieee80211k=0`, `bss_transition=0`):** leaving them enabled caused Pocket 3 live preview to flicker and constantly reconnect in Multiview even with 0 Wi-Fi `tx failed`. Turning both off immediately stabilized dual Pocket 4P + Pocket 3 previews on the iPad mini 5.
- **Backup start/stop:** a DJI Mic 2 or Mic Mini 2S link button can start and stop recording on
  a Pocket 4-series camera it is connected to.
- **External timecode option:** the Pocket 4P accepts a Tentacle Sync E mkII; the Pocket 3 via a
  timecode cable on USB-C. Not needed with the chirp.
- **Seat and screen:** sit within a few rows of the tripods (GO 3S range is about 5 m from its
  remote; expect similar from the iPad). **The app must be dark and work at low brightness** so
  it doesn't bother the audience: a UI requirement for every controller screen.
- **Home rehearsal the week before**, full length, every camera, then sync in Final Cut Pro.
  Use the app at a show only if it passed the rehearsal; otherwise start cameras by hand.

## Other tools looked at and set aside

Besides the ones in `design.md` › "Existing tools":
- **Final Cut Pro for iPad + Final Cut Camera:** real live multicam for up to four cameras, but
  only iPhones/iPads, so the DJI and Insta360 cameras can't join.
- **Camera Tools for DJI** ($7.99): controls the Pocket 3, but group control over Bluetooth only
  for Action 4/5 Pro/6 and Osmo 360; no Pocket 4/4P.
- **BT Cam:** many brands incl. GO 3S and DJI Action/360, not the Pockets.
- **multicam-controller** (a Mac app on GitHub): appeared to list the Pocket 3; not evaluated
  (fetch limits at the time).
- **DJI's Osmo GPS controller BLE protocol** (dji-sdk demo): covers Action/360 models, not the
  Pockets.

## Session log

**2026-12-20, design chat.** Research, design doc (rev 47), phases 0–3, Phase 1 chunk list.
Show-kit plan for the first show (about two weeks out) using existing apps only.

**2026-12-20, chunk 1 chat.**
- Pinned OpenCine at `936570cc` (the commit OpenPocketCine's shipping build pins).
- Built the skeleton: thin Xcode app plus the `MulticamKit` package, iOS 26.0, universal,
  Swift 6, signing via a local xcconfig.
- Ran an independent review by reading, since no compiler was available: 1 blocker, 1 major and
  several minor findings, all fixed (see the chunk 1 plan's Review section).
- Jim switched to the paid developer account mid-session, and decided builds move to Claude Code
  on the Mac.
- A separate process created the GitHub repo and added the org workflows and the baseline
  `.gitignore`.
- Fixed that `.gitignore`, which had hidden `Package.resolved`.
- Moved the rules into `docs/development.md`; `AGENTS.md` is the local entry point.
- Chunk 1 status: awaiting its first real build. Next step: the Handoff section of
  `plans/phase1-chunk1-skeleton.md`.
- Unresolved from the chat: Jim asked whether Claude could use "Rex". Claude found no tool,
  connector or plugin by that name, and Jim didn't say what it is. If it's a tool he uses, note
  it here.

**2026-12-20, plan review & Phase 0 Mudi 7 / Pocket hardware diagnostics.**
- Ran an independent plan review + Codex (`gpt-6.3-astra`) review; revised Phase 1 into Phase 1a
  (4-camera hardware-first core, 2 consecutive fault-injected rehearsals, early macOS PR CI) and
  Phase 1b (Action 6/Nano/X6 + full gear catalog), split Phase 2 into 2a (Sync + FCPXML) and 2b
  (100% local AI editor on M4 Max Mac Studio), removed clap-slate assumptions, and replaced
  OpenCine's `RecordAll` `.strict`/stop-if-any toggle with explicit Start All & confirmed Stop All
  on `RecordPlan.make(..., policy: .eligibleSubset)`.
- Configured and verified the Mudi 7 `SHOW` 5 GHz profile (`scripts/configure-mudi7.sh`, 25/25
  live UCI/bridge checks passing). Confirmed via SSH that GL.iNet 4.9+ Main Network has AP
  isolation off (`isolate=0`) and `br-lan` multicast snooping off (`0`), and that 5 GHz and 6 GHz
  cannot run simultaneously on the Mudi 7 chipset.
- Installed OpenPocketCine TestFlight (`https://testflight.apple.com/join/1tmt3aEB`) on the iPad
  mini 5 and tested **Pocket 4P + Pocket 3 over `SHOW`** (accessed via top-right Multiview grid
  icon, since tapping a camera on *Your cameras* defaults to single-camera AP mode):
  - Confirmed peer-to-peer LAN works (`Mac 192.168.8.167` ↔ `iPad 192.168.8.175`, 0% loss).
  - Pocket 4P (`192.168.8.203`, 600 Mbps 802.11ax) and Pocket 3 (`192.168.8.187`, 433 Mbps
    802.11ac) both joined `SHOW` and stayed connected with `0 tx failed`.
  - **Pocket 4P BLE recovery:** Pocket 4P disappeared from Bluetooth after an interrupted handoff;
    normal restart and *Wireless Connection → Reset Connection* did not recover it, but **holding
    the Pocket 4P physical Record button for 10 seconds** forced a deeper reboot and immediately
    restored BLE discovery. (OpenPocketCine's *"Turn off DJI Frame Tap"* prompt is just its 20s
    scan-timeout reminder about DJI's physical remote accessory.)
  - **Pocket 3 preview stability:** Initially Pocket 3's preview flickered and constantly
    reconnected (and earlier dropped twice after 30s waiting on DHCP before succeeding on attempt
    3), even while `logread` showed `0 tx failed`. Disabling **802.11k/v (`ieee80211k=0`,
    `bss_transition=0`)** on `SHOW` immediately fixed Pocket 3—both Pocket 4P and Pocket 3
    streamed smoothly side-by-side on the iPad mini 5 (A12) with no flicker or disconnects.
  - **Recording findings (both cameras on latest firmware as of 2026-12-20):** Physical record on
    both Pockets updates OpenPocketCine live; starting and stopping **Pocket 4P alone** (and via
    its Multiview `…` menu, confirmed by the red preview border) works cleanly; starting and
    stopping **Pocket 3 alone** works; **Multiview Stop stops both Pockets simultaneously**.
    However, inside Multiview with both cameras, tapping `…` → Record on **Pocket 3** is
    **intermittent**: one attempt printed `"Waiting for camera confirmation"` then timed out with
    `"No confirmation · check camera"` (pinned OpenCine `RecordAll.swift`
    `.timedOut`/`.outcomeUnknown`) with the **Pocket 3 body staying stopped**, while two follow-up
    tests succeeded (`2/3`). Even with stable previews, the **bottom Multiview Record button
    consistently does not start recording** (though it reliably stops both cameras simultaneously
    once recording is initiated from the camera bodies or individual tile/preview windows;
    OpenPocketCine uses `RecordAll.policy = .strict`). Validates our Phase 1a design to use
    `RecordPlan.make(.start, policy: .eligibleSubset)` without gating on live video, and flags
    Pocket 3's intermittent station-mode Multiview start-record confirmation for investigation in
    Chunk 2 (explicit DJI start commands can also offer safe retry, unlike GO 3S's toggle).

**2026-12-21, Phase 0 GO 3S / Osmo Nano hardware check.**
- Tested *Multicam: Action Cam Remote* with the Insta360 GO 3S on the iPad mini 5: it did not
  connect cleanly and was judged unreliable for the first show.
- Swapped the GO 3S out for the **DJI Osmo Nano** for the first-show kit. Because `SHOW` is
  already on 5 GHz channel 149 (5.725–5.850 GHz, the Nano's band), all three DJI cameras
  (**Pocket 4P + Pocket 3 + Osmo Nano**) joined `SHOW` and appeared stably together in
  **OpenPocketCine Multiview** on the iPad mini 5 — removing Multicam and Split View from Phase 0.
- Deferred the 60-minute rehearsal (3:25 AM) and pivoted to Phase 1a Chunk 1 build/test on the Mac.

**2026-12-21, Phase 1a Chunk 2 live hardware log (iPad mini 5 + Pocket 4P + Pocket 3 + Osmo Nano).**
- All 3 DJI cameras connected simultaneously to **StageCam** (`Pocket 4P 192.168.8.203`, `Pocket 3 192.168.8.187`, `Osmo Nano 192.168.8.171`).
- `session.log` captured real wire timings: Osmo Nano `startRecording` ACK `135 ms` / confirm `715 ms`, `stopRecording` ACK `22 ms` / confirm `2054 ms`; Pocket 4 Pro `startRecording` ACK `587 ms`, `stopRecording` ACK `21 ms` / confirm `1203 ms`.
- Caught and fixed a Pocket 4 Pro retransmit race (`300 ms` retransmit arrived 10 ms after Pocket 4 Pro started recording and replied `0xDF`, falsely rejecting the start): raised default retransmit delay to `1200 ms` and ignored late duplicate replies once `0x00` ACK lands.
- Captured the Pocket 3 Multiview start-record timeout root signature (`docs/future-work.md` #14): after `completeRegistration()` ran while `0x00/0x8E` fired during `identityOnly`, Pocket 3 kept sending `0x02/0x80` telemetry while ignoring all outbound `pktType 0x05` commands (`0x8E` and `0x02/0x02`) until reconnect.
- Made StageCam router- and SSID-agnostic (no hardcoded `"SHOW"` or `"Mudi 7"` in UI/defaults) and added automatic Bluetooth → Wi-Fi re-join on `Connect` when a power-cycled DJI camera drops back to AP mode. Note: DJI Pocket 3 / 4 Pro / Nano shut down BLE when fully powered off, so show practice is **Auto Power Off = Never** or USB-C power.

## Next steps (pick up here)

### Track A — Phase 0 (first recital prep, existing apps)
1. **3-camera start/stop check:** verify starting/stopping all 3 DJI cameras (Pocket 4P, Pocket 3,
   Osmo Nano) from OpenPocketCine Multiview on physical camera bodies (per-tile `…` menu + bottom
   Stop button).
2. **60-minute home rehearsal (Pocket 4P, Pocket 3, Osmo Nano, iPhone 18 Pro Max):** test
   batteries, heat (especially Osmo Nano standalone vs Vision Dock), storage, ~16 GB file splits,
   whether linking a DJI Mic transmitter replaces the Pocket's internal mic track, and measured
   `libltc` chirp decode + Final Cut Pro multicam sync at start, middle, and end (start Phase 2a
   Mac sync/FCPXML experiments on these clips).
3. **OpenPocketCine Multiview workaround:** start cameras via each tile's `…` menu (or camera
   bodies); Multiview's bottom button stops rolling cameras together. Keep
   `scripts/configure-mudi7.sh --verify` handy to confirm `SHOW` settings before the show.

### Track B — Phase 1a (our custom app, Chunk 1 Mac handoff)
1. Point `xcode-select` to Xcode (`sudo xcode-select -s /Applications/Xcode.app/Contents/Developer`;
   currently set to `/Library/Developer/CommandLineTools`).
2. Run the first-session setup from `AGENTS.md` (install `.claude/agents/adversarial-reviewer.md`,
   `.claude/commands/chunk.md`, `chmod +x scripts/*.sh`).
3. Record `xcodebuild -version` in `docs/plans/phase1-chunk1-skeleton.md`, then run
   `scripts/build.sh` and `scripts/test.sh`; fix any issues and run `adversarial-reviewer`.
4. Create `Config/Local.xcconfig` (Team ID + bundle-ID prefix), verify the skeleton app on the
   iPad mini 5 and iPhone, commit both `Package.resolved` files, add the early macOS PR CI job,
   and mark Chunk 1 Done in `docs/plans/README.md`.
5. Start **Chunk 2 (DJI Pockets on `SHOW`)** on a branch/PR and inspect pinned OpenCine's Pocket 3
   start-record confirmation path to see why Multiview start timed out intermittently.

### Open questions still to answer when convenient
- Exact show date, venue, seating distance, and whether stage placement is allowed.
- DJI Mic model/count (Zoom models confirmed 2026-12-21: **Zoom H4** recorder + **Zoom Q8n-4K** video camera, both with **BTA-1** Bluetooth adapters; logged in `docs/future-work.md` #13).
