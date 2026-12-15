defmodule SturdyPlayground.FormatTest do
  use ExUnit.Case, async: true

  alias SturdyPlayground.Format

  test "describes every ending a preview can report" do
    for {ending, text} <- [
          {:current, "current segment"},
          {:same, "same ending"},
          {{:different_state, %{"n" => 2}}, ~s(continues with {"n":2})},
          {{:returned, "new"}, ~s(returns "new")},
          {{:different_value, "new"}, ~s(returns "new" instead)},
          {{:raised, "no"}, "raises no"},
          {:not_reached, "unknown — waiting for an outcome"},
          {{:crashed, :oom}, "crashes: :oom"}
        ] do
      assert Format.ending(ending) == text
    end
  end

  test "describes a call's outcome, or why it has none" do
    call = %Sturdy.Call{
      run_id: "run",
      segment: 1,
      kind: :call,
      name: "draft",
      key: "k",
      args: %{},
      branch: [],
      index: 1
    }

    for {fields, text} <- [
          {[outcome: {:ok, "draft 1"}], ~s("draft 1")},
          {[outcome: {:error, "down"}], ~s(error: "down")},
          {[outcome: :timeout], "timed out"},
          {[kind: :sleep, outcome: {:ok, nil}], "done"},
          {[suspended?: true], "suspended by edit"},
          {[index: nil], "not requested yet"},
          {[], "pending"}
        ] do
      assert Format.outcome(struct!(call, fields)) == text
    end
  end
end
