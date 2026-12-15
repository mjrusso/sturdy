defmodule Sturdy.SegmentTest do
  use ExUnit.Case, async: true

  import Sturdy.Program

  alias Sturdy.Store.Memory
  alias Sturdy.UnconfirmedWriteStore

  setup do
    {:ok, agent} = Memory.start_link()
    %{store: {Memory, agent}, id: "run-#{System.unique_integer([:positive])}"}
  end

  # One review per round, with the same request each round.
  def rounds(input), do: round(input, %{"agent" => "reviewer"}, & &1)

  # Edits of `rounds/1`: a different request, a state that changes from
  # round 3, a raise when building round 2's state, and a renamed key.
  def strict_rounds(input), do: round(input, %{"agent" => "reviewer", "strict" => true}, & &1)

  def marked_rounds(input),
    do: round(input, %{"agent" => "reviewer"}, &if(&1["round"] > 2, do: mark(&1), else: &1))

  def failing_rounds(input),
    do: round(input, %{"agent" => "reviewer"}, &if(&1["round"] == 2, do: raise("no"), else: &1))

  def renamed_rounds(%{"turn" => _turn} = input), do: rounds(input)

  # `rounds/1`, telling the test each time a segment starts.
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

  # Round 1 makes a call; round 2 waits for two signals.
  def signals_after_round(%{"round" => 1} = input) do
    {:ok, _reply} = call("prompt", %{"agent" => "reviewer"})
    continue_as_new(%{input | "round" => 2})
  end

  def signals_after_round(_input), do: [next_signal("approval"), next_signal("approval")]

  # The same request each round; in round 1 it times out quickly.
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

    assert {:ok, %{ended: {:continued, second}}} = Sturdy.journal(ctx.store, id, segment: 1)

    assert {:ok, %{input: ^second, ended: {:continued, third}}} =
             Sturdy.journal(ctx.store, id, segment: 2)

    assert {:ok, %{input: ^third, ended: {:returned, _value}}} =
             Sturdy.journal(ctx.store, id, segment: 3)

    assert {:ok, first} = Sturdy.journal(ctx.store, id, segment: 1)
    assert [%Sturdy.Call{segment: 1, outcome: {:ok, "reply 1"}}] = Sturdy.Journal.calls(first)

    assert {:ok, %{segment: 3, ended: {:returned, _}}} = Sturdy.journal(ctx.store, id)
    assert {:error, :unknown_segment} = Sturdy.journal(ctx.store, id, segment: 4)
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

  test "continue_as_new fails the run from a branch or with a state outside the payload format",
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

  test "a worker that fails to record the end of a segment leaves one boundary", ctx do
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
  end

  test "a late result for a call in an earlier segment doesn't answer the same call", ctx do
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

  test "a preview runs the current segment from its input and ends where it continues",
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
  end

  describe "a preview of earlier segments" do
    setup ctx do
      start(ctx, :rounds, %{round: 1, last: 3})
      for round <- 1..2, do: answer(assert_dispatched(), "reply #{round}")
      assert_dispatched()
      :ok = stop_supervised(ctx.id)
    end

    test "reports a changed request and the recorded one it didn't reach in each round",
         ctx do
      assert {:ok, preview} = preview(ctx, :strict_rounds)
      assert %{current: 3, unknown_at: 1, diverges_at: nil} = preview

      for {report, round} <- Enum.zip(preview.segments, 1..3) do
        assert %{recorded: %{segment: ^round}, reused: []} = report
        assert [%{args: %{"strict" => true}}] = report.new_calls
        assert [recorded] = report.not_reached
        assert recorded.outcome == if(round < 3, do: {:ok, "reply #{round}"})
        assert report.ending == if(round < 3, do: :not_reached, else: :current)
      end

      assert :ok = Sturdy.commit_edit(preview)
    end

    test "names the first segment the new code ends with a different state", ctx do
      assert {:ok, preview} = preview(ctx, :marked_rounds)
      assert %{diverges_at: 2, unknown_at: nil} = preview

      assert [:same, {:different_state, %{"marked" => true, "round" => 3}}, :current] =
               Enum.map(preview.segments, & &1.ending)

      assert Enum.all?(preview.segments, &(&1.new_calls == [] and &1.not_reached == []))
    end

    test "counts a raise on recorded outcomes as a known difference", ctx do
      assert {:ok, %{diverges_at: 1, unknown_at: nil} = preview} =
               preview(ctx, :failing_rounds)

      assert [{:raised, message}, :same, :current] = Enum.map(preview.segments, & &1.ending)
      assert message =~ "no"
    end

    test "runs the segments from from: to the current one", ctx do
      assert {:ok, preview} = preview(ctx, :marked_rounds, from: 2)
      assert [%{segment: 2}, %{segment: 3}] = Enum.map(preview.segments, & &1.recorded)
      assert {:error, :unknown_segment} = preview(ctx, :marked_rounds, from: 4)
    end

    test "runs the current segment only by default, and shows when its input doesn't fit",
         ctx do
      assert {:ok, %{segments: [current]}} = preview(ctx, :renamed_rounds, [])
      assert %{recorded: %{segment: 3}, outcome: {:raised, message}} = current
      assert message =~ "FunctionClauseError"
    end
  end

  test "a worker whose next segment another worker finished stops without running it", ctx do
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

  defp preview(ctx, program, preview_opts \\ [from: 1]) do
    Sturdy.preview(edit_options(ctx, program), preview_opts)
  end

  defp edit_options(ctx, program),
    do: Keyword.put(options(ctx, program, %{}), :program_version, "v2")
end
