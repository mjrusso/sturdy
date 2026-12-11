defmodule Sturdy.Journal do
  @moduledoc """
  A run's journal, folded in store order. Get one with `Sturdy.journal/2`.

  Read its `run_id`, `program_version` (the version the run is selected to
  run), and `returned` (`{:returned, value}` once the program has returned,
  otherwise `nil`) fields. Read its calls
  with `calls/1`, `pending/1`, `call/2`, and `outcome/2`. The other fields
  are internal.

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
    * `version`: `program_version`, the version a worker supplied when the
      journal had selected none. Later `version` records are ignored.
    * `edit`: selects a replacement `program_version`.
    * `wait_resumed`: `key`, appended when edited code reaches a wait the
      edit suspended.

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

  alias Sturdy.Branches
  alias Sturdy.Call
  alias Sturdy.Key

  defmodule InvalidRecord do
    @moduledoc false
    defexception [:message]
  end

  @wait "sturdy.next_signal"

  @type outcome :: {:ok, term()} | {:error, term()} | :timeout

  @typedoc "A folded journal. Only `run_id`, `program_version`, and `returned` are public."
  @type t :: %__MODULE__{
          run_id: term(),
          store: Sturdy.Store.t() | nil,
          count: non_neg_integer(),
          calls: %{String.t() => map()},
          holders: %{
            {String.t(), Key.branch(), non_neg_integer()} => {non_neg_integer(), Key.branch()}
          },
          outcomes: %{String.t() => {outcome(), [String.t()]}},
          signals: %{String.t() => :queue.queue({non_neg_integer(), term()})},
          signal_ids: MapSet.t(String.t()),
          queued: %{String.t() => :queue.queue(String.t())},
          suspended: %{String.t() => String.t()},
          program_version: String.t() | nil,
          selection_generation: non_neg_integer(),
          returned: {:returned, term()} | nil,
          unused_calls: [String.t()] | nil
        }

  @derive {Inspect, only: [:run_id, :count, :program_version, :returned]}
  defstruct run_id: nil,
            store: nil,
            count: 0,
            calls: %{},
            holders: %{},
            outcomes: %{},
            signals: %{},
            signal_ids: MapSet.new(),
            queued: %{},
            suspended: %{},
            program_version: nil,
            selection_generation: 0,
            returned: nil,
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
  @spec load(Sturdy.Store.t(), term()) ::
          {:ok, t(), term()} | {:error, {:store, :load, term()} | {:journal, String.t()}}
  def load(store, run_id) do
    with {:ok, records, cursor} <- load_records(store, run_id),
         {:ok, journal} <- fold_loaded(records, run_id, store),
         do: {:ok, journal, cursor}
  end

  defp load_records(store, run_id) do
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
      {next, decided} = fold_record(journal, record)
      {%{next | count: journal.count + 1}, if(decided, do: [decided | keys], else: keys)}
    end)
  end

  @doc """
  The outcome and dependency IDs recorded for `key`, or `nil`. Unlike
  `call/2`, it finds an outcome recorded before its call.
  """
  @spec outcome(t(), String.t()) :: {outcome(), [String.t()]} | nil
  def outcome(journal, key), do: Map.get(journal.outcomes, key)

  @doc """
  The recorded call with `key`, with its outcome, or `nil`. Pass a pending
  call to `Sturdy.complete/3` to record the outcome of work that finished
  elsewhere.
  """
  @spec call(t(), String.t()) :: Call.t() | nil
  def call(journal, key) do
    if record = recorded(journal, key),
      do: with_outcome(Call.from_record(record, journal.run_id, journal.store), journal)
  end

  @doc false
  @spec recorded(t(), String.t()) :: map() | nil
  def recorded(journal, key), do: Map.get(journal.calls, key)

  @doc "Every recorded call, with its outcome, ordered by branch and position."
  @spec calls(t()) :: [Call.t()]
  def calls(journal) do
    journal.calls
    |> Map.values()
    |> to_calls(journal.run_id, journal.store)
    |> Enum.map(&with_outcome(&1, journal))
  end

  @doc false
  @spec with_outcome(Call.t(), t()) :: Call.t()
  def with_outcome(call, journal) do
    case outcome(journal, call.key) do
      {outcome, deps} -> %{call | outcome: outcome, outcome_deps: deps}
      nil -> call
    end
  end

  @doc false
  @spec to_calls([map()], term(), Sturdy.Store.t() | nil) :: [Call.t()]
  def to_calls(records, run_id, store) do
    records
    |> Enum.map(&Call.from_record(&1, run_id, store))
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

  @doc false
  @spec untaken_signals(t()) :: [%{String.t() => term()}]
  def untaken_signals(journal) do
    for {topic, signals} <- journal.signals, {position, _value} <- :queue.to_list(signals) do
      %{"position" => position, "topic" => topic}
    end
    |> Enum.sort_by(& &1["position"])
  end

  @doc """
  The recorded calls that have no outcome yet, ordered by branch and position.
  This includes unresolved calls from earlier code that the selected program
  may never reach. A worker's `{:waiting, calls}` event reports what the program
  was waiting on when the event was sent.
  """
  @spec pending(t()) :: [Call.t()]
  def pending(journal) do
    journal.calls
    |> Map.values()
    |> Enum.reject(&Map.has_key?(journal.outcomes, &1["key"]))
    |> to_calls(journal.run_id, journal.store)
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

  @doc false
  def call_record(fields, at), do: Map.merge(fields, %{"type" => "call", "at" => at})

  @doc false
  def result_record(key, {status, value}, deps),
    do: %{"type" => "result", "key" => key, Atom.to_string(status) => value, "deps" => deps}

  @doc false
  def data_record(key, data), do: %{"type" => "data", "key" => key, "data" => data}

  @doc false
  def wait_resumed_record(key), do: %{"type" => "wait_resumed", "key" => key}

  @doc false
  def timeout_record(key), do: %{"type" => "timeout", "key" => key}

  @doc false
  def returned_record(value, unused_calls),
    do: %{"type" => "returned", "value" => value, "unused_calls" => unused_calls}

  @doc false
  def edit_record(version), do: %{"type" => "edit", "program_version" => version}

  @doc false
  def version_record(version), do: %{"type" => "version", "program_version" => version}

  @doc false
  def valid_program_version?(version), do: string?(version) and version != ""

  @doc false
  def project_call(journal, fields), do: elem(reserve_call(journal, fields), 0)

  @doc false
  def preview_snapshot(journal), do: suspend_waits(%{journal | returned: nil})

  defp fold_record(%{returned: {:returned, _}} = journal, _record), do: {journal, nil}

  defp fold_record(journal, %{"type" => "call"} = record) do
    key = record_key!(record)

    if Map.has_key?(journal.calls, key) do
      {journal, nil}
    else
      validate_data!(Map.get(record, "data", %{}), key, "call")

      call =
        Map.take(record, ~w(type key name args branch position deps at timeout exclusive data))

      validate_call!(call)
      journal = put_in(journal.calls[key], call)
      reserve_call(journal, call)
    end
  end

  defp fold_record(journal, %{"type" => "data"} = record) do
    key = record_key!(record)

    case journal.calls do
      %{^key => call} ->
        data = validate_data!(record["data"], key, "data")
        call = Map.update(call, "data", data, &Map.merge(data, &1))
        {put_in(journal.calls[key], call), nil}

      _ ->
        {journal, nil}
    end
  end

  defp fold_record(journal, %{"type" => "signal"} = record) do
    id = Map.get(record, "id")

    if MapSet.member?(journal.signal_ids, id) do
      {journal, nil}
    else
      unless is_binary(record["topic"]) and Map.has_key?(record, "value"),
        do: raise(InvalidRecord, "invalid signal record")

      journal = remember_signal_id(journal, Map.fetch(record, "id"))
      take_signal(journal, record["topic"], record["value"])
    end
  end

  defp fold_record(journal, %{"type" => "edit"} = record) do
    version = record["program_version"]

    unless valid_program_version?(version),
      do: raise(InvalidRecord, "edit record has invalid program_version")

    journal = suspend_waits(journal)

    {%{
       journal
       | program_version: version,
         selection_generation: journal.selection_generation + 1
     }, nil}
  end

  defp fold_record(journal, %{"type" => "version"} = record) do
    version = record["program_version"]

    unless valid_program_version?(version),
      do: raise(InvalidRecord, "version record has invalid program_version")

    if journal.program_version,
      do: {journal, nil},
      else: {%{journal | program_version: version}, nil}
  end

  defp fold_record(journal, %{"type" => "wait_resumed"} = record) do
    key = record_key!(record)

    case Map.pop(journal.suspended, key) do
      {nil, _suspended} -> {journal, nil}
      {topic, suspended} -> start_wait(%{journal | suspended: suspended}, key, topic)
    end
  end

  defp fold_record(journal, %{"type" => "timeout"} = record) do
    key = record_key!(record)

    if Map.has_key?(journal.outcomes, key) or Map.has_key?(journal.suspended, key) do
      {journal, nil}
    else
      decide_by_key(journal, key, :timeout, [])
    end
  end

  defp fold_record(journal, %{"type" => "result"} = record) do
    key = record_key!(record)

    if Map.has_key?(journal.outcomes, key) do
      {journal, nil}
    else
      outcome =
        case record do
          %{"ok" => _, "error" => _} -> invalid_result!(key)
          %{"error" => error} -> {:error, error}
          %{"ok" => value} -> {:ok, value}
          _ -> invalid_result!(key)
        end

      deps = record["deps"]

      unless Key.dependency_ids?(deps) do
        raise InvalidRecord, "result record for call #{inspect(key)} has invalid dependency IDs"
      end

      decide_by_key(journal, key, outcome, deps)
    end
  end

  defp fold_record(journal, %{"type" => "returned"} = record) do
    unless Map.has_key?(record, "value"), do: raise(InvalidRecord, "invalid returned record")

    unused_calls = record["unused_calls"]

    unless Key.dependency_ids?(unused_calls),
      do: raise(InvalidRecord, "returned record has invalid unused_calls")

    {%{journal | returned: {:returned, record["value"]}, unused_calls: unused_calls}, nil}
  end

  defp fold_record(journal, _record), do: {journal, nil}

  defp remember_signal_id(journal, :error), do: journal

  defp remember_signal_id(journal, {:ok, id}) do
    unless string?(id), do: raise(InvalidRecord, "signal record ID must be a UTF-8 string")
    %{journal | signal_ids: MapSet.put(journal.signal_ids, id)}
  end

  defp record_key!(%{"key" => key}) when is_binary(key), do: key

  defp record_key!(%{"type" => type}), do: raise(InvalidRecord, "invalid #{type} record")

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

  defp validate_call!(call) do
    name = call["name"]
    timeout = call["timeout"]
    exclusive = call["exclusive"]

    for {field, valid?} <- [
          {"name", string?(name)},
          {"args",
           Map.has_key?(call, "args") and Call.valid_args?(Call.kind(name), call["args"])},
          {"branch", Branches.valid_id?(call["branch"])},
          {"position", non_negative?(call["position"])},
          {"deps", Key.dependency_ids?(call["deps"])},
          {"timeout",
           Map.has_key?(call, "timeout") and (timeout == nil or non_negative?(timeout))},
          {"exclusive",
           Map.has_key?(call, "exclusive") and (exclusive == nil or string?(exclusive))},
          {"at", is_integer(call["at"])}
        ] do
      unless valid? do
        raise InvalidRecord, "call record for call #{inspect(call["key"])} has invalid #{field}"
      end
    end
  end

  defp non_negative?(value), do: is_integer(value) and value >= 0
  defp string?(value), do: is_binary(value) and String.valid?(value)

  defp validate_data!(data, _key, _type) when is_map(data), do: data

  defp validate_data!(_data, key, type),
    do: raise(InvalidRecord, "#{type} record for call #{inspect(key)} has non-map data")

  defp invalid_result!(key),
    do:
      raise(
        InvalidRecord,
        "result record for call #{inspect(key)} must have exactly one of ok or error"
      )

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

    decide(journal, key, outcome, deps)
  end

  defp start_wait(journal, key, topic) do
    case take_first(journal.signals, topic) do
      {:ok, {_position, value}, signals} ->
        decide(%{journal | signals: signals}, key, {:ok, value}, [])

      :empty ->
        {%{journal | queued: enqueue(journal.queued, topic, key)}, nil}
    end
  end

  defp take_signal(journal, topic, value) do
    case take_first(journal.queued, topic) do
      {:ok, key, queued} ->
        decide(%{journal | queued: queued}, key, {:ok, value}, [])

      :empty ->
        {%{journal | signals: enqueue(journal.signals, topic, {journal.count, value})}, nil}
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

  defp decide(journal, key, outcome, deps),
    do: {put_in(journal.outcomes[key], {outcome, deps}), key}
end
