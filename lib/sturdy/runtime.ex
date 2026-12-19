defmodule Sturdy.Runtime do
  @moduledoc """
  Starts and stops program attempts and forwards their calls to the run's
  worker.

  The adapter reports to the worker's pid:

    * `{:sturdy_call, handle, ref, request}` for each
      `t:Sturdy.Runtime.Program.request/0`. The handle identifies the
      attempt. The worker calls `reply/3` to deliver a result. If it
      accepts a `{:continue, [], state}` request or rejects an invalid
      request, it calls `stop/1` without replying.
    * `{:sturdy_exit, handle, reason}` once per attempt after a successful
      `start/4`. `reason` is `{:returned, value}` with a normalized JSON
      value, `{:raised, message}` for a program error with a UTF-8
      message, `{:crashed, reason}` for failures such as a sandbox running
      out of memory, or `{:start, reason}` if asynchronous startup fails.
      Report a return only after the main branch has received all replies
      and joined its children. Sturdy treats an early return, an invalid
      payload, or a malformed exit reason as a program error.
  """

  @type handle :: term()
  @type json_value ::
          nil | boolean() | number() | String.t() | [json_value()] | %{String.t() => json_value()}
  @type program_outcome :: {:returned, json_value()} | {:raised, String.t()} | {:crashed, term()}
  @type exit_reason :: program_outcome() | {:start, term()}

  @typedoc """
  The program's module and function. With `Sturdy.Runtime.Kettlecorn`,
  name a module that exists only in the guest by its alias, such as
  `{Program, :run}`, which needs only the atom on the host. It also takes
  the module's name as a string, such as `"Elixir.Program"`, so a host
  that reads the name from user input doesn't create atoms.
  """
  @type entry :: {module() | String.t(), atom()}

  @doc """
  Starts an attempt owned by `worker`. The adapter must end the attempt and
  release its runtime resources if `worker` exits, including a normal exit.
  """
  @callback start(worker :: pid(), entry(), input :: json_value(), opts :: keyword()) ::
              {:ok, handle()} | {:error, term()}

  @doc "Delivers the worker's reply to the request identified by `ref`."
  @callback reply(handle(), ref :: term(), result :: term()) :: :ok

  @doc """
  Requests cancellation and releases the attempt's runtime resources.
  May be called by a process other than the owner. Cleanup may complete
  asynchronously. Calling this after the attempt has already ended
  returns `:ok`. An explicitly stopped attempt need not send a terminal
  event.
  """
  @callback stop(handle()) :: :ok

  @doc """
  Normalizes a program's return value where the program runs. Raises
  `ArgumentError` for values outside Sturdy's JSON format.
  """
  @spec json_return(term()) :: json_value()
  def json_return(value) do
    Sturdy.Key.json(value)
  rescue
    error in ArgumentError ->
      reraise ArgumentError,
              "invalid program return value: #{Exception.message(error)}",
              __STACKTRACE__
  end
end
