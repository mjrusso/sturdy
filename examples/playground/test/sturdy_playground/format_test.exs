defmodule SturdyPlayground.FormatTest do
  use ExUnit.Case, async: true

  alias SturdyPlayground.Format

  test "distinguishes a wait in the current segment from an unknown ending" do
    assert Format.ending(%{ending: :current, outcome: {:waiting, []}}) == "current segment"

    assert Format.ending(%{ending: :unknown, outcome: {:waiting, []}}) ==
             "unknown — waiting for an outcome"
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
