# Durable approval with Kettlecorn and Slap

The [guest program](guest/approval.ex) records the current time, asks the
[host handler](lib/quote_handler.ex) for a quote, and waits for approval.
The [store](lib/store.ex) saves the journal in a local
[Slap](https://hex.pm/packages/slap_streams) stream so you can
resume the run after restarting the application.

Use the [quickstart](../../README.md#quickstart) to try the edit API with
the in-memory store.

The example uses Elixir 1.20 and Erlang/OTP 29. Run `nix develop` from the
repository root, then run these commands in that same shell.

```sh
just bootstrap
cd examples/approval
mix deps.get
mix kettlecorn.install
```

## Stop and resume the run

```sh
data="$(mktemp -d)"
mix run approval.exs start "$data"
mix run approval.exs approve "$data"
```

`start` prints `Generated quote` and exits after recording the approval wait.
`approve` opens the same journal, records approval, and starts a new guest.
The quote in `Returned` should have the same ID and timestamp. Use a fresh
data directory to generate a new quote.

## Edit the stopped run

Use a fresh data directory and run `edit` between `start` and `approve`:

```sh
data="$(mktemp -d)"
mix run approval.exs start "$data"
mix run approval.exs edit "$data"
mix run approval.exs approve "$data"
```

`edit` previews [v2](guest/approval_v2.ex) against the journal, checks that
it reaches the approval wait without adding calls, and commits the version
to Slap. `approve` reads the selected version from the journal. The return
includes `"program_version":"v2"` and the original quote.

Send all journal writes through the adapter. It assigns every append a Slap
stream sequence based on the starting offset. An edit uses the preview's
offset for both the sequence check and the new producer epoch. A concurrent
write invalidates the preview, and a committed edit fences earlier workers.

## Check an edited guest program

The `check` command compiles the guest program and checks its calls without
opening a journal or invoking `Approval.run/1`. Replace `Program.now/0` with
a direct clock read in a copy of the source:

```sh
edited="$(mktemp -d)/approval.ex"
sed 's/Program.now()/DateTime.utc_now()/' guest/approval.ex > "$edited"
mix run approval.exs check "$edited"
```

The check reports the line with `DateTime.utc_now/0`. Run
`mix run approval.exs check` to check the original program.

## Wake a stopped worker

The [wake-up tests](test/wakeup_test.exs) use the same Slap store with a
shorter program that waits for approval until a deadline. They use Sturdy's
Process runtime, so you can run them without installing Kettlecorn.

```sh
mix test test/wakeup_test.exs
```

One host periodically scans the journals of known runs. It handles stops,
edits, and starts for each run in order. The tests call `scan/2` explicitly
and pass the result of each scan to the next.

When a worker reports a wait, the host stops it and remembers the program
version and call. A later scan resumes the run if the version changes, the
call gets an outcome, or its deadline passes. Idle runs need no process of
their own. To reduce the delay before the next scan, the host can also
check a run when the store reports a write to its journal.

Each program in these tests waits for one call at a time, with a finite
deadline. For a call without a deadline, wait for an outcome or a change
in the program version.

For parallel programs, track every call in the worker's `{:waiting, calls}` event.
Resume the run when any of those calls gets an outcome or reaches its
deadline.

After a restart, the host replays unfinished runs to find out what the
current code needs. In one test, an edit replaces a quote request with an
approval wait. Once approval arrives, `Sturdy.Journal.pending/1` lists only
the old quote. Waiting for that quote would delay a run that can already
finish. Replay can dispatch unfinished work again, so handlers must tolerate
repeated requests.

The host pauses a run if its worker fails or loses ownership. Later scans
skip it until the host clears that status. The example keeps this status in
memory. To preserve pauses across restarts, save them with the list of runs
to scan.
