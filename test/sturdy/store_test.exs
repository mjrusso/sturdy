defmodule Sturdy.StoreTest do
  use ExUnit.Case, async: true

  alias Sturdy.Store.Memory

  defmodule ParkingStore do
    @behaviour Sturdy.Store

    defdelegate load(pid, run, cursor), to: Memory
    defdelegate append(pid, run, records, epoch), to: Memory

    def claim(pid, run, generation) do
      with {:ok, epoch} <- Memory.claim(pid, run, generation) do
        Memory.append(pid, run, [%{"type" => "claim", "epoch" => epoch}], epoch)
      end
    end

    def park(pid, run, epoch, cursor, [%Sturdy.Call{}] = calls) do
      Agent.get_and_update(pid, fn state ->
        case state[run] do
          %{epoch: ^epoch, count: ^cursor} = current ->
            parked = Map.put(%{current | epoch: epoch + 1}, :parked, calls)
            {:ok, Map.put(state, run, parked)}

          %{epoch: ^epoch} ->
            {{:error, :stale_cursor}, state}

          _ ->
            {{:error, :fenced}, state}
        end
      end)
    end
  end

  test "the contract accepts stores whose claims advance the journal" do
    {:ok, pid} = Memory.start_link()
    Sturdy.StoreContract.check({ParkingStore, pid}, "run")
  end

  test "parking saves the blocking call and stops the worker normally" do
    Process.flag(:trap_exit, true)
    {:ok, pid} = Memory.start_link()

    {:ok, worker} =
      Sturdy.Worker.start_link(
        store: {ParkingStore, pid},
        run_id: "run",
        entry: {__MODULE__, :wait},
        program_version: "v1"
      )

    assert_receive {:sturdy, ^worker, "run", :parked}, 1000
    assert_receive {:EXIT, ^worker, :normal}, 1000
    assert [%{kind: :next_signal, args: %{"topic" => "go"}}] = Agent.get(pid, & &1["run"].parked)
    refute_received {:sturdy, ^worker, "run", {:waiting, _}}
  end

  defmodule RacingStore do
    defdelegate load(pid, run, cursor), to: Memory
    defdelegate claim(pid, run, generation), to: Memory
    defdelegate append(pid, run, records, epoch), to: Memory

    def commit_edit(pid, run, cursor, edit) do
      :ok = Sturdy.signal({Memory, pid}, run, "go", "done")
      Memory.commit_edit(pid, run, cursor, edit)
    end

    def park(pid, run, epoch, cursor, [%{kind: :next_signal}] = calls) do
      signal = %{"type" => "signal", "topic" => run, "value" => "done"}
      {:ok, records, _head} = Memory.load(pid, run, nil)

      unless signal in records do
        {:ok, nil} = Memory.append(pid, run, [signal], nil)
      end

      ParkingStore.park(pid, run, epoch, cursor, calls)
    end
  end

  def wait(_), do: Sturdy.Program.next_signal("go")

  def sleep(_), do: Sturdy.Program.sleep(0)

  test "a signal racing with the store's edit makes the preview stale" do
    {:ok, pid} = Memory.start_link()

    {:ok, preview} =
      Sturdy.preview(
        store: {RacingStore, pid},
        run_id: "run",
        entry: {__MODULE__, :wait},
        program_version: "v2"
      )

    assert {:error, :stale_preview} = Sturdy.commit_edit(preview)
  end

  test "a signal racing with park is consumed without a second wake" do
    {worker, _pid} = start_race(:wait, "go")
    assert_receive {:sturdy, ^worker, "go", {:returned, "done"}}, 1000
  end

  test "an unrelated signal leaves the same wait parked at the new journal head" do
    {worker, pid} = start_race(:wait, "other")
    assert_receive {:sturdy, ^worker, "other", :parked}, 1000
    assert {:ok, journal} = Sturdy.journal({RacingStore, pid}, "other")
    assert [%{topic: "other"}] = Sturdy.Journal.signals(journal)
    assert [%{args: %{"topic" => "go"}}] = Agent.get(pid, & &1["other"].parked)
  end

  test "an already due timer runs before another park" do
    {worker, _pid} = start_race(:sleep, "timer")
    assert_receive {:sturdy, ^worker, "timer", {:returned, _}}, 1000
  end

  defp start_race(entry, run) do
    {:ok, pid} = Memory.start_link()

    {:ok, worker} =
      Sturdy.Worker.start_link(
        store: {RacingStore, pid},
        run_id: run,
        entry: {__MODULE__, entry},
        program_version: "v1",
        owner: self()
      )

    {worker, pid}
  end

  test "completion validates a stored outcome without a live worker" do
    assert {:ok, %{"segment" => 3, "key" => "k", "error" => "lost", "deps" => []}} =
             Sturdy.Store.completion(3, "k", {:error, "lost"})

    assert {:error, :invalid_completion} = Sturdy.Store.completion(3, "k", {:ok, self()})

    for opts <- [[deps: [:turn]], [deps: [<<255>>]], [unknown: []], nil, [{:deps, []} | :bad]] do
      assert {:error, :invalid_completion} = Sturdy.Store.completion(3, "k", {:ok, "A"}, opts)
    end
  end

  test "claims ignore selections after the first return, even across batches" do
    {:ok, memory} = Sturdy.Store.Memory.start_link()
    edit = %{"type" => "edit", "program_version" => "v2"}
    returned = %{"type" => "returned", "value" => nil}
    assert {:ok, nil} = Sturdy.Store.Memory.append(memory, "run", [edit, returned, edit], nil)
    assert {:ok, nil} = Sturdy.Store.Memory.append(memory, "run", [edit], nil)
    assert {:ok, _epoch} = Sturdy.Store.Memory.claim(memory, "run", 1)
  end

  test "the memory store implements the journal contract" do
    {:ok, memory} = Sturdy.Store.Memory.start_link()
    Sturdy.StoreContract.check({Sturdy.Store.Memory, memory}, "run")
  end
end
