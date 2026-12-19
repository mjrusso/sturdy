defmodule Sturdy.Call do
  @moduledoc """
  A request made through `Sturdy.Program`. Handlers receive external calls
  in `prepare/2` and `dispatch/2`. Hosts can inspect calls in the worker's
  `{:waiting, calls}` event, in a `Sturdy.Journal`, or in a preview report.

    * `run_id`: the ID of the run that made the call.
    * `segment`: the segment number when the program made the call.
    * `key`: unique within a segment. The same key can occur in later
      segments. Include `run_id`, `segment`, and `key` in the idempotency
      key for external work.
    * `kind`: the `Sturdy.Program` function that made the call: `:call`,
      `:next_signal`, `:sleep`, or `:now`. Only a `:call` goes to the
      handler.
    * `name` and `args`: as passed to `Sturdy.Program.call/3`, in their
      recorded JSON form. A wait's `args` are `%{"topic" => topic}` and a
      sleep's are `%{"ms" => ms}`.
    * `branch`: the path to the branch that made the call, or `[]` for the
      main process.
    * `position`: the call's zero-based position in its branch when first
      recorded. After an edit, two calls can share a position.
    * `deps`: the [dependency IDs](Sturdy.Handler.html#module-dependency-ids)
      of every result the branch had received when it made the call.
    * `at`: when the call was first recorded, in milliseconds since the
      epoch, or `nil` for a call the journal doesn't hold yet.
    * `timeout` and `exclusive`: the call's options, or `nil`.
    * `data`: the map `c:Sturdy.Handler.prepare/2` returned, plus fields
      added by `Sturdy.put_data/2`.
    * `resumed?`: `true` when a handler receives a call an earlier attempt
      already recorded.
    * `suspended?`: an edit sets this flag on queued waits. It clears
      when the edited code reaches the wait or a direct `result` resolves
      it. A suspended wait ignores signals and timeouts. See
      [Resolving calls and waits](Sturdy.Journal.html#module-resolving-calls-and-waits).
      Only `Sturdy.Journal.calls/1`, `Sturdy.Journal.pending/1`, and
      `Sturdy.Journal.call/2` set it.
    * `outcome` and `outcome_deps`: the call's outcome (`{:ok, value}`,
      `{:error, reason}`, or `:timeout`) and the dependency IDs attached to
      it. `Sturdy.Journal.calls/1`, `Sturdy.Journal.call/2`, and preview
      reports fill in the outcome when available. Calls passed to a
      handler or sent in a `:waiting` event have `outcome: nil`.
    * `index`: the position of the call's `call` record in the run's
      journal, counting from 0 across all segments, or `nil` for a call
      the journal doesn't hold yet, including one passed to
      `c:Sturdy.Handler.prepare/2`.
    * `outcome_index`: the index of the `result`, `timeout`, or `signal`
      record that resolved the call. It can precede `index`, for example
      when a signal arrives before its wait. It is `nil` if the call has
      no outcome or the preview computed the outcome without a stored
      outcome record.

  ## Program order

  Recorded calls keep their original `position` and `index` across edits.
  The journal also omits `Sturdy.Program.parallel_map/2` calls. To see
  where the edited code starts parallel branches and which calls it
  makes in each one, read `steps` in `Sturdy.Preview.Segment`.

  The `store` field is internal. Pass the original recorded external call to
  `Sturdy.complete/3` or `Sturdy.put_data/2`. Calls from
  `c:Sturdy.Handler.prepare/2` and previews are read-only.
  """

  @type kind :: :call | :next_signal | :sleep | :now

  @type t :: %__MODULE__{
          run_id: term(),
          segment: pos_integer(),
          key: String.t(),
          kind: kind(),
          name: String.t(),
          args: Sturdy.Runtime.json_value(),
          branch: Sturdy.Key.branch(),
          position: non_neg_integer() | nil,
          deps: [String.t()],
          at: integer() | nil,
          timeout: non_neg_integer() | nil,
          exclusive: String.t() | nil,
          data: %{String.t() => Sturdy.Runtime.json_value()},
          store: Sturdy.Store.t() | nil,
          resumed?: boolean(),
          suspended?: boolean(),
          outcome: Sturdy.Journal.outcome() | nil,
          outcome_deps: [String.t()],
          index: non_neg_integer() | nil,
          outcome_index: non_neg_integer() | nil
        }

  @enforce_keys [:run_id, :segment, :key, :kind, :name, :args, :branch]
  @derive {Inspect, except: [:store]}
  defstruct [
    :run_id,
    :segment,
    :key,
    :kind,
    :name,
    :args,
    :branch,
    :position,
    :at,
    :timeout,
    :exclusive,
    :store,
    :outcome,
    :index,
    :outcome_index,
    outcome_deps: [],
    deps: [],
    data: %{},
    resumed?: false,
    suspended?: false
  ]

  @doc """
  Returns the call's deadline in milliseconds since the Unix epoch.
  For a sleep, this is when the sleep elapses. Returns `nil` when the
  call has no deadline or has no timestamp yet.
  """
  @spec deadline(t()) :: integer() | nil
  def deadline(%__MODULE__{at: nil}), do: nil
  def deadline(%__MODULE__{kind: :sleep, at: at, args: %{"ms" => ms}}), do: at + ms
  def deadline(%__MODULE__{timeout: nil}), do: nil
  def deadline(%__MODULE__{at: at, timeout: timeout}), do: at + timeout

  @doc false
  def from_record(record, run_id, store) do
    %__MODULE__{
      run_id: run_id,
      store: store,
      segment: record["segment"],
      key: record["key"],
      kind: kind(record["name"]),
      name: record["name"],
      args: record["args"],
      branch: record["branch"],
      position: record["position"],
      index: record[:index],
      deps: record["deps"] || [],
      at: record["at"],
      timeout: record["timeout"],
      exclusive: record["exclusive"],
      data: Map.get(record, "data", %{})
    }
  end

  @doc false
  def kind("sturdy.now"), do: :now
  def kind("sturdy.next_signal"), do: :next_signal
  def kind("sturdy.sleep"), do: :sleep
  def kind(_name), do: :call

  @doc false
  def valid_args?(:now, args), do: args == %{}

  def valid_args?(:next_signal, %{"topic" => topic} = args) when map_size(args) == 1,
    do: is_binary(topic) and String.valid?(topic)

  def valid_args?(:sleep, %{"ms" => ms} = args) when map_size(args) == 1,
    do: is_integer(ms) and ms >= 0

  def valid_args?(kind, _args), do: kind == :call
end
