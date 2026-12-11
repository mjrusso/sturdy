# Durable approval with Kettlecorn and Slap

The [guest program](guest/approval.ex) records the current time, asks the
[host handler](lib/quote_handler.ex) for a quote, and waits for approval.
The [store](lib/store.ex) saves the journal in a local
[Slap](https://hex.pm/packages/slap_streams) stream so the program can
resume in a fresh BEAM.

This example demonstrates restart recovery and edits backed by Slap.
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

The `check` command inspects the call report without opening a journal or
running the guest. Replace `Program.now/0` with a direct clock read in a copy
of the source:

```sh
edited="$(mktemp -d)/approval.ex"
sed 's/Program.now()/DateTime.utc_now()/' guest/approval.ex > "$edited"
mix run approval.exs check "$edited"
```

The check reports the line with `DateTime.utc_now/0`. Run
`mix run approval.exs check` to check the original program.
