![Sturdy. Pause, edit, and resume Elixir programs.](site/assets/sturdy.png)

[![Hex][hex-badge]][hex] [![HexDocs][docs-badge]][docs]

# Sturdy

Sturdy is a durable execution library for Elixir. It lets you write
programs that can wait days for approval, survive a deploy, and resume
with the same input and recorded results. You can even fix a program
after it fails or change its code while it waits.

Sturdy runs inside your Elixir application. You write the program as an
Elixir function using `Sturdy.Program`. Trusted programs run in your BEAM.
For untrusted code, use a
[Kettlecorn sandbox](#run-a-program-in-a-kettlecorn-sandbox).

Your application starts a Sturdy **worker** to run the program. You write
a **handler** for external work, such as fetching a quote or sending an email.

You assign a unique ID to each **run** of a program.
Sturdy records the run's input, program version, calls, outcomes, and
signals in a **journal**. You provide storage for the journal.

A run can outlive its worker. To resume an unfinished run, start a new
worker with the same run ID and journal store. The worker runs the
program from the top and reuses recorded outcomes for matching calls.
Sturdy doesn't save the call stack or local variables.

If an external call has no recorded outcome, Sturdy may ask your
application to perform the work again. Use an idempotency key for work
with side effects.

Suppose a purchase program gets a quote, waits for approval, and then
fails while formatting the result. You can fix the code and resume the
same run without fetching another quote or asking for approval again.

You can [preview the edit](#preview-and-apply-an-edit) before applying it.
Sturdy runs the new code against a copy of the journal. In this case, the
preview shows the corrected result using the original quote and approval.
If a call needs a new result, the preview reports the call without
dispatching it.

Here are a few ways to try Sturdy:

- **[Quickstart](#quickstart)** — Fix the bug in the purchase example
  above and finish the same run.
- **[Approval example][approval-example]** — Edit a stopped run and
  resume it after restarting the application.
- **[Playground][playground]** — Run and edit programs in your browser
  and explore the journal as a tree.

## Install

Sturdy requires Elixir 1.20 or later. Add [Sturdy](https://hex.pm/packages/sturdy)
to the dependencies in `mix.exs` and run `mix deps.get`.

```elixir
{:sturdy, "~> 0.1.0"}
```

See the [API reference](https://hexdocs.pm/sturdy/api-reference.html)
for the program, host, and adapter interfaces.

## Quickstart

In this example, the purchase program **fails on purpose** after
receiving approval. You'll preview a fix, then start a new worker to
finish the same run with the original quote and approval.

Copy the Elixir blocks below into `quickstart.exs` in order. The
script installs Sturdy from Hex. You don't need a Mix project or any
external services.

### Define the program and handler

`Purchase.run/1` is the program. It requests a price with
`Sturdy.Program.call/3` and waits for approval with
`Sturdy.Program.next_signal/2`. The `Shop` handler prints
`Pricing notebook` each time it looks up the price.

```elixir
Mix.install([{:sturdy, "~> 0.1.0"}])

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

The script starts a worker to run `Purchase.run/1`. The worker records
each call in `Sturdy.Store.Memory`. When it reports that the program is
waiting, the script sends an approval signal.

The program then raises because `<>` expects a string and the price is
an integer. The script waits for the worker to exit before starting
its replacement.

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

Use string interpolation to format the price. Give the fixed program
a new module name, `FixedPurchase`, so both versions can coexist in the
same BEAM.

```elixir
defmodule FixedPurchase do
  def run(item) do
    {:ok, price} = Sturdy.Program.call("quote", %{"item" => item})
    decision = Sturdy.Program.next_signal("approval")
    "#{item} at $#{price}: #{decision}"
  end
end
```

Keep the run ID, store, and handler. Change the entry function and
version label, then preview the fix against the journal.

```elixir
options = Keyword.merge(options, entry: {FixedPurchase, :run}, program_version: "v2")

{:ok, preview} = Sturdy.preview(options)
current = Sturdy.Preview.current(preview)

{:returned, "notebook at $12: approved"} = current.outcome
[] = current.new_calls

IO.inspect(current.outcome, label: "outcome")
IO.inspect(current.new_calls, label: "new_calls")
```

The preview shows that the fixed program can finish using the original
quote and approval. Commit the edit and start a replacement worker with
the same options you previewed.

```elixir
:ok = Sturdy.commit_edit(preview)

{:ok, replacement} = Sturdy.Worker.start_link(options)
{:returned, result} = next_event.(replacement)

IO.puts(result)
```

### Inspect the journal

At the end of the script, read the journal and print each call's name,
arguments, and outcome.

```elixir
{:ok, journal} = Sturdy.journal(store, "purchase-1")

for call <- Sturdy.Journal.calls(journal) do
  IO.inspect({call.name, call.args, call.outcome})
end
```

Run `elixir quickstart.exs`. **The `ArgumentError` is expected.**
The script continues, previews the fix, and finishes the run using
the recorded quote and approval.

```text
Pricing notebook
** (ArgumentError) construction of binary failed: segment 3 of type 'binary': expected a binary but got: 12
    quickstart.exs:7: Purchase.run/1
    ...
outcome: {:returned, "notebook at $12: approved"}
new_calls: []
notebook at $12: approved
{"quote", %{"item" => "notebook"}, {:ok, 12}}
{"sturdy.next_signal", %{"topic" => "approval"}, {:ok, "approved"}}
```

`Pricing notebook` prints only once. The replacement worker replays
both calls using the recorded price and approval. It never asks `Shop`
for another quote.

The quickstart stores the journal in memory. It disappears when the
script exits. The [approval example][approval-resume] shows how to save
the journal and resume a run after restarting the application.

The [playground][playground] shows calls as a tree and lets you browse
individual records in journal order.

## Concepts

### Runs and workers

A **worker** is an Elixir process that starts the program, records new
calls in the **journal**, and looks up outcomes for matching calls. Each
pass through the program is an **attempt**.

In the quickstart, two workers make two attempts at the same **run**,
`"purchase-1"`. The second worker runs the fixed code from the top and
reuses the outcomes recorded during the first attempt. This is **replay**.

A worker **claims** an unfinished run at startup. If the run has already
returned, the worker reports the saved value without claiming it.

A later claim or edit **fences** the earlier worker, so the store rejects
its writes. The earlier worker reports `:fenced` and stops when it sees
the edit or has a write rejected.

A long-running program can end a **segment** with
`Sturdy.Program.continue_as_new/1`. The next segment starts the program
again with new input. A restart replays only the current segment.
See [Run a long-running loop](#run-a-long-running-loop).

### Calls and signals

A **call** is a request the program makes through `Sturdy.Program`.
The purchase program makes two calls. It asks for a quote with `call/3`
and waits for approval with `next_signal/2`. Sleeps and clock reads
are calls too.

Your application's **handler** does the work for `call/3`. A **signal**
is a value your application sends to a run on a named topic. In the
quickstart, the handler supplies the price and the script sends
`"approved"` on the `"approval"` topic. The journal records both
**outcomes**.

### Versions and edits

A **program version** is a label your application chooses, such as
`"v1"`. Sturdy stores only the label. Your application maps each label
to a module for the Process runtime or a compiled bundle for Kettlecorn.

An **edit** selects a different program version for an unfinished run.
You preview the edit against the journal, then commit it.

In the quickstart, changing how the program formats the price leaves
the quote request unchanged, so Sturdy reuses the recorded price. If
you edit the code to request a quote for `"pencil"` instead of
`"notebook"`, the arguments change and the handler gets a new request.

The approval wait still matches, so Sturdy reuses the original approval.
If each item needs its own approval, include the item in the signal topic
both when the program waits and when your application sends the signal.
Give each new approval a distinct signal ID, even if the topic changes.
Reuse that ID only when retrying the same approval.
See [Keep call identities stable](#keep-call-identities-stable) for the
full matching rules.

## Write a program

Write a function that takes one input and returns a value. A worker calls
that function on each attempt. Use [`Sturdy.Program`][program-api] for work
whose results you want to reuse on replay.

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

### Keep replay predictable

Use `now/0` for the clock and `call/3` for I/O or random values.
An unrecorded clock read or random value can make a replay take a
different path. The default Process runtime doesn't check for these.
Compiling with Kettlecorn runs a [replay check](#check-a-program-for-replay)
that flags direct clock reads and randomness.

Sturdy normalizes inputs, call arguments, results, signals, and program
return values through JSON. For example, `%{status: :approved}` becomes
`%{"status" => "approved"}`. If a call returns `{:ok, receipt}`, return
`receipt` from the program or put it in a map. Tuples aren't valid
[journal payloads][payloads].

### Run calls in parallel

Each item in `parallel_map/2` gets its own branch. Sturdy identifies
branches by item position. If you insert or reorder items in an edit,
[check which calls still match](#keep-call-identities-stable).

If two branches could write to the same file or session, pass its name
as `exclusive:` to `call/3`. The first call reserves the resource for
that item's branch. A call on the same resource from another item's
branch raises `ArgumentError` instead of waiting.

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

When a reviewer revises the draft, the worker sends
`{:continued, segment, state}` to its owner. By default, the same worker
calls `Review.run/1` with the revised text and the next round number.
If you've
[scheduled a different version](#change-the-code-for-the-next-segment),
the worker stops and the host starts the next round with that version.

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

For a new run, `input:` defaults to `nil`. The worker records the input
as a [journal payload][payloads] and passes the normalized value to the
program. For example, `%{item: "notebook"}` becomes
`%{"item" => "notebook"}`. Keep secrets out of the journal. Use stable
references such as record IDs.

Each run has its own journal. A store can hold many runs, and you
choose how to organize their records. The store must preserve record
order within each run.

Implement [`Sturdy.Store`][store-api] to keep the journal across host
restarts. Sturdy includes an in-memory store for tests, and the
[approval example][approval-example] shows a persistent adapter.

The default [runtime][runtime-api], `Sturdy.Runtime.Process`, runs programs in
the host BEAM. To run untrusted code or check programs for replay, see
[the Kettlecorn runtime](#run-a-program-in-a-kettlecorn-sandbox).

### Handle external calls

If your program uses `call/3`, configure one handler per worker with
`handler: {module, config}`. Programs that use only built-in operations
don't need a handler.

The worker calls your [handler's `dispatch/2` callback][handler-api] with
a `Sturdy.Call` and the config. Match on `call.name` to route requests
to different functions or modules.

`dispatch/2` runs in the worker process. Return an outcome if it's ready.
For slow work, start a separate process and return `:pending` so the
worker can keep handling other calls and deadlines. Record the outcome
later with `Sturdy.complete/3`.

### Handle repeated dispatches

A worker can stop after a payment succeeds but before it records the
result. When the next worker reaches that call, it may ask the handler
to charge the customer again. Send the same idempotency key on each
dispatch so the payment service can recognize the request.

Build the key from `call.run_id`, `call.segment`, and `call.key`. A call
key is unique only within a segment. If the program makes a new call to
[retry the payment](#retry-a-failed-call), use the payment ID instead.

If a service returns a job ID, save it with `Sturdy.put_data/2`. On
redispatch, the handler can look up the job using the ID in `call.data`.
The [handler example][handler-api] shows how to choose an idempotency
key in `prepare/2` and save a job ID in `dispatch/2`.

Stopping a worker, timing out a call, or editing the program to remove
the call doesn't cancel work the handler already started. To
[cancel a job][cancel-job], ask the job service to stop it. Wait for
confirmation before reporting cancellation to Sturdy.

### Retry a failed call

When a handler returns `{:error, reason}`, Sturdy records that outcome.
Restarting the worker replays the error. To try again, have the program
make another call. If the handler raises an exception, the worker stops
and reports the failure to its owner.

This program tries a payment up to three times. It retries only when
the service is unavailable, waiting one second before the second attempt
and two seconds before the third.

```elixir
defmodule Payment do
  import Sturdy.Program

  def run(payment), do: charge(payment, [1_000, 2_000])

  defp charge(payment, delays) do
    case call("charge", payment) do
      {:ok, receipt} ->
        %{"receipt" => receipt}

      {:error, "unavailable"} when delays != [] ->
        [delay | rest] = delays
        sleep(delay)
        charge(payment, rest)

      {:error, reason} ->
        %{"error" => reason}
    end
  end
end
```

The journal records each call and sleep. If the worker stops during a
sleep, the next worker waits only for the time remaining.

Each retry gets a new call key. To charge the customer only once, include
a stable payment ID in `payment` and have the handler use it as the
payment service's idempotency key for all three attempts.

### Send values and inspect the journal

Your application can use [`Sturdy`][host-api] to send signals, complete
calls, and read the journal even when the worker has stopped.

- `signal/5` sends a value to the oldest call waiting on a topic. If no
  call is waiting, the run buffers the signal, even before the first
  worker starts. Signals have no effect after the run returns. To retry
  a send, reuse the same `id:`, topic, and value.
- `complete/3` records the outcome of an external call. Pass the call
  from `dispatch/2`, a `{:waiting, calls}` event, or the journal.

To record an outcome and update application data in one transaction,
build the record with [`Sturdy.Store.completion/4`][completion]. If later
calls depend on information their arguments don't capture, supply
[dependency IDs][dependency-ids] with `deps:`. Your store writes the record
and arranges to wake the run.

Use `Sturdy.journal(store, run_id)` to [inspect the current segment](#inspect-the-journal).
Pass `segment: n` to see an earlier segment as it was when it ended.
`Sturdy.journals/2` returns all segments in order with one store read.

Each journal lists the versions selected for that segment in `versions`.
Each entry pairs a version label with the index of the record that
selected it. The `ended` field is `nil` until the segment continues as new
or the program returns.

Use [`Sturdy.Journal`][journal-api] to inspect the segment.

- `calls/1` lists recorded calls and their outcomes. Use `call/2` to look
  up one call by key.
- `pending/1` lists every call without an outcome, including calls the
  edited code no longer reaches. See [Handle worker events](#handle-worker-events)
  for how to identify the calls blocking the current attempt.
- `signals/1` lists buffered signals. A wait marked `suspended?` can't
  consume signals until the edited code reaches it.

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
| `:parked` | The store saved the blocking calls and released the claim. The worker sends this event in place of `{:waiting, calls}`. |
| `{:continued, segment, state}` | The program called `continue_as_new/1`, and the run started `segment` with `state`. The worker keeps running unless `{:next_version, version}` follows. |
| `{:next_version, version}` | Another version was selected for the segment that just started. Start a worker with that version. |
| `{:returned, value}` | The run has a recorded return value. |
| `{:failed, reason}` | Check `reason` to decide [whether to restart the worker][worker-retries]. |
| `:fenced` | A later claim or edit took over the run. |

The worker exits after `:parked`, `{:next_version, version}`, a return,
a failure, or a fencing event. Monitor it and wait for `:DOWN` before
starting a replacement on the same node.

If your store implements [`park/5`][park], the worker passes the blocking
calls to the store. Otherwise, the owner receives them in
`{:waiting, calls}`. An outcome may arrive before the owner acts on the
event.

### Test a store adapter

Every store must check the program selection generation in `claim/3`,
even if it doesn't support edits. This count changes when a run starts,
an edit commits, or a new segment begins. Checking it prevents a worker
from taking over with an outdated input or version. Use
`Sturdy.Store.selection_generation/1` to compute it.

Use [`Sturdy.StoreContract`][store-contract] in an ExUnit test. Start with
an empty journal and make sure no other process claims or writes to the
run during the test. The checks also cover `commit_edit/4` and `park/5`
if your store implements them.

```elixir
test "the store implements the journal contract", %{store: store, run_id: run_id} do
  Sturdy.StoreContract.check(store, run_id)
end
```

## Resume a run

The journal tells you which version to run. Your application needs to
keep the code for each version as long as an unfinished run might use it.
Before starting the first worker, save the run ID, initial input, program
version, and configuration for the handler and runtime.

Suppose the quickstart's worker stopped and you don't know whether the
edit took effect. While the in-memory store is still running, read its
journal to find the saved result or the version to resume. This example
uses the quickstart's `store` and its `Purchase`, `FixedPurchase`, and
`Shop` modules.

```elixir
run_id = "purchase-1"
entries = %{"v1" => {Purchase, :run}, "v2" => {FixedPurchase, :run}}
{:ok, journal} = Sturdy.journal(store, run_id)

case journal.ended do
  {:returned, value} ->
    IO.puts(value)

  nil ->
    version = journal.program_version || "v1"

    options = [
      run_id: run_id,
      store: store,
      entry: Map.fetch!(entries, version),
      program_version: version,
      handler: {Shop, nil}
    ]

    input = if journal.input == :unrecorded, do: [input: "notebook"], else: []
    Sturdy.Worker.start_link(input ++ options)
end
```

If the first worker stopped before recording the version or input, use
the original values for whichever is missing. An unfinished first segment
rejects a different input with
`{:failed, {:input_mismatch, supplied, recorded}}`. Later segments use
the state passed to `continue_as_new/1` and ignore `input:`.

If an edit changes the selected version between the journal read and
worker startup, the worker can report
`{:failed, {:program_version_mismatch, supplied, selected}}`. Read the
journal again before retrying.

A worker started for a completed run reports the stored result. Use a
new run ID to start over.

### Resume a supervised worker after a long wait

A run that waits for days doesn't need a running worker. If your store
implements [`park/5`][park], the worker asks it to save the blocking calls
and release the claim in one operation. On success, the worker reports
`:parked` and exits.

Your application must wake the run when an outside writer appends to the
journal or the earliest deadline passes. The host can crash before it
receives `:parked`, so make sure it can recover those wake-ups from
storage on restart.

Without `park/5`, your application can manage the wait itself. For example,
here's how to handle an approval with a 24-hour timeout:

1. Start the worker with
   `DynamicSupervisor.start_child(supervisor, {Sturdy.Worker, options})` and
   set `owner:` to the host process that receives worker events.
2. When `{:waiting, calls}` arrives, find the approval call and read its
   deadline with `Sturdy.Call.deadline/1`. Persist a wake-up for that time,
   then call `DynamicSupervisor.terminate_child(supervisor, worker)`.
3. Check for `{:returned, value}` or `{:failed, reason}` after the worker
   stops. Approval may have arrived between the waiting event and the
   stop, letting the program continue. Clear the wake-up if the run
   returned or failed. For a failure, [check the reason][worker-retries]
   before restarting.
4. On approval, persist a job that sends the signal with a stable `id:` and
   then requests an immediate wake-up. If the host exits before the wake-up
   is saved, the job can run again. It reuses the same `id:`, so the signal
   is applied only once.
5. Handle stops and wake-ups for each run one at a time. Wait for the
   previous worker to exit before starting another. On a wake-up, read
   the selected version from the journal. Start a worker only if the run
   is unfinished and has no worker.

If your application can find unfinished runs after a restart, it can use
the journal to recover deadlines and approvals without a separate job
queue. The [approval example][approval-wakeup] shows how one host can
periodically check known runs and resume them after an edit or a crash.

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
3. **Review the result.** `{:ok, preview}` means Sturdy produced a report.
   Check `Sturdy.Preview.current(preview).outcome` to see whether the
   program returned, continued to another segment, raised, crashed, or
   stopped at a call. A live worker can go further when an outcome arrives
   or a deadline passes.
   Use the [segment report][preview-segment] to see how the edit affects calls.

   | Field | What to look for |
   | --- | --- |
   | `reused` | Which calls used recorded results? |
   | `new_calls` | Which calls have no record in the journal? |
   | `pending` | Which recorded calls lacked an outcome when the preview reached them? |
   | `not_reached` | Which recorded calls did the preview never reach? |
   | `steps` | In what order did each branch make calls and start parallel branches? |

4. **Commit the preview.** `Sturdy.commit_edit/1` accepts any preview
   outcome. The store checks the journal cursor, selects the new version,
   and fences earlier workers in one operation. If the journal has changed,
   the commit returns `{:error, :stale_preview}`. Preview again and review
   the new result before retrying. After a storage error, read the journal
   to check whether the edit took effect.
5. **Resume the run.** Start a worker with the code and runtime settings
   you previewed. If the journal has no recorded input, pass the same
   input you used for the preview. If a later edit selected a different
   version, resume with the version in the journal.

### Keep call identities stable

Within a segment, Sturdy matches calls by branch, name, arguments, and
[dependency IDs][dependency-ids] from earlier results. It also counts how
many times the branch has already called the same name with the same
arguments. See [`Sturdy.Key`][key-api] for the exact format.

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
number, for example `Sturdy.preview(options, from: 1)`.

Sturdy previews each segment independently in a fresh runtime. In the
[review loop](#run-a-long-running-loop), changing the draft produced in
round one won't change the draft used to preview round two. Each preview
uses that round's recorded input.

Read `outcome` for the result of each preview. The `ending` field compares
that result with the recorded ending.

| `ending` | Meaning |
| --- | --- |
| `:same` | The program returned the same value or continued with the same state. |
| `:different` | The value or state changed, the program switched between returning and continuing, or it raised an exception. |
| `:unknown` | The preview stopped at an unresolved call or the runtime crashed. |
| `:current` | The recorded segment hasn't ended yet. |

In the [full report][preview-api], `preview.diverges_at` identifies the first
segment with a known difference. `preview.unknown_at` identifies the first
segment whose ending the preview couldn't determine. Either field can be
`nil`.

To inspect just one segment, use `Sturdy.preview_segment(options, n)`.
Its report includes the branch steps and can't be committed.

### Change the code for the next segment

Suppose you want to change how drafts are reviewed starting with the
next round. Preview the new version while the current worker runs, then
pass the preview to `Sturdy.select_next_version/1`. The current round
finishes with its existing code.

The preview uses the current round's input. Check that the replacement
also accepts the state the current code may pass to `continue_as_new/1`.
Here, the preview stops while waiting for a review.

```elixir
{:ok, preview} = Sturdy.preview(options_for_v2)
{:waiting, _calls} = Sturdy.Preview.current(preview).outcome
:ok = Sturdy.select_next_version(preview)
```

When the program calls `continue_as_new/1` and the version changes, the
worker sends `{:continued, segment, state}` followed by `{:next_version, version}`
and stops. Wait for it to exit, then start a worker with the selected version.

Preview again if `Sturdy.select_next_version/1` returns either of these errors.

- `{:error, :stale_selection}` means a worker recorded the initial input
  or another selection or edit took effect.
- `{:error, :segment_ended}` means the run moved to the next segment.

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

A sandboxed program can still request work through `Sturdy.Program.call/3`.
Your handler decides which operations the program may perform. Check the
call name and arguments before dispatching external work.

Add `{:kettlecorn, "~> 0.5.0"}` to the host project's dependencies, run
`mix deps.get`, then run `mix kettlecorn.install`. Suppose `program.ex`
defines `Program.run/1`. Compile it into a bundle:

```elixir
entry = {Program, :run}
version = "v1"
out = Path.join("build", version)
sources = %{"lib/program.ex" => File.read!("program.ex")}

{:ok, bundle} =
  Sturdy.Runtime.Kettlecorn.compile(sources,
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

By default, `compile/2` builds Sturdy's guest library for each program
bundle. To share one copy across builds, compile it once and pass the
result as `:library`.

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

If your own guest library calls `Sturdy.Program`, include Sturdy's guest
modules only once. You have two options.

- Compile your library against the bundle returned by `compile_library/1`.
  Pass that bundle as `:library` and your own library under
  `compile: [deps: [...]]`.
- Merge `Sturdy.Runtime.Kettlecorn.guest_sources/0` into your library's
  sources and pass the combined library as `:library`.

Rebuild the library when you upgrade Sturdy. If the guest sources
don't match, `compile/2` returns `{:error, {:library, :mismatch}}`.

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
  {:ok, receipt} = Sturdy.Program.call("charge", %{"amount" => total})
  receipt
end
```

Use `Map.fetch!/2` if you want a missing key to raise `KeyError`.

```elixir
def run(order) do
  total = Map.fetch!(order, "total")
  {:ok, receipt} = Sturdy.Program.call("charge", %{"amount" => total})
  receipt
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
Hex archive locally. `just test-package` runs the store contract and the
quickstart against the unpacked archive without Kettlecorn. See the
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

[hex-badge]: https://img.shields.io/hexpm/v/sturdy.svg
[hex]: https://hex.pm/packages/sturdy
[docs-badge]: https://img.shields.io/badge/HexDocs-docs-blue.svg
[docs]: https://hexdocs.pm/sturdy
[approval-example]: https://github.com/mjrusso/sturdy/blob/main/examples/approval/README.md
[playground]: https://github.com/mjrusso/sturdy/blob/main/examples/playground/README.md
[approval-resume]: https://github.com/mjrusso/sturdy/blob/main/examples/approval/README.md#stop-and-resume-the-run
[approval-wakeup]: https://github.com/mjrusso/sturdy/blob/main/examples/approval/README.md#wake-a-stopped-worker
[approval-clock-check]: https://github.com/mjrusso/sturdy/blob/main/examples/approval/README.md#check-an-edited-guest-program
[payloads]: https://hexdocs.pm/sturdy/Sturdy.Program.html#module-journal-payloads
[program-api]: https://hexdocs.pm/sturdy/Sturdy.Program.html
[host-api]: https://hexdocs.pm/sturdy/Sturdy.html
[store-contract]: https://hexdocs.pm/sturdy/Sturdy.StoreContract.html
[park]: https://hexdocs.pm/sturdy/Sturdy.Store.html#c:park/5
[completion]: https://hexdocs.pm/sturdy/Sturdy.Store.html#completion/4
[store-api]: https://hexdocs.pm/sturdy/Sturdy.Store.html
[handler-api]: https://hexdocs.pm/sturdy/Sturdy.Handler.html
[dependency-ids]: https://hexdocs.pm/sturdy/Sturdy.Handler.html#module-dependency-ids
[cancel-job]: https://hexdocs.pm/sturdy/Sturdy.Handler.html#module-cancelling-a-job
[runtime-api]: https://hexdocs.pm/sturdy/Sturdy.Runtime.html
[worker-api]: https://hexdocs.pm/sturdy/Sturdy.Worker.html
[worker-retries]: https://hexdocs.pm/sturdy/Sturdy.Worker.html#module-retrying-a-failed-run
[process-runtime]: https://hexdocs.pm/sturdy/Sturdy.Runtime.Process.html
[kettlecorn-runtime]: https://hexdocs.pm/sturdy/Sturdy.Runtime.Kettlecorn.html
[check-api]: https://hexdocs.pm/sturdy/Sturdy.Check.html
[preview-segment]: https://hexdocs.pm/sturdy/Sturdy.Preview.Segment.html
[preview-api]: https://hexdocs.pm/sturdy/Sturdy.Preview.html
[journal-api]: https://hexdocs.pm/sturdy/Sturdy.Journal.html
[key-api]: https://hexdocs.pm/sturdy/Sturdy.Key.html
[kettlecorn-sandbox]: https://hexdocs.pm/kettlecorn/sandbox.html
