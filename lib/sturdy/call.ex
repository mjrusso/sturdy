defmodule Sturdy.Call do
  @moduledoc """
  A call the program made through `Sturdy.Program`. A handler receives one
  for each call it performs. A host gets them from the worker's
  `{:waiting, calls}` event, from a journal with `Sturdy.Journal.calls/1`,
  `Sturdy.Journal.pending/1`, and `Sturdy.Journal.call/2`, and from a
  preview report.

    * `run_id`: the ID of the run that made the call.
    * `key`: the call key, unique within the run. Combine it with `run_id`
      to build an idempotency key for a service shared across runs.
    * `kind`: the `Sturdy.Program` function that made the call: `:call`,
      `:next_signal`, `:sleep`, or `:now`. Only a `:call` goes to the
      handler.
    * `name` and `args`: as passed to `Sturdy.Program.call/3`, in their
      recorded JSON form. A wait's `args` are `%{"topic" => topic}` and a
      sleep's are `%{"ms" => ms}`.
    * `branch`: the `Sturdy.Program.parallel_map/2` branch that made the call,
      and `position`, the call's index in that branch.
    * `deps`: the [dependency IDs](Sturdy.Handler.html#module-dependency-ids)
      of every result the branch had received when it made the call.
    * `at`: when the call was first recorded, in milliseconds since the
      epoch, or `nil` for a call the journal doesn't hold yet.
    * `timeout` and `exclusive`: the call's options, or `nil`.
    * `data`: the map `c:Sturdy.Handler.prepare/2` returned, plus fields
      added by `Sturdy.put_data/2`.
    * `resumed?`: `true` when a handler receives a call an earlier attempt
      already recorded.
    * `outcome` and `outcome_deps`: the call's outcome (`{:ok, value}`,
      `{:error, reason}`, or `:timeout`) and the dependency IDs attached to
      it. `Sturdy.Journal.calls/1`, `Sturdy.Journal.call/2`, and preview
      reports fill in the outcome when available. Calls passed to a
      handler or sent in a `:waiting` event have `outcome: nil`.

  The `store` field is internal. Pass the original recorded external call to
  `Sturdy.complete/3` or `Sturdy.put_data/2`. Calls from
  `c:Sturdy.Handler.prepare/2` and previews are read-only.
  """

  @type kind :: :call | :next_signal | :sleep | :now

  @type t :: %__MODULE__{
          run_id: term(),
          key: String.t(),
          kind: kind(),
          name: String.t(),
          args: term(),
          branch: Sturdy.Key.branch(),
          position: non_neg_integer() | nil,
          deps: [String.t()],
          at: integer() | nil,
          timeout: non_neg_integer() | nil,
          exclusive: String.t() | nil,
          data: map(),
          store: Sturdy.Store.t() | nil,
          resumed?: boolean(),
          outcome: Sturdy.Journal.outcome() | nil,
          outcome_deps: [String.t()]
        }

  @enforce_keys [:run_id, :key, :kind, :name, :args, :branch]
  @derive {Inspect, except: [:store]}
  defstruct [
    :run_id,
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
    outcome_deps: [],
    deps: [],
    data: %{},
    resumed?: false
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
      key: record["key"],
      kind: kind(record["name"]),
      name: record["name"],
      args: record["args"],
      branch: record["branch"],
      position: record["position"],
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
  def valid_args?(:next_signal, %{"topic" => topic}),
    do: is_binary(topic) and String.valid?(topic)

  def valid_args?(:sleep, %{"ms" => ms}), do: is_integer(ms) and ms >= 0
  def valid_args?(kind, _args), do: kind not in [:next_signal, :sleep]
end
