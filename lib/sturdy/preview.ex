defmodule Sturdy.Preview do
  @moduledoc """
  The report from `Sturdy.preview_edit/1`, which runs replacement code
  against a copy of a run's journal. The preview leaves the stored journal
  unchanged and skips handler dispatch.
  Program code can still cause side effects that bypass `Sturdy.Program`,
  such as writing a file under `Sturdy.Runtime.Process`.

  Preview suspends queued waits as an edit would. When a new or suspended wait
  reaches a buffered signal, the preview consumes that signal in its
  private copy of the journal. Any call without an outcome stops its branch.
  A new `Sturdy.Program.now/0` call stops its branch and appears in `new_calls`.
  A `now/0` call that an earlier attempt recorded without a result reuses
  the call record's `at` time and lets the branch continue.

  `outcome` is `{:returned, value}`, `{:continued, state}` (the program
  called `Sturdy.Program.continue_as_new/1`), `{:raised, message}`,
  `{:crashed, reason}`, or `{:waiting, calls}`. The waiting outcome lists
  the calls that blocked the preview, in branch and position order.

  The preview uses the journal snapshot and does not simulate deadline expiry.
  An overdue external call can appear in `pending`. On resume, a timeout
  or another outcome can let the worker reach calls beyond this report.

  The report puts each call, as a `Sturdy.Call`, into one of four lists,
  based on what the journal held when the preview reached the call:

    * `reused`: calls that used a recorded outcome or a clock read's
      recorded timestamp.
    * `new_calls`: calls the preview reached that had neither an outcome
      nor a `call` record.
    * `pending`: recorded calls that lacked an outcome when the preview
      reached them, such as recorded external calls or suspended waits.
    * `not_reached`: stored calls the preview did not reach.

  Each call includes its outcome if the preview knows it. A new or suspended
  wait that takes a buffered signal shows the signal's value in `outcome`
  and stays in `new_calls` or `pending`, respectively. The journal doesn't
  show whether a pending call's external work is still active.

  `run_id` and `program_version` identify the edit. The `store` and `cursor`
  fields are internal. Pass the original report to `Sturdy.commit_edit/1`
  to apply the edit against this snapshot.

  Each list is ordered by branch and position. A call the journal holds
  comes from its `call` record. For a new call, or one answered before it
  was recorded, the entry describes the current request, with `at` set to
  `nil` and empty `data`.

  ## Errors

  `Sturdy.preview_edit/1` returns `{:error, reason}` when the preview can't
  produce a report:

    * `:timeout`: the preview observed that its deadline had passed.
    * `{:store, :load, reason}`: the journal read failed.
    * `{:journal, message}`: the journal has invalid metadata.
    * `{:input_mismatch, supplied, recorded}`: the supplied `:input`
      differs from the unfinished first segment's recorded input.
    * `{:start, reason}`: the runtime failed to start.
    * `{:runtime, :reply, diagnostic}`: the runtime's `reply/3` failed.
    * `{:preview_process, reason}`: the preview process failed.

  If stopping the runtime fails, the result is
  `{:error, {:cleanup, result, diagnostic}}`, where `result` is the report
  or error the preview reached.
  """

  alias Sturdy.Branches
  alias Sturdy.Call
  alias Sturdy.Callback
  alias Sturdy.Journal
  alias Sturdy.Replay
  alias Sturdy.Runtime
  alias Sturdy.Store

  @type t :: %__MODULE__{
          run_id: term(),
          program_version: String.t(),
          store: Store.t(),
          cursor: term(),
          outcome:
            Runtime.program_outcome()
            | {:continued, Runtime.json_value()}
            | {:waiting, [Call.t()]},
          reused: [Call.t()],
          new_calls: [Call.t()],
          pending: [Call.t()],
          not_reached: [Call.t()]
        }

  @derive {Inspect, except: [:store]}
  defstruct [
    :run_id,
    :program_version,
    :store,
    :cursor,
    :outcome,
    reused: [],
    new_calls: [],
    pending: [],
    not_reached: []
  ]

  @type failure ::
          :timeout
          | {:store, :load, term()}
          | {:journal, String.t()}
          | {:input_mismatch, term(), term()}
          | {:start, term()}
          | {:runtime, :reply, String.t()}
          | {:preview_process, term()}

  @typedoc "The preview report or an execution or cleanup error."
  @type result ::
          {:ok, t()}
          | {:error, failure()}
          | {:error, {:cleanup, {:ok, t()} | {:error, failure()}, String.t()}}

  @doc false
  @spec run(keyword(), keyword()) :: result()
  def run(options, preview_opts) do
    options = Sturdy.Worker.validate_options!(options)
    timeout = preview_opts |> Keyword.validate!(timeout: 30_000) |> Keyword.fetch!(:timeout)

    unless timeout == :infinity or (is_integer(timeout) and timeout >= 0) do
      raise ArgumentError,
            ":timeout must be a non-negative integer or :infinity, got: #{inspect(timeout)}"
    end

    store = Keyword.fetch!(options, :store)
    run_id = Keyword.fetch!(options, :run_id)
    input = Sturdy.Worker.supplied_input(options)

    with {:ok, journal, cursor} <- Journal.load(store, run_id),
         :ok <- Journal.check_input(journal, input) do
      preview = %__MODULE__{
        run_id: run_id,
        program_version: Keyword.fetch!(options, :program_version),
        store: store,
        cursor: cursor
      }

      execute(journal, options, Journal.program_input(journal, input), timeout, preview)
    end
  end

  defp execute(journal, options, input, timeout, preview) do
    caller = self()
    deadline = deadline(timeout)
    runtime = Keyword.fetch!(options, :runtime)
    entry = Keyword.fetch!(options, :entry)

    {pid, monitor} =
      spawn_monitor(fn ->
        state = %{
          journal: Journal.preview_snapshot(journal),
          preview: preview,
          branches: Branches.new(),
          reached: %{},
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

      {:fork, children, branches} ->
        reply(%{state | branches: branches}, ref, children)

      {:reply, value, branches} ->
        reply(%{state | branches: branches}, ref, value)

      {:call, plan, branches} ->
        journal = apply_transition(state.journal, plan.transition)
        reached = Map.put(state.reached, plan.entry["key"], {plan.report, plan.entry})
        state = %{state | journal: journal, reached: reached}

        case Replay.resolve(plan, journal, branches) do
          {:reply, value, branches} -> reply(%{state | branches: branches}, ref, value)
          {:wait, branches} -> {:ok, %{state | branches: branches}}
        end
    end
  end

  defp apply_transition(journal, {:new_call, fields, _prepare?}),
    do: Journal.project_call(journal, fields)

  defp apply_transition(journal, {:records, records}), do: Journal.fold(journal, records)
  defp apply_transition(journal, {:catch_up, _key}), do: journal
  defp apply_transition(journal, :unchanged), do: journal

  defp waiting_outcome(state) do
    records =
      for {key, {_group, entry}} <- state.reached,
          is_nil(Journal.outcome(state.journal, key)),
          do: entry

    {:waiting, Journal.to_calls(state.journal, records, nil)}
  end

  defp result(state, outcome) do
    groups = Enum.group_by(Map.values(state.reached), &elem(&1, 0), &elem(&1, 1))
    not_reached = state.journal.calls |> Map.drop(Map.keys(state.reached)) |> Map.values()

    %{
      state.preview
      | outcome: outcome,
        reused: calls_with_outcomes(groups[:reused], state),
        new_calls: calls_with_outcomes(groups[:new_calls], state),
        pending: calls_with_outcomes(groups[:pending], state),
        not_reached: calls_with_outcomes(not_reached, state)
    }
  end

  defp calls_with_outcomes(records, state) do
    state.journal
    |> Journal.to_calls(records || [], nil)
    |> Enum.map(&Journal.with_outcome(&1, state.journal))
  end

  defp reply(state, ref, value) do
    case Callback.ok(fn -> state.adapter.reply(state.handle, ref, value) end, "runtime reply/3") do
      :ok -> {:ok, state}
      {:error, diagnostic} -> {:error, {:runtime, :reply, diagnostic}}
    end
  end
end
