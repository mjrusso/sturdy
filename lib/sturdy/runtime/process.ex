defmodule Sturdy.Runtime.Process do
  @moduledoc """
  Runs a program as ordinary processes on this node. Accepts no options.

  Use this adapter for tests and trusted programs. Direct clock reads and
  network calls can change a program's path on replay. Calls through
  `Sturdy.Program` reuse matching recorded outcomes.

  The adapter stops the program's main process on cancellation. Programs
  that start independent processes must manage their lifetime.
  """

  @behaviour Sturdy.Runtime
  @behaviour Sturdy.Runtime.Program

  @doc false
  def validate_options([]), do: :ok
  def validate_options(_opts), do: {:error, "Sturdy.Runtime.Process accepts no options"}

  @impl Sturdy.Runtime
  def start(worker, entry, input, opts) do
    with :ok <- validate_options(opts), do: start_process(worker, entry, input)
  end

  defp start_process(worker, entry, input) do
    pid =
      spawn_link(fn ->
        Process.flag(:trap_exit, true)
        handle = self()
        owner = Process.monitor(worker)

        root =
          spawn_link(fn ->
            send(handle, {:sturdy_ended, self(), main(worker, handle, entry, input)})
          end)

        report(worker, owner, root)
      end)

    {:ok, pid}
  end

  @impl Sturdy.Runtime
  def reply(_handle, {pid, ref}, result) do
    send(pid, {:sturdy_reply, ref, result})
    :ok
  end

  @impl Sturdy.Runtime
  def stop(handle) do
    # Keep a runtime exit during cancellation from propagating through the startup link.
    Process.unlink(handle)
    send(handle, :sturdy_stop)
    :ok
  end

  @impl Sturdy.Runtime.Program
  def request({worker, handle}, request) do
    ref = make_ref()
    send(worker, {:sturdy_call, handle, {self(), ref}, request})

    receive do
      {:sturdy_reply, ^ref, result} -> result
    end
  end

  defp main(worker, handle, entry, input) do
    value = Sturdy.Runtime.Program.run({__MODULE__, {worker, handle}}, entry, input)
    {:returned, Sturdy.Runtime.json_return(value)}
  rescue
    # reach:disable-next-line bare_rescue -- whatever the program raises ends the run as raised
    exception -> {:raised, Exception.format(:error, exception, __STACKTRACE__)}
  end

  # `root` sends how it ended before its normal exit, so the message comes
  # first. An exception in a branch ends `root` through its link instead.
  defp report(worker, owner, root) do
    receive do
      {:sturdy_ended, ^root, reason} -> send(worker, {:sturdy_exit, self(), reason})
      {:EXIT, ^root, reason} -> send(worker, {:sturdy_exit, self(), exit_reason(reason)})
      {:DOWN, ^owner, :process, ^worker, _reason} -> Process.exit(root, :kill)
      :sturdy_stop -> Process.exit(root, :kill)
    end
  end

  defp exit_reason({exception, stacktrace})
       when is_exception(exception) and is_list(stacktrace) do
    {:raised, Exception.format(:error, exception, stacktrace)}
  end

  defp exit_reason(reason), do: {:crashed, reason}
end
