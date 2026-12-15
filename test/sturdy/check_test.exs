defmodule Sturdy.CheckTest do
  use ExUnit.Case, async: true

  alias Sturdy.Check

  defp call(module, function, arity, lines \\ [3]),
    do: %{module: module, function: function, arity: arity, lines: lines}

  defp report(imports, opts \\ []) do
    [
      %{
        application: "program",
        modules: [
          %{
            module: "Elixir.Program",
            imports: imports,
            funs: Keyword.get(opts, :funs, []),
            instructions: Keyword.get(opts, :instructions, [])
          },
          %{module: "Elixir.Program.Helper", imports: [], funs: [], instructions: []}
        ]
      },
      # Another application's modules aren't the program's to check.
      %{
        application: "library",
        modules: [
          %{
            module: "Elixir.Library",
            imports: [call("Elixir.System", "os_time", 0)],
            funs: [],
            instructions: [%{name: "send", lines: []}]
          }
        ]
      }
    ]
  end

  test "pure modules, the program's own, Sturdy.Program and the allowed ones pass" do
    imports = [
      call("Elixir.Enum", "__in__", 2),
      call("Elixir.Enum", "map", 2),
      call("erlang", "+", 2),
      call("maps", "get", 2),
      call("timer", "minutes", 1),
      call("Elixir.ArgumentError", "exception", 1),
      call("Elixir.Program.Helper", "go", 0),
      call("Elixir.Sturdy.Program", "parallel_map", 2),
      call("Elixir.Sturdy.Program", "continue_as_new", 1),
      call("Elixir.Host.Program", "prompt", 2),
      call("Elixir.Host.Program.TurnFailed", "message", 1)
    ]

    assert Check.check(report(imports), "program", [Host.Program]) == :ok
  end

  test "a call or a function reference that can differ between runs is refused" do
    report =
      report(
        [
          call("Elixir.DateTime", "utc_now", 0, [7]),
          call("erlang", "unique_integer", 1),
          call("timer", "sleep", 1, [8])
        ],
        funs: [call("Elixir.System", "os_time", 0, [9])]
      )

    assert {:error, refusals} = Check.check(report, "program")

    assert Enum.map(refusals, &Check.format/1) == [
             "Program (line 7): calls DateTime.utc_now/0, which isn't on the allowlist",
             "Program (line 3): calls :erlang.unique_integer/1, which can differ between runs",
             "Program (line 8): calls :timer.sleep/1, which isn't on the allowlist",
             "Program (line 9): calls System.os_time/0, which isn't on the allowlist"
           ]
  end

  test "default permissions match exact function arities and exclude atom-table operations" do
    imports = [
      call("Elixir.String", "upcase", 1),
      call("Elixir.String", "upcase", 3),
      call("Elixir.String", "to_existing_atom", 1),
      call("erlang", "binary_to_existing_atom", 2),
      call("erlang", "new_export", 0),
      call("maps", "new_export", 0)
    ]

    assert {:error, [wrong_arity, atom_read, erlang_atom_read, erlang_new, maps_new]} =
             Check.check(report(imports), "program")

    assert wrong_arity.reason =~ "String.upcase/3"
    assert atom_read.reason =~ "String.to_existing_atom/1"
    assert erlang_atom_read.reason =~ ":erlang.binary_to_existing_atom/2"
    assert erlang_new.reason == "calls :erlang.new_export/0, which isn't on the allowlist"
    assert maps_new.reason =~ ":maps.new_export/0"

    assert Check.check(report([call("Elixir.String", "to_existing_atom", 1)]), "program", [String]) ==
             :ok
  end

  test "apply, send and receive are refused" do
    instructions = for name <- ~w(apply send wait_timeout), do: %{name: name, lines: [4]}
    assert {:error, refusals} = Check.check(report([], instructions: instructions), "program")

    assert Enum.map(refusals, & &1.reason) == [
             "uses apply, which calls a function chosen as it runs",
             "sends a message",
             "receives messages, whose order can differ between runs"
           ]
  end

  test "a refused field access names the source syntax and its lines" do
    report = report([call("elixir_erl_pass", "no_parens_remote", 2, [4, 7])])

    assert {:error, [refusal]} = Check.check(report, "program")

    assert Check.format(refusal) ==
             "Program (line 4, 7): uses `x.field`, which can call a function when `x` is a module. " <>
               "Match on the map or use `Map.fetch!/2` to read a field"

    assert Check.check(report, "program", [:elixir_erl_pass]) == :ok
  end

  test "a report must contain modules for the requested application" do
    assert {:error, [refusal]} = Check.check(report([]), "other")
    assert Check.format(refusal) == ~s(the call report contains no modules for "other")
    assert {:error, [%{module: nil}]} = Check.check([], "program")

    assert {:error, [%{module: nil}]} =
             Check.check([%{application: "program", modules: []}], :program)
  end

  test "the application can be named with an atom" do
    assert Check.check(report([]), :program) == :ok
  end
end
