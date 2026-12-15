defmodule Sturdy do
  @moduledoc """
  Runs durable Elixir programs. When an unfinished run restarts, Sturdy
  runs the program from the top and reuses recorded outcomes for matching
  calls. If the run already returned, Sturdy reports its stored return value.
  Handlers can receive unfinished calls again and must resume or deduplicate
  their work.

  Start a worker with `Sturdy.Worker.start_link/1` and use `Sturdy.Program` for
  durable calls inside the program. The host supplies a `Sturdy.Store` and
  chooses a `Sturdy.Runtime`. Use `journal/3` to read a run, and
  `preview_edit/1` with `commit_edit/1` to replace a run's code.
  """

  alias Sturdy.Call
  alias Sturdy.Journal
  alias Sturdy.Journal.Record
  alias Sturdy.Key
  alias Sturdy.Preview
  alias Sturdy.Worker
  alias Sturdy.Store

  @doc """
  Records a signal on `topic`. The signal goes to the oldest
  `Sturdy.Program.next_signal/2` call waiting on `topic`. If none is waiting,
  the signal is buffered until one arrives. The topic and the optional `:id`
  must be UTF-8 strings. The program receives `value` in the
  [journal payload format](Sturdy.Program.html#module-journal-payloads).
  An invalid value raises `ArgumentError`.

  Supply a stable `id:` for any signal your application may retry. Retry
  with the same ID, topic, and value. The first signal recorded with an ID
  in a run determines its topic and value. Every send without an ID
  records a separate signal.

  A running worker on this or a connected node is notified after the append.
  Use the same store descriptor on each node. A worker waiting for an
  outside result also checks the journal periodically to recover missed
  notifications.

  Returns `:ok` when the store accepts the append, including a retry with
  the same ID, or `{:error, reason}` on append failure. An append failure
  can leave the commit status unknown.
  """
  @spec signal(Store.t(), term(), String.t(), term(), keyword()) :: :ok | {:error, term()}
  def signal(store, run_id, topic, value, opts \\ []) do
    validate_string!(topic, "signal topic")
    opts = Keyword.validate!(opts, [:id])
    record = %{"type" => "signal", "topic" => topic, "value" => signal_json(value)}

    record =
      case Keyword.fetch(opts, :id) do
        {:ok, id} ->
          validate_string!(id, "signal ID")
          Map.put(record, "id", id)

        :error ->
          record
      end

    append_outside(store, run_id, record)
  end

  @doc """
  Saves fields a handler learns about a call's external work, such as the
  ID of a submitted job. Data must be a map in the
  [journal payload format](Sturdy.Program.html#module-journal-payloads). A later
  dispatch of the call receives the saved fields in `call.data`.

  Each field keeps the first value recorded for it, including a value from
  `c:Sturdy.Handler.prepare/2`. A later value for the same field is
  ignored, so a handler from an earlier attempt can't replace the job ID a
  later one saved. Every attempt must therefore submit the same work, for
  example with an idempotency key chosen in `prepare/2`, so that it learns
  the same IDs.

  Call it from `c:Sturdy.Handler.dispatch/2` or any other process, with or
  without a running worker. Returns `:ok` once the store accepts the
  append, even if every field already had a value, or `{:error, reason}`
  if the append fails.

  Raises `ArgumentError` for invalid data, an unrecorded call such as one
  passed to `prepare/2` or one from a preview, or a wait, sleep, or clock read.
  """
  @spec put_data(Call.t(), map()) :: :ok | {:error, term()}
  def put_data(%Call{} = call, data) when is_map(data) do
    store = recorded_call!(call, "Sturdy.put_data/2")
    record = Record.data(call.segment, call.key, handler_json(data))
    append_outside(store, call.run_id, record)
  end

  def put_data(%Call{}, _data), do: raise(ArgumentError, "handler data must be a map")

  @doc """
  Records the outcome of a `Sturdy.Program.call/3` in the journal. Pass
  `{:ok, value}` or `{:error, reason}` with a
  [journal payload](Sturdy.Program.html#module-journal-payloads), and
  `deps:` with a list of strings to attach
  [dependency IDs](Sturdy.Handler.html#module-dependency-ids).

  Use it for work that finishes after `c:Sturdy.Handler.dispatch/2`
  returns. A handler that has the outcome when `dispatch/2` runs returns
  it instead. Pass the call the handler received, or one from a `:waiting`
  event or `Sturdy.Journal.call/2`, such as for a value a person supplies.
  It works from any process, with or without a running worker, and
  notifies a running worker.

  The first outcome in journal order wins, so a late completion, such as
  one that arrives after a timeout, leaves the call's outcome unchanged.
  Returns `:ok` once the store accepts the record, or `{:error, reason}`
  if the append fails. Check the journal before retrying a write whose
  commit status is unknown.

  Raises `ArgumentError` for an invalid outcome or `deps:` value, for a
  call that isn't recorded, such as one passed to `prepare/2` or one from
  a preview, and for a wait, sleep, or clock read. Answer a wait with
  `signal/5`.
  """
  @spec complete(Call.t(), {:ok, term()} | {:error, term()}, keyword()) :: :ok | {:error, term()}
  def complete(%Call{} = call, outcome, opts \\ []) do
    store = recorded_call!(call, "Sturdy.complete/3")
    deps = deps!(opts)
    outcome = completion!(outcome, deps)

    append_outside(
      store,
      call.run_id,
      Record.result(call.segment, call.key, outcome, deps)
    )
  end

  defp recorded_call!(%Call{store: nil}, function) do
    raise ArgumentError,
          "#{function} needs a recorded call; calls passed to prepare/2 and calls in a " <>
            "preview aren't recorded"
  end

  defp recorded_call!(%Call{kind: :call, store: store}, _function), do: store

  defp recorded_call!(%Call{kind: kind}, function) do
    raise ArgumentError,
          "#{function} accepts only a :call, got a #{inspect(kind)}; answer a wait with " <>
            "Sturdy.signal/5"
  end

  @doc """
  Reads the run's current segment. Use it to find the program version to
  resume with (`journal.program_version`), whether the program has returned
  (`journal.ended`), and its calls (`Sturdy.Journal.calls/1`,
  `Sturdy.Journal.pending/1`, and `Sturdy.Journal.call/2`).

  Pass `segment: n` to read an earlier segment instead, as it was when it
  ended. Its `ended` field says how the segment ended. A segment the run
  hasn't reached returns `{:error, :unknown_segment}`.

  Returns `{:error, {:store, :load, reason}}` if the store read fails or
  `{:error, {:journal, message}}` for invalid journal metadata, the same
  reasons a worker reports.
  """
  @spec journal(Store.t(), term(), keyword()) ::
          {:ok, Journal.t()}
          | {:error, :unknown_segment | {:store, :load, term()} | {:journal, String.t()}}
  def journal(store, run_id, opts \\ []) do
    case Keyword.validate!(opts, [:segment]) do
      [segment: segment] when is_integer(segment) and segment > 0 ->
        with {:ok, [journal], _cursor} <- Journal.load_segments(store, run_id, segment, segment),
             do: {:ok, journal}

      [segment: segment] ->
        raise ArgumentError, ":segment must be a positive integer, got: #{inspect(segment)}"

      [] ->
        with {:ok, journal, _cursor} <- Journal.load(store, run_id), do: {:ok, journal}
    end
  end

  @doc """
  Runs replacement code against a copy of the run's journal and returns a
  `Sturdy.Preview` report. The preview leaves the stored journal unchanged
  and skips handler dispatch. Under `Sturdy.Runtime.Process`, direct I/O
  in the program can still have side effects. Pass the report to
  `commit_edit/1` to apply the edit.

  Takes the worker's options (see `Sturdy.Worker`), so one list can preview
  the edit, then start the replacement worker after the commit. It uses
  `:run_id`, `:store`, `:entry`, `:runtime`, `:input`, and
  `:program_version`, the version of the replacement code. Options that
  only affect a running worker, such as `:handler` and `:owner`, are
  ignored. Unknown options and a missing required option raise
  `ArgumentError`.

  `preview_opts` takes `timeout:`, a non-negative integer in milliseconds
  or `:infinity`. An invalid timeout raises `ArgumentError`. The default is
  30 seconds, starting after the journal loads. The preview checks the
  deadline while waiting for program events. Slow runtime callbacks,
  including cleanup, can delay the return.

  See `Sturdy.Preview` for the report and for the errors a preview returns.
  """
  @spec preview_edit(keyword(), keyword()) :: Preview.result()
  def preview_edit(options, preview_opts \\ []), do: Preview.run(options, preview_opts)

  @doc """
  Commits the preview's `:program_version` label if its journal cursor
  still matches the journal head.

  This function doesn't check `preview.outcome`, so review it before you
  pass the preview in. Give each version of the code an immutable label.

  Stop the run's worker before calling this. The commit fences journal writes
  from earlier claims. An earlier worker reports `:fenced` and stops when it
  observes the edit or the store rejects its next write. External work already
  dispatched can continue.

  If a record arrived after the preview, the commit returns
  `{:error, :stale_preview}`. Preview again and retry. On success, start the
  replacement worker with the same build and runtime settings you
  previewed. Sturdy checks the version label against the journal at startup.

  Returns `{:error, :same_program_version}` if the run already selects the
  preview's `:program_version`, `{:error, :already_returned}` if the run
  has returned,
  `{:error, :unsupported}` if the store doesn't implement
  `c:Sturdy.Store.commit_edit/4`, `{:error, {:journal, message}}` for
  invalid journal metadata, and `{:error, :invalid_edit_result}` if the
  store's `commit_edit/4` returns something other than `:ok` or
  `{:error, reason}`. A storage error is returned as `{:error, reason}` and
  can leave the commit status unknown.
  """
  @spec commit_edit(Preview.t()) :: :ok | {:error, term()}
  def commit_edit(%Preview{store: store, run_id: run_id} = preview) do
    with :ok <- Store.commit_edit(store, run_id, preview.cursor, preview.program_version),
         do: notify_workers(store, run_id)
  end

  defp deps!(opts), do: opts |> Keyword.validate!(deps: []) |> Keyword.fetch!(:deps)

  defp completion!({status, value}, deps) when status in [:ok, :error] do
    unless Key.dependency_ids?(deps) do
      raise ArgumentError, "completion dependencies must be a list of strings"
    end

    {status, handler_json(value)}
  end

  defp completion!(_outcome, _deps),
    do: raise(ArgumentError, "completion must be {:ok, value} or {:error, reason}")

  defp handler_json(value) do
    Key.json(value)
  rescue
    error in ArgumentError ->
      reraise ArgumentError,
              "invalid handler payload (#{Exception.message(error)})",
              __STACKTRACE__
  end

  defp signal_json(value) do
    Key.json(value)
  rescue
    error in ArgumentError ->
      reraise ArgumentError, "invalid signal value: " <> Exception.message(error), __STACKTRACE__
  end

  defp validate_string!(value, field) do
    unless is_binary(value) and String.valid?(value) do
      raise ArgumentError, "#{field} must be a UTF-8 string"
    end
  end

  defp append_outside(store, run_id, record) do
    with {:ok, nil} <- Store.append(store, run_id, [record], nil),
         do: notify_workers(store, run_id)
  end

  defp notify_workers(store, run_id) do
    Worker.notify(store, run_id)
    :erpc.multicast(Node.list(:connected), Worker, :notify, [store, run_id])
    :ok
  end
end
