# Changelog

## Unreleased

Sturdy runs durable Elixir programs. On restart it replays the current
segment from the top, reusing recorded outcomes for matching calls.

- Programs can request external work, wait for signals, sleep, read the
  clock, and run parallel branches. `continue_as_new/1` starts a fresh
  segment with new input and carries buffered signals forward.
- Hosts can send signals and complete calls while the worker is stopped.
  Handlers can save external job IDs to recover unfinished work.
- `Sturdy.journal/3` reads one segment. `Sturdy.journals/2` reads all
  segments in order. Each shows the input, selected versions, recorded
  calls and outcomes, buffered signals, and how the segment ended.
- `Sturdy.preview/2` shows how replacement code would run against the
  journal. Hosts can preview one segment or compare several segments
  of the same run. They can commit an edit to the current segment on stores
  that support edits, or schedule a change for the next segment.
- Applications supply storage and handlers. Sturdy includes an in-memory
  store, a store contract test, and a runtime for trusted code in the
  host BEAM.
- The optional Kettlecorn runtime checks programs for replay and runs
  them in a sandbox. Builds can reuse a precompiled guest library.
- The playground example runs and edits programs in the browser and shows
  a run's journal as a tree.
- The approval example uses Slap to persist an edit and resume the selected
  program in a new BEAM.
- `Sturdy.Journal` documents the journal records, and `Sturdy.Key` documents
  version 1 of the call-key format.
