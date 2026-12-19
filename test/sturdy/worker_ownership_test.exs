defmodule Sturdy.WorkerOwnershipTest do
  use ExUnit.Case, async: true

  alias Sturdy.Programs
  alias Sturdy.Store.Memory

  defmodule FailedClaimStore do
    def load(_reason, _run, _cursor), do: {:ok, [], 0}

    def claim({owner, reason}, _run, _generation) do
      send(owner, {:claim_attempt, reason})
      {:error, reason}
    end
  end

  defmodule SharedStore do
    def load({memory, _before_claim}, run, cursor), do: Memory.load(memory, run, cursor)

    def append({memory, _before_claim}, run, records, epoch),
      do: Memory.append(memory, run, records, epoch)

    def claim({memory, before_claim}, run, generation) do
      before_claim.()
      Memory.claim(memory, run, generation)
    end
  end

  defmodule NilClaimStore do
    def load(_config, _run, _cursor), do: {:ok, [], 0}
    def claim(_config, _run, _generation), do: {:ok, nil}
  end

  setup do
    {:ok, agent} = Memory.start_link()
    %{store: {Memory, agent}, id: "run-#{System.unique_integer([:positive])}"}
  end

  describe "committed program versions" do
    test "a saved return needs no claim, even after a stale selection", ctx do
      {Memory, memory} = ctx.store
      owner = self()
      records = [Sturdy.Journal.Record.start("v1", nil), Sturdy.Journal.Record.returned(42)]

      before_claim = fn ->
        send(owner, :claim_attempt)
        {:ok, nil} = Memory.append(memory, ctx.id, records, nil)
      end

      store = {SharedStore, {memory, before_claim}}
      first = start(ctx, :chain, %{}, store: store)
      assert_receive {:sturdy, ^first, _, {:returned, 42}}
      assert_received :claim_attempt
      refute_received :claim_attempt

      ref = Process.monitor(first)
      assert_receive {:DOWN, ^ref, :process, ^first, _reason}
      second = start(ctx, :chain, %{}, store: store, program_version: "v2")
      assert_receive {:sturdy, ^second, _, {:returned, 42}}
      refute_received :claim_attempt
    end

    test "the first worker records its version and later workers must match it", ctx do
      id = ctx.id
      worker = start(ctx, :return_on_message, %{}, program_version: "v1")
      assert eventually(fn -> type_recorded?(ctx, "start") end)
      :ok = GenServer.stop(worker)
      assert {:ok, %{program_version: "v1"}} = Sturdy.journal(ctx.store, id)

      start(ctx, :return_on_message, %{}, program_version: "v2")
      assert_receive {:sturdy, _, ^id, {:failed, {:program_version_mismatch, "v2", "v1"}}}
    end

    test "a delayed starter must use the latest committed version", ctx do
      id = ctx.id
      assert {:ok, [], cursor} = Sturdy.Store.load(ctx.store, id, nil)
      assert :ok = Sturdy.Store.commit_edit(ctx.store, id, cursor, "v2")
      assert {:ok, [_edit], cursor} = Sturdy.Store.load(ctx.store, id, nil)
      assert :ok = Sturdy.Store.commit_edit(ctx.store, id, cursor, "v3")

      start(ctx, :return_on_message, %{},
        entry: {Programs, :return_on_message},
        program_version: "v3"
      )

      program = assert_receive_program()
      {Memory, memory} = ctx.store

      for version <- ["v2", "v1"] do
        worker =
          start(ctx, :return_on_message, %{},
            store: {SharedStore, {memory, fn -> :ok end}},
            entry: {Programs, :return_on_message},
            program_version: version
          )

        monitor = Process.monitor(worker)
        assert_receive {:sturdy, _, ^id, {:failed, {:program_version_mismatch, ^version, "v3"}}}
        assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}
        refute_received {:program, _pid}
      end

      send(program, {:return, "v3"})
      assert_receive {:sturdy, _, ^id, {:returned, "v3"}}
    end

    test "a different input fails a second worker without fencing the running one", ctx do
      id = ctx.id
      start(ctx, :return_on_message, %{round: 1})
      program = assert_receive_program()
      {Memory, memory} = ctx.store

      options = [
        run_id: id,
        store: {SharedStore, {memory, fn -> :ok end}},
        entry: {Programs, :return_on_message},
        program_version: "v1",
        input: %{"round" => 2}
      ]

      {:ok, worker} = Sturdy.Worker.start_link(options)
      monitor = Process.monitor(worker)

      assert_receive {:sturdy, ^worker, ^id,
                      {:failed, {:input_mismatch, %{"round" => 2}, %{"round" => 1}}}}

      assert_receive {:DOWN, ^monitor, :process, ^worker, _reason}

      assert {:error, {:input_mismatch, %{"round" => 2}, %{"round" => 1}}} =
               Sturdy.preview(Keyword.put(options, :program_version, "v2"))

      send(program, {:return, "still running"})
      assert_receive {:sturdy, _, ^id, {:returned, "still running"}}
    end

    test "a worker that read the run before another recorded its input can't fence it", ctx do
      id = ctx.id
      test = self()
      {Memory, memory} = ctx.store

      pause = fn ->
        send(test, {:claiming, self()})
        receive do: (:go -> :ok)
      end

      {:ok, late} =
        Sturdy.Worker.start_link(
          run_id: id,
          store: {SharedStore, {memory, pause}},
          entry: {Programs, :return_on_message},
          program_version: "v1",
          input: %{"round" => 2}
        )

      assert_receive {:claiming, ^late}
      start(ctx, :return_on_message, %{round: 1})
      program = assert_receive_program()

      send(late, :go)

      assert_receive {:sturdy, ^late, ^id,
                      {:failed, {:input_mismatch, %{"round" => 2}, %{"round" => 1}}}}

      send(program, {:return, "still running"})
      assert_receive {:sturdy, _, ^id, {:returned, "still running"}}
    end

    test "an edit between validation and claim leaves the replacement worker's claim intact",
         ctx do
      id = ctx.id
      assert {:ok, [], cursor} = Sturdy.Store.load(ctx.store, id, nil)
      assert :ok = Sturdy.Store.commit_edit(ctx.store, id, cursor, "v2")
      assert {:ok, [_edit], cursor} = Sturdy.Store.load(ctx.store, id, nil)

      {Memory, memory} = ctx.store
      owner = self()

      before_claim = fn ->
        send(owner, {:claiming, self()})

        receive do
          :claim -> :ok
        end
      end

      stale =
        start(ctx, :return_on_message, %{},
          store: {SharedStore, {memory, before_claim}},
          entry: {Programs, :return_on_message},
          program_version: "v2"
        )

      assert_receive {:claiming, ^stale}
      assert :ok = Sturdy.Store.commit_edit(ctx.store, id, cursor, "v3")

      start(ctx, :return_on_message, %{},
        entry: {Programs, :return_on_message},
        program_version: "v3"
      )

      program = assert_receive_program()
      send(stale, :claim)
      assert_receive {:sturdy, _, ^id, {:failed, {:program_version_mismatch, "v2", "v3"}}}
      refute_received {:program, _pid}

      send(program, {:return, "v3"})
      assert_receive {:sturdy, _, ^id, {:returned, "v3"}}
    end

    test "committing an edit fences a worker that claimed at the preview cursor", ctx do
      id = ctx.id
      assert {:ok, [], cursor} = Sturdy.Store.load(ctx.store, id, nil)
      assert :ok = Sturdy.Store.commit_edit(ctx.store, id, cursor, "v2")
      assert {:ok, [_edit], _cursor} = Sturdy.Store.load(ctx.store, id, nil)

      start(ctx, :return_on_message, %{},
        entry: {Programs, :return_on_message},
        program_version: "v2"
      )

      program = assert_receive_program()
      assert {:ok, [_edit, %{"type" => "start"}], cursor} = Sturdy.Store.load(ctx.store, id, nil)
      assert :ok = Sturdy.Store.commit_edit(ctx.store, id, cursor, "v3")
      send(program, {:return, "stale return"})

      assert_receive {:sturdy, _, ^id, :fenced}
      assert {:ok, records, _cursor} = Sturdy.Store.load(ctx.store, id, nil)
      assert Enum.map(records, & &1["program_version"]) == ["v2", "v2", "v3"]
    end

    test "an edit and rollback fence a worker even when it reads both together", ctx do
      id = ctx.id
      input = %{test: Sturdy.TestProcess.name(), timeout: "infinity"}
      worker = start(ctx, :wait, input)
      assert_receive {:sturdy, ^worker, ^id, {:waiting, _calls}}
      monitor = Process.monitor(worker)

      options = [run_id: id, store: ctx.store, entry: {Programs, :wait}, input: input]

      :ok = :sys.suspend(worker)

      try do
        for version <- ["v2", "v1"] do
          assert {:ok, preview} = Sturdy.preview([{:program_version, version} | options])
          assert :ok = Sturdy.commit_edit(preview)
        end

        assert :ok = Sturdy.signal(ctx.store, id, "approval", "approved", id: "approval-1")
      after
        :ok = :sys.resume(worker)
      end

      assert_receive {:sturdy, ^worker, ^id, :fenced}
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

      replacement = start(ctx, :wait, input)
      assert_receive {:sturdy, ^replacement, ^id, {:waiting, _calls}}
      assert :ok = Sturdy.signal(ctx.store, id, "approval", "confirmed", id: "approval-2")
      assert_receive {:sturdy, ^replacement, ^id, {:returned, ["approved", "confirmed"]}}
    end
  end

  describe "fencing" do
    test "a nil epoch from a claim fails before runtime startup", ctx do
      start(ctx, :return_on_message, %{}, store: {NilClaimStore, nil})
      assert_receive {:sturdy, _, _id, {:failed, {:claim, :invalid_epoch}}}
      refute_received {:program, _pid}
    end

    test "claim contention and storage failures are reported to the owner", ctx do
      for {reason, event} <- [
            {:claimed_elsewhere, :fenced},
            {:unavailable, {:failed, {:claim, :unavailable}}}
          ] do
        start(ctx, :chain, %{}, store: {FailedClaimStore, {self(), reason}})
        assert_receive {:sturdy, _, _id, ^event}
        assert_received {:claim_attempt, ^reason}
        refute_received {:claim_attempt, ^reason}
        refute_received {:program, _pid}
      end
    end

    test "a signal during startup does not invalidate the program selection", ctx do
      id = ctx.id
      {Memory, memory} = ctx.store
      attempts = :atomics.new(1, [])

      before_claim = fn ->
        if :atomics.add_get(attempts, 1, 1) <= 4 do
          :ok = Sturdy.signal(ctx.store, id, "unrelated", nil)
        end
      end

      start(ctx, :return_on_message, %{},
        store: {SharedStore, {memory, before_claim}},
        entry: {Programs, :return_on_message}
      )

      program = assert_receive_program()
      assert :atomics.get(attempts, 1) == 1
      send(program, {:return, "claimed"})
      assert_receive {:sturdy, _, ^id, {:returned, "claimed"}}
    end

    test "repeated changes to the program selection exhaust claim retries", ctx do
      id = ctx.id
      {Memory, memory} = ctx.store
      attempts = :atomics.new(1, [])
      assert {:ok, [], cursor} = Sturdy.Store.load(ctx.store, id, nil)
      assert :ok = Sturdy.Store.commit_edit(ctx.store, id, cursor, "v2")

      # Each commit re-selects "v2", which advances the selection generation
      # without changing the version. Sturdy.commit_edit/1 refuses such an
      # edit, so this writes through the store callback directly.
      before_claim = fn ->
        if :atomics.add_get(attempts, 1, 1) <= 4 do
          {:ok, _records, cursor} = Memory.load(memory, id, nil)
          edit = %{"type" => "edit", "program_version" => "v2"}
          :ok = Memory.commit_edit(memory, id, cursor, edit)
        end
      end

      start(ctx, :return_on_message, %{},
        store: {SharedStore, {memory, before_claim}},
        program_version: "v2"
      )

      assert_receive {:sturdy, _, ^id, {:failed, {:claim, :stale_selection}}}
      assert :atomics.get(attempts, 1) == 4
      refute_received {:program, _pid}
    end

    test "a worker that has been taken over can no longer append", ctx do
      first = start(ctx, :chain)
      program = assert_receive_program()
      call = assert_dispatched("a")
      ref = Process.monitor(first)
      program_monitor = Process.monitor(program)

      {:ok, _epoch} = Sturdy.Store.claim(ctx.store, ctx.id, 1)
      answer(call, "A")

      assert_receive {:sturdy, _, _id, :fenced}
      assert_receive {:DOWN, ^ref, :process, ^first, :normal}
      assert_receive {:DOWN, ^program_monitor, :process, ^program, :killed}
    end

    test "a parked worker stops its runtime when it reads a newer owner's return", ctx do
      worker = start(ctx, :wait, %{timeout: :infinity})
      program = assert_receive_program()
      assert eventually(fn -> type_recorded?(ctx, "call") end)
      :sys.get_state(worker)
      worker_monitor = Process.monitor(worker)
      program_monitor = Process.monitor(program)

      {:ok, epoch} = Sturdy.Store.claim(ctx.store, ctx.id, 1)
      returned = %{"type" => "returned", "value" => "new owner"}
      assert {:ok, _epoch} = Sturdy.Store.append(ctx.store, ctx.id, [returned], epoch)

      assert_receive {:sturdy, _, _id, {:returned, "new owner"}}, 5_000
      assert_receive {:DOWN, ^worker_monitor, :process, ^worker, :normal}
      assert_receive {:DOWN, ^program_monitor, :process, ^program, :killed}
    end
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

  defp assert_receive_program do
    assert_receive {:program, pid}
    pid
  end

  defp assert_dispatched(agent) do
    assert_receive {:dispatched, %{args: %{"agent" => ^agent}} = call}
    call
  end

  defp answer(call, value), do: Sturdy.complete(call, {:ok, value}, deps: [call.data["turn"]])
end
