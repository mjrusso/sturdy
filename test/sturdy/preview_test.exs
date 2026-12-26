defmodule Sturdy.PreviewTest do
  use ExUnit.Case, async: true

  import Sturdy.Preview, only: [current: 1]

  alias Sturdy.JournalRecords, as: Records
  alias Sturdy.Preview
  alias Sturdy.Programs
  alias Sturdy.Store.Memory

  defmodule UnreadableStore do
    def load(_config, _run, _cursor), do: {:error, :unavailable}
  end

  defmodule OrderedRuntime do
    @behaviour Sturdy.Runtime

    @impl true
    def start(run, _entry, _input, [{:requests, requests} | opts]) do
      owner = Keyword.get(opts, :owner)
      handle = {make_ref(), owner, opts}

      if owner, do: send(owner, {:runtime_started, handle})

      for request <- requests do
        send(run, {:sturdy_call, handle, make_ref(), request})
      end

      if Keyword.has_key?(opts, :exit), do: send(run, {:sturdy_exit, handle, opts[:exit]})
      {:ok, handle}
    end

    def start(run, _entry, _input, handles: [other, current]) do
      send(run, {:sturdy_call, other, make_ref(), :invalid})
      send(run, {:sturdy_exit, other, {:start, :wrong_attempt}})
      send(run, {:sturdy_exit, other, {:returned, "wrong attempt"}})
      send(run, {:sturdy_exit, current, {:returned, "current"}})
      {:ok, current}
    end

    def start(_run, _entry, _input, error: reason), do: {:error, reason}
    def start(_run, _entry, _input, raise: message), do: raise(message)
    def start(_run, _entry, _input, return: value), do: value

    @impl true
    def reply({_ref, _owner, opts}, _from, _result) do
      if message = opts[:raise_on_reply], do: raise(message)
      :ok
    end

    @impl true
    def stop({_ref, owner, opts} = handle) do
      if owner, do: send(owner, {:runtime_stopped, handle})
      if message = opts[:raise_on_stop], do: raise(message)
      :ok
    end
  end

  def clock(_input), do: Sturdy.Program.now()

  setup do
    {:ok, agent} = Memory.start_link()
    %{store: {Memory, agent}, id: "run-#{System.unique_integer([:positive])}"}
  end

  test "an unchanged program reuses every stored result and appends nothing", ctx do
    run_to_end(ctx, :chain, ["A", "B"])
    {:ok, before, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)

    {:ok, preview} = preview(ctx, :chain, :infinity)
    assert current(preview).outcome == {:returned, ["A", "B"]}
    assert agents(current(preview).reused) == ["a", "b"]
    assert Enum.map(current(preview).reused, & &1.outcome) == [{:ok, "A"}, {:ok, "B"}]

    assert {current(preview).new_calls, current(preview).pending, current(preview).not_reached} ==
             {[], [], []}

    assert {:ok, ^before, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
    assert preview.cursor == length(before)
  end

  test "a completed run can be previewed but an edit cannot advance its journal or epoch", ctx do
    run_to_end(ctx, :chain, ["A", "B"])
    assert {:ok, preview} = preview(ctx, :chain)
    assert current(preview).outcome == {:returned, ["A", "B"]}
    assert {:ok, records, cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
    assert {:ok, epoch} = Sturdy.Store.claim(ctx.store, ctx.id, 1)

    assert {:error, :already_returned} = Sturdy.commit_edit(preview)

    assert {:ok, ^records, ^cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)

    assert {:ok, _next} =
             Sturdy.Store.append(ctx.store, ctx.id, [%{"type" => "claim_probe"}], epoch)
  end

  test "a preview stops the branch at the changed call", ctx do
    run_to_end(ctx, :chain, ["A", "B"])

    {:ok, preview} = preview(ctx, :chain_reworded)
    assert current(preview).reused == []
    assert [%{args: %{"agent" => "a", "careful" => true}} = changed] = current(preview).new_calls
    assert current(preview).outcome == {:waiting, [changed]}
    assert agents(current(preview).not_reached) == ["a", "b"]
    assert Enum.map(current(preview).not_reached, & &1.outcome) == [{:ok, "A"}, {:ok, "B"}]
  end

  test "a step added at the end reuses everything before it", ctx do
    run_to_end(ctx, :chain, ["A", "B"])

    {:ok, preview} = preview(ctx, :chain_longer)
    assert agents(current(preview).reused) == ["a", "b"]
    assert agents(current(preview).new_calls) == ["c"]
  end

  test "a call that hasn't finished is already running", ctx do
    start(ctx, :chain)
    answer(assert_dispatched("a"), "A")
    assert_dispatched("b")

    {:ok, preview} = preview(ctx, :chain)
    assert agents(current(preview).reused) == ["a"]
    assert agents(current(preview).pending) == ["b"]
    assert named_steps(current(preview)) == %{[] => [{:call, "a"}, {:call, "b"}]}
  end

  test "preview consumes each buffered signal once and leaves the journal intact", ctx do
    :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first")

    {:ok, preview} = preview(ctx, :wait)

    assert [
             %{position: 0, index: nil, outcome: {:ok, "first"}, outcome_index: 0},
             %{position: 1, outcome: nil} = blocked
           ] = current(preview).new_calls

    assert current(preview).outcome == {:waiting, [blocked]}
    assert preview.cursor == 1

    :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "second")
    {:ok, original, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)

    {:ok, preview} = preview(ctx, :wait)
    assert current(preview).outcome == {:returned, ["first", "second"]}
    assert Enum.map(current(preview).new_calls, & &1.outcome) == [{:ok, "first"}, {:ok, "second"}]
    assert preview.cursor == 2
    assert {:ok, ^original, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
  end

  test "a new clock read stops preview and is reported as new_calls", ctx do
    runtime = {Sturdy.Runtime.Process, []}

    assert {:ok, preview} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {__MODULE__, :clock}
             )

    assert [%Sturdy.Call{kind: :now, at: nil, index: nil, outcome_index: nil} = clock] =
             current(preview).new_calls

    assert current(preview).outcome == {:waiting, [clock]}
  end

  test "an interrupted clock read reuses its recorded timestamp", ctx do
    key = Records.key("sturdy.now", %{})

    call = Records.call(key, "sturdy.now", %{}, %{"at" => 123})

    {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [call], nil)

    assert {:ok, preview} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: {Sturdy.Runtime.Process, []},
               entry: {__MODULE__, :clock}
             )

    assert current(preview).outcome == {:returned, 123}

    # The clock's result is folded only in the preview.
    assert [%{key: ^key, index: 0, outcome: {:ok, 123}, outcome_index: nil}] =
             current(preview).reused

    assert {:ok, [^call], _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
  end

  test "a suspended wait can take a buffered signal in a preview", ctx do
    key =
      Records.key("sturdy.next_signal", %{"topic" => "approval"})

    wait = Records.call(key, "sturdy.next_signal", %{"topic" => "approval"})

    {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [wait], nil)
    {:ok, [_wait], cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
    :ok = Sturdy.Store.commit_edit(ctx.store, ctx.id, cursor, "v2")

    :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first")

    {:ok, preview} = preview(ctx, :wait)
    assert [%{key: ^key, outcome: {:ok, "first"}, outcome_index: 2}] = current(preview).pending
    assert [%{position: 1} = blocked] = current(preview).new_calls
    assert current(preview).outcome == {:waiting, [blocked]}
    assert preview.cursor == 3
  end

  test "a preview reports no call as suspended", ctx do
    wait = Records.call("w", "sturdy.next_signal", %{"topic" => "approval"})
    {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [wait], nil)
    :ok = Sturdy.Store.commit_edit(ctx.store, ctx.id, 1, "v2")
    {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
    assert [%{suspended?: true}] = Sturdy.Journal.pending(journal)

    assert {:ok, preview} =
             Sturdy.preview(
               program_version: "v3",
               store: ctx.store,
               run_id: ctx.id,
               runtime: {Sturdy.Runtime.Process, []},
               entry: {__MODULE__, :clock}
             )

    %{new_calls: [clock], not_reached: [%{key: "w"} = unreached]} = current(preview)
    refute clock.suspended? or unreached.suspended?
  end

  test "an edit commits only at the preview cursor and selects the replacement version", ctx do
    store = ctx.store
    run = ctx.id

    old_wait = Records.call("old-wait", "sturdy.next_signal", %{"topic" => "approval"})

    assert {:ok, nil} = Sturdy.Store.append(store, run, [old_wait], nil)
    assert {:ok, preview} = preview(ctx, :wait)
    assert :ok = Sturdy.signal(store, run, "approval", "between preview and commit")
    assert {:error, :stale_preview} = Sturdy.commit_edit(preview)
    assert {:ok, [^old_wait, %{"type" => "signal"}], _} = Sturdy.Store.load(store, run, nil)

    assert {:ok, fresh} = preview(ctx, :wait)
    assert :ok = Sturdy.commit_edit(fresh)
    assert {:error, :stale_preview} = Sturdy.commit_edit(fresh)

    assert {:ok,
            [^old_wait, %{"type" => "signal"}, %{"type" => "edit", "program_version" => "v2"}], _} =
             Sturdy.Store.load(store, run, nil)

    assert {:ok, journal} = Sturdy.journal(store, run)
    assert journal.program_version == "v2"

    assert Sturdy.Journal.outcome(journal, "old-wait") ==
             {{:ok, "between preview and commit"}, []}
  end

  test "a result recorded before its call identifies the reused request", ctx do
    args = %{"label" => "first"}
    key = Records.key("question", args)
    result = Sturdy.Journal.Record.result(1, key, {:ok, "early"}, [])
    {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [result], nil)

    assert {:ok, preview} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: {Sturdy.Runtime.Process, []},
               entry: {__MODULE__, :question},
               input: args
             )

    assert current(preview).outcome == {:returned, "early"}

    assert [%{key: ^key, name: "question", args: ^args, branch: [], at: nil, data: %{}} = call] =
             current(preview).reused

    assert call.outcome == {:ok, "early"}
  end

  test "replay replies to the requesting branch and preserves the stored call", ctx do
    key = Records.key("question", %{})
    call = Records.call(key, "question", %{}, %{"branch" => [[0, 1]]})
    result = Sturdy.Journal.Record.result(1, key, {:ok, "saved"}, [])
    {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [call, result], nil)

    assert {:ok, preview} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               entry: {__MODULE__, :question},
               input: %{}
             )

    assert current(preview).outcome == {:returned, "saved"}
    assert current(preview).steps == %{[] => [{:call, key}]}
    assert [%{branch: [[0, 1]]}] = current(preview).reused
  end

  def question(args) do
    {:ok, answer} = Sturdy.Program.call("question", args)
    answer
  end

  test "preview and execution report the same invalid call without recording it", ctx do
    for request <- [
          "string timeout",
          "negative timeout",
          "oversized timeout",
          "atom resource",
          "tuple",
          "oversized integer",
          "improper list"
        ] do
      ctx = %{ctx | id: "#{ctx.id}-#{request}"}
      assert_call_failure(ctx, request)
      assert {:ok, [%{"type" => "start"}], _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
    end
  end

  test "both replay paths reject changes to a recorded exclusive resource", ctx do
    branch = [[0, 0]]
    key = Records.key("prompt", %{}, branch: branch)

    call = %{
      "type" => "call",
      "segment" => 1,
      "key" => key,
      "name" => "prompt",
      "args" => %{},
      "branch" => branch,
      "at" => 0,
      "position" => 0,
      "deps" => [],
      "timeout" => nil,
      "exclusive" => nil
    }

    {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [call], nil)

    assert assert_call_failure(ctx, "resource a") =~
             "cannot change exclusive resource for recorded call"

    assert {:ok, [^call, %{"type" => "start"}], _cursor} =
             Sturdy.Store.load(ctx.store, ctx.id, nil)

    {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
    :ok = Sturdy.complete(Sturdy.Journal.call(journal, key), {:ok, "already answered"})

    assert assert_call_failure(ctx, "resource a") =~
             "cannot change exclusive resource for recorded call"
  end

  @tag :capture_log
  test "a new exclusive call prevents a sibling in the preview from using its resource", ctx do
    runtime = {Sturdy.Runtime.Process, []}
    entry = {__MODULE__, :conflicting_calls}

    assert {:ok, preview} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: entry
             )

    assert [{branch, "agent:shared"}] =
             Enum.map(current(preview).new_calls, &{&1.branch, &1.exclusive})

    [refused] = [[[0, 0]], [[0, 1]]] -- [branch]
    [%{key: key}] = current(preview).new_calls

    assert current(preview).steps == %{
             [] => [{:parallel_map, 0, 2}],
             branch => [{:call, key}],
             refused => []
           }

    assert {:raised, message} = current(preview).outcome
    assert message =~ "agent:shared is used by branch #{inspect(branch)}"
    assert {:ok, [], 0} = Sturdy.Store.load(ctx.store, ctx.id, nil)
  end

  def conflicting_calls(_input) do
    Sturdy.Program.parallel_map([1, 2], fn item ->
      Sturdy.Program.call("prompt", %{"item" => item}, exclusive: "agent:shared")
    end)
  end

  def parallel_call(request) do
    {args, opts} = call_request(request)
    Sturdy.Program.parallel_map([:one], fn _ -> Sturdy.Program.call("prompt", args, opts) end)
  end

  defp call_request("string timeout"), do: {%{}, [timeout: "5"]}
  defp call_request("negative timeout"), do: {%{}, [timeout: -1]}
  defp call_request("oversized timeout"), do: {%{}, [timeout: Integer.pow(10, 310)]}
  defp call_request("atom resource"), do: {%{}, [exclusive: :agent]}
  defp call_request("tuple"), do: {%{"invalid" => {:tuple, 1}}, []}
  defp call_request("oversized integer"), do: {%{"large" => Integer.pow(10, 310)}, []}
  defp call_request("improper list"), do: {%{"invalid" => [1 | :invalid]}, []}
  defp call_request("resource a"), do: {%{}, [exclusive: "agent:a"]}

  defp assert_call_failure(ctx, input) do
    runtime = {Sturdy.Runtime.Process, []}
    entry = {__MODULE__, :parallel_call}

    assert {:ok, %Preview{segments: [%{outcome: {:raised, message}}]}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: entry,
               input: input
             )

    {:ok, worker} =
      Sturdy.Worker.start_link(
        program_version: "v1",
        run_id: ctx.id,
        store: ctx.store,
        runtime: runtime,
        entry: entry,
        input: input,
        handler: {Sturdy.TestHandler, self()}
      )

    monitor = Process.monitor(worker)
    assert_receive {:sturdy, _, _id, {:failed, {:raised, ^message}}}
    assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
    refute_received {:dispatched, _call}
    message
  end

  test "it follows parallel_map branches and stops once every branch has", ctx do
    start(ctx, :writers_and_judge)
    for _writer <- 1..3, do: answer(assert_dispatched(), "draft")
    assert_dispatched("judge")

    {:ok, preview} = preview(ctx, :writers_and_judge)
    assert agents(current(preview).reused) == ["writer-a", "writer-b", "writer-c"]
    assert agents(current(preview).pending) == ["judge"]
    assert current(preview).outcome == {:waiting, current(preview).pending}
  end

  describe "steps" do
    test "list each branch's calls and parallel_map calls in program order", ctx do
      run_to_end(ctx, :nested_fan_outs, List.duplicate("reply", 10))
      {:ok, preview} = preview(ctx, :nested_fan_outs)

      inner = fn item ->
        for i <- 0..1, do: {[[0, item], [0, i]], [{:call, "inner-#{item}-#{i}"}]}
      end

      assert named_steps(current(preview)) ==
               Map.new(
                 [
                   {[], [{:call, "before"}, {:parallel_map, 0, 2}, {:call, "after"}]},
                   {[[0, 0]], [{:call, "before-0"}, {:parallel_map, 0, 2}, {:call, "after-0"}]},
                   {[[0, 1]], [{:call, "before-1"}, {:parallel_map, 0, 2}, {:call, "after-1"}]}
                 ] ++ inner.(0) ++ inner.(1)
               )
    end

    test "include parallel_map items that make no calls", ctx do
      run_to_end(ctx, :empty_items, ["only", "after"])
      {:ok, preview} = preview(ctx, :empty_items)

      assert named_steps(current(preview)) == %{
               [] => [{:parallel_map, 0, 2}, {:parallel_map, 1, 2}, {:call, "after"}],
               [[0, 0]] => [],
               [[0, 1]] => [{:call, "only"}],
               [[1, 0]] => [],
               [[1, 1]] => []
             }
    end

    test "give the edited code's order where position and index don't", ctx do
      start(ctx, :writers_and_judge)
      for _writer <- 1..3, do: answer(assert_dispatched(), "draft")
      assert_dispatched("judge")

      # A wait the edited code recorded at the start of the main branch,
      # after the items' calls, and a signal for it and for each item.
      key = Records.key("sturdy.next_signal", %{"topic" => "go"})
      wait = Records.call(key, "sturdy.next_signal", %{"topic" => "go"})
      {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [wait], nil)
      for _ <- 1..4, do: :ok = Sturdy.signal(ctx.store, ctx.id, "go", "go")

      {:ok, preview} = preview(ctx, :waits_before_writers)
      segment = current(preview)
      steps = named_steps(segment)

      assert steps[[]] == [{:call, "go"}, {:parallel_map, 0, 3}, {:call, "judge"}]
      assert steps[[[0, 0]]] == [{:call, "go"}, {:call, "writer-a"}]

      calls = segment.reused ++ segment.new_calls ++ segment.pending
      [root_wait] = for call <- calls, call.key == key, do: call
      writers = for call <- calls, call.name == "prompt", call.branch != [], do: call
      assert Enum.all?(writers, &(&1.index < root_wait.index))

      item_wait = Enum.find(calls, &(&1.branch == [[0, 0]] and &1.kind == :next_signal))
      writer = Enum.find(writers, &(&1.branch == [[0, 0]]))
      assert item_wait.position == writer.position
    end
  end

  test "it follows a nested join while a sibling is blocked", ctx do
    left = [[0, 0]]
    right = [[0, 1]]
    child = left ++ [[0, 0]]

    requests = [
      {:fork, [], 2},
      {:fork, left, 1},
      {:call, right, "blocked_sibling", %{}, [timeout: 1_000]},
      {:done, child},
      {:join, left, [child]},
      {:call, left, "after_nested_join", %{}, []}
    ]

    runtime = {OrderedRuntime, requests: requests}

    {:ok, preview} =
      Sturdy.preview(
        program_version: "v2",
        store: ctx.store,
        run_id: ctx.id,
        runtime: runtime,
        entry: {Programs, :run}
      )

    assert {:waiting, [%{name: "after_nested_join"}, %{name: "blocked_sibling"} = sibling]} =
             current(preview).outcome

    assert current(preview).outcome == {:waiting, current(preview).new_calls}
    assert Sturdy.Call.deadline(sibling) == nil
  end

  test "preview matches runtime handles exactly", ctx do
    runtime = {OrderedRuntime, handles: [{1.0, nil, []}, {1, nil, []}]}

    opts = [
      store: ctx.store,
      run_id: ctx.id,
      entry: {Programs, :run},
      program_version: "v1",
      runtime: runtime
    ]

    assert {:ok, preview} = Sturdy.preview(opts)
    assert current(preview).outcome == {:returned, "current"}
  end

  for {name, options, diagnostic} <- [
        {"continue before join", [requests: [{:fork, [], 1}, {:continue, [], "skipped"}]],
         "not running"},
        {"return before join", [requests: [{:fork, [], 1}], exit: {:returned, "skipped"}],
         "not running"},
        {"invalid return value", [requests: [], exit: {:returned, {:bad, 1}}],
         "invalid program return value"},
        {"clock arguments", [requests: [{:call, [], "sturdy.now", "oops", []}]],
         "sturdy.now expects %{}"},
        {"extra sleep fields",
         [requests: [{:call, [], "sturdy.sleep", %{"ms" => 1, "extra" => true}, []}]],
         "sturdy.sleep expects %{\"ms\" => ms}"},
        {"extra signal fields",
         [requests: [{:call, [], "sturdy.next_signal", %{"topic" => "go", "extra" => true}, []}]],
         "sturdy.next_signal expects %{\"topic\" => topic}"},
        {"nil timeout",
         [requests: [{:call, [], "sturdy.next_signal", %{"topic" => "go"}, [timeout: nil]}]],
         "timeout must"},
        {"nil resource", [requests: [{:call, [], "work", %{}, [exclusive: nil]}]],
         "exclusive must"},
        {"invalid UTF-8 in an exception", [requests: [], exit: {:raised, <<255>>}],
         "invalid runtime exit reason"},
        {"malformed exit", [requests: [], exit: :invalid], "invalid runtime exit reason"}
      ] do
    test "preview and worker reject #{name}", ctx do
      opts = [
        store: ctx.store,
        run_id: ctx.id,
        entry: {Programs, :run},
        program_version: "v1",
        runtime: {OrderedRuntime, unquote(Macro.escape(options))}
      ]

      assert {:ok, preview} = Sturdy.preview(opts)
      assert {:raised, message} = current(preview).outcome
      assert message =~ unquote(diagnostic)
      {:ok, worker} = Sturdy.Worker.start_link(opts)
      assert_receive {:sturdy, ^worker, _, {:failed, {:raised, ^message}}}
      assert {:ok, %{segment: 1, ended: nil}} = Sturdy.journal(ctx.store, ctx.id)
    end
  end

  test "a join cannot replace the child set from its fork", ctx do
    left = [[0, 0]]
    right = [[0, 1]]
    requests = [{:fork, [], 2}, {:done, left}, {:done, right}, {:join, [], [left, left]}]
    runtime = {OrderedRuntime, requests: requests}

    assert {:ok, %{segments: [%{outcome: {:raised, "join must name the children of its fork"}}]}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )
  end

  test "it returns the startup failure from the runtime", ctx do
    runtime = {OrderedRuntime, error: :runtime_unavailable}

    assert {:error, {:start, :runtime_unavailable}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )
  end

  test "both drivers report an invalid runtime startup result", ctx do
    runtime = {OrderedRuntime, return: :ignore}
    entry = {Programs, :run}
    message = "runtime start/4 must return {:ok, handle} or {:error, reason}"

    assert {:error, {:start, ^message}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: entry
             )

    opts = [
      run_id: ctx.id,
      store: ctx.store,
      runtime: runtime,
      entry: entry,
      owner: self(),
      program_version: "v1"
    ]

    worker = start_supervised!({Sturdy.Worker, opts})
    monitor = Process.monitor(worker)

    assert_receive {:sturdy, _, _id, {:failed, {:start, ^message}}}
    assert_receive {:DOWN, ^monitor, :process, ^worker, reason} when reason in [:normal, :noproc]
  end

  test "runtime startup exceptions are returned to the preview caller", ctx do
    runtime = {OrderedRuntime, raise: "start failed"}

    assert {:error, {:start, diagnostic}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )

    assert diagnostic =~ "start failed"
  end

  test "a reply exception returns a runtime failure and still stops the adapter", ctx do
    runtime =
      {OrderedRuntime, requests: [{:fork, [], 1}], owner: self(), raise_on_reply: "reply failed"}

    assert {:error, {:runtime, :reply, diagnostic}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )

    assert diagnostic =~ "reply failed"
    assert_received {:runtime_started, handle}
    assert_received {:runtime_stopped, ^handle}
  end

  @tag :capture_log
  test "a cleanup exception preserves the failure event and normal worker exit", ctx do
    Process.flag(:trap_exit, true)
    runtime = {OrderedRuntime, requests: [:invalid], raise_on_stop: "stop failed"}

    {:ok, worker} =
      Sturdy.Worker.start_link(
        store: ctx.store,
        run_id: ctx.id,
        program_version: "v1",
        entry: {Programs, :run},
        runtime: runtime
      )

    assert_receive {:sturdy, ^worker, _, {:failed, {:raised, "invalid runtime request"}}}
    assert_receive {:EXIT, ^worker, :normal}
  end

  test "cleanup failure retains an execution failure", ctx do
    runtime =
      {OrderedRuntime,
       requests: [{:fork, [], 1}], raise_on_reply: "reply failed", raise_on_stop: "stop failed"}

    assert {:error, {:cleanup, {:error, {:runtime, :reply, reply}}, stop}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )

    assert reply =~ "reply failed"
    assert stop =~ "stop failed"
  end

  test "cleanup failure retains the preview report", ctx do
    runtime =
      {OrderedRuntime, requests: [{:call, [], "question", %{}, []}], raise_on_stop: "stop failed"}

    assert {:error, {:cleanup, {:ok, %{outcome: {:waiting, [_]}} = report}, diagnostic}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )

    assert report.recorded.segment == 1
    assert report.recorded.store == nil
    assert report.ending == :current
    assert diagnostic =~ "stop failed"
  end

  test "a preview can finish with a timeout longer than one receive interval", ctx do
    opts = [store: ctx.store, run_id: ctx.id, entry: {__MODULE__, :clock}, program_version: "v2"]

    assert {:ok, %{segments: [segment]}} = Sturdy.preview(opts, timeout: 5_000_000_000)
    assert {:waiting, [%{kind: :now}]} = segment.outcome
    assert {:ok, ^segment} = Sturdy.preview_segment(opts, 1, timeout: 5_000_000_000)
  end

  test "an invalid preview timeout raises an argument error", ctx do
    assert_raise ArgumentError, ~r/:timeout must be a non-negative integer or :infinity/, fn ->
      preview(ctx, :chain, -1)
    end
  end

  test "a timed-out preview stops the adapter and keeps its requests out of the caller", ctx do
    runtime = {OrderedRuntime, requests: [{:call, [], "question", %{}, []}], owner: self()}

    assert {:error, :timeout} =
             Sturdy.preview(
               [
                 program_version: "v2",
                 store: ctx.store,
                 run_id: ctx.id,
                 runtime: runtime,
                 entry: {Programs, :run},
                 input: nil
               ],
               timeout: 0
             )

    assert_received {:runtime_started, handle}
    assert_received {:runtime_stopped, ^handle}
    refute_received {:sturdy_call, ^handle, _ref, _request}
  end

  test "a waiting preview stops its adapter when its caller exits", ctx do
    runtime = {OrderedRuntime, requests: [], owner: self()}

    {caller, monitor} =
      spawn_monitor(fn ->
        Sturdy.preview(
          [
            program_version: "v2",
            store: ctx.store,
            run_id: ctx.id,
            runtime: runtime,
            entry: {Programs, :run},
            input: nil
          ],
          timeout: :infinity
        )
      end)

    assert_receive {:runtime_started, handle}
    Process.exit(caller, :shutdown)
    assert_receive {:DOWN, ^monitor, :process, ^caller, :shutdown}
    assert_receive {:runtime_stopped, ^handle}
  end

  test "a stopped store returns a load error to the preview caller", ctx do
    {Memory, agent} = ctx.store
    Agent.stop(agent)
    runtime = {OrderedRuntime, error: :unexpected_start}

    assert {:error, {:store, :load, diagnostic}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )

    assert diagnostic =~ "** (exit)"
    assert {:error, edit_diagnostic} = Sturdy.Store.commit_edit(ctx.store, ctx.id, 0, "v2")
    assert edit_diagnostic =~ "** (exit)"
  end

  test "it returns a failed journal read before starting the runtime", ctx do
    runtime = {OrderedRuntime, error: :unexpected_start}

    assert {:error, {:store, :load, :unavailable}} =
             Sturdy.preview(
               program_version: "v2",
               store: {UnreadableStore, nil},
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :run}
             )
  end

  test "invalid journal metadata is reported without starting the runtime", ctx do
    call = Records.call("old-call", "prompt", %{}, %{"data" => []})
    {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [call], nil)
    runtime = {OrderedRuntime, error: :unexpected_start}

    assert {:error, {:journal, ~s(call record for call "old-call" has non-map data)}} =
             Sturdy.preview(
               program_version: "v2",
               store: ctx.store,
               run_id: ctx.id,
               runtime: runtime,
               entry: {Programs, :chain}
             )
  end

  test "malformed deciding results are reported before startup", ctx do
    runtime = {OrderedRuntime, error: :unexpected_start}
    result = %{"type" => "result", "segment" => 1, "key" => "old-call"}

    for {fields, message} <- [
          {%{}, "must have exactly one of ok or error"},
          {%{"ok" => nil, "error" => nil}, "must have exactly one of ok or error"},
          {%{"ok" => nil, "deps" => [42]}, "has invalid dependency IDs"}
        ] do
      id = make_ref()
      {:ok, nil} = Sturdy.Store.append(ctx.store, id, [Map.merge(result, fields)], nil)

      assert {:error, {:journal, ~s(result record for call "old-call" #{message})}} ==
               Sturdy.preview(
                 program_version: "v2",
                 store: ctx.store,
                 run_id: id,
                 runtime: runtime,
                 entry: {Programs, :chain}
               )
    end
  end

  describe "the edit workflow" do
    test "one options list previews, commits, and starts the replacement", ctx do
      worker = start(ctx, :chain, program_version: "v1")
      answer(assert_dispatched("a"), "A")
      assert_dispatched("b")
      :ok = GenServer.stop(worker)
      assert {:ok, %{program_version: "v1"}} = Sturdy.journal(ctx.store, ctx.id)

      options = [
        run_id: ctx.id,
        store: ctx.store,
        entry: {Programs, :chain_longer},
        input: input(),
        program_version: "v2",
        handler: {Sturdy.TestHandler, self()},
        owner: self()
      ]

      assert {:ok, %Preview{segments: [%{outcome: {:waiting, [_]}}]} = preview} =
               Sturdy.preview(options)

      assert preview.program_version == "v2"
      assert :ok = Sturdy.commit_edit(preview)
      assert {:ok, %{program_version: "v2"}} = Sturdy.journal(ctx.store, ctx.id)

      {:ok, _worker} = Sturdy.Worker.start_link(options)
      answer(assert_dispatched("b"), "B")
      answer(assert_dispatched("c"), "C")
      assert_receive {:sturdy, _, _id, {:returned, ["A", "B", "C"]}}
    end

    test "a changed dependency prevents reuse of an unchanged downstream call", ctx do
      worker = start(ctx, :chain_longer)
      answer(assert_dispatched("a"), "A")
      original = assert_dispatched("b")
      answer(original, "B")
      assert_dispatched("c")
      :ok = GenServer.stop(worker)

      {:ok, preview} = preview(ctx, :chain_reworded)
      :ok = Sturdy.commit_edit(preview)
      replacement = start(ctx, :chain_reworded, program_version: "v2")
      first = assert_dispatched("a")
      :ok = GenServer.stop(replacement)

      {:ok, result} =
        Sturdy.Store.completion(first.segment, first.key, {:ok, "A"}, deps: ["new-turn"])

      {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [result], nil)

      start(ctx, :chain_reworded, program_version: "v2")
      second = assert_dispatched("b")
      assert second.deps == ["new-turn"]
      assert second.key != original.key
    end

    test "a preview needs a program version", ctx do
      assert_raise ArgumentError, ~r/the :program_version option is required/, fn ->
        Sturdy.preview(store: ctx.store, run_id: ctx.id, entry: {Programs, :chain})
      end
    end

    test "an edit committed under a running worker fences it", ctx do
      worker = start(ctx, :chain, program_version: "v1")
      assert_dispatched("a")
      assert_receive {:sturdy, ^worker, _id, {:waiting, _calls}}

      {:ok, preview} =
        Sturdy.preview(
          run_id: ctx.id,
          store: ctx.store,
          entry: {Programs, :chain_longer},
          input: input(),
          program_version: "v2"
        )

      assert :ok = Sturdy.commit_edit(preview)
      assert_receive {:sturdy, ^worker, _id, :fenced}, 500
      refute_received {:sturdy, ^worker, _id, {:failed, _reason}}
    end

    test "an edit must select a different program version", ctx do
      worker = start(ctx, :chain, program_version: "v1")
      assert_dispatched("a")
      :ok = GenServer.stop(worker)

      {:ok, preview} =
        Sturdy.preview(
          run_id: ctx.id,
          store: ctx.store,
          entry: {Programs, :chain},
          input: input(),
          program_version: "v1"
        )

      assert {:error, :same_program_version} = Sturdy.commit_edit(preview)
    end

    test "journal/2 reports a journal it cannot read", ctx do
      assert {:error, {:store, :load, _reason}} = Sturdy.journal({UnreadableStore, nil}, ctx.id)
    end

    test "journal/2 lists the pending calls", ctx do
      start(ctx, :chain)
      answer(assert_dispatched("a"), "A")
      call = assert_dispatched("b")

      assert {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
      assert journal.ended == nil

      assert [%Sturdy.Call{key: key, kind: :call, store: store}] =
               Sturdy.Journal.pending(journal)

      assert {key, store} == {call.key, ctx.store}
      assert Sturdy.Journal.call(journal, key) == %{call | resumed?: false}
      assert Sturdy.Journal.call(journal, "missing") == nil
      assert Enum.map(Sturdy.Journal.calls(journal), & &1.args["agent"]) == ["a", "b"]
    end

    test "invalid runtime options leave the journal and current claim intact", ctx do
      {Memory, memory} = ctx.store
      {:ok, epoch} = Memory.claim(memory, ctx.id, 0)

      for {runtime, hint} <- [
            {{Sturdy.Runtime.Process, max_lifetime: 1000}, "accepts no options"},
            {{Sturdy.Runtime.Kettlecorn, max_lifetime: 1000}, ":vm"},
            {{Sturdy.Runtime.Kettlecorn, app: nil}, ":app"},
            {{Sturdy.Runtime.Kettlecorn, app: "bundle", vm: :invalid}, ":vm"}
          ] do
        opts = [
          program_version: "v2",
          store: ctx.store,
          run_id: ctx.id,
          entry: {Programs, :chain},
          runtime: runtime
        ]

        assert {:error, {:start, message}} = Sturdy.preview(opts)
        assert message =~ hint
        {:ok, worker} = Sturdy.Worker.start_link(opts)
        ref = Process.monitor(worker)
        assert_receive {:sturdy, ^worker, _, {:failed, {:start, ^message}}}
        assert_receive {:DOWN, ^ref, :process, ^worker, _}
        assert {:ok, [], 0} = Memory.load(memory, ctx.id, nil)
        assert {:ok, ^epoch} = Memory.append(memory, ctx.id, [], epoch)
      end
    end

    test "a preview rejects an unknown option", ctx do
      assert_raise ArgumentError, ~r/unknown keys \[:entrypoint\]/, fn ->
        Sturdy.preview(
          program_version: "v2",
          store: ctx.store,
          run_id: ctx.id,
          entrypoint: {Programs, :chain}
        )
      end
    end
  end

  defp preview(ctx, program, timeout \\ 30_000) do
    Sturdy.preview(
      [
        store: ctx.store,
        run_id: ctx.id,
        runtime: {Sturdy.Runtime.Process, []},
        entry: {Programs, program},
        input: input(),
        program_version: "v2"
      ],
      timeout: timeout
    )
  end

  defp input, do: %{test: Sturdy.TestProcess.name(), timeout: "infinity"}

  defp agents(calls), do: calls |> Enum.map(& &1.args["agent"]) |> Enum.sort()

  # A segment's steps, with each call named by its agent or wait topic.
  defp named_steps(segment) do
    names =
      Map.new(
        segment.reused ++ segment.new_calls ++ segment.pending,
        &{&1.key, &1.args["agent"] || &1.args["topic"]}
      )

    Map.new(segment.steps, fn {branch, steps} ->
      {branch,
       Enum.map(steps, fn
         {:call, key} -> {:call, names[key]}
         step -> step
       end)}
    end)
  end

  defp run_to_end(ctx, program, answers) do
    start(ctx, program)
    for value <- answers, do: answer(assert_dispatched(), value)
    assert_receive {:sturdy, _, _id, {:returned, _value}}
  end

  defp start(ctx, program, extra \\ []) do
    options = [
      run_id: ctx.id,
      store: ctx.store,
      runtime: {Sturdy.Runtime.Process, []},
      handler: {Sturdy.TestHandler, self()},
      owner: self(),
      entry: {Programs, program},
      program_version: "v1",
      input: input()
    ]

    options = Keyword.merge(options, extra)

    start_supervised!({Sturdy.Worker, options}, id: make_ref())
  end

  defp assert_dispatched(agent \\ nil) do
    assert_receive {:dispatched, call}
    if agent, do: assert(call.args["agent"] == agent)
    call
  end

  defp answer(call, value), do: Sturdy.complete(call, {:ok, value}, deps: [call.data["turn"]])
end
