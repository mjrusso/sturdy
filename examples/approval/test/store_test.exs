Code.require_file("test/support/store_contract.ex", Mix.Project.deps_paths().sturdy)

defmodule ApprovalExample.StoreTest do
  use ExUnit.Case

  alias ApprovalExample.Store

  @tag :tmp_dir
  test "the local Slap stream implements the journal contract", %{tmp_dir: dir} do
    run = start_stream(dir)
    Sturdy.StoreContract.check({Store, nil}, run)
  end

  @tag :tmp_dir
  test "an edit can commit only before a competing outside append", %{tmp_dir: dir} do
    run = start_stream(dir)
    {:ok, epoch} = Store.claim(nil, run, 0)
    {:ok, _records, cursor} = Store.load(nil, run, nil)
    edit = %{"type" => "edit", "program_version" => "v2"}
    signal = %{"type" => "signal", "topic" => "approval", "value" => "approved"}

    writer = Task.async(fn -> Store.append(nil, run, [signal], nil) end)
    result = Store.commit_edit(nil, run, cursor, edit)
    assert {:ok, nil} = Task.await(writer)
    {:ok, records, _cursor} = Store.load(nil, run, cursor)

    case result do
      :ok ->
        assert records == [edit, signal]
        assert {:error, :fenced} = Store.append(nil, run, [signal], epoch)

      {:error, :stale_preview} ->
        assert records == [signal]
        assert {:ok, _epoch} = Store.append(nil, run, [signal], epoch)
    end
  end

  defp start_stream(dir) do
    start_supervised!({Slap.Streams.Cluster, store: {:local, dir}, shards: 1})
    :ok = Slap.Streams.Cluster.await_ready(30_000)

    {:ok, _status, _info} =
      Slap.Streams.create("/approval-test", content_type: "application/json")

    "/approval-test"
  end
end
