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
