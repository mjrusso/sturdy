# Changelog

## Unreleased

First release. Sturdy resumes an unfinished Elixir program by running it from
the top and reusing recorded outcomes for matching calls.

- Programs can request external work, wait for signals, read recorded time,
  sleep, and run branches concurrently.
- The journal records the program's input. A worker resuming an unfinished
  first segment rejects a different input.
- Programs can end a segment with `Sturdy.Program.continue_as_new/1`. The
  next segment starts from the given state and replays nothing from
  earlier segments. Buffered signals carry over.
- Hosts can read one segment with `Sturdy.journal/3` or all segments in
  one store read with `Sturdy.journals/2`. Each journal lists the versions
  selected for the segment and shows how it ended. The run ID, segment,
  and key identify a call.
- Hosts can use `index` and `outcome_index` to find the journal records
  that created a call and resolved it.
- `Sturdy.Call.suspended?` identifies waits suspended by an edit.
- `Sturdy.preview/2` with `from: n` runs segment `n` through the current
  one and reports where the new code would have ended each segment
  differently.
- `Sturdy.Journal.signals/1` lists a segment's buffered signals as
  `Sturdy.Signal` structs, with each signal's journal index, the segment
  it was sent in, and its ID.
- Hosts can send signals and record outcomes while a worker is stopped.
  They can inspect the selected program version, recorded calls and
  outcomes, and the program's return value.
- Handlers can save external job IDs in the journal and recover them on
  redispatch.
- Hosts can preview replacement code against a run's journal and commit a
  new version on stores that implement `commit_edit/4`. The preview reports
  which calls blocked replay and includes the outcomes of calls it could
  resolve. `Sturdy.select_next_version/1` commits a preview for the next
  segment without stopping the current one.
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
