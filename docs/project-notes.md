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
- **Show network:** GL.iNet Mudi 7 travel router (`192.168.8.1`), SSID **`SHOW`** (5 GHz only, channel 149, 80 MHz `802.11ax`, pure `WPA2-Personal`, `random_bssid` off, AP/LAN isolation off, `br-lan` multicast snooping off, 12h DHCP leases). Re-apply or verify anytime with `scripts/configure-mudi7.sh` (`--verify`, `--keep-key`, or interactive passphrase; no passwords stored in git).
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
- **Only one controller per camera:** fully close DJI Mimo and the Insta360 app.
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
