default:
    @just --list

test:
    mix test

# Needs the Kettlecorn runtime: `mix kettlecorn.install`.
test-kettlecorn:
    mix test --only kettlecorn

compile:
    mix compile --warnings-as-errors

format:
    mix format

format-check:
    mix format --check-formatted

lint: format-check
    mix deps.unlock --check-unused || (echo "Run 'mix deps.unlock --unused' to fix" && exit 1)

credo:
    mix credo

credo-diff:
    mix credo diff --from-git-merge-base "${STURDY_BASE:-HEAD}"

types:
    mix dialyzer --format short

reach:
    mix reach.check --arch --smells

# Report the risk of changes since the baseline.
reach-changed:
    mix reach.check --changed --base "${STURDY_BASE:-HEAD}"

xref-cycles:
    mix xref graph --format cycles --label compile-connected --fail-above 0

precommit: compile lint credo-diff types reach xref-cycles test

docs:
    mix docs --warnings-as-errors

package:
    mix hex.build

bootstrap:
    mix local.hex --force --if-missing
    mix local.rebar --force --if-missing

deps:
    mix deps.get

test-package:
    #!/usr/bin/env bash
    set -euo pipefail
    tmp=$(mktemp -d)
    trap 'rm -rf -- "$tmp"' EXIT
    mix hex.build --output "$tmp/sturdy.tar"
    cd "$tmp"
    mkdir sturdy
    tar -xOf sturdy.tar contents.tar.gz | tar -xz -C sturdy
    test -s sturdy/LICENSE
    elixir -e '
      Mix.install([{:sturdy, path: Path.expand("sturdy")}])
      false = Code.ensure_loaded?(Kettlecorn)
      true = File.regular?(Application.app_dir(:sturdy, "priv/guest/runtime.ex"))
      Code.require_file("sturdy/test/support/store_contract.ex")
      {:ok, pid} = Sturdy.Store.Memory.start_link()
      Sturdy.StoreContract.check({Sturdy.Store.Memory, pid}, "smoke")
    '

    # The release under test may not be on Hex yet.
    awk '
      /^## / { quickstart = ($0 == "## Quickstart") }
      quickstart && /^```elixir$/ { code = 1; next }
      /^```/ { code = 0 }
      code && /^Mix[.]install\(/ {
        print "Mix.install([{:sturdy, path: Path.expand(\"sturdy\")}])"
        installs++
        next
      }
      code { print }
      END { if (installs != 1) exit 1 }
    ' sturdy/README.md > quickstart.exs
    elixir quickstart.exs | tee quickstart.log
    test "$(grep -c '^Pricing notebook$' quickstart.log)" = 1
    grep -Fxq 'notebook at $12: approved' quickstart.log

bench:
    mix run bench/replay.exs
