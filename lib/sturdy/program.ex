defmodule Sturdy.Program do
  @moduledoc """
  Functions a program calls to do durable work. The journal records outcomes
  for external calls, signal waits, sleeps, and clock reads. When the program
  restarts from the top, matching calls return their recorded outcomes.

  Make these calls from the program's main process or from a
  `parallel_map/2` branch. Calls from other processes raise. Only the
  main process can call `continue_as_new/1`.
  Runtime adapters connect these functions to the worker through
  `Sturdy.Runtime.Program`.

  ## Journal payloads

  Sturdy normalizes inputs, call arguments, outcomes, handler data,
  signals, and return values through JSON. Use UTF-8 strings, numbers,
  atoms, proper lists, and plain maps. Map keys must be strings or atoms
  other than `nil`. Integers, including recorded timeouts, can have up to
  310 digits.

  Atom keys become strings. Atom values also become strings except for
  `nil`, `true`, and `false`. For example, `%{status: :approved}`
  becomes `%{"status" => "approved"}`.

  Convert tuples, structs, and PIDs before passing them as payloads.
  Map keys must be unique after conversion.
  """

  @context :sturdy_program

  @doc false
  def enter(channel, branch), do: Process.put(@context, {channel, branch})

  @doc """
  Requests external work named `name` from the worker's handler. Pass `args`
  in the [journal payload format](#module-journal-payloads). Returns
  `{:ok, value}`, `{:error, reason}`, or `:timeout`. Names beginning with
  `sturdy.` are reserved and raise `ArgumentError`, as do options other
  than `timeout:` and `exclusive:`. Neither option accepts `nil`.

  Set `timeout:` to a non-negative integer in milliseconds. Omit it or
  pass `:infinity` for no deadline.
  Once the deadline passes, the worker can record a timeout. The first
  recorded outcome wins. Dispatched work can continue after timeout.
  Run slow work outside `c:Sturdy.Handler.dispatch/2` so the worker can
  process deadlines and requests from other branches. A recorded call
  keeps its original deadline on replay.

  Repeated calls with identical names and arguments in one branch match
  by occurrence. If you insert an identical call before a recorded call,
  the inserted call can take its outcome. Keep the recorded call's arguments
  and give the inserted call distinct arguments. When designing a program,
  include a stable ID in each request that needs its own outcome across edits.

  Set `exclusive:` to a UTF-8 string naming a resource, such as a shared
  session or file. If you don't need a reservation, omit the option.

  Within each enclosing `parallel_map`, the first recorded call naming the
  resource reserves it for that item's branch and the branches it starts.
  A call on it from another item's branch raises `ArgumentError`. The
  parent can use the resource again when the map returns. Changing
  `exclusive:` on a matching recorded call ends the attempt and the worker
  reports `{:failed, {:raised, message}}` to the owner.
  """
  @spec call(String.t(), term(), keyword()) ::
          {:ok, Sturdy.Runtime.json_value()} | {:error, Sturdy.Runtime.json_value()} | :timeout
  def call(name, args, opts \\ []) when is_binary(name) do
    if String.starts_with?(name, "sturdy.") do
      raise ArgumentError,
            "call names beginning with \"sturdy.\" are reserved, got: #{inspect(name)}"
    end

    record_call(name, args, Keyword.validate!(opts, [:timeout, :exclusive]))
  end

  defp record_call(name, args, opts) do
    {channel, branch} = context!()

    case request(channel, {:call, branch, name, args, opts}) do
      {:sturdy_refused, message} -> raise ArgumentError, message
      outcome -> outcome
    end
  end

  @doc """
  Fully enumerates the finite input, then runs `fun` in one task and one
  durable branch per item. Returns the results in input order. There is no
  concurrency limit. Pass batches to bound concurrency for large inputs.

  Branch identity includes each item's position. When an edit reorders the
  items, calls that move to a different branch can run again.
  """
  @spec parallel_map(Enumerable.t(), (term() -> term())) :: [term()]
  def parallel_map(items, fun) when is_function(fun, 1) do
    case Enum.to_list(items) do
      [] -> []
      items -> run_branches(context!(), items, fun)
    end
  end

  defp run_branches({channel, branch}, items, fun) do
    branches = request(channel, {:fork, branch, length(items)})

    results =
      items
      |> Enum.zip(branches)
      |> Enum.map(fn {item, child} ->
        Task.async(fn -> in_branch(channel, child, fun, item) end)
      end)
      |> Task.await_many(:infinity)

    :ok = request(channel, {:join, branch, branches})
    results
  end

  # A branch says when it is done, so a preview can tell a program that
  # waits on its branches from one that is blocked.
  defp in_branch(channel, branch, fun, item) do
    enter(channel, branch)
    result = fun.(item)
    :ok = request(channel, {:done, branch})
    result
  end

  @doc """
  Waits for the next signal on `topic` and returns the
  [journal payload](#module-journal-payloads) recorded by `Sturdy.signal/5`.

  With `timeout:` set to a non-negative integer in milliseconds, a timeout
  record can resolve the wait after the deadline, and the wait returns
  `:timeout` if that record comes before a signal. The default,
  `:infinity`, waits without a deadline. Passing `nil` is invalid.
  """
  @spec next_signal(String.t(), keyword()) :: Sturdy.Runtime.json_value() | :timeout
  def next_signal(topic, opts \\ []) when is_binary(topic) do
    opts = Keyword.validate!(opts, [:timeout])

    case record_call("sturdy.next_signal", %{"topic" => topic}, opts) do
      {:ok, value} -> value
      :timeout -> :timeout
    end
  end

  @doc """
  Waits `ms` milliseconds, counted from the first attempt that reached this call.

  If the worker stops during the sleep, the application must start another
  worker to continue the run. See [Resume a run](readme.html#resume-a-run).
  """
  @spec sleep(non_neg_integer()) :: :ok
  def sleep(ms) when is_integer(ms) and ms >= 0 do
    {:ok, nil} = record_call("sturdy.sleep", %{"ms" => ms}, [])
    :ok
  end

  @doc "The time, in milliseconds since the Unix epoch, as the first attempt read it."
  @spec now() :: integer()
  def now do
    {:ok, ms} = record_call("sturdy.now", %{}, [])
    ms
  end

  @doc """
  Ends the current segment and starts the next one with `state` as the
  program's input. This function never returns.

  Use it at the end of a round in a long-running loop. If the worker
  restarts, it replays only the current round. Buffered signals carry
  over. Calls, outcomes, and resource reservations stay in the old segment.

  The next segment receives `state` in normalized
  [journal payload format](#module-journal-payloads). Calling this function
  from a `parallel_map/2` branch or passing an invalid state raises
  `ArgumentError`.
  """
  @spec continue_as_new(term()) :: no_return()
  def continue_as_new(state) do
    {channel, branch} = context!()

    unless branch == [] do
      raise ArgumentError,
            "continue_as_new can be called only from the program's main process, " <>
              "not from a parallel_map branch"
    end

    # The worker ends the attempt instead of replying.
    _reply = request(channel, {:continue, branch, continue_state(state)})
    raise "the worker answered a continue_as_new request"
  end

  defp continue_state(state) do
    Sturdy.Key.json(state)
  rescue
    error in ArgumentError ->
      reraise ArgumentError,
              "invalid continue_as_new state: " <> Exception.message(error),
              __STACKTRACE__
  end

  defp request({module, state}, request), do: module.request(state, request)

  defp context! do
    Process.get(@context) ||
      raise "calls can be made only from the program's main process or a parallel_map " <>
              "branch; start this process with parallel_map"
  end
end
