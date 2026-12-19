defmodule Sturdy.SegmentTest do
  use ExUnit.Case, async: true

  import Sturdy.Program

  alias Sturdy.Store.Memory
  alias Sturdy.UnconfirmedWriteStore

  setup do
    {:ok, agent} = Memory.start_link()
    %{store: {Memory, agent}, id: "run-#{System.unique_integer([:positive])}"}
  end

  def rounds(input), do: round(input, %{"agent" => "reviewer"}, & &1)

  def strict_rounds(input), do: round(input, %{"agent" => "reviewer", "strict" => true}, & &1)

  def marked_rounds(input),
    do: round(input, %{"agent" => "reviewer"}, &if(&1["round"] > 2, do: mark(&1), else: &1))

  def failing_rounds(input),
    do: round(input, %{"agent" => "reviewer"}, &if(&1["round"] == 2, do: raise("no"), else: &1))

  def crash(_input), do: exit(:out_of_memory)

  def crash_after_boundary(%{"test" => test}), do: continue_as_new(test)

  def crash_after_boundary(test) do
    send(Sturdy.TestProcess.whereis(test), :started_second_segment)
    exit(:out_of_memory)
  end

  def renamed_rounds(%{"turn" => _turn} = input), do: rounds(input)

  def counted_rounds(input) do
    send(Sturdy.TestProcess.whereis(input["test"]), {:segment_started, input["round"]})
    rounds(input)
  end

  defp mark(state), do: Map.put(state, "marked", true)

  defp round(%{"round" => round, "last" => last} = input, request, next) do
    {:ok, reply} = call("prompt", request)
    replies = Map.get(input, "replies", []) ++ [reply]

    if round < last,
      do: continue_as_new(next.(Map.merge(input, %{"round" => round + 1, "replies" => replies}))),
      else: replies
  end

  def signals_after_round(%{"round" => 1} = input) do
    {:ok, _reply} = call("prompt", %{"agent" => "reviewer"})
    continue_as_new(%{input | "round" => 2})
  end

  def signals_after_round(_input), do: [next_signal("approval"), next_signal("approval")]

  # Both rounds need the same call key to test a late completion.
  def timed_out_round(%{"round" => 1} = input) do
    :timeout = call("prompt", %{"agent" => "reviewer"}, timeout: 50)
    continue_as_new(%{input | "round" => 2})
  end

  def timed_out_round(_input) do
    {:ok, reply} = call("prompt", %{"agent" => "reviewer"})
    reply
  end

  def continue_from_branch(_input), do: parallel_map([1], fn _ -> continue_as_new(%{}) end)
  def continue_with_pid(_input), do: continue_as_new(%{"to" => self()})
  def continue_now(_input), do: continue_as_new(%{"round" => 2})

  defmodule FailingStop do
    def start(worker, _entry, _input, owner: owner, failure: failure) do
      handle = {owner, failure}
      send(worker, {:sturdy_call, handle, make_ref(), {:continue, [], 2}})
      {:ok, handle}
    end

    def stop({owner, failure}) do
      send(owner, :stopping)
      if failure == :raise, do: raise("cleanup failed"), else: :invalid
    end
  end

  for {failure, expected} <- [raise: "cleanup failed", invalid: "must return :ok"] do
    test "a failed stop leaves the current segment unfinished (#{failure})", ctx do
      Process.flag(:trap_exit, true)
      runtime = {FailingStop, [owner: self(), failure: unquote(failure)]}
      opts = Keyword.put(options(ctx, :continue_now, %{}), :runtime, runtime)
      {:ok, pid} = Sturdy.Worker.start_link(opts)
      assert_receive {:sturdy, ^pid, _, {:failed, {:runtime, :stop, message}}}
      assert message =~ unquote(expected)
      assert_receive {:EXIT, ^pid, :normal}
      assert_received :stopping
      refute_received :stopping
      assert {:ok, %{segment: 1, ended: nil}} = Sturdy.journal(ctx.store, ctx.id)
    end
  end

  test "a crash just after a segment boundary retries with the new input", ctx do
    worker = start(ctx, :crash_after_boundary, %{test: Sturdy.TestProcess.name()})
    assert_receive {:sturdy, ^worker, _, {:continued, 2, _}}
    assert_receive :started_second_segment
    assert_receive :started_second_segment
    assert_receive {:sturdy, ^worker, _, {:failed, {:crashed, :out_of_memory}}}
  end

  test "a run continues through three segments under one claim", ctx do
    id = ctx.id
    start(ctx, :rounds, %{round: 1, last: 3})

    calls =
      for {round, next} <- [{1, 2}, {2, 3}, {3, nil}] do
        call = answer(assert_dispatched(), "reply #{round}")
        assert call.segment == round

        if next do
          assert_receive {:sturdy, _, ^id, {:continued, ^next, %{"round" => ^next}}}
        end

        call
      end

    assert_receive {:sturdy, _, ^id, {:returned, ["reply 1", "reply 2", "reply 3"]}}
    refute_received {:sturdy, _, ^id, :fenced}
    assert [key, key, key] = Enum.map(calls, & &1.key)

    # Indexes count across segments, so each call follows the boundaries
    # before it.
    {:ok, records, _cursor} = Sturdy.Store.load(ctx.store, id, nil)
    boundaries = for {%{"type" => "continued"}, index} <- Enum.with_index(records), do: index
    assert [first, second, third] = Enum.map(calls, & &1.index)
    assert %{"type" => "call"} = Enum.at(records, first)
    assert [b2, b3] = boundaries
    assert first < b2 and b2 < second and second < b3 and b3 < third

    assert {:ok, journals} = Sturdy.journals(ctx.store, id)

    assert [
             %{segment: 1, versions: [{"v1", _}], ended: {:continued, second}},
             %{segment: 2, input: second, ended: {:continued, third}},
             %{segment: 3, input: third, ended: {:returned, _value}}
           ] = journals

    assert {:ok, first} = Sturdy.journal(ctx.store, id, segment: 1)
    assert [%Sturdy.Call{segment: 1, outcome: {:ok, "reply 1"}}] = Sturdy.Journal.calls(first)

    assert {:ok, %{segment: 3, ended: {:returned, _}}} = Sturdy.journal(ctx.store, id)
    assert {:error, :unknown_segment} = Sturdy.journal(ctx.store, id, segment: 4)

    for journal <- journals do
      assert {:ok, journal} == Sturdy.journal(ctx.store, id, segment: journal.segment)
    end
  end

  @tag :capture_log
  test "reading one segment fails on a bad record in a later segment", ctx do
    {Memory, agent} = ctx.store

    records = [
      Sturdy.Journal.Record.start("v1", %{"round" => 1}),
      Sturdy.Journal.Record.continued(2, %{"round" => 2}),
      %{"type" => "result", "segment" => 2.0, "key" => "x", "outcome" => ["ok", 1], "deps" => []}
    ]

    {:ok, nil} = Memory.append(agent, ctx.id, records, nil)

    assert {:error, {:journal, _message}} = Sturdy.journal(ctx.store, ctx.id, segment: 1)
  end

  test "continue_as_new rejects calls from branches and invalid state",
       ctx do
    for {program, message} <- [
          continue_from_branch: "only from the program's main process",
          continue_with_pid: "invalid continue_as_new state"
        ] do
      ctx = %{ctx | id: "#{ctx.id}-#{program}"}
      start(ctx, program)
      assert_receive {:sturdy, _, _id, {:failed, {:raised, raised}}}
      assert raised =~ message
      assert {:ok, %{segment: 1}} = Sturdy.journal(ctx.store, ctx.id)
    end
  end

  test "recovery writes exactly one continued record after an unconfirmed append", ctx do
    {Memory, memory} = ctx.store

    # Prefix 0: the record isn't written. Prefix 1: written, status unknown.
    for prefix <- [0, 1] do
      ctx = %{ctx | id: "#{ctx.id}-#{prefix}"}
      store = {UnconfirmedWriteStore, {memory, "continued", prefix}}
      worker = start(ctx, :rounds, %{round: 1, last: 2}, store: store)
      monitor = Process.monitor(worker)
      answer(assert_dispatched(), "reply 1")
      assert_receive {:sturdy, _, _id, {:failed, {:store, :append, :timeout}}}
      assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}

      start(ctx, :rounds, %{round: 1, last: 2})
      answer(assert_dispatched(), "reply 2")
      assert_receive {:sturdy, _, _id, {:returned, ["reply 1", "reply 2"]}}
      refute_received {:dispatched, _call}

      {:ok, records, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
      assert [_continued] = for(%{"type" => "continued"} = record <- records, do: record)
    end
  end

  test "signals from before and after a boundary reach the next segment in store order", ctx do
    id = ctx.id
    start(ctx, :signals_after_round, %{round: 1}, entry: {__MODULE__, :signals_after_round})
    call = assert_dispatched()

    :ok = Sturdy.signal(ctx.store, id, "approval", "before", id: "first")
    answer(call, "reply")
    assert_receive {:sturdy, _, ^id, {:continued, 2, _state}}

    :ok = Sturdy.signal(ctx.store, id, "approval", "before", id: "first")
    :ok = Sturdy.signal(ctx.store, id, "approval", "after")
    assert_receive {:sturdy, _, ^id, {:returned, ["before", "after"]}}

    assert {:ok, %{segments: [first, second]}} = preview(ctx, :signals_after_round)
    assert [%{id: "first", value: "before"}] = Sturdy.Journal.signals(first.recorded)
    assert Sturdy.Journal.signals(second.recorded) == []
    assert second.outcome == {:returned, ["before", "after"]}
  end

  test "a late result cannot resolve a call with the same key in a later segment", ctx do
    id = ctx.id
    start(ctx, :timed_out_round, %{round: 1}, entry: {__MODULE__, :timed_out_round})
    first = assert_dispatched()
    assert_receive {:sturdy, _, ^id, {:continued, 2, _state}}
    second = assert_dispatched()
    assert {first.key, first.segment, second.segment} == {second.key, 1, 2}

    :ok = Sturdy.complete(first, {:ok, "late"})
    :ok = Sturdy.complete(second, {:ok, "current"})
    assert_receive {:sturdy, _, ^id, {:returned, "current"}}
  end

  test "a preview uses the current input and stops at continue_as_new",
       ctx do
    assert {:ok, %Sturdy.Preview{segments: [%{outcome: {:continued, %{"round" => 2}}}]}} =
             Sturdy.preview(options(ctx, :continue_now, %{}))

    assert {:ok, [], _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)

    start(ctx, :rounds, %{round: 1, last: 2})
    answer(assert_dispatched(), "reply 1")
    assert_receive {:sturdy, _, _id, {:continued, 2, _state}}
    assert_dispatched()

    options = options(ctx, :rounds, %{}) |> Keyword.delete(:input)
    assert {:ok, preview} = Sturdy.preview(options)
    assert [%{outcome: {:waiting, [%Sturdy.Call{segment: 2}]}}] = preview.segments
  end

  defp options(ctx, program, input) do
    [
      run_id: ctx.id,
      store: ctx.store,
      entry: {__MODULE__, program},
      program_version: "v1",
      handler: {Sturdy.TestHandler, self()},
      owner: self(),
      input: input
    ]
  end

  defp start(ctx, program, input \\ %{}, extra \\ []) do
    options = Keyword.merge(options(ctx, program, input), extra)
    start_supervised!({Sturdy.Worker, options}, id: ctx.id)
  end

  defp assert_dispatched do
    assert_receive {:dispatched, call}
    call
  end

  defp answer(call, value) do
    :ok = Sturdy.complete(call, {:ok, value})
    call
  end

  test "a preview compares a returned segment's value with the recorded one", ctx do
    id = ctx.id
    start(ctx, :rounds, %{round: 1, last: 2})
    for round <- 1..2, do: answer(assert_dispatched(), "reply #{round}")
    assert_receive {:sturdy, _, ^id, {:returned, _value}}

    assert {:ok, preview} = preview(ctx, :rounds)
    assert [:same, :same] = Enum.map(preview.segments, & &1.ending)
    assert %{diverges_at: nil, unknown_at: nil} = preview

    assert {:error, :already_returned} =
             Sturdy.select_next_version(%{preview | program_version: "v2"})
  end

  describe "segment previews" do
    setup ctx do
      start(ctx, :rounds, %{round: 1, last: 3})
      for round <- 1..2, do: answer(assert_dispatched(), "reply #{round}")
      assert_dispatched()
      :ok = stop_supervised(ctx.id)
    end

    test "each round shows the new request and the original request it replaced",
         ctx do
      assert {:ok, preview} = preview(ctx, :strict_rounds)
      assert %{unknown_at: 1, diverges_at: nil} = preview
      assert %{recorded: %{segment: 3}, ending: :current} = Sturdy.Preview.current(preview)

      for {report, round} <- Enum.zip(preview.segments, 1..3) do
        assert %{recorded: %{segment: ^round}, reused: []} = report
        assert [%{args: %{"strict" => true}}] = report.new_calls
        assert [recorded] = report.not_reached
        assert recorded.outcome == if(round < 3, do: {:ok, "reply #{round}"})
        assert report.ending == if(round < 3, do: :unknown, else: :current)
      end

      assert :ok = Sturdy.commit_edit(preview)
    end

    test "diverges_at identifies the first change in continuation state", ctx do
      assert {:ok, preview} = preview(ctx, :marked_rounds)
      assert %{diverges_at: 2, unknown_at: nil} = preview

      assert [:same, :different, :current] = Enum.map(preview.segments, & &1.ending)

      assert {:continued, %{"marked" => true, "round" => 3}} =
               Enum.at(preview.segments, 1).outcome

      assert Enum.all?(preview.segments, &(&1.new_calls == [] and &1.not_reached == []))
    end

    test "an exception counts as a known difference", ctx do
      assert {:ok, %{diverges_at: 1, unknown_at: nil} = preview} =
               preview(ctx, :failing_rounds)

      assert [:different, :same, :current] = Enum.map(preview.segments, & &1.ending)
      assert {:raised, message} = hd(preview.segments).outcome
      assert message =~ "no"
    end

    test "a crash leaves the ending unknown and preserves the reason", ctx do
      assert {:ok, %{diverges_at: nil, unknown_at: 1, segments: [first | _]}} =
               preview(ctx, :crash)

      assert %{ending: :unknown, outcome: {:crashed, :out_of_memory}} = first
    end

    test "the from option includes the requested segment through the current one", ctx do
      assert {:ok, preview} = preview(ctx, :marked_rounds, from: 2)
      assert [%{segment: 2}, %{segment: 3}] = Enum.map(preview.segments, & &1.recorded)
      assert {:error, :unknown_segment} = preview(ctx, :marked_rounds, from: 4)
    end

    test "preview_segment returns one report and rejects unknown segments", ctx do
      assert {:ok, %Sturdy.Preview.Segment{recorded: %{segment: 1}, ending: :same}} =
               Sturdy.preview_segment(edit_options(ctx, :marked_rounds), 1)

      assert {:error, :unknown_segment} =
               Sturdy.preview_segment(edit_options(ctx, :marked_rounds), 4)
    end

    test "the default preview reports an input pattern mismatch in the current segment",
         ctx do
      assert {:ok, %{segments: [current]}} = preview(ctx, :renamed_rounds, [])
      assert %{recorded: %{segment: 3}, outcome: {:raised, message}} = current
      assert message =~ "FunctionClauseError"
    end
  end

  describe "select_next_version/1" do
    setup ctx do
      worker = start(ctx, :rounds, %{round: 1, last: 3})
      %{worker: worker, call: assert_dispatched()}
    end

    test "stops the worker when the new version takes effect", ctx do
      id = ctx.id
      monitor = Process.monitor(ctx.worker)
      {:ok, preview} = preview_version(ctx, "v2")
      assert :ok = Sturdy.select_next_version(preview)
      assert :ok = Sturdy.select_next_version(preview)
      assert {:ok, journal} = Sturdy.journal(ctx.store, id)
      assert journal.program_version == "v1"
      assert Sturdy.Journal.next_version(journal) == "v2"

      answer(ctx.call, "reply 1")
      assert_receive {:sturdy, _, ^id, {:continued, 2, _state}}
      assert_receive {:sturdy, _, ^id, {:next_version, "v2"}}
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
      refute_received {:dispatched, _call}

      monitor = Process.monitor(start(ctx, :rounds, %{}, program_version: "v1"))
      assert_receive {:sturdy, _, ^id, {:failed, {:program_version_mismatch, "v1", "v2"}}}
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}

      start(ctx, :rounds, %{}, program_version: "v2")
      assert %{segment: 2} = assert_dispatched()
      assert {:ok, [first, %{versions: [{"v2", _}]}]} = Sturdy.journals(ctx.store, id)
      assert Sturdy.Journal.next_version(first) == "v2"
    end

    test "treats a different version on the same preview as a new selection", ctx do
      {:ok, current} = preview_version(ctx, "v1")
      assert {:error, :same_program_version} = Sturdy.select_next_version(current)
      assert :ok = Sturdy.select_next_version(%{current | program_version: "v2"})
      assert {:error, :same_program_version} = Sturdy.select_next_version(current)

      answer(ctx.call, "reply 1")
      assert_receive {:sturdy, _, _id, {:next_version, "v2"}}
    end

    test "rejects an invalid version before writing to the journal", ctx do
      {:ok, preview} = preview_version(ctx, "v2")
      {:ok, before} = Sturdy.journal(ctx.store, ctx.id)

      for version <- ["", nil] do
        assert_raise ArgumentError, ~r/must be a nonempty string/, fn ->
          Sturdy.select_next_version(%{preview | program_version: version})
        end
      end

      assert {:ok, %{count: count}} = Sturdy.journal(ctx.store, ctx.id)
      assert count == before.count
    end

    test "rejects stale selections and preserves the original decision on retry", ctx do
      id = ctx.id
      {:ok, older} = preview_version(ctx, "v2")
      {:ok, newer} = preview_version(ctx, "v3")
      assert :ok = Sturdy.select_next_version(newer)
      assert {:error, :stale_selection} = Sturdy.select_next_version(older)

      # Selecting the current version cancels the selection.
      {:ok, back} = preview_version(ctx, "v1")
      assert :ok = Sturdy.select_next_version(back)
      {:ok, same} = preview_version(ctx, "v1")
      assert {:error, :same_program_version} = Sturdy.select_next_version(same)

      {:ok, late} = preview_version(ctx, "v2")
      answer(ctx.call, "reply 1")
      assert_receive {:sturdy, _, ^id, {:continued, 2, _state}}
      assert %{segment: 2} = assert_dispatched()
      refute_received {:sturdy, _, ^id, {:next_version, _version}}
      assert {:error, :segment_ended} = Sturdy.select_next_version(late)

      # A retry gets the decision on the first attempt.
      assert :ok = Sturdy.select_next_version(newer)
      assert {:error, :stale_selection} = Sturdy.select_next_version(older)
      assert {:error, :same_program_version} = Sturdy.select_next_version(same)
    end

    test "an edit cancels the pending selection", ctx do
      id = ctx.id
      {:ok, selected} = preview_version(ctx, "v2")
      assert :ok = Sturdy.select_next_version(selected)
      {:ok, before_edit} = preview_version(ctx, "v4")

      :ok = stop_supervised(id)
      {:ok, edit} = preview_version(ctx, "v3")
      assert :ok = Sturdy.commit_edit(edit)
      assert {:error, :stale_selection} = Sturdy.select_next_version(before_edit)

      start(ctx, :rounds, %{round: 1, last: 3}, program_version: "v3")
      answer(ctx.call, "reply 1")
      assert_receive {:sturdy, _, ^id, {:continued, 2, _state}}
      assert %{segment: 2} = assert_dispatched()
      refute_received {:sturdy, _, ^id, {:next_version, _version}}
      assert {:ok, %{program_version: "v3"}} = Sturdy.journal(ctx.store, id)
    end
  end

  describe "concurrent selection and continuation" do
    setup ctx do
      worker = start(ctx, :rounds, %{round: 1, last: 3})
      {Sturdy.Store.Memory, memory} = ctx.store
      %{worker: worker, memory: memory, call: assert_dispatched()}
    end

    test "a worker with a stale snapshot cannot take over after a version change", ctx do
      id = ctx.id
      test = self()
      {:ok, preview} = preview_version(ctx, "v2")
      :ok = Sturdy.select_next_version(preview)

      pause = fn ->
        send(test, {:claiming, self()})
        receive do: (:go -> :ok)
      end

      store = {Sturdy.HookStore, {ctx.memory, %{claim: pause}}}
      options = Keyword.put(options(ctx, :rounds, %{round: 1, last: 3}), :store, store)
      late = start_supervised!({Sturdy.Worker, options}, id: :late)
      assert_receive {:claiming, ^late}

      monitor = Process.monitor(ctx.worker)
      answer(ctx.call, "reply 1")
      assert_receive {:sturdy, _, ^id, {:next_version, "v2"}}
      assert_receive {:DOWN, ^monitor, :process, _pid, _reason}

      current = start(ctx, :rounds, %{}, program_version: "v2")
      assert %{segment: 2} = call = assert_dispatched()
      send(late, :go)
      assert_receive {:sturdy, ^late, ^id, {:failed, {:program_version_mismatch, "v1", "v2"}}}

      answer(call, "reply 2")
      assert_receive {:sturdy, ^current, ^id, {:continued, 3, _state}}
      refute_received {:sturdy, ^current, ^id, :fenced}
    end

    test "a selection succeeds if recorded before the segment ends, even if confirmed later",
         ctx do
      id = ctx.id

      finish_segment = fn
        [%{"type" => "next_version"}] ->
          answer(ctx.call, "reply 1")
          assert_receive {:sturdy, _, ^id, {:continued, 2, _state}}

        _records ->
          :ok
      end

      store = {Sturdy.HookStore, {ctx.memory, %{append: finish_segment}}}
      options = Keyword.put(options(ctx, :rounds, %{round: 1, last: 3}), :store, store)
      {:ok, preview} = Sturdy.preview(Keyword.put(options, :program_version, "v2"))

      assert :ok = Sturdy.select_next_version(preview)
      assert_receive {:sturdy, _, ^id, {:next_version, "v2"}}
      assert :ok = Sturdy.select_next_version(%{preview | store: ctx.store})
    end
  end

  test "a worker skips the next segment if another worker already finished it", ctx do
    id = ctx.id
    test = self()
    {Sturdy.Store.Memory, memory} = ctx.store
    input = %{round: 1, last: 2, test: Sturdy.TestProcess.name()}

    pause = fn
      [%{"type" => "continued"}] ->
        send(test, {:continued_appended, self()})
        receive do: (:go -> :ok)

      _records ->
        :ok
    end

    store = {Sturdy.HookStore, {memory, %{append: pause}}}
    first = start(ctx, :counted_rounds, input, store: store)
    assert_receive {:segment_started, 1}
    answer(assert_dispatched(), "reply 1")
    assert_receive {:continued_appended, ^first}

    other = start_supervised!({Sturdy.Worker, options(ctx, :counted_rounds, input)}, id: :other)
    assert_receive {:segment_started, 2}
    answer(assert_dispatched(), "reply 2")
    assert_receive {:sturdy, ^other, ^id, {:returned, ["reply 1", "reply 2"]}}

    send(first, :go)
    assert_receive {:sturdy, ^first, ^id, {:returned, ["reply 1", "reply 2"]}}
    refute_receive {:segment_started, 2}, 100
  end

  defp preview_version(ctx, version) do
    options = options(ctx, :rounds, %{round: 1, last: 3})
    Sturdy.preview(Keyword.put(options, :program_version, version))
  end

  defp preview(ctx, program, preview_opts \\ [from: 1]) do
    Sturdy.preview(edit_options(ctx, program), preview_opts)
  end

  defp edit_options(ctx, program),
    do: Keyword.put(options(ctx, program, %{}), :program_version, "v2")
end
