defmodule ApprovalExample.WakeupTest do
  use ExUnit.Case

  alias Slap.Streams
  alias Sturdy.{Call, Journal, Program, Worker}

  @store {ApprovalExample.Store, nil}
  @moduletag :tmp_dir

  def quote(timeout), do: Program.call("quote", %{}, timeout: timeout)
  def approve(timeout), do: Program.next_signal("approval", timeout: timeout)
  def dispatch(%Call{name: "quote"}, _config), do: :pending

  defp journal(run) do
    {:ok, journal} = Sturdy.journal(@store, run)
    journal
  end

  defp options(run, version) do
    entry = Map.fetch!(%{"quote" => :quote, "approval" => :approve}, version)

    [
      store: @store,
      run_id: run,
      entry: {__MODULE__, entry},
      program_version: version,
      handler: {__MODULE__, nil}
    ]
  end

  defp run_until_idle(run, timeout, version) do
    {:ok, worker} = Worker.start_link([input: timeout] ++ options(run, version))

    case receive_event(worker, Process.monitor(worker), nil) do
      {:waiting, [call]} -> {:waiting, version, call}
      terminal -> terminal
    end
  end

  defp receive_event(worker, monitor, last) do
    receive do
      {:sturdy, ^worker, _, {:waiting, [call]} = event} ->
        # Let the worker record a timeout if the deadline has already passed.
        if remaining(call) > 0, do: stop(worker)
        receive_event(worker, monitor, event)

      {:sturdy, ^worker, _, event} ->
        receive_event(worker, monitor, event)

      {:DOWN, ^monitor, :process, ^worker, reason}
      when reason in [:normal, :noproc] and last != nil ->
        last

      {:DOWN, ^monitor, :process, ^worker, reason} ->
        exit({:worker_down, reason})
    end
  end

  defp stop(worker) do
    GenServer.stop(worker)
  catch
    :exit, {:noproc, _} -> :ok
  end

  defp remaining(call), do: max(Call.deadline(call) - System.system_time(:millisecond), 0)

  defp scan(runs, previous \\ %{}) do
    for {run, timeout} <- runs, current = journal(run), current.ended == nil, into: %{} do
      {run, resume(current, timeout, previous[run])}
    end
  end

  defp resume(current, timeout, {:waiting, version, call} = wait) do
    if current.program_version == version and current.segment == call.segment and
         match?(%{outcome: nil, suspended?: false}, Journal.call(current, call.key)) and
         remaining(call) > 0 do
      wait
    else
      resume(current, timeout, nil)
    end
  end

  defp resume(current, timeout, nil) do
    # Replay to find the current wait. Earlier versions can leave pending calls.
    run_until_idle(current.run_id, timeout, current.program_version || "approval")
  end

  defp resume(_, _, {:failed, _} = failure), do: failure
  defp resume(_, _, :fenced), do: :fenced

  defp open_store(dir) do
    start_supervised!({Streams.Cluster, store: {:local, dir}, shards: 1})
    :ok = Streams.Cluster.await_ready(30_000)
  end

  setup %{tmp_dir: dir} do
    open_store(dir)

    for run <- ["/approval", "/other"] do
      {:ok, _, _} = Streams.create(run, content_type: "application/json")
    end

    :ok
  end

  defp signal(run) do
    :ok = Sturdy.signal(@store, run, "approval", "approved", id: "decision")
  end

  defp switch_to_approval(run) do
    {:ok, preview} = Sturdy.preview(options(run, "approval"))
    :ok = Sturdy.commit_edit(preview)
  end

  test "approval resumes only the run that received it" do
    runs = [{"/approval", 60_000}, {"/other", 60_000}]
    first = scan(runs)
    idle_count = journal("/other").count
    signal("/approval")

    second = scan(runs, first)
    assert second["/approval"] == {:returned, "approved"}
    assert scan(runs, second) == Map.take(first, ["/other"])
    assert journal("/other").count == idle_count
  end

  test "a later scan resumes a wait when its deadline passes" do
    runs = [{"/approval", 1_000}]
    first = scan(runs)
    {:waiting, _, call} = first["/approval"]
    Process.sleep(remaining(call) + 1)

    assert scan(runs, first) == %{"/approval" => {:returned, "timeout"}}
  end

  test "a fresh scan recovers a deadline that passed offline", %{tmp_dir: dir} do
    runs = [{"/approval", 1_000}]
    assert %{"/approval" => {:waiting, _, call}} = scan(runs)
    stop_supervised!(Streams.Cluster)
    Process.sleep(remaining(call) + 1)
    open_store(dir)

    assert scan(runs) == %{"/approval" => {:returned, "timeout"}}
  end

  test "a crash after an edit leaves the new code ready to run", %{tmp_dir: dir} do
    run = "/approval"
    runs = [{run, 60_000}]

    {host, ref} =
      spawn_monitor(fn ->
        {:waiting, "quote", _} = run_until_idle(run, 60_000, "quote")
        switch_to_approval(run)
        exit(:simulated_crash)
      end)

    assert_receive {:DOWN, ^ref, :process, ^host, :simulated_crash}, 5_000
    stop_supervised!(Streams.Cluster)
    open_store(dir)

    recovered = scan(runs)
    assert {:waiting, "approval", %{kind: :next_signal}} = recovered[run]
    signal(run)
    assert [%{name: "quote", suspended?: false}] = Journal.pending(journal(run))
    assert scan(runs, recovered) == %{run => {:returned, "approved"}}
  end

  test "a late quote does not restart a worker waiting for approval" do
    run = "/approval"
    runs = [{run, 60_000}]
    old = run_until_idle(run, 60_000, "quote")
    {:waiting, "quote", quote} = old
    switch_to_approval(run)
    waits = scan(runs, %{run => old})
    assert {:waiting, "approval", %{kind: :next_signal}} = waits[run]

    :ok = Sturdy.complete(quote, {:ok, 1250})
    count = journal(run).count
    assert scan(runs, waits) == waits
    assert journal(run).count == count
  end

  test "a failed run stays paused on later scans" do
    runs = [{"/approval", -1}]
    failed = scan(runs)
    assert {:failed, _} = failed["/approval"]
    count = journal("/approval").count
    assert scan(runs, failed) == failed
    assert journal("/approval").count == count
  end
end
