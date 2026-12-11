defmodule Sturdy.TestHandler do
  @moduledoc """
  Sends dispatched calls to the test process so it can complete them.
  Calls named `"ask"` stay pending without sending a message.
  """

  @behaviour Sturdy.Handler

  @impl true
  def prepare(call, _test), do: %{"turn" => "turn-" <> call.key}

  @impl true
  def dispatch(%{name: "ask"}, _test), do: :pending

  def dispatch(call, test) do
    send(test, {:dispatched, call})
    :pending
  end
end
