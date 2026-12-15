defmodule SturdyPlayground.TreeTest do
  use ExUnit.Case, async: true

  alias SturdyPlayground.Tree

  defmodule Program do
    import Sturdy.Program

    def run(%{"round" => round}) do
      {:ok, _} = call("before", %{})

      parallel_map(["a", "b"], fn item ->
        {:ok, _} = call("item", %{"item" => item})

        parallel_map([1], fn n -> call("nested", %{"item" => item, "n" => n}) end)
      end)

      parallel_map([1], fn _n -> :no_calls end)
      {:ok, _} = call("after", %{})

      if round < 2, do: continue_as_new(%{"round" => round + 1}), else: next_signal("done")
    end
  end

  defmodule Echo do
    @behaviour Sturdy.Handler
    @impl true
    def dispatch(%Sturdy.Call{args: args}, _config), do: {:ok, args}
  end

  setup do
    {:ok, agent} = Sturdy.Store.Memory.start_link()
    store = {Sturdy.Store.Memory, agent}
    options = [run_id: "tree", store: store, entry: {Program, :run}, program_version: "v1"]

    {:ok, worker} =
      Sturdy.Worker.start_link(options ++ [input: %{"round" => 1}, handler: {Echo, nil}])

    assert_receive {:sturdy, ^worker, "tree", {:waiting, [%Sturdy.Call{kind: :next_signal}]}},
                   5_000

    :ok = Sturdy.signal(store, "tree", "unused", "extra")
    :ok = Sturdy.signal(store, "tree", "done", "yes")
    assert_receive {:sturdy, ^worker, "tree", {:returned, "yes"}}, 5_000

    {:ok, journals} = Sturdy.journals(store, "tree")

    previews =
      Map.new(journals, fn journal ->
        {:ok, report} = Sturdy.preview_segment(options, journal.segment)
        {journal.segment, Tree.preview(report)}
      end)

    %{store: store, segments: Tree.build(journals, previews), previews: previews}
  end

  test "builds a node per segment with how each ended", %{segments: segments} do
    assert [
             %{number: 1, ended: {:continued, %{"round" => 2}}},
             %{number: 2, ended: {:returned, "yes"}}
           ] = segments
  end

  test "lays out every parallel_map between the calls around it", %{segments: [segment | _]} do
    assert [
             {:call, %Sturdy.Call{name: "before"}, nil},
             {:parallel_map, 0, [{0, item_a}, {1, item_b}]},
             {:parallel_map, 1, [{0, []}]},
             {:call, %Sturdy.Call{name: "after"}, nil}
           ] = segment.layout.items

    for {item, items} <- [{"a", item_a}, {"b", item_b}] do
      assert [
               {:call, %Sturdy.Call{name: "item", args: %{"item" => ^item}}, nil},
               {:parallel_map, 0, [{0, [{:call, %Sturdy.Call{name: "nested"}, nil}]}]}
             ] = items
    end
  end

  test "takes each call from the journal, and adds the calls the preview doesn't place", ctx do
    {:ok, [first | _]} = Sturdy.journals(ctx.store, "tree")
    [before | rest] = Enum.sort_by(Sturdy.Journal.calls(first), & &1.index)
    fresh = %{before | outcome: {:ok, "fresh"}}
    unplaced = %{before | key: "unplaced", index: 999}

    layout = Tree.layout(ctx.previews[1], {:running, first.versions}, [fresh, unplaced | rest])
    assert [{:call, %Sturdy.Call{outcome: {:ok, "fresh"}}, nil} | _] = layout.items
    assert {:call, %Sturdy.Call{key: "unplaced"}, nil} = List.last(layout.items)
  end

  test "lists the signals buffered at the end of each segment", %{segments: segments} do
    [_first, second] = segments
    assert [%Sturdy.Signal{topic: "unused", value: "extra", segment: 2}] = second.signals
  end
end
