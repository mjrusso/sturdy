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

  Save IDs learned during dispatch, such as a job ID, with
  `Sturdy.put_data/2`. Each data field keeps its first value, so choose the
  idempotency key in `prepare/2`: every attempt then submits the same job
  and learns the same ID.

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
        {:ok, job_id} =
          Jobs.submit_or_get(jobs, call.args,
            idempotency_key: call.data["submission"],
            callback: %{
              "run_id" => call.run_id,
              "segment" => call.segment,
              "call_key" => call.key
            }
          )

        :ok = Sturdy.put_data(call, %{"job_id" => job_id})
        Jobs.outcome(jobs, job_id)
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

  ## Dependency IDs

  Use dependency IDs when a later call depends on an earlier result that its
  arguments don't show, such as a conversation an agent continues from turn
  to turn. A handler attaches them to an outcome, such as the ID of an agent
  turn, with the `deps:` option, either in the outcome `dispatch/2` returns
  or in `Sturdy.complete/3`:

      def dispatch(%Sturdy.Call{name: "turn"} = call, _config) do
        {reply, turn_id} = MyApp.Agent.turn(call.args)
        {:ok, reply, deps: [turn_id]}
      end

  Once a branch receives the outcome, Sturdy includes those IDs when hashing
  later call keys and passes them to handlers in `Sturdy.Call.deps`. When an
  earlier call gets a new outcome with different dependency IDs, such as
  after an edit, later calls get new keys even if their names and arguments
  are unchanged. They run again instead of reusing outcomes recorded after
  the old result.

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
