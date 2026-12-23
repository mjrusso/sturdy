# Sturdy playground

Run and edit Sturdy programs in a browser. The **Tree** tab groups
calls by segment and `parallel_map` branch. The **Records** tab shows
the same run in journal order. Both update as the program runs.

You can send signals, kill and restart a worker, and preview an edit
against recorded outcomes. Apply the edit to the current segment or
schedule it for the next one.

The Phoenix LiveView app listens on `127.0.0.1`. Programs compile and run
in [Kettlecorn](https://hex.pm/packages/kettlecorn) VMs. The compiler
checks for operations that can change the result of a replay, such as
direct clock reads, and marks them in the editor.

Restarting the server clears the in-memory journals. The
[approval example](../approval/README.md) shows how to use a persistent
store to resume a run after an application restart.

## Run it

The playground uses Elixir 1.20 and Erlang/OTP 29. From the repository
root, run `nix develop`, then run these commands in the development shell.

```sh
just bootstrap
cd examples/playground
mix setup
mix kettlecorn.install
mix phx.server
```

Open <http://localhost:4000>. The browser needs internet access because
[live_monaco_editor](https://hex.pm/packages/live_monaco_editor) loads
[Monaco](https://microsoft.github.io/monaco-editor/) from jsDelivr.

## Things to try

Start each example with **review** in the editor unless the instructions
say otherwise. The program drafts a document, lints three sections in
parallel, and waits for a `review` signal. Send `approve` to publish the
draft. Any other value starts another round. The **Load a program** menu
also offers two variations, **retry publish** and **carry feedback**.

**Continue as new.** Start a run and send feedback such as `Tighten the
intro`. Segment 1 ends and segment 2 starts the program again with
`round: 2`. The worker keeps running across the boundary.

**Signal before the program asks.** Start a run and send two pieces of
feedback while the lints are pending. The segment lists them as buffered.
Segment 1 takes the first signal. Segment 2 takes the second. Select
segment 2's `next_signal` call to see which record supplied its value.
In **Records**, both signals appear before either wait.

**Restart a worker.** Start a run. While the lints are pending, click
**Kill worker**, then **Resume**. The new worker reuses recorded outcomes
and requests any unfinished lints again. The original lints keep running,
so you may see two completions for the same lint in **Events**. The first
outcome in the journal wins.

**Repair a failed run.** Start a run, click **publish up** to take the
service down, and send `approve`. The call returns an error, so the match
on `{:ok, url}` fails. Once the run fails, click **publish down** to
restore the service.

Load **retry publish** and click **This segment**. The preview reuses
the recorded error and stops at the new `sleep` call. Click **Commit as
an edit**. The worker waits five seconds, retries the request, and
publishes the draft. The tree labels the new calls **retry publish**.

**Change the code at the next segment.** Start a new run with **review**
and send feedback. Wait until segment 2 asks for review.

1. Load **carry feedback** and click **All segments**. This version sends
   the reviewers' feedback with each draft request. In both segments, the
   preview crosses out the recorded draft and shows the new request below
   it. The preview stops there, before the lints and the review prompt,
   so it can't tell how segment 1 would end.
2. Committing an edit would draft the current round again. To finish the
   round with **review**, click **Use from the next segment** and send
   more feedback.
3. A new worker starts segment 3 with **carry feedback**. Inspect its first
   draft request. The feedback list is empty because **review** discarded
   the earlier comments.
4. Send feedback again. The draft request in segment 4 includes your latest
   comment in `feedback`.

**Replace a call with an edit.** Start a run and wait for the review
prompt. Load **carry feedback**, click **This segment**, and commit the
edit. The tree crosses out the old draft and shows the new request below
it. The edited program reuses the lint results because the lint requests
haven't changed.

**Let the review time out.** Start a run with the input
`{"doc": "launch-post", "round": 1, "review_timeout": 10000}`. Ten seconds
after the program starts waiting, `next_signal/2` returns `:timeout`, the
wait turns orange in the tree, and the run returns
`{"status": "no review", …}`. If you send feedback before the deadline,
the next round gets a fresh ten-second wait.

**Fail the replay check.** Replace `now()` with `DateTime.utc_now()` and
click **Check**. Sturdy's replay checker rejects the clock read, and the
editor marks the line.

**Complete a call by hand.** The handler answers `draft`, `lint`, and
`publish`. Any other call name stays pending. Rename `call("draft", ...)`
to `call("ask", ...)`, start a run, and select the pending call. Its
details include a form that records an outcome with `Sturdy.complete/3`.

## How it's built

- `SturdyPlayground.Versions` compiles source with
  `Sturdy.Runtime.Kettlecorn.compile/2`. Unchanged presets keep their
  names. Each distinct edit gets a label such as `custom 1` or `custom 2`.
- `SturdyPlayground.Runs` starts a `SturdyPlayground.Runs.Server` per run.
  The server owns the run's `Sturdy.Worker`, logs its events, and starts a
  replacement after `{:next_version, version}`.
- `SturdyPlayground.Handler` simulates the external services with delays
  and `Sturdy.complete/3`.
- `SturdyPlayground.Tree` gets calls and outcomes from `Sturdy.journals/2`.
  The journal omits `parallel_map` calls and preserves the original positions
  of calls after an edit. To recover program order, the run server previews
  each segment with its selected version using `Sturdy.preview_segment/3`.
  The tree uses the resulting `steps` to place calls within branches.
  Each preview starts a VM, so the server caches the result until the
  segment changes. New calls appear at the end of the segment until the
  next preview finishes.
- The **Records** tab reads the records from the store directly.
  `Sturdy.Journal` documents each record type.

Run the tests with `mix test`. They compile the shipped programs in
Kettlecorn, so they need `mix kettlecorn.install`.
