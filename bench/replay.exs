defmodule ReplayBench do
  alias Sturdy.Journal.Record
  alias Sturdy.Program
  alias Sturdy.Store.Memory

  @behaviour Sturdy.Handler
  @impl true
  def dispatch(_call, :independent), do: {:ok, 1}
  def dispatch(call, :dependent), do: {:ok, 1, deps: [call.key]}

  def rounds(1), do: Program.next_signal("finish")
  def rounds(left), do: Program.continue_as_new(left - 1)

  def run(%{"segments" => left, "calls" => calls} = input) do
    Enum.each(1..calls, fn i -> {:ok, 1} = Program.call("work", %{"i" => i}) end)

    if left > 1 do
      Program.continue_as_new(%{input | "segments" => left - 1})
    else
      Program.next_signal("finish")
    end
  end

  def measure(segments, calls, mode) do
    {:ok, store} = Memory.start_link()

    opts = [
      store: {Memory, store},
      run_id: "bench",
      entry: {__MODULE__, :run},
      program_version: "v1"
    ]

    input = %{"segments" => segments, "calls" => calls}
    stop_at_wait(opts ++ [input: input, handler: {__MODULE__, mode}])

    recovery = median(fn -> stop_at_wait(opts) end)
    current = median(fn -> preview(opts, [], 1) end)
    full = median(fn -> preview(opts, [from: 1], segments) end)
    Agent.stop(store)
    :io.format("~8B ~14B ~10B ~16B ~12B~n", [segments, calls, recovery, current, full])
  end

  def measure_signals(segments) do
    {:ok, store} = Memory.start_link()

    opts = [
      store: {Memory, store},
      run_id: "signals",
      entry: {__MODULE__, :rounds},
      program_version: "v2"
    ]

    records =
      Enum.flat_map(1..segments, fn i ->
        start =
          if i == 1, do: Record.start("v1", segments), else: Record.continued(i, segments - i + 1)

        signal = %{
          "type" => "signal",
          "id" => Integer.to_string(i),
          "topic" => "buffered",
          "value" => i
        }

        [start, signal]
      end)

    {:ok, nil} = Memory.append(store, "signals", records, nil)
    run = fn -> preview(opts, [from: 1], segments) end
    elapsed = median(run)
    report = run.()
    ^segments = length(Sturdy.Journal.signals(Sturdy.Preview.current(report).recorded))
    bytes = :erts_debug.size_shared(report) * :erlang.system_info(:wordsize)
    Agent.stop(store)
    :io.format("~8B ~12B ~14B~n", [segments, elapsed, bytes])
  end

  defp stop_at_wait(opts) do
    {:ok, pid} = Sturdy.Worker.start_link(opts)
    await_wait(pid)
    GenServer.stop(pid)
  end

  defp await_wait(pid) do
    receive do
      {:sturdy, ^pid, _, {:continued, _, _}} -> await_wait(pid)
      {:sturdy, ^pid, _, {:waiting, [%{name: "sturdy.next_signal"}]}} -> :ok
      {:sturdy, ^pid, _, event} -> raise inspect(event)
    after
      30_000 -> raise "worker did not reach the signal wait"
    end
  end

  defp preview(opts, range, count) do
    {:ok, %{segments: reports, diverges_at: nil, unknown_at: nil} = preview} =
      Sturdy.preview(opts, range)

    ^count = length(reports)
    {:waiting, [_]} = Sturdy.Preview.current(preview).outcome
    preview
  end

  defp median(fun) do
    fun.()
    samples = for _ <- 1..11, do: elem(:timer.tc(fun), 0)
    Enum.at(Enum.sort(samples), 5)
  end
end

IO.puts("Median of 11 samples in microseconds (Memory store)")
IO.puts("segments  calls/segment   recovery  preview current  preview all")

for {segments, calls} <- [{1, 10}, {1, 100}, {1, 1000}, {10, 100}, {100, 10}] do
  ReplayBench.measure(segments, calls, :independent)
end

IO.puts("Each call adds one dependency ID")
ReplayBench.measure(1, 250, :dependent)

IO.puts("One buffered signal with a unique ID per segment")
IO.puts("segments  preview all   report bytes")
for segments <- [100, 200, 400], do: ReplayBench.measure_signals(segments)
