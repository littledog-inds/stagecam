---
description: Run the plan → build → adversarial review → fix loop for the next (or a named) chunk
argument-hint: "[phase-chunk, e.g. 1-2]  (default: the next chunk in docs/plans/README.md)"
---

Work on chunk $ARGUMENTS of the StageCam app (if no argument, the first chunk in
`docs/plans/README.md` that is not "Done").

Follow the process in `docs/development.md` › "Engineering workflow" exactly:

1. Read `docs/development.md`, `docs/design.md`, `docs/plans/README.md`, `docs/future-work.md` (items
   owned by this chunk), and the previous chunk's plan file.
2. If the chunk has no plan file, write `docs/plans/phase<N>-chunk<M>-<slug>.md` first and present
   a short summary of its decisions and acceptance criteria before building, unless every
   decision follows directly from the design doc.
3. Build it in small steps, running `scripts/build.sh` and `scripts/test.sh` as you go.
4. Launch the `adversarial-reviewer` agent with the plan file path and `git diff` of the chunk.
5. Fix every in-scope finding; rebuild and retest. File out-of-scope findings in
   `docs/future-work.md`. Re-run the reviewer if the fixes were substantial.
6. Fill in the plan file's "Review" section (findings and what was done), mark the chunk in
   `docs/plans/README.md`, and commit with a message that says what was verified and how.
7. If acceptance needs real hardware (cameras, the iPad mini), stop there and give the operator exact
   steps to run and what to report back.
