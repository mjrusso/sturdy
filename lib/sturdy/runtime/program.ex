defmodule Sturdy.Runtime.Program do
  @moduledoc """
  The program side of a runtime adapter. Programs use `Sturdy.Program`; this
  module is for adapter authors.

  The adapter starts the program with `run/3` where the program runs and
  passes a channel, `{module, state}`, where `module` implements this
  behaviour. Each `Sturdy.Program` function sends a request to the
  channel's `request/2`, which forwards it to the worker and returns the
  worker's reply.
  """

  @doc "Forwards a request to the run's worker and returns its reply."
  @callback request(state :: term(), request()) :: term()

  @typedoc "The connection from the program to its worker."
  @type channel :: {module(), term()}

  @typedoc "A request from the program to the worker."
  @type request ::
          {:call, Sturdy.Key.branch(), String.t(), term(), keyword()}
          | {:fork, Sturdy.Key.branch(), pos_integer()}
          | {:join, Sturdy.Key.branch(), [Sturdy.Key.branch()]}
          | {:done, Sturdy.Key.branch()}

  @doc "Runs `module.function(input)` as the program's main process."
  @spec run(channel(), {module(), atom()}, term()) :: term()
  def run(channel, {module, function}, input) do
    Sturdy.Program.enter(channel, [])
    apply(module, function, [input])
  end
end
