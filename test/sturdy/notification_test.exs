defmodule Sturdy.NotificationTest do
  use ExUnit.Case, async: false

  alias Sturdy.Store.Memory

  test "a missing worker registry does not turn a committed write into a failure" do
    {:ok, agent} = Memory.start_link()
    store = {Memory, agent}
    :ok = Supervisor.terminate_child(Sturdy.Supervisor, Sturdy.Registry)
    on_exit(fn -> {:ok, _} = Supervisor.restart_child(Sturdy.Supervisor, Sturdy.Registry) end)

    assert :ok = Sturdy.signal(store, "run", "approval", true)

    assert {:ok, preview} =
             Sturdy.preview(
               store: store,
               run_id: "run",
               entry: {__MODULE__, :wait},
               program_version: "v2"
             )

    assert :ok = Sturdy.commit_edit(preview)
    assert {:ok, %{program_version: "v2"} = journal} = Sturdy.journal(store, "run")
    assert [%{topic: "approval", value: true}] = Sturdy.Journal.signals(journal)
  end

  def wait(_input), do: Sturdy.Program.next_signal("approval")
end
