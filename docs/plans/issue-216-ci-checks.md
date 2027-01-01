# Workflow pins and timecode checks (#216)

## Goal

Address the stale workflow references and missing fuzz tests under #213.
Leave the security monitor open for its own scan of main.

## Changes and acceptance criteria

- Pin the remaining 12 shared workflow calls and their helper references to
  `c48b7b5c3eb1c355d8cbec75ffbc03d03e6cccbb`, the revision already in the PR gate.
  Check all workflows with actionlint and online zizmor.
- Run 10,000 iterations on synthetic timecodes with Swift libFuzzer on Linux.
  Check the frame index, the 80-bit round trip and rejection of both a single flipped bit and an invalid decimal digit.
  Keep the harness outside the shipping packages.

## Repeat the check

Use the commands in the `fuzz-ltc` job in [ci.yml](../../.github/workflows/ci.yml)
from the repository root with a Linux Swift 6 toolchain that includes libFuzzer.
Apple Swift 6.4.4 on this Mac rejects `-sanitize=fuzzer`.
GitHub discards the runner after the job. For a crash, copy the value after
`Base64:` in the libFuzzer log into `INPUT_BASE64`. On Linux, replay the exact
input with the same build in a fresh directory.

```sh
printf '%s' "$INPUT_BASE64" | base64 --decode > case.bin
/tmp/fuzz-ltc case.bin
```

## Limits

A test run cannot change the repository age, require PR reviews, or supply past approvals.
The owner must decide which branch rules to enforce and who can review a solo maintainer's changes.
Only a new scan of main can establish which alerts remain.

## Review

Claude found a missing workflow compatibility check and a gap in the developer guide.
I compared the inputs, secrets, permissions and helper pins of all 16 calls with
the shared workflows at the new revision. The milestone planner still needs
`models: read`. The security monitor dropped `contents: read`, so its caller now omits it.
The developer guide links to the Linux check.

A second Claude review led to the replay steps and the invalid-digit check.
Recheck the pinned revisions when the shared workflow branch moves.

Xcode 27.3 passed the Swift type check. Swift 6.2.4 on Linux completed 10,000 runs.
Actionlint passed. Online zizmor went from 12 reference mismatches to zero findings
under the repository settings. Event-specific workflows still need their next GitHub run.
