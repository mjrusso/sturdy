defmodule SturdyPlayground.RunsTest do
  use ExUnit.Case

  alias SturdyPlayground.Runs
  alias SturdyPlayground.Services
  alias SturdyPlayground.Tree
  alias SturdyPlayground.Versions

  @moduletag timeout: 120_000

  setup do
    on_exit(fn ->
      for {service, false} <- Services.list(), do: Services.toggle(service)
    end)
  end

  defp preset(name) do
    {^name, source} = List.keyfind(Versions.presets(), name, 0)
    {:ok, version} = Versions.compile(source)
    version
  end

  defp start(version) do
    {:ok, id} = Runs.start(version, %{"doc" => "post", "round" => 1})
    id
  end

  defp await(id, check, timeout \\ 30_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_await(id, check, deadline)
  end

  defp do_await(id, check, deadline) do
    {:ok, %{segments: segments}} = Runs.snapshot(id)

    cond do
      check.(segments) ->
        segments

      System.monotonic_time(:millisecond) > deadline ->
        flunk("timed out; the run is at #{inspect(segments, pretty: true, limit: 20)}")

      true ->
        Process.sleep(50)
        do_await(id, check, deadline)
    end
  end

  defp waiting_for_review?(segments) do
    Enum.any?(List.last(segments).calls, &(&1.kind == :next_signal and &1.outcome == nil))
  end

  # The calls a segment's layout from a preview shows, with their annotations.
  defp rows(%{layout_note: nil, layout: %{items: items}}), do: rows(items)
  defp rows(%{layout_note: _note}), do: []

  defp rows(items) when is_list(items) do
    Enum.flat_map(items, fn
      {:call, call, annotation} -> [{call, annotation}]
      {:parallel_map, _parallel, branches} -> Enum.flat_map(branches, &rows(elem(&1, 1)))
    end)
  end

  test "a preset's version is named after it, and other source is numbered" do
    version = preset("review")
    assert version.label == "review"
    assert {:ok, ^version} = Versions.compile(version.source)

    {:ok, custom} = Versions.compile(version.source <> "\n# edited\n")
    assert custom.label =~ ~r/^custom \d+$/
  end

  test "a review that doesn't arrive in time ends the run" do
    {:ok, id} =
      Runs.start(preset("review"), %{"doc" => "post", "round" => 1, "review_timeout" => 200})

    [segment] = await(id, &match?([%{ended: {:returned, _}}], &1))
    assert {:returned, %{"status" => "no review", "rounds" => 1}} = segment.ended

    assert [%Sturdy.Call{outcome: :timeout}] =
             Enum.filter(segment.calls, &(&1.kind == :next_signal))
  end

  test "feedback continues the run as a new segment, and approval returns" do
    id = start(preset("review"))
    await(id, &waiting_for_review?/1)

    :ok = Runs.signal(id, "review", "More detail")
    segments = await(id, &(length(&1) == 2 and waiting_for_review?(&1)))
    assert [%{ended: {:continued, %{"round" => 2}}}, %{number: 2}] = segments

    :ok = Runs.signal(id, "review", "approve")
    [_first, second] = await(id, &match?([_, %{ended: {:returned, _}}], &1))
    assert {:returned, %{"rounds" => 2, "url" => "https://docs.example.com/post"}} = second.ended
  end

  test "a draft completes with feedback that isn't a string" do
    id = start(preset("carry feedback"))
    await(id, &waiting_for_review?/1)

    :ok = Runs.signal(id, "review", %{"comment" => "Shorten the introduction"})
    [_first, second] = await(id, &(length(&1) == 2 and waiting_for_review?(&1)))

    draft = Enum.find(second.calls, &(&1.name == "draft"))
    assert {:ok, text} = draft.outcome
    assert text =~ "Shorten the introduction"
  end

  test "a rejected edit leaves a returned run returned" do
    id = start(preset("review"))
    await(id, &waiting_for_review?/1)
    :ok = Runs.signal(id, "review", "approve")
    await(id, &match?([%{ended: {:returned, _}}], &1))

    {:ok, preview} = Runs.preview(id, preset("carry feedback"), :current)
    assert {:error, :already_returned} = Runs.commit_edit(preview)
    assert {:ok, %{status: :returned}} = Runs.summary(id)
  end

  defp stop_before_start do
    version = preset("review")
    :sys.suspend(SturdyPlayground.Store)

    try do
      id = start(version)
      :ok = Runs.kill(id)
      id
    after
      :sys.resume(SturdyPlayground.Store)
    end
  end

  test "resume uses the original input and version if the worker died before startup" do
    id = stop_before_start()
    assert :ok = Runs.resume(id)

    assert [%{input: %{"doc" => "post", "round" => 1}, versions: [{"review", 0}]}] =
             await(id, &waiting_for_review?/1)
  end

  test "an edit before startup changes the version and preserves the input" do
    id = stop_before_start()
    {:ok, preview} = Runs.preview(id, preset("carry feedback"), :current)
    assert {:waiting, [_]} = hd(preview.segments).outcome
    assert :ok = Runs.commit_edit(preview)

    assert [%{input: %{"doc" => "post", "round" => 1}, versions: [{"carry feedback", 0}]}] =
             await(id, &waiting_for_review?/1)
  end

  test "a killed worker resumes from the journal" do
    id = start(preset("review"))
    [segment] = await(id, &waiting_for_review?/1)
    recorded = Enum.filter(segment.calls, & &1.outcome)

    :ok = Runs.kill(id)
    :ok = Runs.resume(id)
    :ok = Runs.signal(id, "review", "approve")
    [segment] = await(id, &match?([%{ended: {:returned, _}}], &1))

    for call <- recorded do
      assert Enum.find(segment.calls, &(&1.key == call.key)).outcome == call.outcome
    end
  end

  test "an edit repairs a run whose publish failed" do
    Services.toggle("publish")
    id = start(preset("review"))
    await(id, &waiting_for_review?/1)
    :ok = Runs.signal(id, "review", "approve")
    await(id, fn _segments -> match?({:ok, %{status: :failed}}, Runs.summary(id)) end)
    Services.toggle("publish")

    fix = preset("retry publish")
    assert {:ok, %{segments: [current]} = preview} = Runs.preview(id, fix, :current)
    assert {:waiting, [%Sturdy.Call{kind: :sleep}]} = current.outcome
    assert :ok = Runs.commit_edit(preview)

    [segment] = await(id, &match?([%{ended: {:returned, _}}], &1))
    assert [{"review", _start}, {label, _edit}] = segment.versions
    assert label == fix.label

    [failed, retried] = Enum.filter(segment.calls, &(&1.name == "publish"))

    # Until a preview places the retried call, it's listed at the end without
    # an annotation.
    [segment] =
      await(id, fn [segment] ->
        Enum.any?(
          rows(segment),
          &match?({%{key: key}, {:version, _}} when key == retried.key, &1)
        )
      end)

    annotations = Map.new(rows(segment), fn {call, annotation} -> {call.key, annotation} end)
    assert annotations[retried.key] == {:version, label}
    assert annotations[failed.key] == nil
  end

  test "compiling source creates no atom for its module's name" do
    name = "PlaygroundAtomCheck#{System.unique_integer([:positive])}"
    {_name, source} = hd(Versions.presets())
    source = String.replace(source, ~r/defmodule\s+[\w.]+/, "defmodule #{name}", global: false)

    assert {:ok, %{entry: {"Elixir." <> ^name, :run}}} = Versions.compile(source)
    assert_raise ArgumentError, fn -> String.to_existing_atom("Elixir." <> name) end
  end

  test "a failed edit leaves the run's worker running" do
    id = start(preset("review"))
    await(id, &waiting_for_review?/1)

    {:ok, preview} = Runs.preview(id, preset("carry feedback"), :current)
    :ok = Runs.signal(id, "unrelated", "after the preview")

    assert {:error, :stale_preview} = Runs.commit_edit(preview)
    assert {:ok, %{status: :running, version: "review"}} = Runs.summary(id)
  end

  test "a version selected for the next segment starts at the boundary" do
    id = start(preset("review"))
    await(id, &waiting_for_review?/1)

    next = preset("carry feedback")
    assert {:ok, %{segments: [current]} = preview} = Runs.preview(id, next, :current)
    # It drafts with the feedback, so as an edit it would draft this round again.
    assert [%Sturdy.Call{name: "draft"}] = current.new_calls
    assert :ok = Runs.select_next_version(preview)

    :ok = Runs.signal(id, "review", "Shorter")
    [_first, second] = await(id, &(length(&1) == 2 and waiting_for_review?(&1)))
    assert [{label, _index}] = second.versions
    assert label == next.label

    # Segment 2 starts from the state review passed, which has no feedback yet.
    draft = Enum.find(second.calls, &(&1.name == "draft"))
    assert draft.args["feedback"] == []
  end

  test "a preview shows the edited code's calls, and a commit keeps the ones it replaced" do
    id = start(preset("review"))
    await(id, &waiting_for_review?/1)

    edit = preset("carry feedback")
    assert {:ok, %{segments: [current]} = preview} = Runs.preview(id, edit, :current)

    # It stops at the new draft, so the lints and the wait aren't reached.
    %{items: items, not_reached: not_reached} = Tree.preview_layout(current)

    assert [
             {:call, %{kind: :now}, {:status, :reused}},
             {:call, old, {:replaced, :preview}},
             {:call, new, {:status, :new}}
           ] = items

    assert old.name == "draft" and old.index != nil
    assert new.name == "draft" and new.index == nil and new.args["feedback"] == []

    assert ["lint", "lint", "lint", "sturdy.next_signal"] =
             Enum.map(not_reached, fn {:call, call, {:status, :not_reached}} -> call.name end)

    assert :ok = Runs.commit_edit(preview)

    # The new draft takes the old one's place, before the lints it reuses.
    new_key = new.key
    old_key = old.key

    [segment] =
      await(id, fn [segment] ->
        rows = rows(segment)

        Enum.any?(rows, &match?({%{key: ^new_key}, {:version, _}}, &1)) and
          Enum.any?(rows, &(elem(&1, 0).kind == :next_signal))
      end)

    assert [
             {:call, %{kind: :now}, nil},
             {:call, %{key: ^old_key}, {:replaced, "carry feedback"}},
             {:call, %{key: ^new_key}, {:version, "carry feedback"}},
             {:parallel_map, 0, _},
             _wait
           ] = segment.layout.items
  end

  test "a call the handler doesn't know waits for a completion from the page" do
    source =
      String.replace(
        preset("review").source,
        ~s|{:ok, draft} = call("draft", %{"doc" => doc, "round" => round})|,
        ~s|{:ok, draft} = call("ask", %{"doc" => doc, "round" => round})|
      )

    {:ok, version} = Versions.compile(source)
    id = start(version)

    [segment] = await(id, fn [segment] -> Enum.any?(segment.calls, &(&1.name == "ask")) end)

    ask = Enum.find(segment.calls, &(&1.name == "ask"))
    assert ask.outcome == nil
    assert :ok = Runs.complete(id, 1, ask.key, {:ok, "a human draft"})

    [segment] = await(id, &waiting_for_review?/1)

    assert Enum.find(segment.calls, &(&1.name == "ask")).outcome == {:ok, "a human draft"}
  end
end
