# Resume an approval run after a restart

A program gets a quote for a notebook and waits for approval. The
application exits while the program waits. You'll restart it to approve
the purchase and finish the run with the original quote.

You can even [edit the program](#edit-the-stopped-run) while it's
stopped. When you restart the application, Sturdy runs the new code
using the recorded quote.

The [quickstart](../../README.md#quickstart) keeps the journal in memory.
Here, the application saves it to disk in a local
[Slap](https://hex.pm/packages/slap_streams) stream. The `start`, `edit`,
and `approve` commands each open the journal in the directory you supply.

## Run the example

From the repository root, run `nix develop` to get Elixir 1.20 and
Erlang/OTP 29. Run the remaining commands in that shell.

```sh
just bootstrap
cd examples/approval
mix deps.get
mix kettlecorn.install
```

The [program](guest/approval.ex) runs in a
[Kettlecorn](https://hex.pm/packages/kettlecorn) sandbox. The Elixir
application outside the sandbox runs the [quote handler](lib/quote_handler.ex)
and manages the [journal store](lib/store.ex).

## Stop and resume the run

The example always uses the run ID `/sturdy/approval`. A fresh directory
gives you an empty journal for that ID. Keep the shell open so you can
reuse `$data` when you approve the purchase.

```sh
data="$(mktemp -d)"
mix run approval.exs start "$data"
```

Look for `Generated quote` and note the quote's `id` and `requested_at`.
Once the worker records the approval wait, the command stops the worker
and exits.

Now send approval and start a new worker for the same run.

```sh
mix run approval.exs approve "$data"
```

Compare the quote in `Returned` with the one printed by `start`. The ID
and timestamp match, and **`Generated quote` appears only once** across
the two commands. The program ran from the top, but Sturdy reused the
recorded clock reading and quote. The approval signal let the program
finish.

## Edit the stopped run

[Version 2](guest/approval_v2.ex) adds `program_version` to the return
value. It makes the same calls as the original program, so it can reuse
the quote and the approval wait.

Start a new run in a fresh directory. This time, preview and commit the
edit before approving the purchase.

```sh
data="$(mktemp -d)"
mix run approval.exs start "$data"
mix run approval.exs edit "$data"
```

The [edit command](approval.exs) checks that version 2 reaches the
existing approval wait without making any new calls. It then records
the version label in the journal and prints `Committed v2`.

```sh
mix run approval.exs approve "$data"
```

The application reads the version label from the journal to choose
which code to run. Look for `"program_version":"v2"` in `Returned`,
alongside the original quote and `"decision":"approved"`.

## Check an edited guest program

The program uses `Program.now/0` so replay gives it the original timestamp.
A direct clock read could change the arguments to the quote request and
cause the handler to generate a second quote.

Try replacing the clock read in a temporary copy of the program.

```sh
edited="$(mktemp -d)/approval.ex"
sed 's/Program.now()/DateTime.utc_now()/' guest/approval.ex > "$edited"
mix run approval.exs check "$edited"
```

**This check fails on purpose.** Sturdy points to the line that calls
`DateTime.utc_now/0`. The command compiles the program and checks its
calls without opening a journal or running `Approval.run/1`.

Run the check without a file argument to verify the original program.
It prints `Guest program passed the replay check.`

```sh
mix run approval.exs check
```

## How it works

### Wake a stopped worker

In the walkthrough, you decide when to run `approve`. In an application,
approval might arrive while the worker is stopped, or a deadline might
pass while the host is offline. The [wake-up tests](test/wakeup_test.exs)
show how a single host can recover both events by periodically scanning
the journals of known runs.

```sh
mix test test/wakeup_test.exs
```

The tests use the same Slap store with Sturdy's Process runtime, so they
don't need Kettlecorn. Each call to `scan/2` checks the journals once
and returns the state to pass to the next scan.

#### Decide when to resume

The host handles starts, stops, and edits for each run one at a time.

1. When a worker reports `{:waiting, calls}`, the host stops it and
   remembers the program version and blocking call for the next scan.
2. On each scan, the host leaves the run idle only if the program version
   and segment are unchanged and the same call is still active, has no
   outcome, and hasn't reached its deadline. Otherwise, the host starts
   a worker.
3. If a worker fails or loses its claim, the host pauses the run. Later
   scans skip it until the host clears the pause. The tests keep pauses
   in memory. To preserve them across restarts, save them with the list
   of runs to scan.

Each program in the tests waits for one call at a time. For parallel
programs, track every call in the waiting event and resume when any one
gets an outcome or reaches its deadline. A store notification can
trigger an earlier scan.

#### Recover after an edit

After a restart, the host has forgotten which calls were blocking each
run. On the first scan, it replays each unfinished run with the version
selected in the journal to find out what still blocks it.

One test replaces a pending quote request with an approval wait. Once
approval arrives, `Sturdy.Journal.pending/1` lists only the old quote.
The edited program can already finish. Waiting for every pending call
would leave it stuck until the quote arrived.

Replay can dispatch unfinished work again, so
[make repeated requests safe](../../README.md#handle-repeated-dispatches).

### How the store commits an edit

Route all journal writes through the [Slap adapter](lib/store.ex).
It uses each append's starting offset as its stream sequence. For an
edit, the adapter also uses the preview's offset as the new producer
epoch.

If another writer appends first, the offset changes and the edit fails.
If the edit commits first, Slap rejects further writes from the old
worker. See [Preview and apply an edit](../../README.md#preview-and-apply-an-edit)
for how to handle a stale preview.
