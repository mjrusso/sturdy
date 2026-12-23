defmodule Sturdy.Worker do
  @moduledoc """
  Runs one program through a runtime adapter and resolves calls against its
  journal.

  The worker claims an unfinished run once at startup. A later claim or
  edit commit fences its writes (see `Sturdy.Store`). Each attempt starts
  at the top with the current journal.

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
      When resuming, pass the original `:input` again if `journal.input` is
      `:unrecorded`. Otherwise, omit it. An unfinished first segment rejects
      a different input. Later segments use the state passed to
      `Sturdy.Program.continue_as_new/1` and ignore `:input`.
    * `:handler`: `{module, config}` implementing `Sturdy.Handler`. One
      handler can serve multiple call names. Omit this option if the
      program uses only built-in operations.
    * `:owner`: the PID that receives the run's events. `start_link/1`
      defaults it to the caller. A child spec (`{Sturdy.Worker, options}`)
      requires it, because a supervisor calls `start_link/1`.

  ## Events

  The worker sends each event (`t:event/0`) to the owner as
  `{:sturdy, worker_pid, run_id, event}`:

    * `{:waiting, calls}`: every unfinished branch is waiting for a
      call's outcome. `calls` holds a `Sturdy.Call` for each. See
      [When the program waits](#module-when-the-program-waits).
    * `:parked`: the store saved the wait and released the claim.
      The worker stops.
    * `{:continued, segment, state}`: the program called
      `Sturdy.Program.continue_as_new/1`, and the run started segment
      `segment` with `state` as its input. The worker keeps running, unless
      it sends `{:next_version, version}` next.
    * `{:next_version, version}`: `Sturdy.select_next_version/1` selected
      another version for the segment that just started. The worker
      stops. Start a worker with that version to run the segment.
    * `{:returned, value}`: the program returned `value`, now or in an
      earlier attempt. The worker stops.
    * `{:failed, reason}`: the worker stops. Check `reason` before restarting
      it. See [Why a worker stops](#module-why-a-worker-stops).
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

  Once all unfinished branches are waiting, the worker collects the calls
  blocking progress in branch and position order. If the store implements
  `c:Sturdy.Store.park/5`, the worker passes those calls to the store.
  On success, it sends `:parked` to the owner and exits normally.

  Without `c:Sturdy.Store.park/5`, the worker stays alive and sends
  `{:waiting, calls}` to the owner. Match on `kind` and `args` to find a
  particular call, such as
  `%Sturdy.Call{kind: :next_signal, args: %{"topic" => "approval"}}`.

  The worker reports each new wait, including waits on a new attempt.
  It processes messages already in its mailbox before sending the event.
  A handler that returns an outcome or calls `Sturdy.complete/3` before
  `dispatch/2` returns won't trigger a waiting event for that call.

  The event describes the program when the worker sent it. An outcome can
  arrive before the owner acts on the event, and the program then
  continues. A worker can be stopped at any point, and a later worker
  resumes the run from the journal.

  ## Why a worker stops

  When the program returns, the worker saves the value in a `returned`
  record. The value must be a [journal payload](Sturdy.Program.html#module-journal-payloads).
  The worker and any later workers report the normalized value in
  `{:returned, value}`.

  A worker reports `:fenced` if it loses a claim, detects a change to the
  program selection, or has a write rejected as fenced. If it reads
  another worker's saved return first, it reports `{:returned, value}`.

  On failure, the worker sends `{:failed, reason}`. It exits normally
  after reporting a failure or `:fenced`.

  | Reason | What happened |
  | --- | --- |
  | `{:raised, message}` | The program raised an exception, or Sturdy rejected a runtime request or exit. |
  | `{:crashed, reason}` | The program crashed twice with no new journal records between crashes. |
  | `{:start, reason}` | The runtime failed to start the program. |
  | `{:claim, :stale_selection}` | The input or version selection kept changing while the worker tried to claim the run. It gave up after three retries. |
  | `{:claim, reason}` | The worker couldn't claim the run. |
  | `{:program_version_mismatch, supplied, selected}` | The supplied version differs from the version selected for the unfinished run. |
  | `{:input_mismatch, supplied, recorded}` | The supplied input differs from the input recorded for the unfinished first segment. |
  | `{:store, operation, reason}` | The worker couldn't read or write the journal or park the run. |
  | `{:journal, message}` | The journal contains invalid metadata. |
  | `{:handler, callback, message}` | The handler failed during `prepare/2` or `dispatch/2`. |
  | `{:no_handler, name}` | The worker needed to dispatch an external call but had no handler. |
  | `{:runtime, :reply, message}` | The runtime couldn't deliver a reply to the program. |
  | `{:runtime, :stop, message}` | The runtime failed to stop at `continue_as_new/1`. The segment remains unfinished. |

  Before claiming the run, the worker checks the version, input, and
  built-in runtime options. If a check fails, the worker doesn't call
  `c:Sturdy.Store.claim/3`. The Kettlecorn VM checks its own options when
  it starts.

  ## Retrying a failed run

  Whether to retry depends on the cause. For example, `{:start, reason}`
  can mean the runtime is temporarily unavailable or its options are invalid.

  * For `{:claim, :stale_selection}` or a version or input mismatch, reread
    the journal. Use the selected version and omit `:input` if the journal
    already contains it.
  * Fix invalid records, missing handlers, and program errors before
    restarting. For `{:crashed, reason}`, inspect the crash first. The
    worker already retried once without making journal progress.
  * For temporary store, handler, or runtime failures, limit retries and
    increase the delay between attempts. A handler may have started work
    before it failed. Reuse the same idempotency key on redispatch.

  If a handler returns `{:error, reason}`, Sturdy records it as the call
  outcome. Restarting the worker replays that error.
  """

  use GenServer, restart: :temporary
  require Logger

  alias Sturdy.Branches
  alias Sturdy.Call
  alias Sturdy.Callback
  alias Sturdy.Journal
  alias Sturdy.Journal.Record
  alias Sturdy.Key
  alias Sturdy.Options
  alias Sturdy.Replay
  alias Sturdy.Store

  defmodule Attempt do
    @moduledoc false

    @enforce_keys [:handle, :branches]
    defstruct @enforce_keys ++ [targets: %{}, waiting: :running]
  end

  @typedoc "The payload of a `{:sturdy, worker_pid, run_id, event}` message."
  @type event ::
          {:waiting, [Sturdy.Call.t()]}
          | {:continued, pos_integer(), Sturdy.Runtime.json_value()}
          | {:next_version, String.t()}
          | {:returned, Sturdy.Runtime.json_value()}
          | {:failed, failure()}
          | :parked
          | :fenced

  @typedoc "The reason in a `{:failed, reason}` event. See [Why a worker stops](#module-why-a-worker-stops)."
  @type failure ::
          {:raised, String.t()}
          | {:crashed, term()}
          | {:start, term()}
          | {:claim, term()}
          | {:program_version_mismatch, String.t(), String.t()}
          | {:input_mismatch, Sturdy.Runtime.json_value(), Sturdy.Runtime.json_value()}
          | {:store, :load | :append | :park, term()}
          | {:journal, String.t()}
          | {:handler, :prepare | :dispatch, String.t()}
          | {:no_handler, String.t()}
          | {:runtime, :reply | :stop, String.t()}

  @journal_poll_interval 1_000
  @claim_retries 3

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
    opts = Options.child_spec!(options)

    %{
      id: {__MODULE__, worker_id(opts.store, opts.run_id)},
      start: {__MODULE__, :start_link, [options]},
      restart: :temporary
    }
  end

  @doc """
  Starts a worker. If a worker already registered the same store and run
  ID on this node, returns `{:error, {:already_started, pid}}`. Raises
  `ArgumentError` for missing, unknown, or malformed worker options.

  For unfinished runs, the worker checks built-in runtime options before
  claiming the run. If that check fails, the owner receives
  `{:failed, {:start, reason}}`.

  A successful start returns `{:ok, pid}`. The worker loads the journal
  asynchronously. If the run has returned, it reports the saved value
  without claiming the run. The owner receives read and claim failures as
  `{:failed, reason}` events, or `:fenced` if the worker loses the claim.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(options) do
    options = Options.worker!(options)
    name = {:via, Registry, {Sturdy.Registry, worker_id(options.store, options.run_id)}}
    GenServer.start_link(__MODULE__, options, name: name)
  end

  defp worker_id(store, run) do
    :crypto.hash(:sha256, :erlang.term_to_binary({store, run}, [:deterministic]))
  end

  @doc false
  def notify(store, run) do
    id = worker_id(store, run)
    notify_local(id)
    :erpc.multicast(Node.list(:connected), __MODULE__, :notify_local, [id])
    :ok
  end

  @doc false
  def notify_local(id) do
    for {pid, _value} <- local_workers(id), do: send(pid, :sturdy_notify)
    :ok
  end

  defp local_workers(id) do
    Registry.lookup(Sturdy.Registry, id)
  rescue
    # The write already committed. The registry can be down during a restart.
    ArgumentError -> []
  end

  @impl true
  def init(options) do
    id = options.run_id
    store = options.store

    state = %{
      id: id,
      store: store,
      runtime: options.runtime,
      entry: options.entry,
      program_version: options.program_version,
      input: options.input,
      handler: options.handler,
      owner: options.owner,
      epoch: nil,
      generation: nil,
      journal: Journal.new(id, store),
      cursor: nil,
      attempt: nil,
      last_crash_count: nil,
      journal_poll_scheduled?: false,
      active: %{}
    }

    {:ok, state, {:continue, :start}}
  end

  @impl true
  def handle_continue(:start, state) do
    result =
      with {:ok, state} <- claim(state, @claim_retries),
           {:ok, state} <- refresh(state),
           {:ok, state} <- record_start(state) do
        start_attempt(Map.delete(state, :input))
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

  def handle_info({:timeout, timer, {:sturdy_deadline, key, kind}}, state)
      when is_reference(timer) do
    if state.active[key] == timer,
      do: finish(deadline_reached(state, key, kind)),
      else: {:noreply, state}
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
    reason = Replay.exit_reason(attempt.branches, reason)
    finish(ended(%{state | attempt: nil}, reason))
  end

  def handle_info({:sturdy_exit, _handle, _reason}, state), do: {:noreply, state}

  def handle_info(
        {:sturdy_check_waiting, handle},
        %{attempt: %Attempt{handle: handle, waiting: :scheduled}} = state
      ) do
    if Branches.stopped?(state.attempt.branches) do
      wait_for_calls(state, waiting_calls(state))
    else
      {:noreply, put_in(state.attempt.waiting, :running)}
    end
  end

  def handle_info({:sturdy_check_waiting, _handle}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{attempt: nil}), do: :ok

  def terminate(_reason, %{runtime: {adapter, _opts}, attempt: %Attempt{handle: handle}}) do
    case Callback.stop_runtime(adapter, handle) do
      :ok -> :ok
      {:error, diagnostic} -> Logger.error("Sturdy runtime cleanup failed: #{diagnostic}")
    end
  end

  ## Attempts

  defp start_attempt(state) do
    case Callback.start_runtime(state.runtime, state.entry, state.journal.input) do
      {:ok, handle} ->
        attempt = %Attempt{handle: handle, branches: Branches.new()}
        {:ok, %{state | attempt: attempt}}

      {:error, reason} ->
        fail(state, {:start, reason})
    end
  end

  defp ended(state, {:start, reason}), do: fail(state, {:start, reason})

  defp ended(state, {:returned, value}), do: append(state, [Record.returned(value)])

  defp ended(state, {:raised, message}), do: fail(state, {:raised, message})

  defp ended(state, {:crashed, reason}) do
    with {:ok, state} <- refresh(state) do
      if state.last_crash_count == state.journal.count,
        do: fail(state, {:crashed, reason}),
        else: start_attempt(%{state | last_crash_count: state.journal.count})
    end
  end

  # The old attempt stops before the boundary is read back, so outcomes the
  # read delivers can't reach the old segment's reply targets.
  defp continue_segment(%{attempt: attempt} = state, input) do
    {adapter, _opts} = state.runtime
    state = %{state | attempt: nil}

    case Callback.stop_runtime(adapter, attempt.handle) do
      :ok -> start_segment(state, input)
      {:error, diagnostic} -> fail(state, {:runtime, :stop, diagnostic})
    end
  end

  defp start_segment(state, input) do
    segment = state.journal.segment + 1
    Enum.each(state.active, fn {_key, timer} -> cancel_timer(timer) end)
    state = %{state | last_crash_count: nil, active: %{}}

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

      {:fork, children, _parallel, branches} ->
        send_reply(state, ref, children, branches)

      {:call, plan, branches} ->
        state = put_in(state.attempt.branches, branches)

        with {:ok, state} <- apply_transition(state, plan) do
          serve(state, ref, plan, Replay.resolve(plan, state.journal, state.attempt.branches))
        end
    end
  end

  defp serve(state, ref, _plan, {:reply, outcome, branches}),
    do: send_reply(state, ref, outcome, branches)

  defp serve(state, ref, plan, {:wait, branches}) do
    key = plan.entry["key"]
    call = Journal.to_call(state.journal, Journal.recorded(state.journal, key))
    call = %{call | branch: plan.requester, resumed?: plan.transition != :new_call}
    target = {call.branch, ref, call.kind != :sleep}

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

  defp apply_transition(state, %Replay{transition: :new_call, entry: fields}) do
    record = Record.call(fields, System.system_time(:millisecond))

    with {:ok, record} <- prepare_record(state, record, Call.kind(record["name"])) do
      append(state, Replay.new_records(record))
    end
  end

  defp apply_transition(state, %Replay{transition: {_action, record}}),
    do: append(state, [record])

  defp apply_transition(state, %Replay{transition: :catch_up, entry: %{"key" => key}}) do
    if Map.has_key?(state.active, key), do: {:ok, state}, else: refresh(state)
  end

  defp apply_transition(state, %Replay{transition: action}) when action in [:reuse, :wait],
    do: {:ok, state}

  defp prepare_record(%{handler: nil} = state, record, :call),
    do: fail(state, {:no_handler, record["name"]})

  defp prepare_record(state, record, :call) do
    with {:ok, data} <- prepare(state, record), do: {:ok, Map.put(record, "data", data)}
  end

  defp prepare_record(_state, record, _kind), do: {:ok, record}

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

  defp activate(state, %{key: key}) when is_map_key(state.active, key),
    do: {:ok, state}

  defp activate(state, %{key: key} = call) do
    now = System.system_time(:millisecond)

    case Replay.activation(call, now) do
      {:expire, outcome} ->
        append(state, [outcome])

      {:activate, deadline} ->
        state = put_in(state.active[key], arm(key, deadline, now))

        case maybe_dispatch(state, call) do
          {:ok, :pending} ->
            {:ok, state}

          # The worker records a returned outcome with its own epoch, before
          # it handles a deadline message that may already be queued.
          {:ok, record} ->
            append(state, [record])

          {:no_handler, _name} = reason ->
            fail(state, reason)

          {:error, diagnostic} ->
            fail(state, {:handler, :dispatch, diagnostic})
        end
    end
  end

  defp maybe_dispatch(%{handler: nil}, %{kind: :call, name: name}), do: {:no_handler, name}

  defp maybe_dispatch(%{handler: {module, config}}, %{kind: :call} = call) do
    Callback.invoke(fn -> Record.dispatch_result(call, module.dispatch(call, config)) end)
  end

  defp maybe_dispatch(_state, _call), do: {:ok, :pending}

  defp arm(_key, nil, _now), do: nil

  # Erlang timers must expire by the runtime's end time. A deadline beyond
  # that limit cannot come due in this worker's lifetime.
  defp arm(key, {kind, deadline}, now) do
    delay = max(deadline - now, 0)
    end_time = System.convert_time_unit(:erlang.system_info(:end_time), :native, :millisecond)

    if delay <= end_time - System.monotonic_time(:millisecond) do
      :erlang.start_timer(delay, self(), {:sturdy_deadline, key, kind})
    end
  end

  defp deadline_reached(state, key, kind) do
    if Journal.suspended?(state.journal, key),
      do: {:ok, %{state | active: Map.delete(state.active, key)}},
      else: append(state, [Replay.deadline_record(state.journal.segment, key, kind)])
  end

  ## The journal

  defp deliver(state, key) do
    {timer, active} = Map.pop(state.active, key)
    cancel_timer(timer)
    reply_target(%{state | active: active}, key)
  end

  defp cancel_timer(timer) when is_reference(timer),
    do: Process.cancel_timer(timer)

  defp cancel_timer(nil), do: :ok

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
    with {:ok, journal, cursor, decided} <- load_journal(state),
         :ok <- check_generation(state, journal) do
      apply_journal(%{state | journal: journal, cursor: cursor}, decided)
    end
  end

  defp load_journal(state) do
    case Store.load(state.store, state.id, state.cursor) do
      {:ok, records, cursor} ->
        case Journal.fold_decisions(state.journal, records) do
          {:ok, journal, decided} -> {:ok, journal, cursor, decided}
          {:error, reason} -> fail(state, reason)
        end

      {:error, reason} ->
        fail(state, {:store, :load, reason})
    end
  end

  # While the worker holds the claim, only its own `start` and `continued`
  # records may change the generation, and `state.generation` counts them.
  # Any other change to the version or input also changes the generation,
  # so this check covers them.
  defp check_generation(%{epoch: nil}, _journal), do: :ok

  defp check_generation(state, %{selection_generation: generation}) do
    if generation == state.generation, do: :ok, else: {:stop, :fenced, state}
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

  # Check the version and input before each claim so a mismatched worker
  # cannot fence the current owner.
  defp apply_journal(%{epoch: nil, journal: %{program_version: version}} = state, _decided)
       when version != nil and version != state.program_version,
       do: fail(state, {:program_version_mismatch, state.program_version, version})

  defp apply_journal(%{epoch: nil} = state, _decided) do
    case Journal.check_input(state.journal, state.input) do
      :ok -> {:ok, state}
      {:error, mismatch} -> fail(state, mismatch)
    end
  end

  defp apply_journal(state, decided) do
    Enum.reduce_while(decided, {:ok, state}, fn key, {:ok, state} ->
      case deliver(state, key) do
        {:ok, _state} = next -> {:cont, next}
        stop -> {:halt, stop}
      end
    end)
  end

  defp fail(state, reason), do: {:stop, {:failed, reason}, state}

  defp finish({:ok, state}), do: {:noreply, schedule_wait_check(state)}

  defp finish({:stop, event, state}) do
    tell(state, event)
    {:stop, :normal, state}
  end

  # The check runs after the messages already in the mailbox, such as the
  # notification from a Sturdy.complete/3 call made in dispatch/2.
  defp schedule_wait_check(%{attempt: %Attempt{waiting: :running}} = state) do
    if Branches.stopped?(state.attempt.branches) do
      send(self(), {:sturdy_check_waiting, state.attempt.handle})
      put_in(state.attempt.waiting, :scheduled)
    else
      state
    end
  end

  defp schedule_wait_check(state), do: state

  defp wait_for_calls(%{store: {module, config}} = state, calls) do
    now = System.system_time(:millisecond)

    cond do
      not function_exported?(module, :park, 5) ->
        tell(state, {:waiting, calls})
        {:noreply, put_in(state.attempt.waiting, :reported)}

      # A zero-delay timer can arrive after the wait check on every replay.
      Enum.any?(calls, &(Sturdy.Call.deadline(&1) <= now)) ->
        {:noreply, put_in(state.attempt.waiting, :running)}

      true ->
        result =
          Callback.invoke(fn ->
            module.park(config, state.id, state.epoch, state.cursor, calls)
          end)

        finish(park_result(state, result))
    end
  end

  defp park_result(state, {:ok, :ok}), do: {:stop, :parked, state}
  defp park_result(state, {:ok, {:error, :fenced}}), do: {:stop, :fenced, state}

  defp park_result(state, {:ok, {:error, :stale_cursor}}),
    do: refresh(put_in(state.attempt.waiting, :running))

  defp park_result(state, {:ok, {:error, reason}}), do: fail(state, {:store, :park, reason})
  defp park_result(state, {:error, reason}), do: fail(state, {:store, :park, reason})
  defp park_result(state, _), do: fail(state, {:store, :park, :invalid_result})

  defp waiting_calls(state) do
    state.attempt.targets
    |> Enum.map(fn {key, {branch, _ref, _poll?}} ->
      %{Journal.recorded(state.journal, key) | "branch" => branch}
    end)
    |> then(&Journal.to_calls(state.journal, &1))
  end

  defp check_runtime(%{runtime: {adapter, opts}} = state)
       when adapter in [Sturdy.Runtime.Process, Sturdy.Runtime.Kettlecorn] do
    case adapter.validate_options(opts) do
      :ok -> :ok
      {:error, reason} -> fail(state, {:start, reason})
    end
  end

  defp check_runtime(_state), do: :ok

  defp claim(state, retries_left) do
    with {:ok, state} <- refresh(state),
         :ok <- check_runtime(state) do
      case Store.claim(state.store, state.id, state.journal.selection_generation) do
        {:error, :stale_selection} when retries_left > 0 -> claim(state, retries_left - 1)
        result -> claim_result(state, result)
      end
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
    case Callback.reply(adapter, handle, ref, result) do
      :ok ->
        waiting = if state.attempt.waiting == :scheduled, do: :scheduled, else: :running
        {:ok, %{state | attempt: %{state.attempt | branches: branches, waiting: waiting}}}

      {:error, diagnostic} ->
        fail(state, {:runtime, :reply, diagnostic})
    end
  end

  defp tell(state, event), do: send(state.owner, {:sturdy, self(), state.id, event})
end
