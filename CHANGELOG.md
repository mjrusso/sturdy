# Changelog

## 0.1.0

Initial release. Requires Elixir 1.20 or later.

Sturdy runs durable Elixir programs. When an unfinished run restarts,
Sturdy replays the current segment and reuses recorded outcomes for
matching calls.

- Programs can request external work, wait for signals, sleep, read the
  clock, and run parallel branches.
- You can preview an edit against a copy of the journal. If a call needs
  a new result, the preview reports it without dispatching it. If your
  store supports edits, you can apply the edit to an unfinished run.
- Long-running programs can start a new segment with fresh input and
  schedule a code change for the next segment.
- You can inspect the journal, send signals, and complete external calls
  while a worker is stopped. Sturdy may dispatch unfinished calls again,
  so handlers should make retries safe.
- Applications supply storage and handlers for external calls. Sturdy
  includes an in-memory store and runs trusted programs in the host BEAM.
  The optional Kettlecorn runtime checks programs for replay and runs
  them in a sandbox.
- Store adapters can save a run's blocking calls and release its claim in
  one operation. They can also build completion records to write alongside
  application data. Use `Sturdy.StoreContract.check/2` to test an adapter
  in ExUnit.

The [quickstart](README.md#quickstart) walks through fixing a failed run.
The [playground][playground] lets you try edits in the browser. The
[approval example][approval-example] shows how to persist a run and resume
it in a fresh BEAM.

[playground]: https://github.com/mjrusso/sturdy/blob/v0.1.0/examples/playground/README.md
[approval-example]: https://github.com/mjrusso/sturdy/blob/v0.1.0/examples/approval/README.md
