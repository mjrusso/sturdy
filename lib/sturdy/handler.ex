defmodule Sturdy.Handler do
  @moduledoc """
  Handles external work, such as an HTTP request or a model call.
  Call arguments, outcomes, and handler data use the
  [journal payload format](Sturdy.Program.html#module-journal-payloads).

  A handler is `{module, config}`. For a new call, Sturdy calls `prepare/2`
  if the module defines it, records the call, and then calls `dispatch/2`.

      defmodule MyApp.EchoHandler do
        @behaviour Sturdy.Handler

        @impl true
        def dispatch(%Sturdy.Call{name: "echo", args: args}, _config), do: {:ok, args}
      end

  `dispatch/2` runs in the worker process. Return an outcome if it's
  ready. For slow work, start a separate process and return `:pending`.
  Any process can record the outcome later with `Sturdy.complete/3`.

      def dispatch(%Sturdy.Call{name: "render"} = call, _config) do
        Task.start(fn ->
          :ok = Sturdy.complete(call, MyApp.Renderer.render(call.args))
        end)

        :pending
      end

  If the restarted program reaches a pending call, Sturdy can dispatch it
  again with `resumed?: true` and the stored `data`. Overdue calls time out
  before redispatch. Use the IDs in the stored data to find the existing work
  or resend the request with the same idempotency key. A call key is unique
  only within a segment of a run: a program that continues as new can make
  the same request in each segment. Build idempotency keys from
  `call.run_id`, `call.segment`, and `call.key`.

  Choose an idempotency key in `prepare/2` and reuse it on every dispatch.
  If the job service returns a job ID, save it with `Sturdy.put_data/2`.
  Each data field keeps its first value, so the service must return the
  same job ID for repeated submissions with that key.

  A takeover can happen between recording a call and dispatching it, so
  two workers can dispatch the same call. A completion can also arrive
  concurrently with a recovery dispatch.

  A timeout resolves the call while any work the handler already dispatched
  can continue. A callback failure stops the worker and reports
  `{:failed, {:handler, callback, message}}` to the owner.

  ## External jobs

  This example assumes string run IDs and a job service that returns the
  same job ID when a submission is retried with the same idempotency key.
  The service includes `callback` in its completion message, which lets
  the host find the call even after a restart.

  `Jobs.outcome/2` returns `:pending` while the job is running and the
  tagged outcome when it finishes. If the job finishes after `dispatch/2`
  returns `:pending` and its completion callback is lost, the current
  worker can keep waiting. On redispatch, `Jobs.outcome/2` can recover the
  result using the saved job ID.

      def prepare(%Sturdy.Call{run_id: run_id, segment: segment, key: key}, _config) do
        %{"submission" => Enum.join([run_id, segment, key], "/")}
      end

      def dispatch(%Sturdy.Call{data: %{"job_id" => job_id}}, jobs) do
        Jobs.outcome(jobs, job_id)
      end

      def dispatch(call, jobs) do
        callback = %{
          "run_id" => call.run_id,
          "segment" => call.segment,
          "call_key" => call.key
        }

        opts = [idempotency_key: call.data["submission"], callback: callback]

        case Jobs.submit_or_get(jobs, call.args, opts) do
          {:ok, job_id} ->
            :ok = Sturdy.put_data(call, %{"job_id" => job_id})
            Jobs.outcome(jobs, job_id)

          {:error, :cancelled} ->
            {:error, "cancelled"}
        end
      end

      def job_finished(store, callback, outcome) do
        %{"run_id" => run_id, "segment" => segment, "call_key" => key} = callback

        with {:ok, journal} <- Sturdy.journal(store, run_id, segment: segment),
             %Sturdy.Call{} = call <- Sturdy.Journal.call(journal, key) do
          Sturdy.complete(call, outcome)
        end
      end

  The callback passes `{:ok, value}` or `{:error, reason}` as `outcome`.
  If submission succeeds but recording the job ID fails, the next dispatch
  uses the same submission key to recover the job.

  ## Cancelling a job

  Ask the job service to cancel the job by its saved ID or submission key.
  If the job already finished, report its actual outcome. If the service
  confirms cancellation, you can report it as an ordinary error with
  `Sturdy.complete(call, {:error, "cancelled"})`. The first outcome in the
  journal still wins, including a timeout.

  A cancellation request can reach the service before the original
  submission. Don't treat "job not found" as confirmation that the job
  won't start. For example, the service can record the cancellation
  under `call.data["submission"]` and reject later submissions with
  that key. In the example above, `dispatch/2` translates the service's
  `{:error, :cancelled}` response into the call outcome `{:error, "cancelled"}`.

  An agent might finish a reply while you cancel its turn.
  To prevent a cancelled turn from posting, the conversation service must
  check the turn's status and save the reply in one atomic operation.
  A separate check can miss a cancellation just before the write.

  If cancellation must survive a host crash, save the request in a durable
  job queue. On retry, check whether the job has finished or been cancelled.
  If so, report that outcome to Sturdy. If the job is still running, retry
  cancellation only if the service supports safe retries with the same ID.

  Deliver cancellation requests independently of the worker. After a
  timeout or an edit, Sturdy may never dispatch the call again.

  ## Dependency IDs

  Use dependency IDs when a later call depends on an earlier result that its
  arguments don't show, such as a conversation an agent continues from turn
  to turn.

  Supply `deps:` in the outcome returned by `dispatch/2`, in `Sturdy.complete/3`,
  or in `Sturdy.Store.completion/4` when recording the outcome in your own
  transaction.

      def dispatch(%Sturdy.Call{name: "turn"} = call, _config) do
        {reply, turn_id} = MyApp.Agent.turn(call.args)
        {:ok, reply, deps: [turn_id]}
      end

  Sturdy includes these IDs in the keys of later calls in the same branch
  and passes them to handlers in `Sturdy.Call.deps`.

  Suppose an edit changes the first question in a conversation. If the
  agent returns a different turn ID, the next question gets a new call key
  even if its wording is unchanged. Sturdy asks the agent again.

  Each `Sturdy.Program.parallel_map/2` branch starts with the parent's
  dependency IDs. When the map returns, the parent adds every branch's IDs
  to its own.
  """

  @doc """
  Returns the initial `call.data` as a JSON-compatible map. Use this
  optional callback to choose IDs before Sturdy records the call. Leave
  external work to `dispatch/2`. If you omit `prepare/2`, `data` starts empty.
  """
  @callback prepare(Sturdy.Call.t(), config :: term()) :: map()

  @doc """
  Starts the external work for a recorded call. Runs in the worker.

  Return `{:ok, value}` or `{:error, reason}`, with a JSON-compatible
  payload, to record the call's outcome. `{:error, reason}` is the
  program's result for the call, like an outcome passed to
  `Sturdy.complete/3`. Add `deps:` as a third element, as in
  `{:ok, value, deps: ids}`, to attach
  [dependency IDs](#module-dependency-ids). Return `:pending` when the
  outcome comes later through `Sturdy.complete/3`. An exception or any
  other return value stops the worker with
  `{:failed, {:handler, :dispatch, message}}`.
  """
  @callback dispatch(Sturdy.Call.t(), config :: term()) ::
              {:ok, term()}
              | {:error, term()}
              | {:ok, term(), [deps: [String.t()]]}
              | {:error, term(), [deps: [String.t()]]}
              | :pending

  @optional_callbacks prepare: 2
end
