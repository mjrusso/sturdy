# Changelog

## Unreleased

First release. Sturdy resumes an unfinished Elixir program by running it from
the top and reusing recorded outcomes for matching calls.

- Programs can request external work, wait for signals, read recorded time,
  sleep, and run branches concurrently.
- The journal stores the program's input. A worker resuming an unfinished
  first segment rejects a different input.
- `Sturdy.Program.continue_as_new/1` starts a new segment with the supplied
  state. Buffered signals carry over. A restart replays only the current
  segment.
- Hosts can send signals and complete calls even when the worker is stopped.
  Handlers can save external job IDs and recover them on redispatch.
- `Sturdy.journal/3` reads one segment. `Sturdy.journals/2` reads all
  segments in one pass. Each journal shows which versions were selected,
  which calls it recorded, and how the segment ended.
  `Sturdy.Journal.signals/1` lists buffered signals, including the segment
  and journal index where each arrived.
- A run ID, segment number, and call key identify a call. Its `index` and
  `outcome_index` locate the records that created and resolved it.
  `suspended?` identifies waits suspended by an edit.
- `Sturdy.preview/2` runs replacement code against the current segment.
  Pass `from: n` to include earlier segments or use `Sturdy.preview_segment/3`
  to inspect one segment. Each report shows the steps in each branch,
  the calls that blocked replay, and how the ending compares with the
  recorded one.
- On stores that implement `commit_edit/4`, hosts can commit a preview
  to replace the current segment's code. `Sturdy.select_next_version/1`
  schedules a version change for the next segment while the worker runs.
- Hosts can read a recorded call's absolute deadline with
  `Sturdy.Call.deadline/1` when scheduling stopped workers.
- Applications supply their own storage and handlers. Sturdy includes an
  in-memory store, a store contract test, and a runtime for trusted code in
  the host BEAM.
- The optional Kettlecorn adapter compiles and checks programs for replay
  and runs them in a sandbox. Each successful build returns a new bundle
  path to keep with the program version.
- `Sturdy.Runtime.Kettlecorn.compile/2` can compile against a prebuilt
  guest library from `compile_library/1`, or a host library that includes
  `guest_sources/0`. It rejects a library whose recorded source digest is
  from another Sturdy version.
- The approval example uses Slap to persist an edit and resume the selected
  program in a new BEAM.
- `Sturdy.Journal` documents the journal records, and `Sturdy.Key` documents
  version 1 of the call-key format.
