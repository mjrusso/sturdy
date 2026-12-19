defmodule Sturdy.Runtime.Program do
  @moduledoc """
  Connects `Sturdy.Program` to a runtime adapter.

  In the program's main process, call `run/3` with a channel
  `{module, state}`. The module implements this behaviour. Its `request/2`
  callback forwards durable calls to the worker. When the worker accepts
  a continuation, it stops the attempt without replying.
  """

  @doc "Forwards a request and waits for a reply or the end of the attempt."
  @callback request(state :: term(), request()) :: term()

  @typedoc "The connection from the program to its worker."
  @type channel :: {module(), term()}

  @typedoc """
  A request from the program to the worker. External calls accept
  `:timeout` and `:exclusive`. Omit unused options instead of passing
  `nil`. Names starting with `sturdy.` are reserved. Built-in calls
  require these exact argument maps.

    * `sturdy.next_signal` takes `%{"topic" => topic}` and accepts only `:timeout`.
    * `sturdy.sleep` takes `%{"ms" => ms}` and no options.
    * `sturdy.now` takes `%{}` and no options.
  """
  @type request ::
          {:call, Sturdy.Key.branch(), String.t(), term(), keyword()}
          | {:fork, Sturdy.Key.branch(), pos_integer()}
          | {:join, Sturdy.Key.branch(), [Sturdy.Key.branch()]}
          | {:done, Sturdy.Key.branch()}
          | {:continue, Sturdy.Key.branch(), Sturdy.Runtime.json_value()}

  @doc "Runs `module.function(input)` as the program's main process."
  @spec run(channel(), {module(), atom()}, term()) :: term()
  def run(channel, {module, function}, input) do
    Sturdy.Program.enter(channel, [])
    apply(module, function, [input])
  end
end
