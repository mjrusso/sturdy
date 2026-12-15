defmodule Sturdy.Worker do
  @moduledoc """
  Runs one program through a runtime adapter and resolves calls against its
  journal.

  The worker claims the run once when it starts. A later claim or edit
  commit fences its writes (see `Sturdy.Store`). Each attempt starts at the
  top with the current journal.

  The worker records each new call before dispatch. On replay it returns
  the recorded outcome for a matching call. If an external call is still
  pending, the worker checks its original deadline. It records a timeout
  for an overdue call. Otherwise it can dispatch the call again with
  `resumed?: true`.

  After each append, the worker reads the new records. The store's record order
  determines how concurrent writes, such as a signal and a timeout, resolve
  a call.

  ## Options

    * `:run_id` (required): the run's ID in the store.
    * `:store` (required): a `t:Sturdy.Store.t/0`.
    * `:entry` (required): `{module, function}`, called with the input
      (`t:Sturdy.Runtime.entry/0`).
    * `:runtime`: `{adapter, opts}`, a `Sturdy.Runtime` and the options for
      its `start/4`. Default `{Sturdy.Runtime.Process, []}`.
    * `:program_version` (required): a nonempty string naming the version
      of the supplied code, such as `"v1"` or a commit hash. For an
      unfinished run, supply the version selected by the journal. Read it
      from `Sturdy.journal/3`. If no version is selected, the worker records
      the supplied version.
      A worker can report a finished run's stored return value with any
      valid version label.
    * `:input`: the initial [journal payload](Sturdy.Program.html#module-journal-payloads).
      Defaults to `nil`. The first worker records the normalized value
      and passes it to the program. For example, `%{round: 1}` becomes
      `%{"round" => 1}`. Keep secrets out of the journal.
      Omit `:input` when resuming. An unfinished first segment rejects a
      different input. Later segments use the state passed to
      `Sturdy.Program.continue_as_new/1` and ignore `:input`.
    * `:handler`: `{module, config}` implementing `Sturdy.Handler` for
      external calls.
    * `:owner`: the PID that receives the run's events. `start_link/1`
      defaults it to the caller. A child spec (`{Sturdy.Worker, options}`)
      requires it, because a supervisor calls `start_link/1`.

  ## Events

  The worker sends each event (`t:event/0`) to the owner as
  `{:sturdy, worker_pid, run_id, event}`:

    * `{:waiting, calls}`: every unfinished branch is waiting for a
      call's outcome. `calls` holds a `Sturdy.Call` for each. See
      [When the program waits](#module-when-the-program-waits).
    * `{:continued, segment, state}`: the program called
      `Sturdy.Program.continue_as_new/1`, and the run started segment
      `segment` with `state` as its input. The worker keeps running, unless
      it sends `{:next_version, version}` next.
    * `{:next_version, version}`: `Sturdy.select_next_version/1` selected
      another version for the segment that just started. The worker
      stops. Start a worker with that version to run the segment.
    * `{:returned, value}`: the program returned `value`, now or in an
      earlier attempt. The worker stops.
    * `{:failed, reason}`: the worker encountered a failure and stops. See
      [When the program ends](#module-when-the-program-ends).
    * `:fenced`: a later claim or edit commit took over the run. The worker
      stops.

  The worker sends terminal events before it exits. Monitor it and wait for
  its `:DOWN` before starting a replacement for the same run on this node.
  For workers started on demand under supervision, use
  `DynamicSupervisor.start_child/2`. A `DynamicSupervisor` ignores child
  spec IDs.

  A static supervisor can still hold the old child after `:DOWN`. If
  `Supervisor.start_child/2` returns `{:error, {:already_started, old_pid}}`
  for the worker you just monitored, retry with a short, bounded backoff.

  ## When the program waits

  Once all unfinished branches are waiting, the worker sends
  `{:waiting, calls}`. The list contains the recorded calls blocking
  progress, ordered by branch and position. Match on `kind` and `args`
  to find a particular call, such as
  `%Sturdy.Call{kind: :next_signal, args: %{"topic" => "approval"}}`.

  The worker reports each new wait, including waits on a new attempt.
  It processes messages already in its mailbox before sending the event.
  A handler that returns an outcome or calls `Sturdy.complete/3` before
  `dispatch/2` returns won't trigger a waiting event for that call.

  The event describes the program when the worker sent it. An outcome can
  arrive before the owner acts on the event, and the program then
  continues. A worker can be stopped at any point, and a later worker
  resumes the run from the journal.

  ## When the program ends

  A return appends a `returned` record for later workers to report. Programs
  must return a [journal payload](Sturdy.Program.html#module-journal-payloads).
  The `{:returned, value}` event carries the normalized value from the journal.

  If the program raises, the worker reports `{:failed, {:raised, message}}`
  and stops. A crash restarts the program. If that attempt crashes without any
  new journal records, the worker reports `{:failed, {:crashed, reason}}`
  and stops. Runtime startup failures report `{:failed, {:start, reason}}`
  and stop the worker.

  A fenced claim reports `:fenced` and stops the worker normally. Other
  claim errors report `{:failed, {:claim, reason}}`. If edits keep
  committing while the worker claims the run, a conditional claim retries
  up to three times before reporting `{:failed, {:claim, :contention}}`.
  For an unfinished run, a version mismatch reports
  `{:failed, {:program_version_mismatch, supplied, selected}}`. In the
  first segment, a different input reports
  `{:failed, {:input_mismatch, supplied, recorded}}`. The worker checks
  both before claiming the run so a mismatch leaves the current claim intact.
  Journal read and write failures report
  `{:failed, {:store, operation, reason}}`.
  Invalid journal metadata reports `{:failed, {:journal, message}}`.
  Handler callback failures report `{:failed, {:handler, callback, message}}`.
  A call made by a run started without `:handler` reports
  `{:failed, {:no_handler, name}}`.
  Runtime reply failures report `{:failed, {:runtime, :reply, message}}`.
  If the runtime fails to stop at `continue_as_new/1`, the worker reports
  `{:failed, {:runtime, :stop, message}}` and leaves the segment unfinished.

  After reporting a failure to its owner, the worker exits normally.
  """

  use GenServer, restart: :temporary

  alias Sturdy.Branches
  alias Sturdy.Call
  alias Sturdy.Callback
  alias Sturdy.Journal
  alias Sturdy.Journal.Record
  alias Sturdy.Key
  alias Sturdy.Replay
  alias Sturdy.Store

  defmodule Attempt do
    @moduledoc false

    @enforce_keys [:handle, :started_at_count, :branches]
    defstruct [
      :handle,
      :started_at_count,
      :branches,
      reached: MapSet.new(),
      targets: %{},
      waiting?: false,
      check_scheduled?: false
    ]
  end

  defmodule Activation do
    @moduledoc false
    @enforce_keys [:token, :timer]
    defstruct [:token, :timer]
  end

  @typedoc "The payload of a `{:sturdy, worker_pid, run_id, event}` message."
  @type event ::
          {:waiting, [Sturdy.Call.t()]}
          | {:continued, pos_integer(), Sturdy.Runtime.json_value()}
          | {:next_version, String.t()}
          | {:returned, Sturdy.Runtime.json_value()}
          | {:failed, failure()}
          | :fenced

  @typedoc "Why the worker stopped. See [When the program ends](#module-when-the-program-ends)."
  @type failure ::
          {:raised, String.t()}
          | {:crashed, term()}
          | {:start, term()}
          | {:claim, term()}
          | {:program_version_mismatch, String.t(), String.t()}
          | {:input_mismatch, Sturdy.Runtime.json_value(), Sturdy.Runtime.json_value()}
          | {:store, :load | :append, term()}
          | {:journal, String.t()}
          | {:handler, :prepare | :dispatch, String.t()}
          | {:no_handler, String.t()}
          | {:runtime, :reply | :stop, String.t()}

  @journal_poll_interval 1_000
  @claim_retries 3

  @option_names [
    :run_id,
    :store,
    :entry,
    :runtime,
    :program_version,
    :input,
    :handler,
    :owner
  ]

  @doc """
  A child spec for starting a worker under a supervisor. Its ID is
  derived from the store descriptor and run ID. Raises `ArgumentError`
  unless `options` include `:owner`.

  Treat the generated ID as opaque. To refer to a static child, keep the
  ID from the spec you started or set your own with `Supervisor.child_spec/2`.

  Pass sensitive store configuration by reference. OTP supervisor reports
  can include the child start arguments.
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(options) do
    unless Keyword.has_key?(options, :owner) do
      raise ArgumentError, "a supervised Sturdy.Worker needs an :owner option"
    end

    key = :erlang.term_to_binary(registration_key(options), [:deterministic])
    id = :crypto.hash(:sha256, key)

    %{
      id: {__MODULE__, id},
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary
    }
  end

  @doc """
  Starts a worker. If a worker already registered the same store and run
  ID on this node, returns `{:error, {:already_started, pid}}`. Raises
  `ArgumentError` for an unknown option, a missing required option, an
  invalid `:program_version`, or an `:input` outside the journal payload
  format.

  A successful start returns `{:ok, pid}`. The worker loads the journal and
  claims the run asynchronously. The owner receives read and claim failures
  as `{:failed, reason}` events, or `:fenced` if the worker loses the claim.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    options = options |> validate_options!() |> Keyword.put_new(:owner, self())
    name = {:via, Registry, {Sturdy.Registry, registration_key(options)}}
    GenServer.start_link(__MODULE__, options, name: name)
  end

  defp registration_key(options) do
    {Keyword.fetch!(options, :store), Keyword.fetch!(options, :run_id)}
  end

  @doc false
  def validate_options!(options) do
    options =
      options
      |> Keyword.validate!(@option_names)
      |> Keyword.put_new(:runtime, {Sturdy.Runtime.Process, []})

    for key <- [:run_id, :store, :entry, :program_version], not Keyword.has_key?(options, key) do
      raise ArgumentError, "the #{inspect(key)} option is required"
    end

    version = Keyword.fetch!(options, :program_version)

    unless Record.valid_program_version?(version) do
      raise ArgumentError, ":program_version must be a nonempty string, got: #{inspect(version)}"
    end

    case Keyword.fetch(options, :input) do
      {:ok, input} -> Keyword.put(options, :input, input_json(input))
      :error -> options
    end
  end

  @doc false
  @spec supplied_input(keyword()) :: Journal.supplied_input()
  def supplied_input(options) do
    case Keyword.fetch(options, :input) do
      {:ok, input} -> {:supplied, input}
      :error -> :none
    end
  end

  defp input_json(input) do
    Key.json(input)
  rescue
    error in ArgumentError ->
      reraise ArgumentError, "invalid :input: " <> Exception.message(error), __STACKTRACE__
  end

  @doc false
  def notify(store, run) do
    for {pid, _value} <- Registry.lookup(Sturdy.Registry, {store, run}),
        do: send(pid, :sturdy_notify)

    :ok
  end

  @impl true
  def init(options) do
    id = Keyword.fetch!(options, :run_id)
    store = Keyword.fetch!(options, :store)

    state = %{
      id: id,
      store: store,
      runtime: Keyword.fetch!(options, :runtime),
      entry: Keyword.fetch!(options, :entry),
      program_version: Keyword.get(options, :program_version),
      input: supplied_input(options),
      handler: Keyword.get(options, :handler),
      owner: Keyword.fetch!(options, :owner),
      epoch: nil,
      generation: nil,
      journal: Journal.new(id, store),
      cursor: nil,
      attempt: nil,
      attempts: 0,
      journal_poll_scheduled?: false,
      active: %{}
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    result =
      with {:ok, state, _decided} <- load_snapshot(state),
           :ok <- check_input(state),
           {:ok, state} <- claim(state, @claim_retries),
           {:ok, state} <- refresh(state),
           {:ok, state} <- record_start(state) do
        start_attempt(state)
      end

    finish(result)
  end

  @impl true
  def handle_info(
        {:sturdy_call, handle, ref, request},
        %{attempt: %Attempt{handle: handle}} = state
      ),
      do: finish(request(state, ref, request))

  def handle_info({:sturdy_call, _handle, _ref, _request}, state), do: {:noreply, state}

  def handle_info({:sturdy_deadline, key, token, kind}, state) do
    case state.active[key] do
      %Activation{token: ^token} ->
        finish(deadline_reached(state, key, kind))

      _ ->
        {:noreply, state}
    end
  end

  def handle_info(:sturdy_notify, state), do: finish(refresh(state))

  def handle_info(:sturdy_poll_journal, state) do
    state = %{state | journal_poll_scheduled?: false}

    if waiting_on_outside_result?(state) do
      case refresh(state) do
        {:ok, state} ->
          {:noreply, schedule_journal_poll(state, waiting_on_outside_result?(state))}

        stop ->
          finish(stop)
      end
    else
      {:noreply, state}
    end
  end

  def handle_info(
        {:sturdy_exit, handle, reason},
        %{attempt: %Attempt{handle: handle} = attempt} = state
      ) do
    finish(ended(%{state | attempt: nil}, attempt, reason))
  end

  def handle_info({:sturdy_exit, _handle, _reason}, state), do: {:noreply, state}

  def handle_info(
        {:sturdy_check_waiting, handle},
        %{attempt: %Attempt{handle: handle}} = state
      ) do
    state = put_in(state.attempt.check_scheduled?, false)
    {:noreply, state |> check_waiting() |> report_waiting()}
  end

  def handle_info({:sturdy_check_waiting, _handle}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{attempt: nil}), do: :ok

  def terminate(_reason, %{runtime: {adapter, _opts}, attempt: %Attempt{handle: handle}}) do
    adapter.stop(handle)
  end

  ## Attempts

  defp start_attempt(state) do
    input = Journal.program_input(state.journal, state.input)

    case Callback.start_runtime(state.runtime, state.entry, input) do
      {:ok, handle} ->
        attempt = %Attempt{
          handle: handle,
          started_at_count: state.journal.count,
          branches: Branches.new()
        }

        {:ok, %{state | attempt: attempt, attempts: state.attempts + 1}}

      {failure, reason} when failure in [:error, :callback_error] ->
        fail(state, {:start, reason})
    end
  end

  defp ended(state, _attempt, {:start, reason}), do: fail(state, {:start, reason})

  defp ended(state, attempt, {:returned, value}) do
    unused_calls =
      state.journal.calls
      |> Map.keys()
      |> Enum.reject(&MapSet.member?(attempt.reached, &1))
      |> Enum.sort()

    record = Record.returned(value, unused_calls)
    append(state, [record])
  end

  defp ended(state, _attempt, {:raised, message}), do: fail(state, {:raised, message})

  defp ended(state, attempt, {:crashed, reason}) do
    with {:ok, state} <- refresh(state) do
      # Only crashes restart the program within this worker.
      if state.attempts > 1 and state.journal.count == attempt.started_at_count,
        do: fail(state, {:crashed, reason}),
        else: start_attempt(state)
    end
  end

  # The old attempt stops before the boundary is read back, so outcomes the
  # read delivers can't reach the old segment's reply targets.
  defp continue_segment(%{attempt: attempt} = state, input) do
    {adapter, _opts} = state.runtime
    state = %{state | attempt: nil}

    case Callback.ok(fn -> adapter.stop(attempt.handle) end, "runtime stop/1") do
      :ok -> start_segment(state, input)
      {:error, diagnostic} -> fail(state, {:runtime, :stop, diagnostic})
    end
  end

  defp start_segment(state, input) do
    segment = state.journal.segment + 1
    Enum.each(state.active, fn {_key, activation} -> cancel_timer(activation) end)
    state = %{state | attempts: 0, active: %{}}

    with {:ok, state} <- append(state, [Record.continued(segment, input)]) do
      tell(state, {:continued, segment, input})

      if state.journal.program_version == state.program_version,
        do: start_attempt(state),
        else: {:stop, {:next_version, state.journal.program_version}, state}
    end
  end

  ## Requests from the program

  defp request(state, ref, request) do
    case Replay.plan(state.journal, state.attempt.branches, request) do
      {:error, message} ->
        fail(state, {:raised, message})

      {:continued, input} ->
        continue_segment(state, input)

      {:reply, value, branches} ->
        send_reply(state, ref, value, branches)

      {:fork, children, branches} ->
        send_reply(state, ref, children, branches)

      {:call, plan, branches} ->
        state = put_in(state.attempt.branches, branches)

        with {:ok, state} <- apply_transition(state, plan.transition) do
          state = update_in(state.attempt.reached, &MapSet.put(&1, plan.entry["key"]))
          serve(state, ref, plan, Replay.resolve(plan, state.journal, state.attempt.branches))
        end
    end
  end

  defp serve(state, ref, _plan, {:reply, outcome, branches}),
    do: send_reply(state, ref, outcome, branches)

  defp serve(state, ref, plan, {:wait, branches}) do
    key = plan.entry["key"]
    call = Journal.to_call(state.journal, Journal.recorded(state.journal, key), state.store)
    call = %{call | branch: plan.branch, resumed?: plan.origin == :recorded}
    target = {plan.branch, ref, call.kind != :sleep}

    attempt = %{
      state.attempt
      | branches: branches,
        targets: Map.put(state.attempt.targets, key, target)
    }

    state = %{state | attempt: attempt}

    with {:ok, state} <- activate(state, call) do
      {:ok, schedule_journal_poll(state, polling_target?(state.attempt.targets[key]))}
    end
  end

  defp apply_transition(state, {:new_call, fields, prepare?}) do
    record = Record.call(fields, System.system_time(:millisecond))

    with {:ok, record} <- prepare_record(state, record, prepare?) do
      append(state, Replay.new_records(record))
    end
  end

  defp apply_transition(state, {:records, records}), do: append(state, records)

  defp apply_transition(state, {:catch_up, key}) do
    if Map.has_key?(state.active, key), do: {:ok, state}, else: refresh(state)
  end

  defp apply_transition(state, :unchanged), do: {:ok, state}

  defp prepare_record(_state, record, false), do: {:ok, record}

  defp prepare_record(%{handler: nil} = state, record, true),
    do: fail(state, {:no_handler, record["name"]})

  defp prepare_record(state, record, true) do
    with {:ok, data} <- prepare(state, record), do: {:ok, Map.put(record, "data", data)}
  end

  defp prepare(state, record) do
    result =
      Callback.invoke(fn ->
        {module, config} = state.handler

        data =
          if Code.ensure_loaded?(module) and function_exported?(module, :prepare, 2),
            do: module.prepare(Call.from_record(record, state.id, nil), config),
            else: %{}

        unless is_map(data) do
          raise ArgumentError, "handler prepare/2 must return a JSON-compatible map"
        end

        Key.json(data)
      end)

    case result do
      {:ok, _data} = ok -> ok
      {:error, diagnostic} -> fail(state, {:handler, :prepare, diagnostic})
    end
  end

  defp dispatch(state, call) do
    invoked =
      Callback.invoke(fn ->
        {module, config} = state.handler
        dispatch_result(module.dispatch(call, config))
      end)

    with {:ok, result} <- invoked, do: result
  end

  defp dispatch_result(:pending), do: :pending

  defp dispatch_result({status, value}) when status in [:ok, :error],
    do: dispatch_result({status, value, []})

  defp dispatch_result({status, value, opts}) when status in [:ok, :error] and is_list(opts) do
    deps = opts |> Keyword.validate!(deps: []) |> Keyword.fetch!(:deps)

    unless Key.dependency_ids?(deps) do
      raise ArgumentError, "handler dispatch/2 dependencies must be a list of strings"
    end

    {:outcome, {status, dispatch_json(value)}, deps}
  end

  defp dispatch_result(other) do
    raise ArgumentError,
          "handler dispatch/2 must return {:ok, value}, {:error, reason}, either with " <>
            "options, or :pending, got: #{inspect(other)}"
  end

  defp dispatch_json(value) do
    Key.json(value)
  rescue
    error in ArgumentError ->
      reraise ArgumentError,
              "handler dispatch/2 returned an invalid payload (#{Exception.message(error)})",
              __STACKTRACE__
  end

  defp activate(state, %{key: key}) when is_map_key(state.active, key),
    do: {:ok, state}

  defp activate(state, %{key: key} = call) do
    now = System.system_time(:millisecond)

    case Replay.activation(call, now) do
      {:expire, outcome} ->
        append(state, [outcome])

      {:activate, deadline} ->
        token = make_ref()
        timer = arm(key, token, deadline, now)

        case maybe_dispatch(state, call) do
          :pending ->
            {:ok, put_in(state.active[key], %Activation{token: token, timer: timer})}

          # The worker records a returned outcome with its own epoch, before
          # it handles a deadline message that may already be queued.
          {:outcome, outcome, deps} ->
            state = put_in(state.active[key], %Activation{token: token, timer: timer})
            append(state, [Record.result(call.segment, key, outcome, deps)])

          {:no_handler, _name} = reason ->
            fail(state, reason)

          {:error, diagnostic} ->
            fail(state, {:handler, :dispatch, diagnostic})
        end
    end
  end

  defp maybe_dispatch(%{handler: nil}, %{kind: :call, name: name}), do: {:no_handler, name}

  defp maybe_dispatch(state, %{kind: :call} = call), do: dispatch(state, call)
  defp maybe_dispatch(_state, _call), do: :pending

  defp arm(_key, _token, nil, _now), do: nil

  # Erlang timers must expire by the runtime's end time. A deadline beyond
  # that limit cannot come due in this worker's lifetime.
  defp arm(key, token, {kind, deadline}, now) do
    delay = max(deadline - now, 0)
    end_time = System.convert_time_unit(:erlang.system_info(:end_time), :native, :millisecond)

    if delay <= end_time - System.monotonic_time(:millisecond) do
      Process.send_after(self(), {:sturdy_deadline, key, token, kind}, delay)
    end
  end

  defp deadline_reached(state, key, kind) do
    if Journal.suspended?(state.journal, key),
      do: {:ok, %{state | active: Map.delete(state.active, key)}},
      else: append(state, [Replay.deadline_record(state.journal.segment, key, kind)])
  end

  ## The journal

  defp deliver(state, key) do
    {activation, active} = Map.pop(state.active, key)
    cancel_timer(activation)
    reply_target(%{state | active: active}, key)
  end

  defp cancel_timer(%Activation{timer: timer}) when is_reference(timer),
    do: Process.cancel_timer(timer)

  defp cancel_timer(_activation), do: :ok

  defp reply_target(%{attempt: nil} = state, _key), do: {:ok, state}

  defp reply_target(state, key) do
    case Map.pop(state.attempt.targets, key) do
      {nil, _targets} ->
        {:ok, state}

      {{branch, ref, _poll?}, targets} ->
        {:reply, outcome, branches} =
          Replay.answer(state.attempt.branches, branch, Journal.outcome(state.journal, key))

        state = put_in(state.attempt.targets, targets)
        send_reply(state, ref, outcome, branches)
    end
  end

  defp waiting_on_outside_result?(%{attempt: nil}), do: false

  defp waiting_on_outside_result?(%{attempt: %Attempt{targets: targets}}) do
    Enum.any?(targets, fn {_key, target} -> polling_target?(target) end)
  end

  defp polling_target?({_branch, _ref, poll?}), do: poll?
  defp polling_target?(nil), do: false

  defp schedule_journal_poll(%{journal_poll_scheduled?: false} = state, true) do
    Process.send_after(self(), :sturdy_poll_journal, @journal_poll_interval)
    %{state | journal_poll_scheduled?: true}
  end

  defp schedule_journal_poll(state, _needed?), do: state

  defp append(state, records) do
    with {:ok, state} <- store_append(state, records), do: refresh(state)
  end

  # The worker appends only to a run that hasn't returned, so each of its
  # `start` and `continued` records advances the generation.
  defp store_append(state, records) do
    case Store.append(state.store, state.id, records, state.epoch) do
      {:ok, epoch} ->
        generation = state.generation + Store.selection_generation(records)
        {:ok, %{state | epoch: epoch, generation: generation}}

      {:error, :fenced} ->
        {:stop, :fenced, state}

      {:error, reason} ->
        fail(state, {:store, :append, reason})
    end
  end

  defp refresh(state) do
    with {:ok, state, decided} <- load_snapshot(state),
         do: apply_journal(state, decided)
  end

  defp load_snapshot(state) do
    with {:ok, journal, cursor, decided} <- load_journal(state),
         :ok <- check_selection(state, journal) do
      {:ok, %{state | journal: journal, cursor: cursor}, decided}
    end
  end

  defp load_journal(state) do
    case Store.load(state.store, state.id, state.cursor) do
      {:ok, records, cursor} ->
        case Journal.try_fold_decisions(state.journal, records) do
          {:ok, journal, decided} -> {:ok, journal, cursor, decided}
          {:error, message} -> fail(state, {:journal, message})
        end

      {:error, reason} ->
        fail(state, {:store, :load, reason})
    end
  end

  defp check_selection(state, journal) do
    with :ok <- check_generation(state, journal), do: check_version(state, journal)
  end

  # While the worker holds the claim, only its own `start` and `continued`
  # records may change the generation, and `state.generation` counts them.
  # Any other change to the version or input also changes the generation,
  # so this check covers them.
  defp check_generation(%{epoch: nil}, _journal), do: :ok

  defp check_generation(state, %{selection_generation: generation}) do
    if generation == state.generation, do: :ok, else: {:stop, :fenced, state}
  end

  # A returned run runs no code, so any version can read its return value.
  defp check_version(_state, %{ended: {:returned, _value}}), do: :ok

  defp check_version(%{epoch: nil} = state, %{program_version: version})
       when version != nil and version != state.program_version,
       do: fail(state, {:program_version_mismatch, state.program_version, version})

  defp check_version(_state, _journal), do: :ok

  # Checked before each claim, so a mismatched worker doesn't fence the
  # run's worker.
  defp check_input(state) do
    with {:error, mismatch} <- Journal.check_input(state.journal, state.input),
         do: fail(state, mismatch)
  end

  defp record_start(%{journal: %{input: :unrecorded}} = state) do
    record =
      Record.start(
        state.program_version,
        Journal.program_input(state.journal, state.input)
      )

    append(state, [record])
  end

  defp record_start(state), do: {:ok, state}

  defp apply_journal(%{journal: %{ended: {:returned, value}}} = state, _decided),
    do: {:stop, {:returned, value}, state}

  defp apply_journal(state, decided) do
    Enum.reduce_while(decided, {:ok, state}, fn key, {:ok, state} ->
      case deliver(state, key) do
        {:ok, _state} = next -> {:cont, next}
        stop -> {:halt, stop}
      end
    end)
  end

  defp fail(state, reason), do: {:stop, {:failed, reason}, state}

  defp finish({:ok, state}), do: {:noreply, report_waiting(state)}

  defp finish({:stop, event, state}) do
    tell(state, event)
    {:stop, :normal, state}
  end

  # The check runs after the messages already in the mailbox, such as the
  # notification from a Sturdy.complete/3 call made in dispatch/2.
  defp report_waiting(%{attempt: %Attempt{waiting?: false, check_scheduled?: false}} = state) do
    if Branches.stopped?(state.attempt.branches) do
      send(self(), {:sturdy_check_waiting, state.attempt.handle})
      put_in(state.attempt.check_scheduled?, true)
    else
      state
    end
  end

  defp report_waiting(state), do: state

  defp check_waiting(%{attempt: %Attempt{waiting?: false, branches: branches}} = state) do
    if Branches.stopped?(branches) do
      tell(state, {:waiting, waiting_calls(state)})
      put_in(state.attempt.waiting?, true)
    else
      state
    end
  end

  defp check_waiting(state), do: state

  defp waiting_calls(state) do
    state.attempt.targets
    |> Enum.map(fn {key, {branch, _ref, _poll?}} ->
      %{Journal.recorded(state.journal, key) | "branch" => branch}
    end)
    |> then(&Journal.to_calls(state.journal, &1, state.store))
  end

  defp claim(state, retries_left) do
    case Store.claim(state.store, state.id, state.journal.selection_generation) do
      :stale_selection when retries_left > 0 ->
        with {:ok, state, _decided} <- load_snapshot(state),
             :ok <- check_input(state),
             do: claim(state, retries_left - 1)

      :stale_selection ->
        claim_result(state, {:error, :contention})

      result ->
        claim_result(state, result)
    end
  end

  defp claim_result(state, {:ok, epoch}),
    do: {:ok, %{state | epoch: epoch, generation: state.journal.selection_generation}}

  defp claim_result(state, {:error, reason}) when reason in [:claimed_elsewhere, :fenced],
    do: {:stop, :fenced, state}

  defp claim_result(state, {:error, reason}), do: fail(state, {:claim, reason})

  defp send_reply(
         %{runtime: {adapter, _opts}, attempt: %Attempt{handle: handle}} = state,
         ref,
         result,
         branches
       ) do
    case Callback.ok(fn -> adapter.reply(handle, ref, result) end, "runtime reply/3") do
      :ok -> {:ok, %{state | attempt: %{state.attempt | branches: branches, waiting?: false}}}
      {:error, diagnostic} -> fail(state, {:runtime, :reply, diagnostic})
    end
  end

  defp tell(state, event), do: send(state.owner, {:sturdy, self(), state.id, event})
end
