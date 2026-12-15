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
  `preview/2` with `commit_edit/1` or `select_next_version/1` to replace
  a run's code.
  """

  alias Sturdy.Call
  alias Sturdy.Journal
  alias Sturdy.Journal.Record
  alias Sturdy.Journal.Selection
  alias Sturdy.Key
  alias Sturdy.Preview
  alias Sturdy.Worker
  alias Sturdy.Store

  @doc """
  Sends `value` to the oldest `Sturdy.Program.next_signal/2` call waiting
  on `topic`. If no call is waiting, the journal buffers the signal, even
  before the first worker starts. Signals recorded after the run returns
  have no effect.

  The topic and optional `:id` must be UTF-8 strings. The program receives
  `value` in the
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

  The first value recorded for each field wins, including values from
  `c:Sturdy.Handler.prepare/2`. If two attempts submit different jobs,
  only one ID survives. Use the same idempotency key on every attempt.

  Call it from `c:Sturdy.Handler.dispatch/2` or any other process, with or
  without a running worker. Returns `:ok` once the store accepts the
  append, even if every field already had a value, or `{:error, reason}`
  if the append fails.

  Raises `ArgumentError` for invalid data or a call you can't update.
  Only recorded external calls are writable. Calls from `prepare/2` and
  previews are read-only.
  """
  @spec put_data(Call.t(), map()) :: :ok | {:error, term()}
  def put_data(%Call{} = call, data) when is_map(data) do
    store = recorded_call!(call, "Sturdy.put_data/2")
    record = Record.data(call.segment, call.key, handler_json(data))
    append_outside(store, call.run_id, record)
  end

  def put_data(%Call{}, _data), do: raise(ArgumentError, "handler data must be a map")

  @doc """
  Records the outcome of an external call. Pass `{:ok, value}` or
  `{:error, reason}` with a [journal payload](Sturdy.Program.html#module-journal-payloads).
  Optionally pass `deps:` with a list of [dependency IDs](Sturdy.Handler.html#module-dependency-ids).

  Use this when work finishes after `c:Sturdy.Handler.dispatch/2` returns
  `:pending`. Any process can complete the call, even if the worker has
  stopped. Pass the call from `dispatch/2`, a `{:waiting, calls}` event,
  or a journal read with `journal/3` or `journals/2`. Sturdy notifies
  a running worker.

  The first outcome in journal order wins, so a late completion, such as
  one that arrives after a timeout, leaves the call's outcome unchanged.
  Returns `:ok` once the store accepts the record, or `{:error, reason}`
  if the append fails. Check the journal before retrying a write whose
  commit status is unknown.

  Raises `ArgumentError` for an invalid outcome or `deps:` value, or for
  a call you can't update. Calls from `prepare/2` and previews are
  read-only. Use `signal/5` to answer a signal wait.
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
          "#{function} needs a recorded call from dispatch/2, a waiting event, or the journal. " <>
            "Calls from prepare/2 and previews are read-only."
  end

  defp recorded_call!(%Call{kind: :call, store: store}, _function), do: store

  defp recorded_call!(%Call{kind: :next_signal}, function) do
    raise ArgumentError, "#{function} cannot answer a signal wait. Use Sturdy.signal/5."
  end

  defp recorded_call!(%Call{kind: kind}, function) do
    raise ArgumentError,
          "#{function} accepts only external calls, got #{inspect(kind)}"
  end

  @doc """
  Reads the current segment of a run. Use `journal.program_version` to
  choose the code to resume, `journal.ended` to check for a return value,
  and `Sturdy.Journal.calls/1` to inspect the recorded calls.

  An empty journal returns `{:ok, journal}` with `segment: 1` and `count: 0`.
  Until the first worker records the input, `journal.input` is `:unrecorded`,
  even if signals or edits have already arrived.

  Pass `segment: n` to read an earlier segment as it was when it ended.
  Segment numbers start at 1. If the run hasn't reached segment `n`,
  this function returns `{:error, :unknown_segment}`.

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
  Reads and folds the journal once and returns the segments in order,
  with the current segment last. Each journal lists the versions selected
  for that segment and shows how it ended. Returns the same errors as
  `journal/3` apart from `:unknown_segment`.
  """
  @spec journals(Store.t(), term()) ::
          {:ok, [Journal.t(), ...]}
          | {:error, {:store, :load, term()} | {:journal, String.t()}}
  def journals(store, run_id) do
    with {:ok, journals, _cursor} <- Journal.load_segments(store, run_id),
         do: {:ok, journals}
  end

  @doc """
  Runs replacement code against a copy of the journal. The returned
  `Sturdy.Preview` contains a `Sturdy.Preview.Segment` for each segment
  previewed. Review the report before passing it to `commit_edit/1`
  or `select_next_version/1`.

  The preview leaves the stored journal unchanged and skips handler
  dispatch. Under `Sturdy.Runtime.Process`, direct I/O in the program
  can still have side effects.

  Pass the options you would use to start the replacement worker (see
  `Sturdy.Worker`). Set `:program_version` to the replacement's label.
  The preview ignores worker-only options such as `:handler` and `:owner`.

  Each segment uses its recorded input. Before the first worker starts,
  the preview uses `:input`, which defaults to `nil`. While the first
  segment is unfinished, supplying a different input returns
  `{:error, {:input_mismatch, supplied, recorded}}`.

  The second argument accepts two options.

    * `from:` defaults to the current segment. Pass a positive segment
      number to preview that segment and each one through the current
      segment, in order. Each starts a fresh runtime. A number beyond
      the current segment returns `{:error, :unknown_segment}`.
    * `timeout:` sets a separate time limit for each segment. Pass a
      non-negative integer in milliseconds or `:infinity`.
      The default is 30 seconds. The preview checks the deadline while
      waiting for program events. Slow runtime callbacks, including
      cleanup, can delay the return.

  Invalid options raise `ArgumentError`.

  See `Sturdy.Preview` for the report and for the errors a preview returns.
  """
  @spec preview(keyword(), keyword()) :: Preview.result()
  def preview(options, preview_opts \\ []), do: Preview.run(options, preview_opts)

  @doc """
  Previews a single segment and returns its `Sturdy.Preview.Segment`
  report. To reconstruct the order of calls in each branch, supply the
  code selected for that segment and read the report's `steps`.

  Accepts the same worker options as `preview/2` and only `timeout:` in
  `preview_opts`. The same errors apply, including `{:error, :unknown_segment}`
  if the run hasn't reached the requested segment. You can't commit a
  single-segment report.
  """
  @spec preview_segment(keyword(), pos_integer(), keyword()) :: Preview.segment_result()
  def preview_segment(options, segment, preview_opts \\ []),
    do: Preview.run_segment(options, segment, preview_opts)

  @doc """
  Commits the preview's `:program_version` label for the current segment
  if its journal cursor still matches the journal head. It cancels a
  version selected with `select_next_version/1`.

  Review the last report in `preview.segments` first. You can commit
  even if the preview raised or crashed. Give each version of the code
  an immutable label.

  Stop the run's worker before calling this. The commit fences journal writes
  from earlier claims. An earlier worker reports `:fenced` and stops when it
  observes the edit or the store rejects its next write. External work already
  dispatched can continue.

  If a record arrived after the preview, the commit returns
  `{:error, :stale_preview}`. Preview again and retry. On success, start the
  replacement worker with the same build and runtime settings you
  previewed. Sturdy checks the version label against the journal at startup.

  The commit records only the version. If no worker has started the run,
  the journal has no input yet, so start the first worker with the same
  `:input` the preview used. Sturdy can't check it.

  The following errors also return `{:error, reason}`.

    * `:same_program_version` if the current segment already uses this version.
    * `:already_returned` if the run has returned.
    * `:unsupported` if the store doesn't implement `c:Sturdy.Store.commit_edit/4`.
    * `{:journal, message}` for invalid journal metadata.
    * `:invalid_edit_result` if the store's `commit_edit/4` returns a value
      other than `:ok` or `{:error, reason}`.

  After a storage error, check the journal to see whether the edit took effect.
  """
  @spec commit_edit(Preview.t()) :: :ok | {:error, term()}
  def commit_edit(%Preview{store: store, run_id: run_id} = preview) do
    with :ok <- Store.commit_edit(store, run_id, preview.cursor, preview.program_version),
         do: notify_workers(store, run_id)
  end

  @doc """
  Selects the preview's `:program_version` for the next segment. The
  current worker keeps running. Read `Sturdy.Journal.next_version/1` to
  check the selection. To cancel it, preview the current version and
  select it again. This works on stores without edit support.

  If the version changes at `Sturdy.Program.continue_as_new/1`, the worker
  sends `{:continued, segment, state}` and then `{:next_version, version}`
  to its owner. Wait for the worker to exit before starting its replacement.

  The preview runs the replacement with the current segment's recorded
  input. The next segment may receive different state. Check that the
  replacement accepts the state the current code can pass to
  `Sturdy.Program.continue_as_new/1`.

  Returns `:ok` on success or `{:error, reason}` on failure.

    * `:stale_selection` means another selection or edit took effect
      after the preview. Preview again.
    * `:segment_ended` means the run moved to another segment. Preview
      that segment before selecting a version.
    * `:same_program_version` means the next segment would already start
      with this version.
    * `:already_returned` means the run has returned.

  Retrying with the same preview returns the original decision, even if
  the run has moved on. After a storage error, retry that preview. An empty
  or invalid version label raises `ArgumentError` before any write.
  """
  @spec select_next_version(Preview.t()) :: :ok | {:error, term()}
  def select_next_version(%Preview{store: store, run_id: run_id} = preview) do
    Selection.select(store, run_id, preview.selection, preview.program_version)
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
