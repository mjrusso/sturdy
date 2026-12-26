defmodule Sturdy.WorkerTest do
  use ExUnit.Case, async: true

  alias Sturdy.JournalRecords, as: Records
  alias Sturdy.Programs
  alias Sturdy.Store.Memory
  alias Sturdy.UnconfirmedWriteStore

  defmodule InvalidPreparation do
    @behaviour Sturdy.Handler

    @impl true
    def prepare(_call, _owner), do: []

    @impl true
    def dispatch(call, owner) do
      send(owner, {:dispatched, call})
      :pending
    end
  end

  defmodule CapturingPreparation do
    @behaviour Sturdy.Handler

    @impl true
    def prepare(call, owner) do
      send(owner, {:prepared, call})
      %{}
    end

    @impl true
    def dispatch(_call, _owner), do: :pending
  end

  defmodule FailingHandler do
    @behaviour Sturdy.Handler

    @impl true
    def prepare(_call, :prepare), do: raise("prepare failed")
    def prepare(_call, _phase), do: %{}

    @impl true
    def dispatch(_call, :dispatch), do: raise(MatchError, term: :dispatch_failed)
  end

  defmodule EchoHandler do
    @behaviour Sturdy.Handler

    @impl true
    def dispatch(call, _config), do: {:ok, call.args["agent"]}
  end

  defmodule CompletingHandler do
    @behaviour Sturdy.Handler

    @impl true
    def dispatch(call, _config) do
      :ok = Sturdy.complete(call, {:ok, call.args["agent"]}, deps: ["turn-" <> call.key])
      :pending
    end
  end

  defmodule ReturningHandler do
    @behaviour Sturdy.Handler

    @impl true
    def dispatch(%{args: %{"agent" => "reject"}}, _config), do: {:error, "rejected"}
    def dispatch(%{args: %{"agent" => "no outcome"}}, _config), do: :ok
    def dispatch(%{args: %{"agent" => "bad payload"}}, _config), do: {:ok, self()}
    def dispatch(%{args: %{"agent" => "bad deps"}}, _config), do: {:ok, "A", deps: [:turn]}
    def dispatch(%{args: %{"agent" => "deps"}}, _config), do: {:error, "B", deps: ["turn-b"]}

    # Use the outside-writer path to record a timeout before dispatch returns.
    def dispatch(%{args: %{"agent" => "late"}} = call, _config) do
      timeout = Sturdy.Journal.Record.timeout(call.segment, call.key)
      {:ok, nil} = Sturdy.Store.append(call.store, call.run_id, [timeout], nil)
      {:ok, "late"}
    end

    # dispatch/2 runs in the worker, so it can wait until the call's deadline
    # message is queued in its own mailbox.
    def dispatch(%{args: %{"agent" => "after deadline"}}, _config) do
      await_deadline_message()
      {:ok, "after deadline"}
    end

    def dispatch(call, _config), do: {:ok, call.args["agent"]}

    defp await_deadline_message do
      {:messages, messages} = Process.info(self(), :messages)

      unless Enum.any?(
               messages,
               &match?({:timeout, _timer, {:sturdy_deadline, _key, :timeout}}, &1)
             ) do
        Process.sleep(1)
        await_deadline_message()
      end
    end
  end

  defmodule FailedStore do
    def claim(_operation, _run, _generation), do: {:ok, 1}
    def load(:load, _run, _cursor), do: {:error, :unavailable}
    def load(:malformed, _run, _cursor), do: {:ok, :not_records, 0}

    def load(:stuck, _run, nil), do: {:ok, [], 1}

    def load(operation, _run, cursor) when operation in [:rewind, :stuck],
      do: {:ok, [%{"type" => "signal", "topic" => "x", "value" => 1}], cursor}

    def load(_operation, _run, _cursor), do: {:ok, [], nil}
    def append(:append, _run, _records, _epoch), do: {:error, :unavailable}
    def append(:raise, _run, _records, _epoch), do: raise(MatchError, term: :store_failure)
  end

  setup do
    {:ok, agent} = Memory.start_link()
    %{store: {Memory, agent}, id: "run-#{System.unique_integer([:positive])}"}
  end

  describe "a worker that stops while a turn is running" do
    test "an overdue handler call times out without being dispatched again", ctx do
      args = %{"agent" => "a"}
      key = Records.key("prompt", args)

      append(ctx, [
        %{
          "type" => "call",
          "segment" => 1,
          "key" => key,
          "name" => "prompt",
          "args" => args,
          "branch" => [],
          "position" => 0,
          "deps" => [],
          "at" => System.system_time(:millisecond) - 1_000,
          "timeout" => 50,
          "exclusive" => nil
        }
      ])

      start(ctx, :overdue_request, %{}, entry: {__MODULE__, :overdue_request})

      assert_receive {:sturdy, _, _id, {:returned, "timeout"}}
      refute_received {:dispatched, _call}
      assert type_recorded?(ctx, "timeout")
    end

    test "the next worker resumes the same turn instead of starting another", ctx do
      worker = start(ctx, :chain)
      call = assert_dispatched("a")
      refute call.resumed?

      kill(worker)
      start(ctx, :chain)

      resumed = assert_dispatched("a")
      assert resumed.resumed?
      assert resumed.key == call.key
      assert resumed.data == call.data

      answer(resumed, "A")
      answer(assert_dispatched("b"), "B")
      assert_receive {:sturdy, _, _id, {:returned, ["A", "B"]}}
    end

    test "data saved after the worker stops comes back with the call", ctx do
      worker = start(ctx, :chain)
      call = assert_dispatched("a")
      kill(worker)
      :ok = Sturdy.put_data(call, %{"sent_to" => "agent-7"})

      start(ctx, :chain)
      assert assert_dispatched("a").data["sent_to"] == "agent-7"
    end

    test "a later data value doesn't replace a field that already has one", ctx do
      worker = start(ctx, :chain)
      call = assert_dispatched("a")
      :ok = Sturdy.put_data(call, %{"job" => "job-1"})

      :ok = Sturdy.put_data(call, %{"job" => "job-0", "turn" => "other", "status" => "sent"})

      kill(worker)
      start(ctx, :chain)

      resumed = assert_dispatched("a")
      assert resumed.data == Map.merge(call.data, %{"job" => "job-1", "status" => "sent"})
    end

    test "data the handler added after the call was recorded comes back with it", ctx do
      worker = start(ctx, :chain)
      call = assert_dispatched("a")
      :ok = Sturdy.put_data(call, %{"sent_to" => "agent-7"})

      kill(worker)
      start(ctx, :chain)

      resumed = assert_dispatched("a")
      assert resumed.data == Map.put(call.data, "sent_to", "agent-7")
    end

    test "a result that reached the stopped worker's store is reused", ctx do
      worker = start(ctx, :chain)
      answer(assert_dispatched("a"), "A")
      assert_dispatched("b")

      kill(worker)
      start(ctx, :chain)

      resumed = assert_dispatched("b")
      assert resumed.resumed?
      answer(resumed, "B")
      assert_receive {:sturdy, _, _id, {:returned, ["A", "B"]}}
      refute_received {:dispatched, _call}
    end
  end

  test "a completion committed after startup is reused without redispatch", ctx do
    args = %{"agent" => "a"}
    key = Records.key("prompt", args)
    append(ctx, [Records.call(key, "prompt", args)])

    start(ctx, :gated_call, %{},
      entry: {__MODULE__, :gated_call},
      handler: {FailingHandler, :dispatch}
    )

    program = assert_receive_program()

    append(ctx, [
      %{"type" => "result", "segment" => 1, "key" => key, "ok" => "durable", "deps" => []}
    ])

    send(program, :call)
    assert_receive {:sturdy, _, _id, {:returned, "durable"}}
  end

  def bad_call_option(_input), do: Sturdy.Program.call("agent", %{}, timout: 5)
  def reserved_call(_input), do: Sturdy.Program.call("sturdy.now", %{})

  def branch_gate(%{"test" => name}) do
    test = Sturdy.TestProcess.whereis(name)

    Sturdy.Program.parallel_map([:wait, :gate], fn
      :wait ->
        Sturdy.Program.next_signal("approval")

      :gate ->
        send(test, {:gate, self()})

        receive do
          :open -> "open"
        end
    end)
  end

  def gated_call(input) do
    Programs.report(input)

    receive do
      :call ->
        {:ok, value} = Sturdy.Program.call("prompt", %{"agent" => "a"})
        value
    end
  end

  def overdue_request(_input),
    do: Sturdy.Program.call("prompt", %{"agent" => "a"}, timeout: 50)

  test "non-map preparation data fails before recording or dispatching a call", ctx do
    start(ctx, :chain, %{}, handler: {InvalidPreparation, self()})

    assert_receive {:sturdy, _, _id, {:failed, {:handler, :prepare, diagnostic}}}
    assert diagnostic =~ "handler prepare/2 must return a JSON-compatible map"

    assert {:ok, [%{"type" => "start"}], _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
    refute_received {:dispatched, _call}
  end

  test "handler exceptions are reported at the callback that failed", ctx do
    for {phase, message} <- [
          {:prepare, "prepare failed"},
          {:dispatch, ":dispatch_failed"}
        ] do
      ctx = %{ctx | id: "#{ctx.id}-#{phase}"}
      start(ctx, :chain, %{}, handler: {FailingHandler, phase})
      assert_receive {:sturdy, _, _id, {:failed, {:handler, ^phase, detail}}}
      assert detail =~ message
      assert detail =~ "Sturdy.WorkerTest.FailingHandler.#{phase}/2"
      assert type_recorded?(ctx, "call") == (phase == :dispatch)
    end
  end

  test "a timed call missing its timestamp fails journal loading", ctx do
    args = %{"agent" => "a"}
    key = Records.key("prompt", args)

    call = Records.call(key, "prompt", args, %{"timeout" => 50})
    append(ctx, [Map.delete(call, "at")])

    start(ctx, :overdue_request, %{}, entry: {__MODULE__, :overdue_request})

    assert_receive {:sturdy, _, _id, {:failed, {:journal, message}}}
    assert message == ~s(call record for call "#{key}" has invalid at)
    refute_received {:dispatched, _call}
  end

  test "invalid metadata in a stored call or update is reported before replay", ctx do
    call = Records.call("old-call", "prompt", %{})

    for {type, records} <- [
          {"call", [Map.put(call, "data", [])]},
          {"data", [call, %{"type" => "data", "segment" => 1, "key" => "old-call", "data" => []}]}
        ] do
      ctx = %{ctx | id: "#{ctx.id}-#{type}"}
      append(ctx, records)
      start(ctx, :chain)

      assert_receive {:sturdy, _, _id, {:failed, {:journal, message}}}
      assert message == ~s(#{type} record for call "old-call" has non-map data)
      refute_received {:program, _pid}
    end
  end

  test "a malformed deciding result is reported to the owner before replay", ctx do
    append(ctx, [%{"type" => "result", "segment" => 1, "key" => "old-call"}])
    worker = start(ctx, :chain)
    monitor = Process.monitor(worker)

    assert_receive {:sturdy, ^worker, _id, {:failed, {:journal, message}}}
    assert message == ~s(result record for call "old-call" must have exactly one of ok or error)
    assert_receive {:DOWN, ^monitor, :process, ^worker, reason} when reason in [:normal, :noproc]
    refute_received {:program, _pid}
  end

  test "a duplicate start reports the worker that already owns the local registration", ctx do
    worker = start(ctx, :chain)
    call = assert_dispatched("a")

    assert {:error, {:already_started, ^worker}} =
             Sturdy.Worker.start_link(
               program_version: "v1",
               run_id: ctx.id,
               store: ctx.store,
               runtime: {Sturdy.Runtime.Process, []},
               entry: {Programs, :chain}
             )

    answer(call, "A")
    answer(assert_dispatched("b"), "B")
    assert_receive {:sturdy, _, _id, {:returned, ["A", "B"]}}
  end

  test "invalid handler data and results raise in the caller and leave the call open", ctx do
    start(ctx, :chain)
    call = assert_dispatched("a")
    invalid = %{"item" => 1, item: 2}

    assert_raise ArgumentError, ~r/duplicate JSON object key/, fn ->
      Sturdy.put_data(call, invalid)
    end

    assert_raise ArgumentError, ~r/duplicate JSON object key/, fn ->
      Sturdy.complete(call, {:ok, invalid})
    end

    assert_raise ArgumentError, ~r/completion must be/, fn ->
      Sturdy.complete(call, :pending)
    end

    for deps <- [[:turn], ["valid" | :invalid]] do
      assert_raise ArgumentError, ~r/dependencies must be a list of strings/, fn ->
        Sturdy.complete(call, {:ok, "A"}, deps: deps)
      end
    end

    assert_raise ArgumentError, ~r/JSON strings must be valid UTF-8/, fn ->
      Sturdy.complete(call, {:ok, <<255>>})
    end

    assert_raise ArgumentError, ~r/^invalid handler payload .*unsupported JSON value/, fn ->
      Sturdy.complete(call, {:ok, self()})
    end

    assert_raise ArgumentError,
                 "invalid handler payload (JSON arrays must be proper lists)",
                 fn ->
                   Sturdy.complete(call, {:ok, [1 | :invalid]})
                 end

    :ok = Sturdy.put_data(call, %{receipt: "sent"})
    answer(call, "A")
    answer(assert_dispatched("b"), "B")
    assert_receive {:sturdy, _, _id, {:returned, ["A", "B"]}}
  end

  test "a journal read or write failure is reported to the owner", ctx do
    for operation <- [:load, :append] do
      start(ctx, :chain, %{}, store: {FailedStore, operation})
      assert_receive {:sturdy, _, _id, {:failed, {:store, ^operation, :unavailable}}}
      refute_received {:dispatched, _call}
    end

    store = {FailedStore, :append}
    assert {:error, :unavailable} = Sturdy.signal(store, ctx.id, "approval", "yes")

    call = %Sturdy.Call{
      run_id: ctx.id,
      segment: 1,
      key: "call",
      kind: :call,
      name: "prompt",
      args: %{},
      branch: [],
      store: store
    }

    assert {:error, :unavailable} = Sturdy.complete(call, {:ok, "yes"})
    assert {:error, :unavailable} = Sturdy.put_data(call, %{"job" => "job-1"})
  end

  test "a malformed load result is reported before runtime startup", ctx do
    for reason <- [:malformed, :rewind, :stuck] do
      start(ctx, :chain, %{}, store: {FailedStore, reason})
      assert_receive {:sturdy, _, _id, {:failed, {:store, :load, :invalid_load_result}}}
    end

    refute_received {:program, _pid}
  end

  test "a store exception during a guest call is reported as a store failure", ctx do
    start(ctx, :chain, %{}, store: {FailedStore, :raise})
    assert_receive {:sturdy, _, _id, {:failed, {:store, :append, message}}}
    assert message =~ ":store_failure"
    refute_received {:dispatched, _call}
  end

  test "signals reject invalid journal strings before appending", ctx do
    for invalid <- [:approval, <<255>>] do
      assert_raise ArgumentError, "signal topic must be a UTF-8 string", fn ->
        Sturdy.signal(ctx.store, ctx.id, invalid, "yes")
      end

      assert_raise ArgumentError, "signal ID must be a UTF-8 string", fn ->
        Sturdy.signal(ctx.store, ctx.id, "approval", "yes", id: invalid)
      end
    end

    assert {:ok, [], 0} = Sturdy.Store.load(ctx.store, ctx.id, nil)
  end

  test "a result committed before an append error is reused on restart", ctx do
    {Memory, memory} = ctx.store
    store = {UnconfirmedWriteStore, {memory, "result", 1}}
    worker = start(ctx, :chain, %{}, store: store, handler: {EchoHandler, nil})
    monitor = Process.monitor(worker)

    assert_receive {:sturdy, _, _id, {:failed, {:store, :append, :timeout}}}
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

    start(ctx, :chain)
    answer(assert_dispatched("b"), "B")
    assert_receive {:sturdy, _, _id, {:returned, ["a", "B"]}}
  end

  test "a completion recorded while the worker is down is reused with its dependencies", ctx do
    worker = start(ctx, :chain)
    first = assert_dispatched("a")
    kill(worker)

    {:ok, _, cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)

    {:ok, record} =
      Sturdy.Store.completion(first.segment, first.key, {:ok, "A"}, deps: ["turn-a"])

    assert {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, [record], nil)
    assert :ok = Sturdy.complete(first, {:ok, "A"}, deps: ["turn-a"])
    assert {:ok, [^record, ^record], _} = Sturdy.Store.load(ctx.store, ctx.id, cursor)

    start(ctx, :chain)
    second = assert_dispatched("b")
    assert second.deps == ["turn-a"]
    answer(second, "B")
    assert_receive {:sturdy, _, _id, {:returned, ["A", "B"]}}
  end

  test "a clock read recovers after an interrupted append at any record boundary", ctx do
    {Memory, memory} = ctx.store

    for prefix_size <- 0..2 do
      ctx = %{ctx | id: "#{ctx.id}-#{prefix_size}"}
      store = {UnconfirmedWriteStore, {memory, "call", prefix_size}}
      worker = start(ctx, :clock, %{}, store: store, entry: {__MODULE__, :clock})
      monitor = Process.monitor(worker)
      assert_receive {:sturdy, _, _id, {:failed, {:store, :append, :timeout}}}

      assert_receive {:DOWN, ^monitor, :process, ^worker, reason}
                     when reason in [:normal, :noproc]

      assert {:ok, [version | prefix], cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
      assert version["type"] == "start"
      assert cursor == prefix_size + 1

      start(ctx, :clock, %{}, entry: {__MODULE__, :clock})
      assert_receive {:sturdy, _, _id, {:returned, reading}}
      assert is_integer(reading)

      assert {:ok, [^version, call, result, returned], 4} =
               Sturdy.Store.load(ctx.store, ctx.id, nil)

      assert %{"name" => "sturdy.now", "at" => ^reading} = call
      assert %{"type" => "result", "segment" => 1, "ok" => ^reading} = result
      assert %{"type" => "returned", "value" => ^reading} = returned
      assert Enum.take([call, result], prefix_size) == prefix
    end
  end

  def clock(_input), do: Sturdy.Program.now()

  describe "a program that crashes" do
    test "runs again with every finished call answered from the journal", ctx do
      start(ctx, :writers_and_judge)
      program = assert_receive_program()

      writers = for _writer <- 1..3, do: assert_dispatched()
      for call <- writers, do: answer(call, "draft by " <> call.args["agent"])
      judge = assert_dispatched("judge")

      Process.exit(program, :kill)
      assert_receive_program()

      # The worker survived the program crash and still has the judge's call in flight.
      refute_receive {:dispatched, _call}

      answer(judge, "b wins")
      assert_receive {:sturdy, _, _id, {:returned, "b wins"}}
    end

    test "retries again when the journal advanced between crashes", ctx do
      start(ctx, :chain)
      first = assert_receive_program()
      a = assert_dispatched("a")
      Process.exit(first, :kill)

      second = assert_receive_program()
      answer(a, "A")
      b = assert_dispatched("b")
      Process.exit(second, :kill)

      assert_receive_program()
      answer(b, "B")
      assert_receive {:sturdy, _, _, {:returned, ["A", "B"]}}
    end

    test "gives up after crashing twice in a row with nothing new recorded", ctx do
      start(ctx, :chain)
      first = assert_receive_program()
      assert_dispatched("a")

      Process.exit(first, :kill)
      Process.exit(assert_receive_program(), :kill)

      assert_receive {:sturdy, _, _id, {:failed, {:crashed, :killed}}}
    end

    test "is not run again when the program raised", ctx do
      start(ctx, :raises)
      assert_receive_program()

      assert_receive {:sturdy, _, _id, {:failed, {:raised, message}}}
      assert message =~ "program bug"
      refute_receive {:program, _pid}
    end

    test "a retry keeps its original claim and cannot overwrite a newer epoch", ctx do
      start(ctx, :return_on_message, %{}, entry: {Programs, :return_on_message})
      program = assert_receive_program()
      {:ok, epoch} = Sturdy.Store.claim(ctx.store, ctx.id, 1)
      Process.exit(program, :kill)

      send(assert_receive_program(), {:return, "stale"})
      assert_receive {:sturdy, _, _id, :fenced}
      assert {:ok, [%{"type" => "start"}], 1} = Sturdy.Store.load(ctx.store, ctx.id, nil)
      assert {:ok, _} = Sturdy.Store.append(ctx.store, ctx.id, [%{"type" => "claim"}], epoch)
    end

    test "a retry observes a return already written by a newer owner", ctx do
      start(ctx, :return_on_message, %{}, entry: {Programs, :return_on_message})
      program = assert_receive_program()
      {:ok, epoch} = Sturdy.Store.claim(ctx.store, ctx.id, 1)
      returned = %{"type" => "returned", "value" => "new owner"}
      assert {:ok, epoch} = Sturdy.Store.append(ctx.store, ctx.id, [returned], epoch)
      Process.exit(program, :kill)

      assert_receive {:sturdy, _, _id, {:returned, "new owner"}}
      refute_received {:program, _pid}

      assert {:ok, [%{"type" => "start"}, ^returned], 2} =
               Sturdy.Store.load(ctx.store, ctx.id, nil)

      assert {:ok, _} = Sturdy.Store.append(ctx.store, ctx.id, [%{"type" => "claim"}], epoch)
    end
  end

  describe "keys" do
    @describetag :capture_log
    test "two parallel_map calls in a row with identical calls keep their own results", ctx do
      worker = start(ctx, :same_calls_twice)
      assert_receive_program()
      [first, second] = for _branch <- 1..2, do: assert_dispatched("same")
      assert first.key != second.key
      answer(first, "1")
      answer(second, "2")

      [third, fourth] = for _branch <- 1..2, do: assert_dispatched("same")
      answer(third, "3")
      answer(fourth, "4")
      assert_receive {:sturdy, _, _id, {:returned, returned}}
      assert Enum.sort(returned) == ["1", "2", "3", "4"]

      ref = Process.monitor(worker)
      assert_receive {:DOWN, ^ref, :process, ^worker, _reason}

      start(ctx, :same_calls_twice)
      assert_receive {:sturdy, _, _id, {:returned, ^returned}}
      refute_received {:program, _pid}
    end

    test "a call depends on every turn result its branch received", ctx do
      start(ctx, :chain)
      a = assert_dispatched("a")
      answer(a, "A")
      b = assert_dispatched("b")

      {:ok, records, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
      calls = for %{"type" => "call"} = record <- records, into: %{}, do: {record["key"], record}
      assert calls[a.key]["deps"] == []
      assert calls[b.key]["deps"] == [a.data["turn"]]
    end

    test "a request the worker can't serve ends the run instead of the worker", ctx do
      worker = start(ctx, :chain)
      assert_receive_program()

      send(
        worker,
        {:sturdy_call, :sys.get_state(worker).attempt.handle, {self(), make_ref()},
         {:call, [[9, 9]], "prompt", %{}, []}}
      )

      assert_receive {:sturdy, _, _id, {:failed, {:raised, _message}}}
    end

    test "after a crash, the branch whose call was recorded first keeps an exclusive resource",
         ctx do
      start(ctx, :shared_agent)
      program = assert_receive_program()
      assert_receive {:dispatched, %{args: %{"agent" => "gate"}} = gate}
      assert_receive {:dispatched, %{args: %{"agent" => "shared"}}}

      Process.exit(program, :kill)
      assert_receive_program()
      # Branch 0 can now reach the shared agent, possibly before branch 1
      # does, but branch 1's call was recorded first.
      answer(gate, "open")

      assert_receive {:sturdy, _, _id, {:failed, {:raised, message}}}
      assert message =~ "agent:shared is used by branch [[0, 1]]"
    end

    test "a refused request leaves the next version 1 ordinal available after dependencies change",
         ctx do
      records =
        Enum.flat_map(
          [
            {[[0, 0]], "reserve", [], 0, "shared", "reserved", []},
            {[[0, 1]], "dependency", [], 0, nil, "ready", ["dep"]},
            {[[0, 1]], "prompt", ["dep"], 1, nil, "recorded prompt", []}
          ],
          fn {branch, name, deps, position, exclusive, value, ids} ->
            key = Records.key(name, %{}, branch: branch, deps: deps)

            [
              %{
                "type" => "call",
                "segment" => 1,
                "key" => key,
                "name" => name,
                "args" => %{},
                "branch" => branch,
                "position" => position,
                "deps" => deps,
                "exclusive" => exclusive,
                "timeout" => nil,
                "at" => 0
              },
              %{"type" => "result", "segment" => 1, "key" => key, "ok" => value, "deps" => ids}
            ]
          end
        )

      append(ctx, records)
      entry = {__MODULE__, :retry_refused_request}
      runtime = {Sturdy.Runtime.Process, []}
      value = ["reserved", "recorded prompt"]

      assert {:ok, %{segments: [%{outcome: {:returned, ^value}, new_calls: []}]}} =
               Sturdy.preview(
                 program_version: "v2",
                 store: ctx.store,
                 run_id: ctx.id,
                 runtime: runtime,
                 entry: entry
               )

      start(ctx, :retry_refused_request, %{}, entry: entry)
      assert_receive {:sturdy, _, _id, {:returned, ^value}}
      refute_received {:dispatched, _call}
    end

    test "a call from a process parallel_map didn't start raises", ctx do
      start(ctx, :call_from_spawned)
      assert_receive {:sturdy, _, _id, {:failed, {:raised, message}}}
      assert message =~ "start this process with parallel_map"
    end
  end

  describe "signals" do
    test "a signal retried after an ambiguous append resolves only one wait", ctx do
      {Memory, memory} = ctx.store
      store = {UnconfirmedWriteStore, {memory, "signal", 1}}

      assert {:error, :timeout} =
               Sturdy.signal(store, ctx.id, "approval", "first", id: "request-1")

      assert :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first", id: "request-1")
      assert :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "second", id: "request-2")

      start(ctx, :wait, %{timeout: :infinity})
      assert_receive {:sturdy, _, _id, {:returned, ["first", "second"]}}
    end

    test "a worker waiting indefinitely reads committed signals without a notification", ctx do
      worker = start(ctx, :wait, %{timeout: :infinity})
      assert eventually(fn -> type_recorded?(ctx, "call") end)
      :sys.get_state(worker)

      append(ctx, [
        %{"type" => "signal", "topic" => "approval", "value" => "first"},
        %{"type" => "signal", "topic" => "approval", "value" => "second"}
      ])

      assert_receive {:sturdy, _, _id, {:returned, ["first", "second"]}}, 5_000
    end

    test "a wait with a deadline beyond the VM timer range can receive a signal", ctx do
      start(ctx, :wait, %{timeout: 10_000_000_000_000})
      assert eventually(fn -> type_recorded?(ctx, "call") end)

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first")
      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "second")
      assert_receive {:sturdy, _, _id, {:returned, ["first", "second"]}}
    end

    test "a signal sent before the program waits is kept for it", ctx do
      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", %{"approve" => true})
      start(ctx, :wait, %{timeout: 50})
      assert_receive {:sturdy, _, _id, {:returned, [%{"approve" => true}, "timeout"]}}
    end

    test "a signal sent to a running worker reaches its wait", ctx do
      start(ctx, :wait, %{timeout: 5_000})
      assert_receive_program()
      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first")
      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "second")
      assert_receive {:sturdy, _, _id, {:returned, ["first", "second"]}}
    end

    test "a signal sent after the deadline, while no worker ran, wins over the timeout", ctx do
      worker = start(ctx, :wait, %{timeout: 50})
      assert_receive_program()
      kill(worker)

      Process.sleep(100)
      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "late")

      start(ctx, :wait, %{timeout: 50})
      assert_receive {:sturdy, _, _id, {:returned, ["late", "timeout"]}}
    end

    test "a signal sent after a wait's timeout record goes to the next wait", ctx do
      worker = start(ctx, :wait_after_timeout)
      assert_receive {:sturdy, ^worker, _, {:waiting, [%{position: 1}]}}

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "for the second")
      assert_receive {:sturdy, ^worker, _, {:returned, ["timeout", "for the second"]}}
    end

    test "a worker that stopped after the deciding record and before the result keeps the decision",
         ctx do
      wait = wait_key(0)
      at = System.system_time(:millisecond)

      append(ctx, [
        %{
          "type" => "call",
          "segment" => 1,
          "key" => wait,
          "name" => "sturdy.next_signal",
          "args" => %{"topic" => "approval"},
          "branch" => [],
          "position" => 0,
          "deps" => [],
          "at" => at,
          "timeout" => 50,
          "exclusive" => nil
        },
        %{"type" => "signal", "topic" => "approval", "value" => "won"},
        %{"type" => "timeout", "segment" => 1, "key" => wait}
      ])

      start(ctx, :wait, %{timeout: 50})
      assert_receive {:sturdy, _, _id, {:returned, ["won", "timeout"]}}
    end

    test "a timeout recorded first leaves the signal for the next wait", ctx do
      wait = wait_key(0)
      at = System.system_time(:millisecond)

      append(ctx, [
        %{
          "type" => "call",
          "segment" => 1,
          "key" => wait,
          "name" => "sturdy.next_signal",
          "args" => %{"topic" => "approval"},
          "branch" => [],
          "position" => 0,
          "deps" => [],
          "at" => at,
          "timeout" => 50,
          "exclusive" => nil
        },
        %{"type" => "timeout", "segment" => 1, "key" => wait},
        %{"type" => "signal", "topic" => "approval", "value" => "kept"}
      ])

      start(ctx, :wait, %{timeout: 50})
      assert_receive {:sturdy, _, _id, {:returned, ["timeout", "kept"]}}
    end
  end

  describe "the input" do
    test "is recorded in normalized form, and a resumed worker starts with it", ctx do
      worker = start(ctx, :return_on_message, %{round: 1})
      assert_receive_program()
      kill(worker)

      assert {:ok, [%{"type" => "start", "format" => 1, "input" => input}], _cursor} =
               Sturdy.Store.load(ctx.store, ctx.id, nil)

      assert %{"round" => 1, "test" => _test} = input
      assert {:ok, %{input: ^input}} = Sturdy.journal(ctx.store, ctx.id)

      {:ok, _worker} = Sturdy.Worker.start_link(resume_options(ctx, {__MODULE__, :input_back}))
      assert_receive {:sturdy, _, _id, {:returned, %{"round" => 1}}}
    end

    test "outside the journal payload format raises before a run or preview starts", ctx do
      options = resume_options(ctx, {__MODULE__, :input_back}) ++ [input: %{"to" => self()}]

      assert_raise ArgumentError, ~r/invalid :input/, fn -> Sturdy.Worker.start_link(options) end
      assert_raise ArgumentError, ~r/invalid :input/, fn -> Sturdy.preview(options) end
    end
  end

  def input_back(input), do: Map.delete(input, "test")

  defp resume_options(ctx, entry) do
    [
      run_id: ctx.id,
      store: ctx.store,
      entry: entry,
      program_version: "v1",
      handler: {Sturdy.TestHandler, self()}
    ]
  end

  test "signals no wait took remain buffered after the program returns", ctx do
    :ok = Sturdy.signal(ctx.store, ctx.id, "elsewhere", "never waited for")
    start(ctx, :clock, %{}, entry: {__MODULE__, :clock})
    assert_receive {:sturdy, _, _id, {:returned, _value}}
    assert {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
    assert [%Sturdy.Signal{index: 0, topic: "elsewhere"}] = Sturdy.Journal.signals(journal)
  end

  describe "a wait suspended by an edit" do
    test "resumed overdue, gets a signal appended before its timeout, once", ctx do
      wait = wait_key(0)

      # The worker stopped right after appending the resumed wait, which was
      # already past its deadline, and a signal came before it recovered.
      append(ctx, [
        %{
          "type" => "call",
          "segment" => 1,
          "key" => wait,
          "name" => "sturdy.next_signal",
          "args" => %{"topic" => "approval"},
          "branch" => [],
          "position" => 0,
          "deps" => [],
          "at" => System.system_time(:millisecond) - 1_000,
          "timeout" => 50,
          "exclusive" => nil
        }
      ])

      {:ok, [_wait], cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
      :ok = Sturdy.Store.commit_edit(ctx.store, ctx.id, cursor, "v2")

      append(ctx, [
        %{"type" => "wait_resumed", "segment" => 1, "key" => wait},
        %{"type" => "signal", "topic" => "approval", "value" => "once"}
      ])

      start(ctx, :wait, %{timeout: 50}, program_version: "v2")
      assert_receive {:sturdy, _, _id, {:returned, ["once", "timeout"]}}
    end

    test "is resumed when the edited program reaches it, and then takes a signal", ctx do
      wait = wait_key(0)

      append(ctx, [
        %{
          "type" => "call",
          "segment" => 1,
          "key" => wait,
          "name" => "sturdy.next_signal",
          "args" => %{"topic" => "approval"},
          "branch" => [],
          "position" => 0,
          "deps" => [],
          "at" => System.system_time(:millisecond),
          "timeout" => 5_000,
          "exclusive" => nil
        }
      ])

      {:ok, [_wait], cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
      :ok = Sturdy.Store.commit_edit(ctx.store, ctx.id, cursor, "v2")

      append(ctx, [
        %{"type" => "signal", "topic" => "approval", "value" => "after the edit"}
      ])

      start(ctx, :wait, %{timeout: 50}, program_version: "v2")
      assert_receive {:sturdy, _, _id, {:returned, ["after the edit", "timeout"]}}
      assert type_recorded?(ctx, "wait_resumed")
    end
  end

  describe "answers from outside" do
    test "a decided call releases its timer and activation while the worker runs", ctx do
      worker = start(ctx, :wait, %{timeout: 30_000})
      assert_receive_program()
      first = wait_key(0)
      second = wait_key(1)
      assert eventually(fn -> Map.has_key?(:sys.get_state(worker).active, first) end)

      assert %{active: %{^first => timer}} = :sys.get_state(worker)
      assert Process.read_timer(timer)

      send(worker, {:timeout, make_ref(), {:sturdy_deadline, first, :timeout}})

      assert %{active: %{^first => ^timer}} = :sys.get_state(worker)

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first answer")

      assert eventually(fn -> Map.has_key?(:sys.get_state(worker).active, second) end)
      assert %{active: active} = :sys.get_state(worker)
      refute Map.has_key?(active, first)
      assert Process.read_timer(timer) == false

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "second answer")
      assert_receive {:sturdy, _, _id, {:returned, ["first answer", "second answer"]}}
    end

    test "answer the call they name, and a timeout recorded first wins over them", ctx do
      start(ctx, :ask_twice, %{timeout: 50})
      assert_receive_program()
      assert eventually(fn -> type_recorded?(ctx, "timeout") end)
      assert eventually(fn -> match?([_, _], ask_keys(ctx)) end)

      [first, second] = ask_keys(ctx)
      :ok = Sturdy.complete(recorded_call(ctx, first), {:ok, "too late"})
      :ok = Sturdy.complete(recorded_call(ctx, second), {:ok, "in time"})

      assert_receive {:sturdy, _, _id, {:returned, ["timeout", "in time"]}}
    end
  end

  describe "an outcome returned by dispatch/2" do
    test "is recorded as the call's outcome, including an error", ctx do
      for {agent, returned} <- [{"accept", "accept"}, {"reject", ["error", "rejected"]}] do
        start_one_call(%{ctx | id: "#{ctx.id}-#{agent}"}, agent)
        assert_receive {:sturdy, _, _id, {:returned, ^returned}}
      end
    end

    test "records the dependency IDs it carries", ctx do
      start_one_call(ctx, "deps")
      assert_receive {:sturdy, _, _id, {:returned, ["error", "B"]}}
      {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
      [call] = Sturdy.Journal.calls(journal)
      assert Sturdy.Journal.outcome(journal, call.key) == {{:error, "B"}, ["turn-b"]}
    end

    test "wins over a timeout that is queued but not yet recorded", ctx do
      start_one_call(ctx, "after deadline", timeout: 0)
      assert_receive {:sturdy, _, _id, {:returned, "after deadline"}}
      refute type_recorded?(ctx, "timeout")
    end

    test "loses to a timeout recorded before it", ctx do
      start_one_call(ctx, "late", timeout: 60_000)
      assert_receive {:sturdy, _, _id, {:returned, "timeout"}}
      assert type_recorded?(ctx, "result")
    end

    test "must be an outcome or :pending with a JSON payload", ctx do
      for {agent, message} <- [
            {"no outcome", ~r/must return \{:ok, value\}, \{:error, reason\}/},
            {"bad payload", ~r/returned an invalid payload .*unsupported JSON value/},
            {"bad deps", ~r/dependencies must be a list of strings/}
          ] do
        start_one_call(%{ctx | id: "#{ctx.id}-#{agent}"}, agent)
        assert_receive {:sturdy, _, _id, {:failed, {:handler, :dispatch, diagnostic}}}
        assert diagnostic =~ message
      end
    end
  end

  def one_call(%{"agent" => agent} = input) do
    opts = [timeout: Programs.timeout(Map.put_new(input, "timeout", "infinity"))]

    case Sturdy.Program.call("prompt", %{"agent" => agent}, opts) do
      {:ok, value} -> value
      {:error, reason} -> ["error", reason]
      :timeout -> "timeout"
    end
  end

  defp start_one_call(ctx, agent, opts \\ []) do
    input = Map.new([{:agent, agent} | opts])
    start(ctx, :one_call, input, entry: {__MODULE__, :one_call}, handler: {ReturningHandler, nil})
  end

  describe "call indexes" do
    test "are set on calls a handler receives and on calls in a waiting event", ctx do
      id = ctx.id
      start(ctx, :writers_and_judge)

      dispatched =
        for _ <- 1..3 do
          assert_receive {:dispatched, call}
          call
        end

      assert_receive {:sturdy, _, ^id, {:waiting, waiting}}

      {:ok, journal} = Sturdy.journal(ctx.store, id)
      indexes = Map.new(Sturdy.Journal.calls(journal), &{&1.key, &1.index})

      for call <- dispatched ++ waiting do
        assert is_integer(call.index)
        assert {call.index, call.outcome_index} == {indexes[call.key], nil}
      end
    end

    test "place each parallel_map between the parent calls before and after it", ctx do
      start(ctx, :nested_fan_outs, %{}, handler: {EchoHandler, nil})
      assert_receive {:sturdy, _, _id, {:returned, "after"}}

      {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
      calls = Sturdy.Journal.calls(journal)
      index = Map.new(calls, &{&1.args["agent"], &1.index})

      under = fn parent ->
        for call <- calls,
            length(call.branch) > length(parent),
            Enum.take(call.branch, length(parent)) == parent,
            do: call.index
      end

      for {parent, before, later} <- [
            {[], "before", "after"},
            {[[0, 0]], "before-0", "after-0"},
            {[[0, 1]], "before-1", "after-1"}
          ] do
        assert index[before] < Enum.min(under.(parent))
        assert index[later] > Enum.max(under.(parent))
      end
    end
  end

  describe "options" do
    test "a handler that completes inside dispatch/2 causes no waiting event", ctx do
      for handler <- [EchoHandler, CompletingHandler] do
        ctx = %{ctx | id: "#{ctx.id}-#{inspect(handler)}"}
        start(ctx, :chain, %{}, handler: {handler, nil})
        assert_receive {:sturdy, _, _id, {:returned, ["a", "b"]}}
        refute_received {:sturdy, _, _id, {:waiting, _calls}}
      end
    end

    test "a call from a waiting event can be completed", ctx do
      start(ctx, :chain)
      assert_dispatched("a")
      assert_receive {:sturdy, _, _id, {:waiting, [call]}}
      assert call.store == ctx.store

      :ok = Sturdy.complete(call, {:ok, "A"})
      answer(assert_dispatched("b"), "B")
      assert_receive {:sturdy, _, _id, {:returned, ["A", "B"]}}
    end

    test "calls passed to prepare/2 and calls in a preview are read-only", ctx do
      start(ctx, :chain, %{}, handler: {CapturingPreparation, self()})
      assert_receive {:prepared, prepared}

      {:ok, preview} =
        Sturdy.preview(
          run_id: "#{ctx.id}-preview",
          store: ctx.store,
          entry: {Programs, :chain},
          input: %{test: Sturdy.TestProcess.name()},
          program_version: "v1"
        )

      assert [previewed] = Sturdy.Preview.current(preview).new_calls

      assert_receive {:sturdy, _, _, {:waiting, [_]}}
      {:ok, %{segments: [segment]}} = Sturdy.preview(resume_options(ctx, {Programs, :chain}))
      [recorded] = Sturdy.Journal.pending(segment.recorded)

      for call <- [prepared, previewed, recorded] do
        assert call.store == nil

        assert_raise ArgumentError, ~r/needs a recorded call/, fn ->
          Sturdy.complete(call, {:ok, "A"})
        end

        assert_raise ArgumentError, ~r/needs a recorded call/, fn ->
          Sturdy.put_data(call, %{"job" => "job-1"})
        end
      end
    end

    test "a signal value must be JSON-compatible", ctx do
      assert_raise ArgumentError, ~r/invalid signal value/, fn ->
        Sturdy.signal(ctx.store, ctx.id, "approval", {:a, 1})
      end
    end

    test "a handler without prepare/2 records empty data", ctx do
      start(ctx, :chain, %{}, handler: {EchoHandler, nil})
      assert_receive {:sturdy, _, _id, {:returned, ["a", "b"]}}
      assert {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
      assert Enum.all?(Sturdy.Journal.calls(journal), &(&1.data == %{}))
    end

    test "a returned run reports its value to a worker with any version", ctx do
      worker = start(ctx, :chain, %{}, handler: {EchoHandler, nil})
      monitor = Process.monitor(worker)

      assert_receive {:sturdy, ^worker, _id, {:returned, ["a", "b"]}}

      assert_receive {:DOWN, ^monitor, :process, ^worker, reason}
                     when reason in [:normal, :noproc]

      replacement = start(ctx, :chain, %{}, program_version: "v9")
      assert_receive {:sturdy, ^replacement, _id, {:returned, ["a", "b"]}}
      refute_received {:sturdy, ^replacement, _id, {:failed, _reason}}
    end

    test "the worker rejects unknown options and invalid versions", ctx do
      options = [run_id: ctx.id, store: ctx.store, entry: {Programs, :chain}]

      for key <- [:handlr, :store] do
        error =
          assert_raise ArgumentError, fn ->
            Sturdy.Worker.start_link([{key, "config-sentinel"} | options])
          end

        assert error.message =~ inspect([key])
        refute error.message =~ "config-sentinel"
      end

      assert_raise ArgumentError, ~r/:program_version must be a nonempty string/, fn ->
        Sturdy.Worker.start_link([program_version: ""] ++ options)
      end

      assert_raise ArgumentError, ~r/the :entry option is required/, fn ->
        Sturdy.Worker.start_link(run_id: ctx.id, store: ctx.store)
      end
    end

    test "malformed options fail before a worker can claim or write the run", ctx do
      options = resume_options(ctx, {Programs, :chain})
      {Memory, memory} = ctx.store
      {:ok, epoch} = Memory.claim(memory, ctx.id, 0)

      for {key, value} <- [
            owner: nil,
            store: :invalid,
            entry: :invalid,
            entry: {"Elixir.Guest", :run},
            handler: :invalid,
            runtime: :invalid,
            runtime: {Sturdy.Runtime.Process, :invalid}
          ] do
        invalid = Keyword.put(options, key, value)
        assert_raise ArgumentError, fn -> Sturdy.Worker.start_link(invalid) end
        assert_raise ArgumentError, fn -> Sturdy.preview(invalid) end
      end

      assert {:ok, [], 0} = Memory.load(memory, ctx.id, nil)
      assert {:ok, ^epoch} = Memory.append(memory, ctx.id, [], epoch)
    end

    test "the runtime defaults to Sturdy.Runtime.Process", ctx do
      {:ok, _worker} =
        Sturdy.Worker.start_link(
          run_id: ctx.id,
          store: ctx.store,
          entry: {__MODULE__, :clock},
          program_version: "v1"
        )

      assert_receive {:sturdy, _, _id, {:returned, reading}}
      assert is_integer(reading)
    end

    test "a child spec requires an owner and keeps store config out of its ID", ctx do
      config = "store-config-sentinel"

      options = [
        run_id: ctx.id,
        store: {Memory, config},
        entry: {Programs, :chain},
        program_version: "v1"
      ]

      assert_raise ArgumentError, ~r/needs an :owner option/, fn ->
        Sturdy.Worker.child_spec(options)
      end

      options = Keyword.put(options, :owner, self())
      assert %{restart: :temporary, id: id} = Sturdy.Worker.child_spec(options)

      refute inspect(id) =~ config
      assert Sturdy.Worker.child_spec(Keyword.put(options, :program_version, "v2")).id == id
    end

    test "one supervisor can start the same run ID in separate stores", ctx do
      {:ok, other_store} = Memory.start_link()
      run_id = ctx.id

      options = [
        run_id: run_id,
        store: ctx.store,
        entry: {Programs, :wait},
        input: %{test: Sturdy.TestProcess.name(), timeout: "infinity"},
        program_version: "v1",
        owner: self()
      ]

      first = start_supervised!({Sturdy.Worker, options})

      second =
        start_supervised!({Sturdy.Worker, Keyword.put(options, :store, {Memory, other_store})})

      assert_receive {:sturdy, ^first, ^run_id, {:waiting, [_]}}
      assert_receive {:sturdy, ^second, ^run_id, {:waiting, [_]}}
    end

    test "handlers and hosts see the run ID on each call", ctx do
      start(ctx, :chain)
      call = assert_dispatched()
      assert call.run_id == ctx.id
      assert call.store == ctx.store

      assert_receive {:sturdy, _, _id, {:waiting, [waiting]}}
      assert %{run_id: run_id, store: store} = waiting
      assert {run_id, store} == {ctx.id, ctx.store}
    end

    test "a program cannot call a reserved name", ctx do
      start(ctx, :reserved_call, %{}, entry: {__MODULE__, :reserved_call})
      assert_receive {:sturdy, _, _id, {:failed, {:raised, message}}}
      assert message =~ ~s(call names beginning with "sturdy." are reserved)
    end

    test "a call from a run without a handler fails as no_handler", ctx do
      start(ctx, :chain, %{}, handler: nil)
      assert_receive {:sturdy, _, _id, {:failed, {:no_handler, "prompt"}}}
    end

    test "a completion or data cannot answer a wait", ctx do
      start(ctx, :wait, %{timeout: :infinity})
      assert_receive {:sturdy, _, _id, {:waiting, [wait]}}

      assert_raise ArgumentError, ~r/Use Sturdy.signal/, fn ->
        Sturdy.complete(wait, {:error, "rejected"})
      end

      assert_raise ArgumentError, ~r/Use Sturdy.signal/, fn ->
        Sturdy.put_data(wait, %{"job" => "job-1"})
      end

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first")
      assert_receive {:sturdy, _, _id, {:waiting, _calls}}
    end

    test "a guest call rejects an unknown option", ctx do
      start(ctx, :bad_call_option, %{}, entry: {__MODULE__, :bad_call_option})
      assert_receive {:sturdy, _, _id, {:failed, {:raised, message}}}
      assert message =~ "unknown keys [:timout]"
    end
  end

  describe "waiting" do
    test "the owner hears once the program's wait is in the journal", ctx do
      start(ctx, :wait, %{timeout: :infinity})
      assert_receive {:sturdy, _, _id, {:waiting, [wait]}}
      assert %Sturdy.Call{kind: :next_signal, args: %{"topic" => "approval"}} = wait
      assert wait.key == wait_key(0)
      assert {:ok, records, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
      assert Enum.any?(records, &(&1["type"] == "call" and &1["key"] == wait.key))
      refute_received {:sturdy, _, _id, {:waiting, _calls}}
    end

    test "the owner hears again each time the program waits again", ctx do
      start(ctx, :wait, %{timeout: :infinity})
      assert_receive {:sturdy, _, _id, {:waiting, _calls}}

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first")
      assert_receive {:sturdy, _, _id, {:waiting, [%{key: key}]}}
      assert key == wait_key(1)

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "second")
      assert_receive {:sturdy, _, _id, {:returned, ["first", "second"]}}
      refute_received {:sturdy, _, _id, {:waiting, _calls}}
    end

    test "a program waits only once every parallel branch is waiting", ctx do
      worker = start(ctx, :branch_gate, %{}, entry: {__MODULE__, :branch_gate})
      assert_receive {:gate, gate}
      assert eventually(fn -> type_recorded?(ctx, "call") end)
      :sys.get_state(worker)
      refute_received {:sturdy, _, _id, {:waiting, _calls}}

      send(gate, :open)
      assert_receive {:sturdy, _, _id, {:waiting, [wait]}}
      assert %{kind: :next_signal, branch: [[0, 0]]} = wait

      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "approved")
      assert_receive {:sturdy, _, _id, {:returned, ["approved", "open"]}}
    end

    test "a new worker reports the wait again when it replays to it", ctx do
      worker = start(ctx, :wait, %{timeout: :infinity})
      assert_receive {:sturdy, _, _id, {:waiting, _calls}}

      kill(worker)
      start(ctx, :wait, %{timeout: :infinity})
      assert_receive {:sturdy, _, _id, {:waiting, _calls}}
    end

    test "parallel branches report every call they wait on, in branch order", ctx do
      start(ctx, :writers_and_judge)
      for _writer <- 1..3, do: assert_dispatched()
      assert_receive {:sturdy, _, _id, {:waiting, calls}}
      assert Enum.map(calls, & &1.branch) == [[[0, 0]], [[0, 1]], [[0, 2]]]
      assert Enum.map(calls, & &1.args["agent"]) == ["writer-a", "writer-b", "writer-c"]
    end

    test "a wait a buffered signal resolves is not reported", ctx do
      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "first")
      :ok = Sturdy.signal(ctx.store, ctx.id, "approval", "second")
      start(ctx, :wait, %{timeout: :infinity})
      assert_receive {:sturdy, _, _id, {:returned, ["first", "second"]}}
      refute_received {:sturdy, _, _id, {:waiting, _calls}}
    end
  end

  describe "sleep" do
    test "keeps its original deadline when the program runs again", ctx do
      worker = start(ctx, :sleeper, %{ms: 1_000})
      program = assert_receive_program()
      assert_receive {:sturdy, ^worker, _, {:waiting, [%{kind: :sleep, key: key, at: at} = call]}}
      assert Sturdy.Call.deadline(call) == at + 1_000
      assert %{active: %{^key => timer}} = :sys.get_state(worker)
      assert is_reference(timer)

      Process.exit(program, :kill)
      assert_receive {:sturdy, ^worker, _, {:waiting, [^call]}}
      assert %{active: %{^key => ^timer}} = :sys.get_state(worker)

      assert_receive {:sturdy, ^worker, _, {:returned, "done"}}, 3_000
      assert System.system_time(:millisecond) >= Sturdy.Call.deadline(call)
    end
  end

  def retry_refused_request(_input) do
    Sturdy.Program.parallel_map([0, 1], fn
      0 ->
        {:ok, value} = Sturdy.Program.call("reserve", %{}, exclusive: "shared")
        value

      1 ->
        try do
          Sturdy.Program.call("prompt", %{}, exclusive: "shared")
          raise "expected the exclusive request to be refused"
        rescue
          ArgumentError ->
            {:ok, "ready"} = Sturdy.Program.call("dependency", %{})
            {:ok, value} = Sturdy.Program.call("prompt", %{})
            value
        end
    end)
  end

  defp start(ctx, program, input \\ %{}, extra \\ []) do
    options =
      Keyword.merge(
        [
          run_id: ctx.id,
          store: ctx.store,
          runtime: {Sturdy.Runtime.Process, []},
          handler: {Sturdy.TestHandler, self()},
          owner: self(),
          entry: {Programs, program},
          program_version: "v1",
          input: Map.put(input, :test, Sturdy.TestProcess.name())
        ],
        extra
      )

    pid = start_supervised!({Sturdy.Worker, options}, id: make_ref())
    pid
  end

  defp wait_key(n) do
    Records.key("sturdy.next_signal", %{"topic" => "approval"}, n: n)
  end

  defp append(ctx, records), do: {:ok, nil} = Sturdy.Store.append(ctx.store, ctx.id, records, nil)

  defp recorded_call(ctx, key) do
    {:ok, journal} = Sturdy.journal(ctx.store, ctx.id)
    Sturdy.Journal.call(journal, key)
  end

  defp ask_keys(ctx) do
    {:ok, records, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
    for %{"type" => "call", "segment" => 1, "name" => "ask"} = call <- records, do: call["key"]
  end

  defp type_recorded?(ctx, type) do
    {:ok, records, _cursor} = Sturdy.Store.load(ctx.store, ctx.id, nil)
    Enum.any?(records, &(&1["type"] == type))
  end

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> eventually_after_sleep(fun, tries)
    end
  end

  defp eventually_after_sleep(fun, tries) do
    Process.sleep(10)
    eventually(fun, tries - 1)
  end

  defp kill(worker) do
    ref = Process.monitor(worker)
    Process.exit(worker, :kill)
    assert_receive {:DOWN, ^ref, :process, ^worker, :killed}
  end

  defp assert_receive_program do
    assert_receive {:program, pid}
    pid
  end

  defp assert_dispatched(agent \\ nil) do
    assert_receive {:dispatched, call}
    if agent, do: assert(call.args["agent"] == agent)
    call
  end

  defp answer(call, value), do: Sturdy.complete(call, {:ok, value}, deps: [call.data["turn"]])
end
