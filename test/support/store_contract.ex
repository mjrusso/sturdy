defmodule Sturdy.StoreContract do
  @moduledoc """
  ExUnit assertions for a `Sturdy.Store` adapter. Pass `check/2` a store and
  the ID of a run with an empty journal.
  """

  import ExUnit.Assertions

  alias Sturdy.Store

  def check({adapter, config} = store, run) do
    assert {:ok, [], start} = Store.load(store, run, nil)
    assert {:ok, first_epoch} = adapter.claim(config, run, 0)
    refute is_nil(first_epoch)

    batch = [record(1), record(2)]
    assert {:ok, next_epoch} = adapter.append(config, run, batch, first_epoch)
    refute is_nil(next_epoch)
    assert {:ok, records, after_batch} = Store.load(store, run, start)
    assert payloads(records) == batch
    assert {:ok, [], after_empty} = Store.load(store, run, after_batch)

    assert {:ok, nil} = adapter.append(config, run, [record(3)], nil)
    assert {:ok, [outside], after_outside} = Store.load(store, run, after_empty)
    assert outside == record(3)

    assert {:ok, second_epoch} = adapter.claim(config, run, 0)
    refute is_nil(second_epoch)
    assert {:error, :fenced} = adapter.append(config, run, [record("stale")], next_epoch)
    assert {:ok, second_next} = adapter.append(config, run, [record(4)], second_epoch)
    refute is_nil(second_next)
    assert {:ok, last_epoch} = adapter.append(config, run, [record(5)], second_next)
    refute is_nil(last_epoch)
    assert {:ok, tail, cursor} = Store.load(store, run, after_outside)
    assert payloads(tail) == [record(4), record(5)]
    assert {:ok, [], _cursor} = Store.load(store, run, cursor)

    assert {:ok, all, _cursor} = Store.load(store, run, nil)
    assert payloads(all) == Enum.map(1..5, &record/1)

    # A start record and a segment boundary advance the program selection
    # generation, and a selection for the next segment doesn't.
    start_record = %{"type" => "start", "format" => 1, "program_version" => "v1", "input" => nil}
    continued = %{"type" => "continued", "segment" => 2, "state" => nil}
    assert {:ok, epoch} = adapter.append(config, run, [start_record], last_epoch)
    assert {:ok, _epoch} = adapter.append(config, run, [continued], epoch)

    next_version = %{
      "type" => "next_version",
      "segment" => 2,
      "generation" => 2,
      "program_version" => "v3",
      "id" => "selection",
      "replaces" => nil
    }

    assert {:ok, nil} = adapter.append(config, run, [next_version], nil)
    assert {:error, :stale_selection} = adapter.claim(config, run, 1)
    assert {:ok, last_epoch} = adapter.claim(config, run, 2)

    if function_exported?(adapter, :commit_edit, 4) do
      check_edits(store, run, last_epoch, start)
    end
  end

  defp check_edits({adapter, config} = store, run, last_epoch, stale_cursor) do
    assert {:ok, epoch} = adapter.claim(config, run, 2)
    refute is_nil(epoch)
    assert {:error, :fenced} = adapter.append(config, run, [record("stale")], last_epoch)

    assert {:error, :stale_selection} = adapter.claim(config, run, 3)

    edit = %{"type" => "edit", "program_version" => "v2"}
    assert {:error, :stale_preview} = adapter.commit_edit(config, run, stale_cursor, edit)
    assert {:ok, next_epoch} = adapter.append(config, run, [record(6)], epoch)
    refute is_nil(next_epoch)

    assert {:ok, _records, cursor} = Store.load(store, run, nil)
    assert :ok = Store.commit_edit(store, run, cursor, "v2")
    assert {:error, :fenced} = adapter.append(config, run, [record("stale")], next_epoch)
    assert {:ok, nil} = adapter.append(config, run, [record(7)], nil)

    assert {:error, :stale_selection} = adapter.claim(config, run, 2)
    assert {:ok, edited_epoch} = adapter.claim(config, run, 3)
    refute is_nil(edited_epoch)
    assert {:ok, non_nil_epoch} = adapter.append(config, run, [record(8)], edited_epoch)
    refute is_nil(non_nil_epoch)
  end

  defp record(value), do: %{"type" => "contract_probe", "value" => value}

  defp payloads(records), do: Enum.filter(records, &(&1["type"] == "contract_probe"))
end
