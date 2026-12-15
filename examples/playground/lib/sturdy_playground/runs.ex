defmodule SturdyPlayground.Runs do
  @moduledoc """
  Starts and controls runs. Each run has a `SturdyPlayground.Runs.Server`
  that owns the run's `Sturdy.Worker` and keeps a log of its events.
  """

  alias SturdyPlayground.Runs.Server
  alias SturdyPlayground.Store
  alias SturdyPlayground.Versions

  @doc "Child specifications for the run registry and supervisors."
  def children do
    [
      {Registry, keys: :unique, name: __MODULE__.Registry},
      {DynamicSupervisor, name: __MODULE__.Supervisor, strategy: :one_for_one},
      {Task.Supervisor, name: __MODULE__.Tasks}
    ]
  end

  @doc "Starts a run of `version` with `input`. Returns the new run's ID."
  @spec start(Versions.Version.t(), term()) :: {:ok, String.t()} | {:error, term()}
  def start(version, input) do
    # Unique in the VM, so a restart never hands out an ID the store holds.
    id = "run-#{System.unique_integer([:positive, :monotonic])}"

    with {:ok, _pid} <-
           DynamicSupervisor.start_child(__MODULE__.Supervisor, {Server, {id, version, input}}),
         do: {:ok, id}
  end

  @doc "Every run's ID, status, and version, newest first."
  @spec list() :: [map()]
  def list do
    __MODULE__.Registry
    |> Registry.select([{{:"$1", :_, :_}, [], [:"$1"]}])
    |> Enum.sort_by(fn "run-" <> number -> String.to_integer(number) end, :desc)
    |> Enum.flat_map(fn id ->
      case call(id, :status) do
        {:ok, status} -> [status]
        {:error, :unknown_run} -> []
      end
    end)
  end

  @doc "The run's status, version, and event log."
  @spec summary(String.t()) :: {:ok, map()} | {:error, :unknown_run}
  def summary(id), do: call(id, :summary)

  @doc """
  The run's summary, its segments as `SturdyPlayground.Tree` nodes, and
  its records in store order.
  """
  @spec snapshot(String.t()) ::
          {:ok,
           %{
             summary: map(),
             segments: [SturdyPlayground.Tree.segment()],
             records: [Sturdy.Store.journal_record()]
           }}
          | {:error, term()}
  def snapshot(id), do: call(id, :snapshot)

  @doc "Builds worker and preview options for this run and version."
  @spec options(String.t(), Versions.Version.t()) :: keyword()
  def options(id, version),
    do: [run_id: id, store: Store.store()] ++ Versions.runtime_options(version)

  @doc "Kills the worker without warning, as a crash or a lost node would."
  def kill(id), do: call(id, :kill)

  @doc "Starts a worker for the version the journal selects."
  def resume(id), do: call(id, :resume)

  @doc """
  Stops the worker, commits the edit, and starts a new worker with the
  previewed version.
  """
  def commit_edit(%Sturdy.Preview{run_id: id} = preview), do: call(id, {:commit_edit, preview})

  @doc "Selects the previewed version for the next segment."
  def select_next_version(%Sturdy.Preview{run_id: id} = preview) do
    with :ok <- Sturdy.select_next_version(preview),
         do: log(id, "Selected #{preview.program_version} for the next segment")
  end

  @doc "Sends a signal with a fresh ID."
  def signal(id, topic, value) do
    signal_id = "playground-#{System.unique_integer([:positive])}"

    with :ok <- Sturdy.signal(Store.store(), id, topic, value, id: signal_id),
         do: log(id, "Sent #{inspect(value)} on #{topic}")
  end

  @doc "Records `outcome` for the pending external call `key` in `segment`."
  def complete(id, segment, key, outcome) do
    with {:ok, journal} <- Sturdy.journal(Store.store(), id, segment: segment),
         %Sturdy.Call{} = call <- Sturdy.Journal.call(journal, key) || {:error, :unknown_call},
         :ok <- Sturdy.complete(call, outcome),
         do: log(id, "Completed #{call.name} by hand with #{inspect(outcome)}")
  end

  @doc "Previews `version` against the run's current segment, or against all of its segments."
  @spec preview(String.t(), Versions.Version.t(), :current | :all) :: Sturdy.Preview.result()
  def preview(id, version, scope) do
    with {:ok, input} <- call(id, :initial_input) do
      range = if scope == :all, do: [from: 1], else: []
      Sturdy.preview([input: input] ++ options(id, version), range)
    end
  end

  @doc "Adds a line to the run's event log."
  @spec log(String.t(), String.t()) :: :ok
  def log(id, text), do: GenServer.cast(via(id), {:log, text})

  defp via(id), do: {:via, Registry, {__MODULE__.Registry, id}}

  defp call(id, message) do
    case Registry.lookup(__MODULE__.Registry, id) do
      [{pid, _value}] -> GenServer.call(pid, message, 30_000)
      [] -> {:error, :unknown_run}
    end
  catch
    # The server can exit between the lookup and the call.
    :exit, {:noproc, _call} -> {:error, :unknown_run}
  end
end
