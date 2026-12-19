![Sturdy. Pause, edit, and resume Elixir programs.](site/assets/sturdy.png)

# Sturdy

Sturdy is a durable execution library for Elixir. A program can wait
days for approval, survive a deploy, and resume with the same input and
recorded results. You can fix a failed run or change the code while it waits.

Your application stores a journal of calls, outcomes, signals, and clock
readings. On restart, Sturdy runs the program from the top and reuses
recorded outcomes for matching calls. For example, if a deploy interrupts
a report, the program can rebuild it from the data it already fetched.

When you [preview an edit](#preview-and-apply-an-edit), Sturdy runs the
new code against a copy of the journal. If a call needs a new result,
the preview reports the call without dispatching it.

Write the program as an Elixir function using `Sturdy.Program`. Run it
in your BEAM for trusted code. For untrusted code, use a
[Kettlecorn sandbox](#run-a-program-in-a-kettlecorn-sandbox).
Your application starts workers and handles external
calls. Sturdy may dispatch a call again if its outcome is missing. Use
an idempotency key for work with side effects.

The [quickstart](#quickstart) fixes a failed purchase run in one script.
The [approval example][approval-example] persists an edit in [Slap][slap] and
resumes the edited run in a fresh BEAM.
The [playground][playground] is a Phoenix LiveView app for running and
editing programs in the browser. It shows a run's journal as a tree.

## Install

Sturdy requires Elixir 1.20 or later. The API is experimental and may
change before the first Hex release. Add it from GitHub with `ref:` set
to the full commit SHA you reviewed:

```elixir
{:sturdy, github: "mjrusso/sturdy", ref: "<commit-sha>"}
```

## Quickstart

The program gets a quote, waits for approval, then fails while formatting
the result. You'll fix the code and finish the same run with the original
quote and approval.

Clone the repository. Save the Elixir blocks below in order as
`quickstart.exs` in the repository root, then run `elixir quickstart.exs`
there with Elixir 1.20 or later.

### Define the program and handler

`Purchase.run/1` is the program. It requests a price with
`Sturdy.Program.call/3` and waits for an approval with
`Sturdy.Program.next_signal/2`. The `Shop` handler runs in the host and
answers the price request. It prints `Pricing notebook` each time it does
that work.

```elixir
Mix.install([{:sturdy, path: File.cwd!()}])

defmodule Purchase do
  def run(item) do
    {:ok, price} = Sturdy.Program.call("quote", %{"item" => item})
    decision = Sturdy.Program.next_signal("approval")
    item <> " at $" <> price <> ": " <> decision
  end
end

defmodule Shop do
  @behaviour Sturdy.Handler

  @impl true
  def dispatch(%Sturdy.Call{name: "quote"} = call, _config) do
    IO.puts("Pricing #{call.args["item"]}")
    {:ok, 12}
  end
end
```

### Start the worker and send approval

The worker runs `Purchase.run/1` and writes to the journal in
`Sturdy.Store.Memory`. When the worker reports that the program is waiting,
the script sends an approval signal. The program then raises because
`<>` expects a string and the price is an integer.

```elixir
next_event = fn worker ->
  receive do
    {:sturdy, ^worker, "purchase-1", event} -> event
  after
    5_000 -> :timeout
  end
end

{:ok, memory} = Sturdy.Store.Memory.start_link()
store = {Sturdy.Store.Memory, memory}

options = [
  run_id: "purchase-1",
  store: store,
  entry: {Purchase, :run},
  input: "notebook",
  handler: {Shop, nil},
  program_version: "v1"
]

{:ok, worker} = Sturdy.Worker.start_link(options)
monitor = Process.monitor(worker)
{:waiting, _calls} = next_event.(worker)
# Reuse this ID when retrying the send so the signal is applied only once.
:ok = Sturdy.signal(store, "purchase-1", "approval", "approved", id: "purchase-1-approval")
{:failed, {:raised, message}} = next_event.(worker)
IO.puts(message)

receive do
  {:DOWN, ^monitor, :process, ^worker, :normal} -> :ok
after
  5_000 -> raise "the worker did not exit"
end
```

After the worker exits, the in-memory store still holds the quote and
approval.

### Preview the fix and resume the run

Keep the run ID, store, and handler. Change the entry function and
give the replacement code a new version label. The fix gets a new module
name, `FixedPurchase`, because both versions are loaded in the same BEAM.
Check that the preview returns the expected outcome and reaches no new
calls, then commit the edit and start a worker with the same options.

```elixir
defmodule FixedPurchase do
  def run(item) do
    {:ok, price} = Sturdy.Program.call("quote", %{"item" => item})
    decision = Sturdy.Program.next_signal("approval")
    "#{item} at $#{price}: #{decision}"
  end
end

options = Keyword.merge(options, entry: {FixedPurchase, :run}, program_version: "v2")

{:ok, preview} = Sturdy.preview(options)
current = Sturdy.Preview.current(preview)
{:returned, "notebook at $12: approved"} = current.outcome
[] = current.new_calls
IO.inspect(current.outcome, label: "outcome")
IO.inspect(current.new_calls, label: "new_calls")
:ok = Sturdy.commit_edit(preview)

{:ok, replacement} = Sturdy.Worker.start_link(options)
{:returned, result} = next_event.(replacement)
IO.puts(result)
```

The script prints the original error and the result after the fix.

```text
Pricing notebook
** (ArgumentError) construction of binary failed: segment 3 of type 'binary': expected a binary but got: 12
    quickstart.exs:7: Purchase.run/1
    ...
outcome: {:returned, "notebook at $12: approved"}
new_calls: []
notebook at $12: approved
```

`Pricing notebook` prints once. The new worker starts
`FixedPurchase.run/1` from the top and uses the journal to answer both the
quote request and the approval wait.

The quickstart keeps the journal in memory, so it lasts only as long as the
script. To resume a run in a fresh BEAM, follow
[Stop and resume the run][approval-resume] in the approval example.

## Concepts

A **run** has a run ID, an input supplied by your application, and a
**journal** stored in `Sturdy.Store`. The journal records the input and
which program version the run uses, along with its calls, signals, and
outcomes.

A **program version** is a label your application chooses, such as `"v1"`.
Sturdy stores only the label. Your application maps each label to the code
for that version: a module for the Process runtime, or a compiled bundle
for the Kettlecorn runtime.

A **call** is a request the program makes through `Sturdy.Program`:
external work with `call/3`, a signal wait, a sleep, or a clock read. The
journal records each call's **outcome**. Your application's **handler**
does the work for `call/3`. A **signal** is a value your application sends
to a run on a named topic, such as an approval. The program waits for
signals with `Sturdy.Program.next_signal/2`.

A **worker** starts the program and records what happens. Each pass
through the program is an **attempt**. Running the program again against
its journal is **replay**. One run can span several attempts and workers.

A long-running program can end a **segment** with
`Sturdy.Program.continue_as_new/1`. The next segment starts the program
again with a new input and replays nothing from earlier segments. See
[Run a long-running loop](#run-a-long-running-loop).

A worker **claims** an unfinished run at startup. If the run has already
returned, the worker reports its saved value without a claim. A later claim or edit
**fences** the earlier worker, and the store rejects its writes from then
on. The earlier worker reports `:fenced` and stops when it sees the edit or
has a write rejected.

An **edit** selects a different program version for an unfinished run.
You preview the edit against the journal, then commit it.

## Write a program

Write a function that takes one input and returns a value. A worker calls
that function on each attempt. Use [`Sturdy.Program`][program-api] for work
that must keep its outcome across attempts.

| Function | What it does |
| --- | --- |
| `call/3` | Requests work by name and arguments. Returns `{:ok, value}`, `{:error, reason}`, or `:timeout`. |
| `next_signal/2` | Waits for the next signal on a topic and returns its value or `:timeout`. |
| `now/0` | Returns the time first recorded for this call, in milliseconds since the Unix epoch. |
| `sleep/1` | Waits for the given number of milliseconds, measured from when the program first reached the call. |
| `parallel_map/2` | Runs one branch per item concurrently and returns results in input order. |
| `continue_as_new/1` | Ends the run's segment and starts the next one with the given state as input. Doesn't return. |

`call/3` and `next_signal/2` accept a non-negative integer `timeout:` in
milliseconds. Omit it or pass `:infinity` to wait indefinitely. Passing
`nil` is invalid.

The first outcome recorded in the journal wins. A signal can resolve a
wait after its deadline if it reaches the journal before the timeout
record. Work already dispatched to a handler may continue after a timeout.

Use `now/0` for the clock and call a handler for I/O or random values.
An unrecorded clock read or random value can make a replay take a
different path. The default Process runtime doesn't check for these.
Compiling with the Kettlecorn runtime runs a
[replay check](#check-a-program-for-replay) that flags direct clock reads
and randomness. Call arguments, outcomes, signals, and program return
values use the journal payload format described in
[`Sturdy.Program`][program-api]. For example,
`%{status: :approved}` becomes `%{"status" => "approved"}`.

Calls in `parallel_map/2` belong to the branch for that item. Pass
`exclusive:` to `call/3` to reserve a named resource for one branch. A call
on that resource from another item's branch raises `ArgumentError` instead
of waiting.
See [Keep call identities stable](#keep-call-identities-stable) before
inserting or reordering items in an edit.

### Run a long-running loop

If a review process loops through ten drafts, a restart in round ten
replays the first nine rounds too. Use [`continue_as_new/1`][program-api]
to give each round its own segment. Then a restart replays only the
current round.

```elixir
defmodule Review do
  import Sturdy.Program

  def run(%{"round" => round, "draft" => draft}) do
    {:ok, review} = call("review", %{"draft" => draft, "round" => round})

    case review do
      %{"approved" => true} ->
        draft

      %{"revised" => revised} ->
        continue_as_new(%{"round" => round + 1, "draft" => revised})
    end
  end
end
```

When a reviewer revises the draft, the worker calls `Review.run/1` again
with the revised text and the next round number. It sends
`{:continued, segment, state}` to its owner. If the next segment uses a
different program version, the worker stops so the host can start its
replacement.

Only the program's main process can call `continue_as_new/1`. Calling it
from a `parallel_map/2` branch raises `ArgumentError`.

Buffered signals carry over in journal order. Each segment starts with
its own calls, outcomes, deadlines, and `exclusive:` reservations.
The journal still contains the records from earlier segments.

Read an earlier segment with `Sturdy.journal(store, run_id, segment: n)`,
or every segment with `Sturdy.journals/2`.

## Integrate Sturdy

### Configure the worker

Pass `run_id:`, `entry: {module, function}`, `program_version:`, and
`store: {module, config}` to [`Sturdy.Worker.start_link/1`][worker-api].
The first worker records `input:` as a [journal payload][program-api].
The program receives the normalized value. For example, `%{item: "notebook"}`
becomes `%{"item" => "notebook"}`. Keep secrets out of the journal.
Use stable references such as record IDs.

Implement [`Sturdy.Store`][store-api] to keep the journal across host
restarts. Sturdy includes an in-memory store for tests, and the
[approval example][approval-example] shows a persistent adapter. The
default [runtime][runtime-api], `Sturdy.Runtime.Process`, runs programs in
the host BEAM. To run untrusted code or check programs for replay, see
[the Kettlecorn runtime](#run-a-program-in-a-kettlecorn-sandbox).

### Handle external calls

Pass `handler: {module, config}` when the program uses `call/3`. The
handler's `dispatch/2` callback receives a `Sturdy.Call` and the config.
It runs in the worker process. Return an outcome if it's ready. For slow
work, start the work in another process, return `:pending`, and record the
outcome later with `Sturdy.complete/3`.

Unfinished calls can be dispatched again. For services that deduplicate
requests, build an idempotency key from `call.run_id`, `call.segment`, and
`call.key`. A call key is unique only within a segment, and a program that
continues as new can make the same request in each segment.
Use `Sturdy.put_data/2` to save a job ID learned during dispatch so the
handler can recover that job from `call.data` on redispatch. See the example
in [`Sturdy.Handler`][handler-api] for both techniques and the optional
`prepare/2` callback.

### Send values and inspect the journal

Use [`Sturdy`][host-api] to send signals, complete calls, or read the
journal while a run's worker is running or stopped.

- `signal/5` sends a value to a topic. A signal for an unfinished run is
  buffered if no call is waiting on that topic. For sends you may retry,
  supply a stable `id:` and reuse the same ID, topic, and value.
- `complete/3` records the outcome of an external call. Pass the call
  from `dispatch/2`, a `{:waiting, calls}` event, or the journal.
- `journal/3` reads the current segment by default. Pass `segment: n` to
  read an earlier segment as it was when it ended.
- `journals/2` returns all segments in order with one store read.

Each journal lists the versions selected for that segment in `versions`.
Each entry pairs a version label with the index of the record that
selected it. The `ended` field is `nil` until the segment continues as new
or the program returns.

Use `Sturdy.Journal.calls/1` for all recorded calls, `pending/1` for calls
without outcomes, and `call/2` for one call by key. A wait
marked `suspended?` can't consume signals until the edited code reaches
it. Use `signals/1` to list buffered signals.

On a recorded call, `index` points to the call record and `outcome_index`
points to the record that resolved it, if any. Indexes start at 0 and
count across all segments. For example, a signal can arrive before the
program asks for it, so a wait's `outcome_index` can be smaller than its
`index`. To see the order of calls within a branch, read the preview's
`steps`.

### Handle worker events

The worker's owner receives `{:sturdy, worker_pid, run_id, event}` messages.
The owner defaults to the caller of `start_link/1`. Set `owner:` when
starting a supervised worker.

| Event | Meaning |
| --- | --- |
| `{:waiting, calls}` | Every unfinished branch is waiting for an outcome. The event lists the calls that blocked progress at that moment. |
| `{:continued, segment, state}` | The program called `continue_as_new/1`, and the run started `segment` with `state`. The worker keeps running unless `{:next_version, version}` follows. |
| `{:next_version, version}` | Another version was selected for the segment that just started. Start a worker with that version. |
| `{:returned, value}` | The run has a recorded return value. |
| `{:failed, reason}` | The worker encountered a failure. |
| `:fenced` | A later claim or edit took over the run. |

The worker exits after `{:next_version, version}`, a return, a failure, or
a fencing event. Monitor it and wait for `:DOWN` before starting a
replacement on the same node.

Use the waiting event to see what's blocking the current attempt.
`Sturdy.Journal.pending/1` lists every call without an outcome, including
calls from code before an edit that the current program no longer reaches.

### Test a store adapter

Add this to your application's `test_helper.exs`:

```elixir
Code.require_file("test/support/store_contract.ex", Mix.Project.deps_paths().sturdy)
```

Every store must check the program selection generation in `claim/3`,
including stores without edit support. See `Sturdy.Store.selection_generation/1`.

Call `Sturdy.StoreContract.check(store, run_id)` with an empty journal to
test claims and appends. The check also exercises edits when the store
implements `commit_edit/4`.

## Resume a run

Before starting a worker, save the run ID, initial input, program version,
and handler and runtime configuration. Once the worker records the input
and version, the journal supplies both on recovery.
Keep the code for each version available by label as long as an unfinished
run might need it.

To resume, read `journal.program_version` with
`Sturdy.journal(store, run_id)`. Start a worker with the entry point and
runtime for that version, the same run ID, and the saved configuration.
If `journal.input` is `:unrecorded`, the first worker hasn't saved the
input yet. Supply the original `input:` and use the initial version if
`journal.program_version` is `nil`.

Otherwise, omit `input:`. During the first segment, the worker reports
`{:failed, {:input_mismatch, supplied, recorded}}` if the supplied input
differs from the recorded input. Later segments use the state passed to
`continue_as_new/1` and ignore `input:`.

If an edit changes the selection before the worker starts, it can report
`{:failed, {:program_version_mismatch, supplied, selected}}`. Read the
journal again before retrying.

If the run already returned, the worker reports the stored result. Use a
new run ID to run the program again from an empty journal.

### Schedule stopped workers under a supervisor

A run that waits for days doesn't need a running worker. Your application
can stop the worker while the run waits and start a new one when an outcome
arrives or a deadline passes. For example, an approval run with a 24-hour
timeout:

1. Start the worker with
   `DynamicSupervisor.start_child(supervisor, {Sturdy.Worker, options})` and
   set `owner:` to the host process that receives worker events.
2. When `{:waiting, calls}` arrives, find the approval call and read its
   deadline with `Sturdy.Call.deadline/1`. Persist a wake-up for that time,
   then call `DynamicSupervisor.terminate_child(supervisor, worker)`.
3. The waiting event describes the program when the worker sent it. If an
   outcome arrives before the stop, the program continues, and the worker
   can send `{:returned, value}` or `{:failed, reason}` before it exits.
   Check for those events after the stop. If the run returned or failed,
   clear the wake-up. Resume a failed run after fixing the cause, with an
   edit if the program raised.
4. On approval, persist a job that sends the signal with a stable `id:` and
   then requests an immediate wake-up. If the host exits before the wake-up
   is saved, the job can run again. It reuses the same `id:`, so the signal
   is applied only once.
5. Handle stops and wake-ups for each run one at a time, so a wake-up never
   starts a worker while the previous worker for that run is still
   stopping. On a wake-up, read the selected version from the journal and
   start a worker only if the run is unfinished and has no worker.

## Preview and apply an edit

To replace the code in the current segment, your store must implement
`commit_edit/4`. Any store can [schedule a change for the next
segment](#change-the-code-for-the-next-segment).

1. **Stop the worker if it's still running.** Wait for it to exit before
   starting a replacement. You can edit a run that's waiting or one that
   failed.
2. **Preview the replacement.** Give the replacement code an immutable
   `program_version:` label. Pass the options you plan to use for the new
   worker to `Sturdy.preview/2`. Sturdy runs the replacement against a
   journal snapshot, skips handler dispatch, and stops each branch at its
   first unresolved call. Direct I/O in a Process runtime program can
   still have side effects during the preview.
3. **Review the result.** `Sturdy.Preview.current(preview)` returns the
   current segment's report. Check its `outcome` for a return, a failure,
   `{:continued, state}`, or `{:waiting, calls}`. Use `reused` and `new_calls`
   to see which outcomes carried over and which requests are new. The
   `steps` field shows where each branch makes calls and starts
   `parallel_map` branches. A live worker can go further than the preview
   when a new outcome arrives or a deadline passes. See
   [`Sturdy.Preview`][preview-api].
4. **Commit the preview.** `Sturdy.commit_edit/1` accepts any preview
   outcome. The store checks the journal cursor, selects the new version,
   and fences earlier workers in one operation. If the journal has changed,
   the commit returns `{:error, :stale_preview}`. Preview again and review
   the new result before retrying.
5. **Resume the run.** Start a worker with the code and runtime settings
   you previewed. If a later edit selected a different version,
   resume with the version in the journal.

### Keep call identities stable

Sturdy matches calls by branch, name and arguments, occurrence, and any
earlier [dependency IDs][handler-api]. See [`Sturdy.Key`][key-api] for
the exact format.

Suppose a program calls
`Sturdy.Program.call("send_reminder", %{"email" => email})` and records its
outcome. If an edit inserts the identical call before it, the inserted call
takes the recorded outcome and the original call can send another reminder.
To preserve the original outcome in an existing run, keep the original
arguments and add `"reminder_id" => "day-14"` only to the new call. When
designing a new program, give both calls stable IDs from the start, such
as `"day-7"` and `"day-14"`.

`parallel_map/2` identifies branches by item position. Inserting or
reordering items can change call keys and cause work to run again, even
when the arguments stay the same. Review `reused` and `new_calls` before
committing an edit that changes the order.

### What carries over after an edit

- **Signals.** Matching waits keep their recorded outcomes. A pending wait
  from the old code is suspended until the replacement reaches it.
  Signals that arrive in the meantime can answer an active wait or stay
  buffered. A new wait appears in `new_calls` even if a buffered signal lets
  the preview continue.
- **Deadlines and reservations.** A matching call keeps its original
  deadline. Changing its `exclusive:` option makes the preview report
  `{:raised, message}`.

See [`Sturdy.Journal`][journal-api] for the record format.

### Preview earlier segments

By default, `Sturdy.preview(options)` runs the replacement against the
current segment. To include earlier segments, pass the first segment
number, for example `Sturdy.preview(options, from: 1)`. Each segment
starts a fresh runtime with its own recorded input. A change to the
outcome of one round won't change the input to the next preview.

For a finished segment, `ending: :same` means the preview returned the
same value or continued with the same state. A different value or state,
a switch between returning and continuing, or an exception gives
`ending: :different`.
If the preview stops at an unresolved call or the runtime crashes,
`ending` is `:unknown`. An unfinished segment always has `ending: :current`.
Read `outcome` to see what happened during the preview.

`preview.diverges_at` identifies the first segment with a known difference.
`preview.unknown_at` identifies the first segment whose ending the
preview couldn't determine. Either field can be `nil`.

To inspect just one segment, use `Sturdy.preview_segment(options, n)`.
Its report includes the branch steps and can't be committed.

### Change the code for the next segment

To let the current round finish with its existing code, pass a preview
to `Sturdy.select_next_version/1` while the worker runs. When the program
calls `continue_as_new/1` and the version changes, the worker sends
`{:continued, segment, state}` followed by `{:next_version, version}` and
stops. Wait for it to exit, then start a worker with the selected version.

The preview uses the current segment's input. Check that the replacement
also accepts the state the current code may pass to `continue_as_new/1`.

```elixir
{:ok, preview} = Sturdy.preview(options_for_v2)
{:waiting, _calls} = Sturdy.Preview.current(preview).outcome
:ok = Sturdy.select_next_version(preview)
```

If another selection or edit took effect after the preview, the request
returns `{:error, :stale_selection}`. If the run moved to the next segment,
it returns `{:error, :segment_ended}`. Preview again in either case.
After a storage error, you can safely retry with the same preview.

Read `Sturdy.Journal.next_version(journal)` to see which version would
start the next segment. To cancel a pending selection, preview the
current version again and select it for the next segment. Committing
an edit to the current segment also cancels the selection.

## Run a program in a Kettlecorn sandbox

The default [Process runtime][process-runtime] runs the program in the host
BEAM, with the same access as the rest of your application. The
[Kettlecorn runtime][kettlecorn-runtime] runs it in a sandboxed VM, and the
worker, journal store, and handler stay in the host. With Kettlecorn:

- You can run programs from users or other untrusted sources.
- `Sturdy.Runtime.Kettlecorn.compile/2` rejects direct clock reads,
  randomness, and message passing before a run starts.
- A preview skips handler dispatch. Unless you enable network or HTTP
  access under `:vm`, it also can't make network requests.
- Each version compiles into its own bundle, so every version can use the
  same module name. With the Process runtime, versions loaded into the same
  BEAM need different module names.

Add `{:kettlecorn, "~> 0.4.0"}` to the host project's dependencies, run
`mix deps.get`, then run `mix kettlecorn.install`. Suppose `program.ex`
defines `Program.run/1`. Compile it into a bundle:

```elixir
entry = {Program, :run}
version = "v1"
out = Path.join("build", version)

{:ok, bundle} =
  Sturdy.Runtime.Kettlecorn.compile(%{"lib/program.ex" => File.read!("program.ex")},
    app: :program,
    out: out,
    entry: entry
  )

runtime = {Sturdy.Runtime.Kettlecorn, app: bundle}
```

Pass `entry: entry`, `runtime: runtime`, and `program_version: version` to
`Sturdy.Worker.start_link/1` with the other worker options. Use
`{Program, :run}` even if the module is compiled only in the guest. If the
module name comes from user input, pass it as a string such as
`"Elixir.Program"`.

Keep the returned bundle path for each version a run can select. Compile
each version into a separate `out:` directory so you can remove that
directory when no run uses the version.

### Reuse a guest library

By default, `compile/2` builds Sturdy's guest library into each program
bundle. A host with its own guest library that calls `Sturdy.Program` needs
the guest modules in that library too, and the default build would add a
second copy. Pass a bundle that already contains them as `:library`
instead, such as one from `compile_library/1`:

```elixir
{:ok, library} = Sturdy.Runtime.Kettlecorn.compile_library(out: "build/library")

{:ok, bundle} =
  Sturdy.Runtime.Kettlecorn.compile(sources,
    app: :program,
    out: out,
    entry: entry,
    library: library
  )
```

If your own guest library calls `Sturdy.Program`, either compile it against
that bundle and add it under `compile: [deps: [...]]`, or merge
`Sturdy.Runtime.Kettlecorn.guest_sources/0` into its sources and pass your
library as `:library`. `compile/2` returns `{:error, {:library, :mismatch}}`
for a library built from another Sturdy version's guest sources, so rebuild
it when you upgrade Sturdy.

### Check a program for replay

`compile/2` runs [`Sturdy.Check`][check-api] on the compiled program's call
report. The checker flags operations such as direct clock reads,
randomness, and message sends or receives. For a failed check, the
compiler returns `{:error, {:check, refusals}}`. Format each refusal with
`Sturdy.Check.format/1`. The [approval example][approval-clock-check]
shows the diagnostic for a direct clock read.

By default, the checker rejects `order.total` when Elixir generates a
fallback that could call `total/0` on a module named by `order`. Sturdy
also converts atom keys in the program's input to strings, so the key
for the order total is `"total"`.

Match on the string key in the function head. A missing key raises
`FunctionClauseError`.

```elixir
def run(%{"total" => total}) do
  Sturdy.Program.call("charge", %{"amount" => total})
end
```

Use `Map.fetch!/2` if you want a missing key to raise `KeyError`.

```elixir
def run(order) do
  Sturdy.Program.call("charge", %{"amount" => Map.fetch!(order, "total")})
end
```

### Set sandbox limits

For user-supplied code, set finite `:max_fuel` and `:max_lifetime` values
under the runtime's `:vm` option. The lifetime includes time spent waiting.
Compilation runs the program's macros, so bound it too, with the same
limits under `compile/2`'s `:compile` option. See
[Kettlecorn's sandbox limits][kettlecorn-sandbox].

## Development

The Nix development shell supplies Elixir 1.20, Erlang/OTP 29, and `just`.
Run these commands from the repository root:

```sh
nix develop
just bootstrap deps
just precommit
```

`just precommit` runs `credo-diff`, which compares against `HEAD` by default.
Set `STURDY_BASE` to a branch or commit to include committed changes.
On pull requests, CI sets it to the base commit SHA.

The Kettlecorn integration tests and the playground suite both need the
Kettlecorn runtime. Run them from the same shell.

```sh
mix kettlecorn.install
just test-kettlecorn
(cd examples/playground && mix deps.get && mix test)
```

Run `just docs` to generate the API reference and `just package` to build the
Hex archive locally. `just test-package` builds a fresh archive and tests it
as a dependency without Kettlecorn. See the
[release steps](https://github.com/mjrusso/sturdy/blob/main/RELEASING.md).

### Replay benchmarks

Run `just bench` to measure worker recovery and previews with the in-memory
store. In the first six cases, the program completes a series of calls,
then waits for a signal.
Recovery includes starting a worker, replaying to the wait, and stopping
the worker. The previews cover the current segment or the whole run.

The first five cases use independent calls, including 1,000 calls split
across 1, 10, and 100 segments. In the sixth case, each of 250 calls adds
a dependency ID to the keys of all later calls. The worker reads the full
journal but replays only the last segment.

The final cases buffer one signal with a unique ID per segment. They measure
how long it takes to preview the whole run and how many bytes the report
occupies on the BEAM heap, counting shared data once.

Each time is the median of 11 runs after one warm-up. Setup time is excluded.

## License

Sturdy is licensed under the [Apache License 2.0](LICENSE).

Copyright (c) 2026, [Michael Russo](https://mjrusso.com).

[approval-example]: https://github.com/mjrusso/sturdy/blob/main/examples/approval/README.md
[playground]: https://github.com/mjrusso/sturdy/blob/main/examples/playground/README.md
[approval-resume]: https://github.com/mjrusso/sturdy/blob/main/examples/approval/README.md#stop-and-resume-the-run
[approval-clock-check]: https://github.com/mjrusso/sturdy/blob/main/examples/approval/README.md#check-an-edited-guest-program
[slap]: https://hex.pm/packages/slap_streams
[program-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/program.ex
[host-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy.ex
[store-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/store.ex
[handler-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/handler.ex
[runtime-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/runtime.ex
[worker-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/worker.ex
[process-runtime]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/runtime/process.ex
[kettlecorn-runtime]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/runtime/kettlecorn.ex
[check-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/check.ex
[preview-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/preview.ex
[journal-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/journal.ex
[key-api]: https://github.com/mjrusso/sturdy/blob/main/lib/sturdy/key.ex
[kettlecorn-sandbox]: https://hexdocs.pm/kettlecorn/sandbox.html
