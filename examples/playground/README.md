# Sturdy playground

Run a document review in your browser. Watch the program draft a post,
check three sections in parallel, and wait for your approval. Then try
[restarting the worker](#restart-a-worker) or [repairing a failed run](#repair-a-failed-run)
to see which results Sturdy reuses.

The playground simulates drafting, linting, and publishing. Approving
a draft won't publish anything outside the app.

## Run the example

From the repository root, run `nix develop` to get Elixir 1.20 and
Erlang/OTP 29. Run these commands in that shell.

```sh
just bootstrap
cd examples/playground
mix setup
mix kettlecorn.install
mix phx.server
```

Open <http://localhost:4000>. The Phoenix LiveView app listens on
`127.0.0.1` and runs your program in a
[Kettlecorn](https://hex.pm/packages/kettlecorn) sandbox.

Your browser needs internet access because
[live_monaco_editor](https://hex.pm/packages/live_monaco_editor) loads
[Monaco](https://microsoft.github.io/monaco-editor/) from jsDelivr.

## Run your first review

1. Leave the [**review** program](priv/programs/1_review.ex) and its
   input unchanged. Click **Start a run**.
2. In **Tree**, watch the `draft` call finish and three `lint` calls
   start. Each checks one section of the post. Select a call to inspect
   its arguments and outcome.
3. When the program reaches `next_signal`, leave **Topic** set to
   `review`. Enter `Tighten the intro` in **Value** and click **Send signal**.
4. A second round starts. Wait for the next review prompt, then send
   `approve` on the same topic. The program publishes the draft and
   returns a URL, the number of rounds, the lint results, and the time
   the final round started.

Both rounds belong to the same run. Each round is a **segment**.
Any response other than `approve` makes the program call
`continue_as_new/1` with the next round number. The same worker starts
the program again with that input. By default, you have five minutes
to respond each time the program asks for review.

Compare the lint calls in **Tree** and **Records**. The tree groups
calls by segment and branch, so the sections always appear in the
same order. The **Records** tab shows the order in which the store
saved the results. The last section can finish first.

The journal survives a worker restart. **Restarting the server clears
all runs.** The [approval example](../approval/README.md) shows how to
keep a journal on disk.

Choosing a preset from **Load a program** replaces the code in the
editor. It leaves **Input** and the selected run unchanged. Click
**Start a run** to try the code in a new run, or **This segment** to
preview it against the selected run's current segment.

## Restart a worker

Start a new run with **review**. While the three lint calls are pending,
click **Kill worker**, then **Resume**. The replacement worker reuses
the finished draft and any recorded lint results. It asks the handler
to repeat unfinished checks.

Look in **Events**. Killing the worker doesn't stop the original checks,
so you may see the same section finish twice. The first outcome recorded
in the journal wins.

## Repair a failed run

Choose **review** from **Load a program** and start a new run. The
service buttons show their current state. Click **publish up** to turn
the service off.

1. Send `approve` and wait for the run to fail. The publish call returns
   an error, but the program expects `{:ok, url}`.
2. Click **publish down** to restore the service. Restarting the same
   code would replay the recorded error.
3. Load [**retry publish**](priv/programs/2_retry_publish.ex) and click
   **This segment** to preview the change against the failed run.
   The new code handles the recorded error and calls `sleep/1`. The
   preview stops there because the journal has no result for that call.
4. Click **Commit as an edit**. The worker waits five seconds, retries
   the publish request, and finishes the run with the new URL.

Look for the **retry publish** label on the new calls in the tree.
You didn't have to approve the draft again.

## Change how the program uses feedback

The original program starts another round when you send feedback, but
it discards the comment. [**carry feedback**](priv/programs/3_carry_feedback.ex)
includes earlier comments in each draft request. Try applying this
change at two different points in a run.

### Replace the current draft

Start a run with **review** and wait for the first review prompt.
Note the record numbers beside the three lint calls.

Load **carry feedback** and click **This segment**. The preview crosses
out the original draft request and shows a new one with an extra
argument, `feedback: []`. The preview has no result for the new request,
so it stops there and marks the lint calls **not reached**.

Click **Commit as an edit**. Once the new draft arrives, compare the
lint calls with the ones you saw earlier. They have the same record
numbers. The worker reused the results because the document, round,
and section arguments stayed the same.

### Keep the current draft and change the next round

1. Start a new run with **review**. Send feedback and wait for segment 2
   to ask for review.
2. Load **carry feedback** and click **All segments**. Both previews
   stop at the changed draft request, before the lints and review prompt.
   Sturdy can't tell how segment 1 would have ended with the new code.
3. Click **Use from the next segment** and send more feedback. Segment 2
   finishes with **review**. A new worker starts segment 3 with
   **carry feedback**.
4. Inspect the draft request in segment 3. The feedback list is empty
   because the first two rounds discarded your comments. Send feedback
   once more. In segment 4, `feedback` contains your latest comment.

## Explore signals, timeouts, and replay

### Send feedback before the program asks

Start a run with **review** and immediately send two short comments,
such as `one` and `two`, before the lint checks finish. Sturdy buffers
both signals. Segment 1 takes the first and segment 2 takes the second.
In **Records**, both signals appear before either wait. Select the
second `next_signal` call in **Tree** to see which record supplied
its value.

### Let a review time out

Load **review**, set **Input** to the following JSON, and start a run.

```json
{"doc": "launch-post", "round": 1, "review_timeout": 10000}
```

The ten seconds start when the program asks for review. If you don't
respond, the wait turns orange in the tree, `next_signal/2` returns
`:timeout`, and the program returns `{"status": "no review", "rounds": 1}`.
If you send feedback in time, the next round gets a fresh ten-second wait.
Remove `review_timeout` from **Input** to restore the five-minute default
for new runs.

### Check an edit before running it

In **review**, replace `now()` with `DateTime.utc_now()` and click **Check**.
Sturdy flags the line in the editor because a direct clock read could give a
different result on replay.

## Complete a call by hand

The handler answers `draft`, `lint`, and `publish`. Other external calls
stay pending until you supply a result.

Reload **review**, change the call name from `"draft"` to `"ask"`, and start
a run. Select the pending `ask` call, leave the status at `ok`, enter
`My first draft`, and click **Complete**. The app records your text with
`Sturdy.complete/3` and the program starts the lint checks.

## How it's built

- [Versions](lib/sturdy_playground/versions.ex) compiles programs with
  `Sturdy.Runtime.Kettlecorn.compile/2`. Each preset keeps its name.
  Each distinct edit gets a label such as `custom 1` or `custom 2`.
- [Runs](lib/sturdy_playground/runs.ex) starts a [server](lib/sturdy_playground/runs/server.ex)
  for each run. The server owns the worker, logs its events, and starts
  a replacement when it receives `{:next_version, version}`.
- The [handler](lib/sturdy_playground/handler.ex) simulates external
  services and calls `Sturdy.complete/3` after a delay.
- **Records** lists [journal records](../../lib/sturdy/journal.ex) in the
  order the store saved them. The [tree](lib/sturdy_playground/tree.ex)
  shows calls in program order. The journal doesn't record `parallel_map`
  itself, so the server uses `Sturdy.preview_segment/3` to find where
  each branch belongs.

Run `mix test` from `examples/playground`. The tests compile the example
programs in Kettlecorn, so they need the runtime you installed with
`mix kettlecorn.install`.
