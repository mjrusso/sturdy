defmodule Sturdy.StoreContract do
  @moduledoc """
  ExUnit assertions for testing a `Sturdy.Store` adapter.

  The checks cover claims, fencing, appends with and without an epoch,
  read cursors, and the program selection generation. They also cover
  `c:Sturdy.Store.commit_edit/4` and `c:Sturdy.Store.park/5` when implemented.
  """

  import ExUnit.Assertions

  alias Sturdy.Journal
  alias Sturdy.Journal.Record
  alias Sturdy.Store

  @doc """
  Use a fresh run ID with an empty journal. No other process should write
  to the run or claim it during the test. The checks leave records in the store.

  The test process claims the run several times.
  If your store uses [reserved epochs](Sturdy.Store.html#module-reserved-epochs),
  configure it to grant fresh claims for this test.

  Returns `:ok` if the checks pass. A failed assertion raises `ExUnit.AssertionError`.
  """
  @spec check(Store.t(), term()) :: :ok
  def check({adapter, _config} = store, run) do
    assert {:ok, [], start} = Store.load(store, run, nil)
    assert {:ok, first_epoch} = Store.claim(store, run, 0)

    batch = [record(1), record(2)]
    assert {:ok, next_epoch} = Store.append(store, run, batch, first_epoch)
    assert {:ok, records, after_batch} = Store.load(store, run, start)
    assert payloads(records) == batch
    assert {:ok, [], after_empty} = Store.load(store, run, after_batch)

    outside = record(3)
    assert {:ok, nil} = Store.append(store, run, [outside], nil)
    assert {:ok, [^outside], after_outside} = Store.load(store, run, after_empty)

    assert {:ok, second_epoch} = Store.claim(store, run, 0)
    assert {:error, :fenced} = Store.append(store, run, [record("stale")], next_epoch)
    assert {:ok, second_next} = Store.append(store, run, [record(4)], second_epoch)
    assert {:ok, last_epoch} = Store.append(store, run, [record(5)], second_next)
    assert {:ok, tail, cursor} = Store.load(store, run, after_outside)
    assert payloads(tail) == [record(4), record(5)]
    assert {:ok, [], _cursor} = Store.load(store, run, cursor)

    assert {:ok, all, _cursor} = Store.load(store, run, nil)
    assert payloads(all) == Enum.map(1..5, &record/1)

    assert {:ok, epoch} = Store.append(store, run, [Record.start("v1", nil)], last_epoch)
    assert {:ok, continued_epoch} = Store.append(store, run, [Record.continued(2, nil)], epoch)
    next_version = Record.next_version(2, 2, "v3", "selection", nil)
    assert {:ok, nil} = Store.append(store, run, [next_version], nil)

    assert {:error, :stale_selection} = Store.claim(store, run, 1)
    assert {:ok, current_epoch} = Store.claim(store, run, 2)
    assert {:error, :fenced} = Store.append(store, run, [record("stale")], continued_epoch)

    if function_exported?(adapter, :commit_edit, 4) do
      check_edits(store, run, current_epoch, start)
    end

    if function_exported?(adapter, :park, 5) do
      check_park(store, run, continued_epoch)
    end

    :ok
  end

  defp check_park({adapter, config} = store, run, fenced_epoch) do
    assert {:ok, records, stale} = Store.load(store, run, nil)
    assert {:ok, journal} = Journal.fold(Journal.new(run, store), records)
    assert {:ok, epoch} = Store.claim(store, run, journal.selection_generation)

    request = {:call, [], "sturdy.next_signal", %{"topic" => "approval"}, []}
    {:call, plan, _branches} = Sturdy.Replay.plan(journal, Sturdy.Branches.new(), request)
    wait = Record.call(plan.entry, System.system_time(:millisecond))
    assert {:ok, next_epoch} = Store.append(store, run, [wait], epoch)
    assert {:ok, tail, head} = Store.load(store, run, stale)
    assert {:ok, journal} = Journal.fold(journal, tail)
    assert [%Sturdy.Call{}] = calls = Journal.pending(journal)

    assert {:error, :fenced} = adapter.park(config, run, fenced_epoch, head, calls)
    assert {:error, :stale_cursor} = adapter.park(config, run, next_epoch, stale, calls)
    assert :ok = adapter.park(config, run, next_epoch, head, calls)
    assert {:error, :fenced} = Store.append(store, run, [record(9)], next_epoch)
  end

  defp check_edits({adapter, config} = store, run, epoch, stale_cursor) do
    assert {:error, :stale_selection} = Store.claim(store, run, 3)

    edit = Record.edit("v2")
    assert {:error, :stale_preview} = adapter.commit_edit(config, run, stale_cursor, edit)

    assert {:ok, next_epoch} = Store.append(store, run, [record(6)], epoch)

    assert {:ok, _records, cursor} = Store.load(store, run, nil)
    assert :ok = Store.commit_edit(store, run, cursor, "v2")
    assert {:ok, records, _cursor} = Store.load(store, run, cursor)
    assert edit in records
    assert {:error, :fenced} = Store.append(store, run, [record("stale")], next_epoch)
    assert {:ok, nil} = Store.append(store, run, [record(7)], nil)

    assert {:error, :stale_selection} = Store.claim(store, run, 2)
    assert {:ok, edited_epoch} = Store.claim(store, run, 3)
    assert {:ok, _epoch} = Store.append(store, run, [record(8)], edited_epoch)
  end

  defp record(value), do: %{"type" => "contract_probe", "value" => value}

  defp payloads(records), do: Enum.filter(records, &(&1["type"] == "contract_probe"))
end
