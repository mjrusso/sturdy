defmodule Sturdy.Journal do
  @moduledoc """
  One segment of a run's journal, folded in store order. Get one with
  `Sturdy.journal/3`, or every segment of a run with `Sturdy.journals/2`.

  Its public fields:

    * `run_id`.
    * `segment`: the segment's number, counting from 1.
    * `program_version`: the version the segment is selected to run.
    * `versions`: the versions selected for the segment, in order. A
      version can be replaced before a worker runs it. Each
      entry is `{version, index}`, where `index` is the position in the
      run's journal of the record that selected the version: a `start`,
      `edit`, or `continued` record. A call whose `Sturdy.Call` `index` is
      larger was first recorded under that version or a later one.
    * `input`: the segment's recorded input, or `:unrecorded` before the
      first worker starts the run.
    * `ended`: `{:continued, state}` once the program continued into the
      next segment, `{:returned, value}` once it returned, otherwise `nil`.
    * `count`: the number of records folded, across all segments. A
      journal of the same run with a larger `count` has read more records.

  Positions in the journal count from 0 across all segments. Read the
  calls with `calls/1`, `pending/1`, `call/2`, and `outcome/2`, and the
  buffered signals with `signals/1`. The other fields are internal.

  ## Segments

  A program that calls `Sturdy.Program.continue_as_new/1` ends its segment.
  The next segment starts with no calls and the given state as its input.
  Records that refer to a call (`call`, `result`, `data`, `timeout`, and
  `wait_resumed`) carry the `segment` they belong to, because call keys
  repeat across segments. The fold ignores such a record unless it belongs
  to the current segment.

  Buffered signals and signal IDs carry over to the next segment, which
  runs the version selected for it with a `next_version` record, or else
  the current version. Calls, outcomes, waits, and reservations don't
  carry over.

  ## Journal format

  The first worker writes `"format" => 1` in the `start` record.
  This version identifies the record layout and replay rules. It is
  independent of the program version and the call key version. Signals
  and edits can precede `start`. Preserve record order when exporting a run.
  Reading a `start` with a missing or unsupported format returns a journal error.

  ## Record types

    * `call`, before a call is made: `key`, `name`, `args`, `branch`,
      `position` (the call's index in its branch, for the edit preview),
      `deps`, `at` (milliseconds since the epoch), `timeout` (milliseconds
      or `nil`) and `exclusive` (resource name or `nil`, see
      `Sturdy.Program.call/3`).
      The handler may add `data`, including IDs for dispatch.
    * `result`: `key`, exactly one of `ok` or `error`, and `deps` (dependency
      IDs). Signal and timeout outcomes carry no dependency IDs.
    * `data`: `key` and a map of fields `Sturdy.put_data/2` adds to the
      call's `data`. A field keeps the first value recorded for it,
      including a value from the `call` record.
    * `signal`, sent from outside the run: `topic`, `value`, and an optional
      UTF-8 string `id` for retries. Only the first signal record with a
      given ID in the run can resolve a wait or be buffered.
    * `timeout`: `key`, appended when a call's deadline passes, or when the
      worker recovers after it passed.
    * `returned`: `value`, the program's return value as JSON, and
      `unused_calls`, the keys of stored calls its final attempt didn't
      reach.
    * `start`: `format`, `program_version`, and `input`, written by the first worker
      to claim the run. The first `start` record sets the input, and sets
      the version if no `edit` record set one first.
    * `edit`: selects a replacement `program_version` and cancels a
      pending `next_version` selection.
    * `wait_resumed`: `key`, appended when edited code reaches a wait the
      edit suspended.
    * `continued`: `segment` names the next segment and `state` supplies
      its input. Only a segment number exactly one greater than the
      current number starts a new segment.
    * `next_version`: requests a `program_version` for the next segment.
      The request's `segment` and `generation` must match the current
      segment and selection generation. The `generation` is a non-negative
      integer. Each request has a nonempty UTF-8 string `id`. Its required
      `replaces` field must match the pending selection's `id`, or be
      `null` if none is pending.
      A request for the version already selected for the next segment
      has no effect. Retries with the same `id` keep the first decision.

  Every `start`, `edit`, and `continued` record before the first
  `returned` advances the run's
  [program selection generation](Sturdy.Store.html#module-program-selection-generation),
  even when the record leaves the selected version and input unchanged.

  Unrecognized records leave the journal state unchanged except for `count`.
  The first `returned` record fixes the outcome and the set of untaken
  signals. Later records only increment `count`.

  ## Resolving calls and waits

  The first eligible outcome in record order wins. For most calls this is a
  `result` or `timeout` with the call's key. A wait (`sturdy.next_signal`) can
  also resolve with a signal. When recorded, an unresolved wait takes the
  oldest buffered signal on its topic or joins the topic queue. A new signal
  goes to the oldest queued wait on that topic or stays buffered.

  An `edit` suspends queued waits and leaves assigned signals in place.
  Signals and timeouts leave suspended waits pending. A direct `result`
  can still resolve one. A `wait_resumed` record lets the wait consume a
  buffered signal or rejoin the queue.
  """

  alias Sturdy.Call
  alias Sturdy.Journal.Record
  alias Sturdy.Journal.Selection
  alias Sturdy.Key

  defmodule InvalidRecord do
    @moduledoc false
    defexception [:message]
  end

  @wait "sturdy.next_signal"
  @keyed ~w(call result data timeout wait_resumed)

  @type outcome ::
          {:ok, Sturdy.Runtime.json_value()} | {:error, Sturdy.Runtime.json_value()} | :timeout

  @typedoc """
  A folded journal. Only `run_id`, `segment`, `program_version`,
  `versions`, `input`, `ended`, and `count` are public.
  """
  @type t :: %__MODULE__{
          run_id: term(),
          store: Sturdy.Store.t() | nil,
          segment: pos_integer(),
          count: non_neg_integer(),
          record_index: non_neg_integer() | nil,
          calls: %{String.t() => map()},
          holders: %{
            {String.t(), Key.branch(), non_neg_integer()} => {non_neg_integer(), Key.branch()}
          },
          outcomes: %{String.t() => {outcome(), [String.t()], non_neg_integer() | nil}},
          call_indexes: %{String.t() => non_neg_integer()},
          signals: %{
            String.t() =>
              :queue.queue({non_neg_integer(), pos_integer(), String.t() | nil, term()})
          },
          signal_ids: MapSet.t(String.t()),
          queued: %{String.t() => :queue.queue(String.t())},
          suspended: %{String.t() => String.t()},
          program_version: String.t() | nil,
          versions: [{String.t(), non_neg_integer()}],
          input: Sturdy.Runtime.json_value() | :unrecorded,
          selection_generation: non_neg_integer(),
          selection: {String.t(), String.t()} | nil,
          ended:
            {:continued, Sturdy.Runtime.json_value()}
            | {:returned, Sturdy.Runtime.json_value()}
            | nil,
          unused_calls: [String.t()] | nil
        }

  @derive {Inspect, only: [:run_id, :segment, :count, :program_version, :input, :ended]}
  defstruct run_id: nil,
            store: nil,
            segment: 1,
            count: 0,
            record_index: nil,
            calls: %{},
            holders: %{},
            outcomes: %{},
            call_indexes: %{},
            signals: %{},
            signal_ids: MapSet.new(),
            queued: %{},
            suspended: %{},
            program_version: nil,
            versions: [],
            input: :unrecorded,
            selection_generation: 0,
            selection: nil,
            ended: nil,
            unused_calls: nil

  @doc false
  @spec new(term(), Sturdy.Store.t() | nil) :: t()
  def new(run_id \\ nil, store \\ nil), do: %__MODULE__{run_id: run_id, store: store}

  @doc false
  @spec fold(t(), [map()]) :: t()
  def fold(journal, records) do
    elem(fold_decisions(journal, records), 0)
  rescue
    error in InvalidRecord -> reraise ArgumentError, error.message, __STACKTRACE__
  end

  @doc false
  # Folds records that aren't in the store, such as a preview's clock
  # results, with no journal index.
  @spec fold_unstored(t(), [map()]) :: t()
  def fold_unstored(journal, records) do
    Enum.reduce(records, journal, &(&2 |> advance(&1, nil) |> elem(0)))
  rescue
    error in InvalidRecord -> reraise ArgumentError, error.message, __STACKTRACE__
  end

  @doc false
  @spec load(Sturdy.Store.t(), term()) ::
          {:ok, t(), term()} | {:error, {:store, :load, term()} | {:journal, String.t()}}
  def load(store, run_id) do
    with {:ok, records, cursor} <- load_records(store, run_id),
         {:ok, journal} <- fold_loaded(records, run_id, store),
         do: {:ok, journal, cursor}
  end

  @doc false
  # The journals of segment `from` through segment `to`, or through the
  # current one when `to` is nil, in order, each ended one as it was when it
  # ended. Also returns the cursor after the last record. Every record is
  # folded, so a bad record fails the load whichever segments are kept.
  @spec load_segments(Sturdy.Store.t(), term(), pos_integer(), pos_integer() | nil) ::
          {:ok, [t(), ...], term()}
          | {:error, :unknown_segment | {:store, :load, term()} | {:journal, String.t()}}
  def load_segments(store, run_id, from \\ 1, to \\ nil) do
    keep? = &(&1 >= from and (is_nil(to) or &1 <= to))

    with {:ok, records, cursor} <- load_records(store, run_id),
         {:ok, {current, ended}} <- fold_segments(records, new(run_id, store), keep?) do
      cond do
        current.segment < from -> {:error, :unknown_segment}
        keep?.(current.segment) -> {:ok, Enum.reverse([current | ended]), cursor}
        true -> {:ok, Enum.reverse(ended), cursor}
      end
    end
  end

  defp fold_segments(records, first, keep?) do
    {:ok,
     Enum.reduce(records, {first, []}, fn record, {journal, ended} ->
       case step(journal, record) do
         {:ended, journal, next} ->
           {next, if(keep?.(journal.segment), do: [journal | ended], else: ended)}

         {:same, next} ->
           {next, ended}
       end
     end)}
  rescue
    error in InvalidRecord -> {:error, {:journal, error.message}}
  end

  # Folds one record. When it starts the next segment, also returns the
  # journal of the segment it ended.
  defp step(journal, record) do
    {next, _decided} = advance(journal, record)

    if next.segment > journal.segment,
      do: {:ended, %{journal | ended: {:continued, next.input}}, next},
      else: {:same, next}
  end

  @doc false
  def load_records(store, run_id) do
    case Sturdy.Store.load(store, run_id, nil) do
      {:ok, _records, _cursor} = ok -> ok
      {:error, reason} -> {:error, {:store, :load, reason}}
    end
  end

  defp fold_loaded(records, run_id, store) do
    case try_fold(new(run_id, store), records) do
      {:ok, _journal} = ok -> ok
      {:error, message} -> {:error, {:journal, message}}
    end
  end

  @doc false
  @spec try_fold(t(), [map()]) :: {:ok, t()} | {:error, String.t()}
  def try_fold(journal, records) do
    case try_fold_decisions(journal, records) do
      {:ok, journal, _keys} -> {:ok, journal}
      error -> error
    end
  end

  @doc false
  def try_fold_decisions(journal, records) do
    {journal, keys} = fold_decisions(journal, records)
    {:ok, journal, Enum.reverse(keys)}
  rescue
    error in InvalidRecord -> {:error, error.message}
  end

  defp fold_decisions(journal, records) do
    Enum.reduce(records, {journal, []}, fn record, {journal, keys} ->
      {next, decided} = advance(journal, record)
      {next, if(decided, do: [decided | keys], else: keys)}
    end)
  end

  defp advance(journal, record), do: advance(journal, record, journal.count)

  # `index` is the record's position in the store, or `nil` for a record
  # that isn't stored. Calls, outcomes, versions, and signals the record
  # adds take it as their index.
  defp advance(journal, record, index) do
    {next, decided} = fold_record(%{journal | record_index: index}, record)
    {%{next | count: journal.count + 1}, decided}
  end

  @doc """
  The outcome and dependency IDs recorded for `key`, or `nil`. Unlike
  `call/2`, it finds an outcome recorded before its call.
  """
  @spec outcome(t(), String.t()) :: {outcome(), [String.t()]} | nil
  def outcome(journal, key) do
    with {outcome, deps, _index} <- Map.get(journal.outcomes, key), do: {outcome, deps}
  end

  @doc """
  The recorded call with `key`, with its outcome, or `nil`. Pass a pending
  call to `Sturdy.complete/3` to record the outcome of work that finished
  elsewhere.
  """
  @spec call(t(), String.t()) :: Call.t() | nil
  def call(journal, key) do
    if record = recorded(journal, key), do: read_call(journal, to_call(journal, record))
  end

  @doc false
  @spec recorded(t(), String.t()) :: map() | nil
  def recorded(journal, key), do: Map.get(journal.calls, key)

  @doc "Every recorded call, with its outcome, ordered by branch and position."
  @spec calls(t()) :: [Call.t()]
  def calls(journal), do: read_calls(journal, Map.values(journal.calls))

  defp read_calls(journal, records) do
    journal |> to_calls(records) |> Enum.map(&read_call(journal, &1))
  end

  defp read_call(journal, call) do
    %{with_outcome(call, journal) | suspended?: suspended?(journal, call.key)}
  end

  @doc false
  @spec with_outcome(Call.t(), t()) :: Call.t()
  def with_outcome(call, journal) do
    case journal.outcomes[call.key] do
      {outcome, deps, index} ->
        %{call | outcome: outcome, outcome_deps: deps, outcome_index: index}

      nil ->
        call
    end
  end

  @doc false
  @spec to_call(t(), map()) :: Call.t()
  def to_call(journal, record) do
    call = Call.from_record(record, journal.run_id, journal.store)
    %{call | index: journal.call_indexes[call.key]}
  end

  @doc false
  @spec to_calls(t(), [map()]) :: [Call.t()]
  def to_calls(journal, records) do
    records
    |> Enum.map(&to_call(journal, &1))
    |> Enum.sort_by(&{&1.branch, &1.position})
  end

  @doc false
  @spec suspended?(t(), String.t()) :: boolean()
  def suspended?(journal, key), do: Map.has_key?(journal.suspended, key)

  @doc false
  @spec refusal(t(), String.t() | nil, Sturdy.Key.branch()) :: String.t() | nil
  def refusal(_journal, nil, _branch), do: nil

  def refusal(journal, resource, branch) do
    if holder = owner(journal, resource, branch) do
      "#{resource} is used by branch #{inspect(holder)} of this parallel_map; " <>
        "a branch can use only resources no other branch of the same call uses"
    end
  end

  @doc """
  The buffered signals: those no wait has taken, including ones sent
  during earlier segments, ordered by `index`. See `Sturdy.Signal`.
  """
  @spec signals(t()) :: [Sturdy.Signal.t()]
  def signals(journal) do
    for {topic, signals} <- journal.signals,
        {index, segment, id, value} <- :queue.to_list(signals) do
      %Sturdy.Signal{index: index, segment: segment, topic: topic, value: value, id: id}
    end
    |> Enum.sort_by(& &1.index)
  end

  @doc """
  The recorded calls that have no outcome yet, ordered by branch and position.
  This includes unresolved calls from earlier code that the selected program
  may never reach. A worker's `{:waiting, calls}` event reports what the program
  was waiting on when the event was sent.
  """
  @spec pending(t()) :: [Call.t()]
  def pending(journal) do
    records = Enum.reject(Map.values(journal.calls), &Map.has_key?(journal.outcomes, &1["key"]))
    read_calls(journal, records)
  end

  @doc false
  @spec owner(t(), String.t(), Sturdy.Key.branch()) :: Sturdy.Key.branch() | nil
  def owner(journal, resource, branch) do
    Enum.find_value(scopes(branch), fn {reversed_parent, [parallel, item]} ->
      case journal.holders[{resource, reversed_parent, parallel}] do
        {first_item, holder} when first_item != item -> holder
        _ -> nil
      end
    end)
  end

  defp scopes(branch) do
    {scopes, _parent} =
      Enum.map_reduce(branch, [], fn child, parent -> {{parent, child}, [child | parent]} end)

    scopes
  end

  defp hold(journal, nil, _branch), do: journal

  defp hold(journal, resource, branch) do
    holders =
      Enum.reduce(scopes(branch), journal.holders, fn {reversed_parent, [parallel, item]},
                                                      holders ->
        Map.put_new(holders, {resource, reversed_parent, parallel}, {item, branch})
      end)

    %{journal | holders: holders}
  end

  @typedoc false
  @type supplied_input :: {:supplied, Sturdy.Runtime.json_value()} | :none

  @doc false
  @spec check_input(t(), supplied_input()) ::
          :ok | {:error, {:input_mismatch, term(), term()}}
  def check_input(%{segment: 1, input: recorded, ended: nil}, {:supplied, supplied})
      when recorded not in [:unrecorded, supplied],
      do: {:error, {:input_mismatch, supplied, recorded}}

  def check_input(_journal, _supplied), do: :ok

  @doc false
  @spec program_input(t(), supplied_input()) :: term()
  def program_input(%{input: :unrecorded}, {:supplied, input}), do: input
  def program_input(%{input: :unrecorded}, :none), do: nil
  def program_input(%{input: input}, _supplied), do: input

  @doc false
  def project_call(journal, fields), do: elem(reserve_call(journal, fields), 0)

  @doc """
  Returns the version selected for the start of the next segment.
  Without a pending selection, the current version carries over.
  Returns `nil` before a version is set or after the run returns.

  For a finished segment, this is the version at the boundary. Later
  edits to the next segment don't change it.
  """
  @spec next_version(t()) :: String.t() | nil
  def next_version(%{ended: {:returned, _}}), do: nil
  def next_version(%{selection: {version, _id}}), do: version
  def next_version(journal), do: journal.program_version

  @doc false
  def preview_snapshot(journal), do: suspend_waits(%{journal | ended: nil})

  defp fold_record(%{ended: {:returned, _}} = journal, _record), do: {journal, nil}

  defp fold_record(journal, record) do
    if Record.selects?(record),
      do: fold_type(%{journal | selection_generation: journal.selection_generation + 1}, record),
      else: fold_type(journal, record)
  end

  defp fold_type(journal, %{"type" => type} = record) when type in @keyed do
    case Record.segment!(record) do
      segment when segment === journal.segment -> fold_keyed(journal, record)
      _other -> {journal, nil}
    end
  end

  defp fold_type(journal, %{"type" => "continued"} = record) do
    if Record.segment!(record) === journal.segment + 1,
      do: {start_segment(journal, record), nil},
      else: {journal, nil}
  end

  defp fold_type(journal, %{"type" => "signal"} = record) do
    id = Map.get(record, "id")

    if MapSet.member?(journal.signal_ids, id) do
      {journal, nil}
    else
      unless is_binary(record["topic"]) and Map.has_key?(record, "value"),
        do: raise(InvalidRecord, "invalid signal record")

      journal = remember_signal_id(journal, Map.fetch(record, "id"))
      take_signal(journal, record["topic"], id, record["value"])
    end
  end

  defp fold_type(journal, %{"type" => "edit"} = record) do
    version = record["program_version"]

    unless Record.valid_program_version?(version),
      do: raise(InvalidRecord, "edit record has invalid program_version")

    journal = suspend_waits(journal)
    {%{put_version(journal, version) | selection: nil}, nil}
  end

  defp fold_type(journal, %{"type" => "next_version"} = record) do
    Record.validate_next_version!(record)
    %{"program_version" => version, "id" => id} = record

    # A retry repeats a record's ID and needs no special case here: the
    # repeat is always rejected, because a selection or a selecting record
    # since the first makes it stale, and otherwise it meets the same state.
    case Selection.decide(journal, record) do
      :selected -> {%{journal | selection: {version, id}}, nil}
      _rejected -> {journal, nil}
    end
  end

  defp fold_type(journal, %{"type" => "start"} = record) do
    Record.validate_format!(record)
    unless Map.has_key?(record, "input"), do: raise(InvalidRecord, "start record has no input")

    version = record["program_version"]

    unless Record.valid_program_version?(version),
      do: raise(InvalidRecord, "start record has invalid program_version")

    if journal.input == :unrecorded do
      journal = if journal.program_version, do: journal, else: put_version(journal, version)
      {%{journal | input: record["input"]}, nil}
    else
      {journal, nil}
    end
  end

  defp fold_type(journal, %{"type" => "returned"} = record) do
    unless Map.has_key?(record, "value"), do: raise(InvalidRecord, "invalid returned record")

    unused_calls = record["unused_calls"]

    unless Key.dependency_ids?(unused_calls),
      do: raise(InvalidRecord, "returned record has invalid unused_calls")

    {%{journal | ended: {:returned, record["value"]}, unused_calls: unused_calls}, nil}
  end

  defp fold_type(journal, _record), do: {journal, nil}

  defp fold_keyed(journal, %{"type" => "call"} = record) do
    key = Record.key!(record)

    if Map.has_key?(journal.calls, key) do
      {journal, nil}
    else
      Record.validate_data!(Map.get(record, "data", %{}), key, "call")

      call =
        Map.take(
          record,
          ~w(type segment key name args branch position deps at timeout exclusive data)
        )

      Record.validate_call!(call)
      journal = put_in(journal.calls[key], call)
      journal = put_in(journal.call_indexes[key], journal.record_index)
      reserve_call(journal, call)
    end
  end

  defp fold_keyed(journal, %{"type" => "data"} = record) do
    key = Record.key!(record)

    case journal.calls do
      %{^key => call} ->
        data = Record.validate_data!(record["data"], key, "data")
        call = Map.update(call, "data", data, &Map.merge(data, &1))
        {put_in(journal.calls[key], call), nil}

      _ ->
        {journal, nil}
    end
  end

  defp fold_keyed(journal, %{"type" => "wait_resumed"} = record) do
    key = Record.key!(record)

    case Map.pop(journal.suspended, key) do
      {nil, _suspended} -> {journal, nil}
      {topic, suspended} -> start_wait(%{journal | suspended: suspended}, key, topic)
    end
  end

  defp fold_keyed(journal, %{"type" => "timeout"} = record) do
    key = Record.key!(record)

    if Map.has_key?(journal.outcomes, key) or Map.has_key?(journal.suspended, key) do
      {journal, nil}
    else
      decide_by_key(journal, key, :timeout, [])
    end
  end

  defp fold_keyed(journal, %{"type" => "result"} = record) do
    key = Record.key!(record)

    if Map.has_key?(journal.outcomes, key) do
      {journal, nil}
    else
      outcome =
        case record do
          %{"ok" => _, "error" => _} -> Record.invalid_result!(key)
          %{"error" => error} -> {:error, error}
          %{"ok" => value} -> {:ok, value}
          _ -> Record.invalid_result!(key)
        end

      deps = record["deps"]

      unless Key.dependency_ids?(deps) do
        raise InvalidRecord, "result record for call #{inspect(key)} has invalid dependency IDs"
      end

      decide_by_key(journal, key, outcome, deps)
    end
  end

  defp start_segment(journal, record) do
    unless Map.has_key?(record, "state"),
      do: raise(InvalidRecord, "continued record has no state")

    # Fields not listed here start empty in the next segment.
    carried =
      Map.take(
        journal,
        ~w(run_id store count record_index signals signal_ids selection_generation)a
      )

    %__MODULE__{segment: record["segment"], input: record["state"]}
    |> Map.merge(carried)
    |> put_version(next_version(journal))
  end

  defp put_version(journal, nil), do: journal
  defp put_version(%{program_version: version} = journal, version), do: journal

  defp put_version(journal, version),
    do: %{
      journal
      | program_version: version,
        versions: journal.versions ++ [{version, journal.record_index}]
    }

  defp remember_signal_id(journal, :error), do: journal

  defp remember_signal_id(journal, {:ok, id}) do
    unless Record.string?(id), do: raise(InvalidRecord, "signal record ID must be a UTF-8 string")
    %{journal | signal_ids: MapSet.put(journal.signal_ids, id)}
  end

  defp reserve_call(journal, %{"key" => key} = fields) do
    journal = hold(journal, fields["exclusive"], fields["branch"])

    if fields["name"] == @wait and not Map.has_key?(journal.outcomes, key) do
      start_wait(journal, key, fields["args"]["topic"])
    else
      {journal, nil}
    end
  end

  defp suspend_waits(journal) do
    suspended =
      for {topic, keys} <- journal.queued,
          key <- :queue.to_list(keys),
          into: journal.suspended,
          do: {key, topic}

    %{journal | queued: %{}, suspended: suspended}
  end

  defp decide_by_key(journal, key, outcome, deps) do
    journal =
      case journal.calls[key] do
        %{"name" => @wait} = call ->
          topic = call["args"]["topic"]

          %{
            journal
            | queued: Map.replace_lazy(journal.queued, topic, &:queue.delete(key, &1)),
              suspended: Map.delete(journal.suspended, key)
          }

        _other ->
          journal
      end

    decide(journal, key, outcome, deps, journal.record_index)
  end

  defp start_wait(journal, key, topic) do
    case take_first(journal.signals, topic) do
      {:ok, {index, _segment, _id, value}, signals} ->
        decide(%{journal | signals: signals}, key, {:ok, value}, [], index)

      :empty ->
        {%{journal | queued: enqueue(journal.queued, topic, key)}, nil}
    end
  end

  defp take_signal(journal, topic, id, value) do
    case take_first(journal.queued, topic) do
      {:ok, key, queued} ->
        decide(%{journal | queued: queued}, key, {:ok, value}, [], journal.record_index)

      :empty ->
        signal = {journal.record_index, journal.segment, id, value}
        {%{journal | signals: enqueue(journal.signals, topic, signal)}, nil}
    end
  end

  defp enqueue(queues, topic, value) do
    queue = Map.get(queues, topic, :queue.new())
    Map.put(queues, topic, :queue.in(value, queue))
  end

  defp take_first(queues, topic) do
    case :queue.out(Map.get(queues, topic, :queue.new())) do
      {{:value, value}, rest} ->
        queues =
          if :queue.is_empty(rest),
            do: Map.delete(queues, topic),
            else: Map.put(queues, topic, rest)

        {:ok, value, queues}

      {:empty, _queue} ->
        :empty
    end
  end

  defp decide(journal, key, outcome, deps, index),
    do: {put_in(journal.outcomes[key], {outcome, deps, index}), key}
end
