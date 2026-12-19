Logger.configure(level: :info)

defmodule ApprovalExample do
  require Logger

  alias ApprovalExample.{QuoteHandler, Store}
  alias Slap.Streams
  alias Sturdy.Journal
  alias Sturdy.Runtime.Kettlecorn, as: GuestRuntime

  @run "/sturdy/approval"
  @store {Store, nil}
  @sources %{
    "v1" => Path.expand("guest/approval.ex", __DIR__),
    "v2" => Path.expand("guest/approval_v2.ex", __DIR__)
  }
  @entry Approval

  def main(args) do
    case args do
      ["check" | source] when length(source) <= 1 ->
        with_bundle(List.first(source) || Map.fetch!(@sources, "v1"), fn _bundle ->
          IO.puts("Guest program passed the replay check.")
        end)

      [action, dir] when action in ["start", "edit", "approve"] ->
        {:ok, cluster} =
          Streams.Cluster.start_link(store: {:local, Path.expand(dir)}, shards: 1)

        try do
          :ok = Streams.Cluster.await_ready(30_000)
          {:ok, _status, _info} = Streams.create(@run, content_type: "application/json")
          run(action)
        after
          Supervisor.stop(cluster)
        end

      _ ->
        Mix.raise("Usage: check [source.ex] | start DATA_DIR | edit DATA_DIR | approve DATA_DIR")
    end
  end

  defp with_bundle(source, use_bundle) do
    suffix = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    out = Path.join(System.tmp_dir!(), "sturdy-approval-" <> suffix)
    File.mkdir!(out)

    try do
      use_bundle.(compile_guest(source, out))
    after
      case File.rm_rf(out) do
        {:ok, _paths} ->
          :ok

        {:error, reason, path} ->
          error = %File.Error{reason: reason, path: path, action: "remove"}

          Logger.warning(
            "Could not clean up approval build #{inspect(out)}: #{Exception.message(error)}"
          )
      end
    end
  end

  defp compile_guest(source, out) do
    sources = %{Path.join("lib", Path.basename(source)) => File.read!(source)}

    case GuestRuntime.compile(sources, app: :approval, out: out, entry: {@entry, :run}) do
      {:ok, bundle} ->
        bundle

      {:error, {:check, refusals}} ->
        Mix.raise(Enum.map_join(refusals, "\n", &Sturdy.Check.format/1))

      {:error, reason} ->
        Mix.raise("Could not compile the guest program: #{inspect(reason)}")
    end
  end

  defp run("start") do
    unless recorded_approval_wait?(journal()) do
      with_version("v1", fn options ->
        {:ok, worker} = Sturdy.Worker.start_link(options)
        await_approval_wait(worker)
        GenServer.stop(worker)
      end)
    end

    IO.puts("Quote saved. Run approve with the same data directory to resume.")
  end

  defp run("edit") do
    journal = journal()
    require_quote!(journal)

    with_version("v2", fn options ->
      with {:ok, preview} <- Sturdy.preview(options),
           %{
             outcome:
               {:waiting, [%Sturdy.Call{kind: :next_signal, args: %{"topic" => "approval"}}]},
             new_calls: []
           } <- Sturdy.Preview.current(preview),
           :ok <- Sturdy.commit_edit(preview) do
        IO.puts("Committed v2. Run approve with the same data directory.")
      else
        %Sturdy.Preview.Segment{} = current ->
          Mix.raise(
            "Expected the preview to reach the existing approval wait without making new calls. " <>
              "Got #{inspect(current.outcome)} with #{length(current.new_calls)} new calls."
          )

        {:error, reason} ->
          Mix.raise("Could not commit the approval edit: #{inspect(reason)}")
      end
    end)
  end

  defp run("approve") do
    journal = journal()
    require_quote!(journal)

    with_version(journal.program_version, fn options ->
      :ok = Sturdy.signal(@store, @run, "approval", "approved", id: "approval")
      {:ok, worker} = Sturdy.Worker.start_link(options)

      receive do
        {:sturdy, ^worker, @run, {:returned, value}} ->
          IO.puts("Returned: " <> JSON.encode!(value))

        {:sturdy, ^worker, @run, reason} ->
          Mix.raise("Approval run reported #{inspect(reason)}")
      after
        30_000 -> Mix.raise("Timed out waiting for the approval result.")
      end
    end)
  end

  # QuoteHandler answers from dispatch/2. If a handler answers later, the
  # worker can report :waiting before the program reaches the approval.
  defp await_approval_wait(worker) do
    receive do
      {:sturdy, ^worker, @run, {:waiting, calls}} ->
        unless Enum.any?(calls, &approval_wait?/1), do: await_approval_wait(worker)

      {:sturdy, ^worker, @run, reason} ->
        Mix.raise("Approval run ended with #{inspect(reason)}")
    after
      30_000 -> Mix.raise("Timed out before the program asked for approval.")
    end
  end

  defp with_version(version, fun) do
    with_bundle(Map.fetch!(@sources, version), fn bundle ->
      fun.(
        run_id: @run,
        store: @store,
        runtime: {GuestRuntime, app: bundle},
        entry: {@entry, :run},
        input: %{"item" => "notebook"},
        program_version: version,
        handler: {QuoteHandler, nil}
      )
    end)
  end

  defp journal do
    {:ok, journal} = Sturdy.journal(@store, @run)
    journal
  end

  defp require_quote!(journal) do
    unless recorded_approval_wait?(journal),
      do: Mix.raise("No quote is waiting for approval. Run start first.")
  end

  defp recorded_approval_wait?(journal), do: Enum.any?(Journal.calls(journal), &approval_wait?/1)

  defp approval_wait?(%Sturdy.Call{kind: :next_signal, args: %{"topic" => "approval"}}),
    do: true

  defp approval_wait?(_call), do: false
end

ApprovalExample.main(System.argv())
