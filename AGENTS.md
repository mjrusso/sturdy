# Sturdy Agent Instructions

These instructions apply throughout the Sturdy repository.

## What Sturdy is

Sturdy restarts durable programs from the top and reuses recorded outcomes
for matching calls. Handlers may receive unfinished calls again.

- Keep Sturdy independent of its consumers and of any sandbox. Add no web
  framework, database, or consumer-specific dependencies. An application
  supplies storage (`Sturdy.Store`) and the calls Sturdy doesn't make itself
  (`Sturdy.Handler`). A runtime adapter (`Sturdy.Runtime`) runs the program.
- The key format in `Sturdy.Key` is a data format: every stored result is
  found by it. Change it only as a new version that still reads the old one,
  and keep the version 1 test values unchanged.
- Decide everything about signals and deadlines from the order of records in
  the store, never from the order a worker meant to write them.
- Do not publish to Hex until the API has settled.

## Working here

- Enter the development shell with `nix develop`, then run
  `just bootstrap deps` on a fresh checkout.
- Run `just precommit` after changes and fix every failure. Set `STURDY_BASE`
  to the target branch to include committed changes in the Credo comparison.
- Write a direct commit title. Include a body when the title and diff need
  additional context.
