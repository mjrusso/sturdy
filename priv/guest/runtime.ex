defmodule Sturdy.Runtime.Kettlecorn.Guest do
  @moduledoc false
  @behaviour Sturdy.Runtime.Program

  def run(entry, input) do
    value = Sturdy.Runtime.Program.run({__MODULE__, nil}, entry, input)
    Sturdy.Runtime.json_return(value)
  end

  @impl true
  def request(nil, request) do
    # The call name must match the host handler in Sturdy.Runtime.Kettlecorn.
    {:ok, result} = Kettlecorn.Host.call("sturdy", %{"request" => request}, timeout: :infinity)
    result
  end
end
