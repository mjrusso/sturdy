defmodule Sturdy.Preview do
  @moduledoc """
  The report from `Sturdy.preview/2`, which runs replacement code against
  a copy of a run's journal. The preview leaves the stored journal
  unchanged and skips handler dispatch. Program code can still cause side
  effects that bypass `Sturdy.Program`, such as writing a file under
  `Sturdy.Runtime.Process`.

  `run_id` identifies the run and `program_version` names the replacement.
  `current` is the segment number when the preview read the journal.
  `segments` lists the `Sturdy.Preview.Segment` reports in order, with the
  current segment last. The `store`, `cursor`, and `selection` fields are internal.

  Review the last report in `segments` before choosing when to apply
  the change. `Sturdy.commit_edit/1` selects the replacement for the
  current segment. `Sturdy.select_next_version/1` schedules the change
  for the next segment.

  ## Earlier segments

  Each segment runs independently with its recorded input and a private
  copy of its journal. The report's `ending` compares the preview's
  outcome with the recorded ending. Even if the replacement would have
  passed different state to the next segment, that segment's preview
  still uses its original input.

  `diverges_at` is the first finished segment the replacement would
  have ended differently. `unknown_at` is the first finished segment
  whose ending the preview couldn't determine. The preview may have
  reached an unresolved call, or its runtime may have crashed. Each
  field is `nil` if no previewed segment meets that condition.

  ## Errors

  `Sturdy.preview/2` and `Sturdy.preview_segment/3` return `{:error, reason}`
  when they cannot produce a report. The reason identifies what went wrong.

    * `:timeout`: a segment's preview exceeded its time limit.
    * `:unknown_segment`: the run hasn't reached the requested segment.
    * `{:store, :load, reason}`: the journal read failed.
    * `{:journal, message}`: the journal has invalid metadata.
    * `{:input_mismatch, supplied, recorded}`: the supplied `:input`
      differs from the unfinished first segment's recorded input.
    * `{:start, reason}`: the runtime failed to start.
    * `{:runtime, :reply, diagnostic}`: the runtime's `reply/3` failed.
    * `{:preview_process, reason}`: the preview process failed.

  If the runtime fails to stop, the preview returns
  `{:error, {:cleanup, result, diagnostic}}`. The segment's original
  `result` is either `{:ok, report}` or `{:error, reason}`.
  """

  alias Sturdy.Branches
  alias Sturdy.Callback
  alias Sturdy.Journal
  alias Sturdy.Journal.Selection
  alias Sturdy.Preview.Segment
  alias Sturdy.Replay
  alias Sturdy.Store

  @type t :: %__MODULE__{
          run_id: term(),
          program_version: String.t(),
          current: pos_integer(),
          segments: [Segment.t(), ...],
          diverges_at: pos_integer() | nil,
          unknown_at: pos_integer() | nil,
          store: Store.t(),
          cursor: term(),
          selection: term()
        }

  @derive {Inspect, except: [:store, :cursor, :selection]}
  defstruct [
    :run_id,
    :program_version,
    :current,
    :store,
    :cursor,
    :selection,
    segments: [],
    diverges_at: nil,
    unknown_at: nil
  ]

  @type failure ::
          :timeout
          | {:store, :load, term()}
          | {:journal, String.t()}
          | :unknown_segment
          | {:input_mismatch, term(), term()}
          | {:start, term()}
          | {:runtime, :reply, String.t()}
          | {:preview_process, term()}

  @type error ::
          {:error, failure()}
          | {:error, {:cleanup, {:ok, Segment.t()} | {:error, failure()}, String.t()}}

  @type result :: {:ok, t()} | error()
  @type segment_result :: {:ok, Segment.t()} | error()

  @doc false
  @spec run(keyword(), keyword()) :: result()
  def run(options, preview_opts) do
    {options, preview_opts, timeout, input} = prepare(options, preview_opts, from: nil)

    segments =
      case Keyword.fetch!(preview_opts, :from) do
        nil ->
          nil

        from ->
          positive!(from, ":from")
          {from, nil}
      end

    with {:ok, journals, cursor} <- load(options, input, segments),
         current = List.last(journals),
         {:ok, reports} <- run_segments(journals, options, input, timeout) do
      {:ok,
       %__MODULE__{
         run_id: Keyword.fetch!(options, :run_id),
         program_version: Keyword.fetch!(options, :program_version),
         current: current.segment,
         segments: reports,
         diverges_at: first_segment(reports, &differs?/1),
         unknown_at: first_segment(reports, &unknown?/1),
         store: Keyword.fetch!(options, :store),
         cursor: cursor,
         selection: Selection.request(current)
       }}
    end
  end

  @doc false
  @spec run_segment(keyword(), pos_integer(), keyword()) :: segment_result()
  def run_segment(options, segment, preview_opts) do
    {options, _preview_opts, timeout, input} = prepare(options, preview_opts, [])
    positive!(segment, "the segment")

    with {:ok, [journal], _cursor} <- load(options, input, {segment, segment}),
         do: execute(journal, options, Journal.program_input(journal, input), timeout)
  end

  defp prepare(options, preview_opts, defaults) do
    options = Sturdy.Worker.validate_options!(options)
    preview_opts = Keyword.validate!(preview_opts, [timeout: 30_000] ++ defaults)
    timeout = Keyword.fetch!(preview_opts, :timeout)

    unless timeout == :infinity or (is_integer(timeout) and timeout >= 0) do
      raise ArgumentError,
            ":timeout must be a non-negative integer or :infinity, got: #{inspect(timeout)}"
    end

    {options, preview_opts, timeout, Sturdy.Worker.supplied_input(options)}
  end

  defp positive!(value, _name) when is_integer(value) and value > 0, do: :ok

  defp positive!(value, name),
    do: raise(ArgumentError, "#{name} must be a positive integer, got: #{inspect(value)}")

  # The current segment's journal, or the journals of segment `from`
  # through segment `to` (the current one when `to` is nil).
  defp load(options, input, nil) do
    with {:ok, current, cursor} <-
           Journal.load(Keyword.fetch!(options, :store), Keyword.fetch!(options, :run_id)),
         do: checked([current], cursor, input)
  end

  defp load(options, input, {from, to}) do
    store = Keyword.fetch!(options, :store)
    run_id = Keyword.fetch!(options, :run_id)

    with {:ok, journals, cursor} <- Journal.load_segments(store, run_id, from, to),
         do: checked(journals, cursor, input)
  end

  defp checked(journals, cursor, input) do
    with :ok <- Journal.check_input(List.last(journals), input), do: {:ok, journals, cursor}
  end

  defp run_segments(segments, options, input, timeout) do
    segments
    |> Enum.reduce_while({:ok, []}, fn journal, {:ok, reports} ->
      input = Journal.program_input(journal, input)

      case execute(journal, options, input, timeout) do
        {:ok, report} -> {:cont, {:ok, [report | reports]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reports} -> {:ok, Enum.reverse(reports)}
      error -> error
    end
  end

  defp first_segment(reports, fun) do
    Enum.find_value(reports, &if(fun.(&1.ending), do: &1.recorded.segment))
  end

  defp differs?({tag, _value}),
    do: tag in [:different_state, :different_value, :returned, :raised]

  defp differs?(_ending), do: false

  defp unknown?(ending), do: ending == :not_reached or match?({:crashed, _reason}, ending)

  defp execute(journal, options, input, timeout) do
    journal = %{journal | store: nil}
    caller = self()
    deadline = deadline(timeout)
    runtime = Keyword.fetch!(options, :runtime)
    entry = Keyword.fetch!(options, :entry)

    {pid, monitor} =
      spawn_monitor(fn ->
        state = %{
          journal: Journal.preview_snapshot(journal),
          recorded: journal,
          branches: Branches.new(),
          reached: %{},
          steps: %{[] => []},
          deadline: deadline,
          caller_monitor: Process.monitor(caller)
        }

        result = run_preview(state, runtime, entry, input)
        send(caller, {:sturdy_preview, self(), result})
      end)

    receive do
      {:sturdy_preview, ^pid, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:preview_process, reason}}
    end
  end

  defp run_preview(state, {adapter, _opts} = runtime, entry, input) do
    case Callback.start_runtime(runtime, entry, input) do
      {:ok, handle} ->
        run_attempt(Map.merge(state, %{adapter: adapter, handle: handle}))

      {:error, reason} ->
        {:error, {:start, reason}}

      {:callback_error, diagnostic} ->
        {:error, {:start, diagnostic}}
    end
  end

  defp run_attempt(state) do
    result =
      case Callback.invoke(fn -> loop(state) end) do
        {:ok, result} -> result
        {:error, diagnostic} -> {:error, {:preview_process, diagnostic}}
      end

    case Callback.ok(fn -> state.adapter.stop(state.handle) end, "runtime stop/1") do
      :ok -> result
      {:error, diagnostic} -> {:error, {:cleanup, result, diagnostic}}
    end
  end

  defp deadline(:infinity), do: :infinity

  defp deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: System.monotonic_time(:millisecond) + timeout

  defp remaining(:infinity), do: :infinity
  defp remaining(deadline), do: deadline - System.monotonic_time(:millisecond)

  defp loop(state) do
    case remaining(state.deadline) do
      milliseconds when is_integer(milliseconds) and milliseconds <= 0 -> {:error, :timeout}
      timeout -> receive_event(state, timeout)
    end
  end

  defp receive_event(state, timeout) do
    receive do
      {:sturdy_call, handle, ref, request} when handle == state.handle ->
        case apply_request(state, ref, request) do
          {:ok, state} ->
            if Branches.stopped?(state.branches),
              do: {:ok, result(state, waiting_outcome(state))},
              else: loop(state)

          {:invalid_request, message} ->
            {:ok, result(state, {:raised, message})}

          {:continued, _input} = outcome ->
            {:ok, result(state, outcome)}

          {:error, _reason} = error ->
            error
        end

      {:sturdy_exit, handle, {:start, reason}} when handle == state.handle ->
        {:error, {:start, reason}}

      {:sturdy_exit, handle, reason} when handle == state.handle ->
        {:ok, result(state, reason)}

      {:DOWN, monitor, :process, _pid, _reason} when monitor == state.caller_monitor ->
        exit(:normal)
    after
      timeout -> {:error, :timeout}
    end
  end

  defp apply_request(state, ref, request) do
    case Replay.plan(state.journal, state.branches, request) do
      {:error, message} ->
        {:invalid_request, message}

      {:continued, _input} = continued ->
        continued

      {:fork, children, parallel, branches} ->
        {:fork, branch, count} = request
        state = add_step(state, branch, {:parallel_map, parallel, count})
        steps = Enum.reduce(children, state.steps, &Map.put(&2, &1, []))
        reply(%{state | steps: steps, branches: branches}, ref, children)

      {:reply, value, branches} ->
        reply(%{state | branches: branches}, ref, value)

      {:call, plan, branches} ->
        journal = apply_transition(state.journal, plan.transition)
        reached = Map.put(state.reached, plan.entry["key"], {plan.report, plan.entry})
        state = %{state | journal: journal, reached: reached}
        state = add_step(state, plan.branch, {:call, plan.entry["key"]})

        case Replay.resolve(plan, journal, branches) do
          {:reply, value, branches} -> reply(%{state | branches: branches}, ref, value)
          {:wait, branches} -> {:ok, %{state | branches: branches}}
        end
    end
  end

  # Steps are collected newest first.
  defp add_step(state, branch, step),
    do: %{state | steps: Map.update(state.steps, branch, [step], &[step | &1])}

  defp apply_transition(journal, {:new_call, fields, _prepare?}),
    do: Journal.project_call(journal, fields)

  defp apply_transition(journal, {:records, records}), do: Journal.fold_unstored(journal, records)
  defp apply_transition(journal, {:catch_up, _key}), do: journal
  defp apply_transition(journal, :unchanged), do: journal

  defp waiting_outcome(state) do
    records =
      for {key, {_group, entry}} <- state.reached,
          is_nil(Journal.outcome(state.journal, key)),
          do: entry

    {:waiting, Journal.to_calls(state.journal, records)}
  end

  defp result(state, outcome) do
    groups = Enum.group_by(Map.values(state.reached), &elem(&1, 0), &elem(&1, 1))
    not_reached = state.journal.calls |> Map.drop(Map.keys(state.reached)) |> Map.values()

    %Segment{
      recorded: state.recorded,
      outcome: outcome,
      ending: ending(outcome, state.recorded.ended),
      reused: calls_with_outcomes(groups[:reused], state),
      new_calls: calls_with_outcomes(groups[:new_calls], state),
      pending: calls_with_outcomes(groups[:pending], state),
      not_reached: calls_with_outcomes(not_reached, state),
      steps: Map.new(state.steps, fn {branch, steps} -> {branch, Enum.reverse(steps)} end)
    }
  end

  defp ending(_outcome, nil), do: :current
  defp ending({:continued, state}, {:continued, state}), do: :same
  defp ending({:returned, value}, {:returned, value}), do: :same
  defp ending({:returned, value}, {:returned, _value}), do: {:different_value, value}
  defp ending({:continued, state}, _ended), do: {:different_state, state}
  defp ending({:waiting, _calls}, _ended), do: :not_reached
  defp ending(outcome, _ended), do: outcome

  defp calls_with_outcomes(records, state) do
    state.journal
    |> Journal.to_calls(records || [])
    |> Enum.map(&Journal.with_outcome(&1, state.journal))
  end

  defp reply(state, ref, value) do
    case Callback.ok(fn -> state.adapter.reply(state.handle, ref, value) end, "runtime reply/3") do
      :ok -> {:ok, state}
      {:error, diagnostic} -> {:error, {:runtime, :reply, diagnostic}}
    end
  end
end
