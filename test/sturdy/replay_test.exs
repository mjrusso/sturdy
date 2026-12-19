defmodule Sturdy.ReplayTest do
  use ExUnit.Case, async: true

  alias Sturdy.{Journal, Store, Worker}
  alias Sturdy.Runtime.Process, as: Local
  alias Sturdy.Store.Memory

  @journal Path.expand("../fixtures/journals/parallel_review.jsonl", __DIR__)

  setup do
    {:ok, memory} = Memory.start_link()
    records = @journal |> File.stream!() |> Enum.map(&JSON.decode!/1)
    %{store: {Memory, memory}, records: records}
  end

  test "malformed requests and invalid branch operations return explicit errors" do
    journal = Journal.new()
    branches = Sturdy.Branches.new()

    assert {:error, "invalid runtime request"} =
             Sturdy.Replay.plan(journal, branches, {:fork, [], 0})

    assert {:error, "invalid runtime request"} =
             Sturdy.Replay.plan(journal, branches, {:call, [[0, -1]], "prompt", %{}, []})

    assert {:error, "unknown branch [[0, 0]]"} =
             Sturdy.Replay.plan(journal, branches, {:call, [[0, 0]], "prompt", %{}, []})

    assert {:error, "the root branch cannot report done"} =
             Sturdy.Replay.plan(journal, branches, {:done, []})

    assert {:error, "continue_as_new can be called only from the program's main process"} =
             Sturdy.Replay.plan(journal, branches, {:continue, [[0, 0]], %{}})
  end

  test "runtime calls must use a supported name and options" do
    for {name, opts} <- [
          {"work", [timout: 100]},
          {"work", [timeout: 10, timeout: 20]},
          {"sturdy.unknown", []},
          {"sturdy.now", [timeout: 10]},
          {"sturdy.sleep", [exclusive: "device"]},
          {"sturdy.next_signal", [exclusive: "device"]}
        ] do
      request = {:call, [], name, %{"ms" => 1, "topic" => "ready"}, opts}

      assert {:error, "invalid runtime request"} =
               Sturdy.Replay.plan(Journal.new(), Sturdy.Branches.new(), request)
    end
  end

  test "a saved journal shows which calls a proposed edit reuses or starts", ctx do
    {:ok, nil} = Store.append(ctx.store, "review", ctx.records, nil)

    assert {:ok, %{segments: [unchanged]}} = preview(ctx.store, :review)

    assert Enum.map(unchanged.reused, & &1.args["agent"]) ==
             ["coder", "first_reviewer", "second_reviewer"]

    assert unchanged.new_calls == []

    assert [%{args: %{"topic" => "approval"}, timeout: 300_000} = wait] =
             unchanged.pending

    assert unchanged.outcome == {:waiting, [wait]}

    assert {:ok, %{segments: [edited]}} = preview(ctx.store, :strict_review)
    assert [%{args: %{"agent" => "coder"}}] = edited.reused
    assert edited.outcome == {:waiting, edited.new_calls}

    assert Enum.map(edited.new_calls, & &1.args["agent"]) ==
             ["first_reviewer", "second_reviewer"]

    assert edited.pending == []
    assert Enum.any?(edited.not_reached, &(&1.kind == :next_signal))
  end

  test "a child call without branch metadata is rejected by both startup paths", ctx do
    records =
      Enum.map(ctx.records, fn
        %{"branch" => [_ | _]} = child -> Map.delete(child, "branch")
        record -> record
      end)

    {:ok, nil} = Store.append(ctx.store, "review", records, nil)

    assert {:error, {:journal, message}} = preview(ctx.store, :review)
    assert message =~ "invalid branch"

    {:ok, _worker} =
      Worker.start_link(
        program_version: "v1",
        store: ctx.store,
        run_id: "review",
        runtime: {Local, []},
        entry: {__MODULE__, :review}
      )

    assert_receive {:sturdy, _, "review", {:failed, {:journal, ^message}}}
  end

  test "outcomes use the requesting child and preview retains stored metadata", ctx do
    records =
      Enum.map(ctx.records, fn
        %{"type" => "call", "segment" => 1, "args" => %{"agent" => "first_reviewer"}} = child ->
          %{child | "branch" => []}

        record ->
          record
      end)

    {:ok, nil} = Store.append(ctx.store, "review", records, nil)

    assert {:ok, %{segments: [%{outcome: {:waiting, [_]}, reused: reused, new_calls: []}]}} =
             preview(ctx.store, :review)

    assert Enum.any?(
             reused,
             &match?(%{branch: [], args: %{"agent" => "first_reviewer"}}, &1)
           )

    :ok = Sturdy.signal(ctx.store, "review", "approval", "approved")

    {:ok, _worker} =
      Worker.start_link(
        program_version: "v1",
        store: ctx.store,
        run_id: "review",
        runtime: {Local, []},
        entry: {__MODULE__, :review}
      )

    assert_receive {:sturdy, _, "review", {:returned, "approved"}}
  end

  test "a resumed wait uses its recorded deadline when the edit removes the timeout", ctx do
    records =
      Enum.map(ctx.records, fn
        %{"name" => "sturdy.next_signal"} = wait -> %{wait | "at" => 0}
        record -> record
      end)

    {:ok, nil} = Store.append(ctx.store, "review", records, nil)
    {:ok, _records, cursor} = Store.load(ctx.store, "review", nil)
    :ok = Store.commit_edit(ctx.store, "review", cursor, "v2")

    {:ok, _worker} =
      Worker.start_link(
        store: ctx.store,
        run_id: "review",
        runtime: {Local, []},
        entry: {__MODULE__, :review},
        program_version: "v2"
      )

    assert_receive {:sturdy, _, "review", {:returned, "timeout"}}
    assert {:ok, replayed, _cursor} = Store.load(ctx.store, "review", nil)

    [wait] =
      for %{"type" => "call", "segment" => 1, "name" => "sturdy.next_signal"} = record <- replayed,
          do: record

    assert wait["timeout"] == 300_000

    assert %{"type" => "timeout", "segment" => 1, "key" => wait["key"]} in replayed

    assert {:ok, journal} = Sturdy.journal(ctx.store, "review")
    assert Sturdy.Call.deadline(Journal.call(journal, wait["key"])) == 300_000
  end

  def review(task), do: review(task, "Review: ")
  def strict_review(task), do: review(task, "Review strictly: ")

  defp review(task, review_prefix) do
    work = prompt("coder", "Implement: " <> task)

    Sturdy.Program.parallel_map(["first_reviewer", "second_reviewer"], fn agent ->
      prompt(agent, review_prefix <> work)
    end)

    Sturdy.Program.next_signal("approval")
  end

  defp prompt(agent, message) do
    args = %{"agent" => agent, "message" => message}
    {:ok, %{"reply" => reply}} = Sturdy.Program.call("prompt", args, exclusive: "agent:" <> agent)
    reply
  end

  defp preview(store, entry) do
    Sturdy.preview(
      program_version: "v2",
      store: store,
      run_id: "review",
      runtime: {Local, []},
      entry: {__MODULE__, entry}
    )
  end
end
