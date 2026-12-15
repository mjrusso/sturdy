defmodule SturdyPlayground.Services do
  @moduledoc """
  The simulated external services the handler calls, and whether each is
  up. A call to a service that is down returns an error.
  """

  use Agent

  @services ["draft", "lint", "publish"]

  def start_link(_arg),
    do: Agent.start_link(fn -> Map.new(@services, &{&1, true}) end, name: __MODULE__)

  @doc "Lists services and their availability in display order."
  @spec list() :: [{String.t(), boolean()}]
  def list, do: Agent.get(__MODULE__, fn up -> Enum.map(@services, &{&1, up[&1]}) end)

  @spec up?(String.t()) :: boolean()
  def up?(service), do: Agent.get(__MODULE__, &Map.get(&1, service, true))

  @spec toggle(String.t()) :: :ok
  def toggle(service) when service in @services,
    do: Agent.update(__MODULE__, &Map.update!(&1, service, fn up -> not up end))
end
