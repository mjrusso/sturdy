defmodule SturdyPlayground.Runs.Server do
  @moduledoc """
  Owns a run's worker and logs its events. After `{:next_version, version}`,
  the server waits for the worker to exit before starting its replacement.
  Other stops require an explicit resume or edit.

  The server previews one segment at a time in the background, starting
  with the current segment. It caches each preview by segment number and
  journal count. The tree uses the last completed preview while a new one
  runs.
  """

  use GenServer, restart: :temporary

  alias SturdyPlayground.Format
  alias SturdyPlayground.Handler
  alias SturdyPlayground.Runs
  alias SturdyPlayground.Store
  alias SturdyPlayground.Tree
  alias SturdyPlayground.Versions

  @max_events 200

  defguardp live?(worker) when worker in [:running, :next_version]

  def start_link({id, _version, _input} = arg),
    do: GenServer.start_link(__MODULE__, arg, name: {:via, Registry, {Runs.Registry, id}})

  @impl true
  def init({id, version, input}) do
    Process.flag(:trap_exit, true)

    state = %{
      id: id,
      status: :stopped,
      version: version.label,
      initial_input: input,
      events: [],
      previews: %{},
      previewing: nil
    }

    {:ok, start_worker(state, version, :unrecorded)}
  end

  @impl true
  def handle_call(:initial_input, _from, state), do: {:reply, {:ok, state.initial_input}, state}

  def handle_call(:summary, _from, state), do: {:reply, {:ok, summary(state)}, state}

  def handle_call(:status, _from, state),
    do: {:reply, {:ok, Map.delete(summary(state), :events)}, state}

  def handle_call(:snapshot, _from, state) do
    case Sturdy.journals(Store.store(), state.id) do
      {:ok, journals} ->
        state = lay_out(journals, state)
        # The store only appends, so these are the records the journals hold.
        records = Enum.take(Store.records(state.id), List.last(journals).count)

        previews =
          Map.new(state.previews, fn {number, {_count, preview}} -> {number, preview} end)

        snapshot = %{
          summary: summary(state),
          segments: Tree.build(journals, previews),
          records: records
        }

        {:reply, {:ok, snapshot}, state}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call(:kill, _from, %{status: {worker, pid}} = state)
      when live?(worker) do
    Process.exit(pid, :kill)

    receive do
      {:EXIT, ^pid, _reason} -> :ok
    end

    {:reply, :ok, log(%{state | status: :stopped}, "Killed the worker")}
  end

  def handle_call(:kill, _from, state), do: {:reply, {:error, :not_running}, state}

  def handle_call(:resume, _from, %{status: {worker, _pid}} = state)
      when live?(worker),
      do: {:reply, {:error, :already_running}, state}

  def handle_call(:resume, _from, state) do
    case resume(state) do
      {:ok, state} -> {:reply, :ok, state}
      error -> {:reply, error, state}
    end
  end

  # If the commit fails, restart the worker only if we stopped it for this edit.
  def handle_call({:commit_edit, preview}, _from, state) do
    with {:ok, version} <- Versions.fetch(preview.program_version) do
      {stopped?, state} = stop_worker(state)

      case Sturdy.commit_edit(preview) do
        :ok ->
          state = log(state, "Committed #{version.label} as an edit")

          {:reply, :ok,
           start_worker(state, version, Sturdy.Preview.current(preview).recorded.input)}

        {:error, reason} ->
          state = log(state, "Edit failed: #{inspect(reason)}")
          {:reply, {:error, reason}, if(stopped?, do: restart(state), else: state)}
      end
    else
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_cast({:log, text}, state), do: {:noreply, log(state, text)}

  @impl true
  def handle_info({:sturdy, pid, _id, event}, %{status: {:running, pid}} = state),
    do: {:noreply, state |> on_event(event) |> lay_out()}

  def handle_info({:sturdy, _pid, _id, _event}, state), do: {:noreply, state}

  # The worker appended the new segment's `continued` record before it
  # stopped, so the journal names the version to restart with.
  def handle_info({:EXIT, pid, _reason}, %{status: {:next_version, pid}} = state),
    do: {:noreply, restart(%{state | status: :stopped})}

  def handle_info({:EXIT, pid, reason}, %{status: {:running, pid}} = state) do
    state = %{state | status: :stopped}

    state =
      if reason in [:normal, :shutdown],
        do: state,
        else: log(state, "Worker exited: #{inspect(reason)}")

    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, _reason}, state), do: {:noreply, state}

  def handle_info({ref, preview}, %{previewing: {ref, number, count}} = state) do
    Process.demonitor(ref, [:flush])
    previews = Map.put(state.previews, number, {count, preview})
    {:noreply, lay_out(%{state | previewing: nil, previews: previews})}
  end

  def handle_info(
        {:DOWN, ref, :process, _pid, reason},
        %{previewing: {ref, number, count}} = state
      ) do
    previews = Map.put(state.previews, number, {count, {:error, reason}})
    {:noreply, lay_out(%{state | previewing: nil, previews: previews})}
  end

  defp summary(state) do
    status =
      case state.status do
        {worker, _pid} when live?(worker) -> :running
        status -> status
      end

    %{id: state.id, status: status, version: state.version, events: state.events}
  end

  defp lay_out(%{previewing: nil} = state) do
    case Sturdy.journals(Store.store(), state.id) do
      {:ok, journals} -> lay_out(journals, state)
      _error -> state
    end
  end

  defp lay_out(state), do: state

  defp lay_out(journals, %{previewing: nil} = state) do
    outdated =
      Enum.find([List.last(journals) | journals], fn %{segment: number, count: count} = journal ->
        journal.program_version != nil and not match?({^count, _preview}, state.previews[number])
      end)

    case outdated do
      nil ->
        state

      %{segment: number, count: count, program_version: label} ->
        task =
          Task.Supervisor.async_nolink(Runs.Tasks, fn ->
            preview_segment(state.id, number, label)
          end)

        %{state | previewing: {task.ref, number, count}}
    end
  end

  defp lay_out(_journals, state), do: state

  defp preview_segment(id, number, label) do
    with {:ok, version} <- Versions.fetch(label),
         {:ok, report} <- Sturdy.preview_segment(Runs.options(id, version), number),
         do: Tree.preview(report)
  end

  defp on_event(state, {:waiting, calls}),
    do: log(state, "Waiting on #{Enum.map_join(calls, ", ", &Format.call_label/1)}")

  defp on_event(state, {:continued, segment, _state}),
    do: log(state, "Continued as segment #{segment}")

  defp on_event(%{status: {:running, pid}} = state, {:next_version, version}),
    do: log(%{state | status: {:next_version, pid}}, "Restarting the worker with #{version}")

  defp on_event(state, {:returned, value}),
    do: log(%{state | status: :returned}, "Returned #{inspect(value)}")

  defp on_event(state, {:failed, {:raised, message}}),
    do: log(%{state | status: :failed}, "Raised: " <> first_line(message))

  defp on_event(state, {:failed, {:crashed, %{"message" => message}}}),
    do: log(%{state | status: :failed}, "Crashed: " <> first_line(message))

  defp on_event(state, {:failed, reason}),
    do: log(%{state | status: :failed}, "Failed: #{inspect(reason)}")

  defp on_event(state, :fenced), do: log(state, "Fenced by a newer worker")

  # Messages from the guest end with a stacktrace.
  defp first_line(message) do
    line = message |> String.split("\n", parts: 2) |> hd()
    if String.length(line) > 200, do: String.slice(line, 0, 199) <> "…", else: line
  end

  defp resume(state) do
    with {:ok, journal} <- Sturdy.journal(Store.store(), state.id),
         {:ok, version} <- Versions.fetch(journal.program_version || state.version),
         do: {:ok, start_worker(state, version, journal.input)}
  end

  defp restart(state) do
    case resume(state) do
      {:ok, state} -> state
      error -> log(state, "Can't restart the worker: #{inspect(error)}")
    end
  end

  # GenServer.stop/1 runs the worker's terminate/2, which stops its runtime.
  # A worker that has already exited makes it exit with :noproc, and its
  # EXIT message is still queued either way.
  defp stop_worker(%{status: {worker, pid}} = state) when live?(worker) do
    state =
      try do
        GenServer.stop(pid)
        state
      catch
        :exit, {:noproc, _call} -> state
        :exit, reason -> log(state, "Worker didn't stop cleanly: #{inspect(reason)}")
      end

    receive do
      {:EXIT, ^pid, _reason} -> :ok
    end

    {true, %{state | status: :stopped}}
  end

  defp stop_worker(state), do: {false, state}

  defp start_worker(state, version, recorded_input) do
    extra = if recorded_input == :unrecorded, do: [input: state.initial_input], else: []
    handler = {Handler, Application.get_env(:sturdy_playground, :call_delay_scale, 1)}
    options = Runs.options(state.id, version) ++ [handler: handler, owner: self()] ++ extra

    case Sturdy.Worker.start_link(options) do
      {:ok, pid} ->
        state = %{state | status: {:running, pid}, version: version.label}
        log(state, "Started a worker with #{version.label}")

      {:error, reason} ->
        log(state, "Worker didn't start: #{inspect(reason)}")
    end
  end

  defp log(state, text) do
    event = %{at: DateTime.utc_now(), text: text}
    %{state | events: Enum.take([event | state.events], @max_events)}
  end
end
