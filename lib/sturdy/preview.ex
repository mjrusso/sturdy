defmodule Sturdy.Preview do
  @moduledoc """
  The report from `Sturdy.preview/2`, which runs replacement code against
  a copy of a run's journal. The preview leaves the stored journal
  unchanged and skips handler dispatch. Program code can still cause side
  effects that bypass `Sturdy.Program`, such as writing a file under
  `Sturdy.Runtime.Process`.

  `run_id` identifies the run and `program_version` names the replacement.
  `segments` lists the `Sturdy.Preview.Segment` reports in order, with the
  current segment last. The `store`, `cursor`, and `selection` fields are internal.

  Review the report from `current/1` before choosing when to apply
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
  alias Sturdy.Options
  alias Sturdy.Preview.Segment
  alias Sturdy.Replay
  alias Sturdy.Store

  @type t :: %__MODULE__{
          run_id: term(),
          program_version: String.t(),
          segments: [Segment.t(), ...],
          diverges_at: pos_integer() | nil,
          unknown_at: pos_integer() | nil,
          store: Store.t(),
          cursor: term(),
          selection: term()
        }

  @enforce_keys [:run_id, :program_version, :store, :cursor, :selection, :segments]
  @derive {Inspect, except: [:store, :cursor, :selection]}
  defstruct @enforce_keys ++ [diverges_at: nil, unknown_at: nil]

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

  @doc """
  Returns the report for the segment that was current when the preview
  read the journal. Its number is `current(preview).recorded.segment`.
  """
  @spec current(t()) :: Segment.t()
  def current(%__MODULE__{segments: segments}), do: List.last(segments)

  @doc false
  @spec run(keyword(), keyword()) :: result()
  def run(options, preview_opts) do
    options = Options.worker!(options)
    preview_opts = Options.preview!(preview_opts, from: nil)

    segments =
      case preview_opts.from do
        nil ->
          nil

        from ->
          positive!(from, ":from")
          {from, nil}
      end

    with {:ok, journals, cursor} <- load(options, segments),
         current = List.last(journals),
         {:ok, reports} <- run_segments(journals, options, preview_opts.timeout) do
      {:ok,
       %__MODULE__{
         run_id: options.run_id,
         program_version: options.program_version,
         segments: reports,
         diverges_at: first_segment(reports, :different),
         unknown_at: first_segment(reports, :unknown),
         store: options.store,
         cursor: cursor,
         selection: Selection.request(current)
       }}
    end
  end

  @doc false
  @spec run_segment(keyword(), pos_integer(), keyword()) :: segment_result()
  def run_segment(options, segment, preview_opts) do
    options = Options.worker!(options)
    preview_opts = Options.preview!(preview_opts, [])
    positive!(segment, "the segment")

    with {:ok, [journal], _cursor} <- load(options, {segment, segment}),
         do: execute(journal, options, preview_opts.timeout)
  end

  defp positive!(value, _name) when is_integer(value) and value > 0, do: :ok

  defp positive!(_value, name),
    do: raise(ArgumentError, "#{name} must be a positive integer")

  # The current segment's journal, or the journals of segment `from`
  # through segment `to` (the current one when `to` is nil).
  defp load(options, nil) do
    with {:ok, current, cursor} <-
           Journal.load(options.store, options.run_id),
         do: checked([current], cursor, options.input)
  end

  defp load(options, {from, to}) do
    with {:ok, journals, cursor} <- Journal.load_segments(options.store, options.run_id, from, to),
         do: checked(journals, cursor, options.input)
  end

  defp checked(journals, cursor, input) do
    with :ok <- Journal.check_input(List.last(journals), input), do: {:ok, journals, cursor}
  end

  defp run_segments(segments, options, timeout) do
    segments
    |> Enum.reduce_while({:ok, []}, fn journal, {:ok, reports} ->
      case execute(journal, options, timeout) do
        {:ok, report} -> {:cont, {:ok, [report | reports]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, reports} -> {:ok, Enum.reverse(reports)}
      error -> error
    end
  end

  defp first_segment(reports, ending) do
    Enum.find_value(reports, &if(&1.ending == ending, do: &1.recorded.segment))
  end

  defp execute(journal, options, timeout) do
    input = Journal.program_input(journal, options.input)
    deadline = deadline(timeout)

    # Sending the recorded journals back from separate processes would
    # duplicate the signal history shared by successive segments.
    recorded = %{journal | store: nil}
    snapshot = Journal.preview_snapshot(recorded)
    caller = self()
    runtime = options.runtime
    entry = options.entry

    {pid, monitor} =
      spawn_monitor(fn ->
        state = %{
          journal: snapshot,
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
        report(result, recorded)

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        {:error, {:preview_process, reason}}
    end
  end

  defp report({:ok, fields}, recorded) do
    ending = ending(fields.outcome, recorded.ended)
    {:ok, struct!(Segment, Map.merge(fields, %{recorded: recorded, ending: ending}))}
  end

  defp report({:error, {:cleanup, result, diagnostic}}, recorded),
    do: {:error, {:cleanup, report(result, recorded), diagnostic}}

  defp report({:error, _reason} = error, _recorded), do: error

  defp run_preview(state, {adapter, _opts} = runtime, entry, input) do
    case Callback.start_runtime(runtime, entry, input) do
      {:ok, handle} ->
        run_attempt(Map.merge(state, %{adapter: adapter, handle: handle}))

      {:error, reason} ->
        {:error, {:start, reason}}
    end
  end

  defp run_attempt(state) do
    result =
      case Callback.invoke(fn -> loop(state) end) do
        {:ok, result} -> result
        {:error, diagnostic} -> {:error, {:preview_process, diagnostic}}
      end

    case Callback.stop_runtime(state.adapter, state.handle) do
      :ok -> result
      {:error, diagnostic} -> {:error, {:cleanup, result, diagnostic}}
    end
  end

  defp deadline(:infinity), do: :infinity

  defp deadline(timeout) when is_integer(timeout) and timeout >= 0,
    do: System.monotonic_time(:millisecond) + timeout

  @max_receive_timeout 0xFFFFFFFF

  defp loop(%{deadline: :infinity} = state), do: receive_event(state, :infinity)

  defp loop(state) do
    remaining = state.deadline - System.monotonic_time(:millisecond)

    if remaining <= 0,
      do: {:error, :timeout},
      else: receive_event(state, min(remaining, @max_receive_timeout))
  end

  defp receive_event(%{handle: handle, caller_monitor: monitor} = state, timeout) do
    receive do
      {:sturdy_call, ^handle, ref, request} ->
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

      {:sturdy_exit, ^handle, reason} ->
        case Replay.exit_reason(state.branches, reason) do
          {:start, _reason} = failure -> {:error, failure}
          outcome -> {:ok, result(state, outcome)}
        end

      {:DOWN, ^monitor, :process, _pid, _reason} ->
        exit(:normal)
    after
      timeout -> loop(state)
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
        {journal, group} = apply_transition(state.journal, plan)
        reached = Map.put(state.reached, plan.entry["key"], {group, plan.entry})
        state = %{state | journal: journal, reached: reached}
        state = add_step(state, plan.requester, {:call, plan.entry["key"]})

        case Replay.resolve(plan, journal, branches) do
          {:reply, value, branches} -> reply(%{state | branches: branches}, ref, value)
          {:wait, branches} -> {:ok, %{state | branches: branches}}
        end
    end
  end

  defp add_step(state, branch, step),
    do: %{state | steps: Map.update(state.steps, branch, [step], &[step | &1])}

  defp apply_transition(journal, %Replay{transition: :new_call, entry: fields}),
    do: {Journal.project_call(journal, fields), :new_calls}

  defp apply_transition(journal, %Replay{transition: {:recover_clock, record}}),
    do: {Journal.project_record(journal, record), :reused}

  defp apply_transition(journal, %Replay{transition: {:resume_wait, record}}),
    do: {Journal.project_record(journal, record), :pending}

  defp apply_transition(journal, %Replay{transition: :reuse}), do: {journal, :reused}

  defp apply_transition(journal, %Replay{transition: action}) when action in [:wait, :catch_up],
    do: {journal, :pending}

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

    %{
      outcome: outcome,
      reused: calls_with_outcomes(groups[:reused], state),
      new_calls: calls_with_outcomes(groups[:new_calls], state),
      pending: calls_with_outcomes(groups[:pending], state),
      not_reached: calls_with_outcomes(not_reached, state),
      steps: Map.new(state.steps, fn {branch, steps} -> {branch, Enum.reverse(steps)} end)
    }
  end

  defp ending(_outcome, nil), do: :current
  defp ending(outcome, outcome), do: :same
  defp ending({:waiting, _calls}, _ended), do: :unknown
  defp ending({:crashed, _reason}, _ended), do: :unknown
  defp ending(_outcome, _ended), do: :different

  defp calls_with_outcomes(records, state) do
    state.journal
    |> Journal.to_calls(records || [])
    |> Enum.map(&Journal.with_outcome(&1, state.journal))
  end

  defp reply(state, ref, value) do
    case Callback.reply(state.adapter, state.handle, ref, value) do
      :ok -> {:ok, state}
      {:error, diagnostic} -> {:error, {:runtime, :reply, diagnostic}}
    end
  end
end
