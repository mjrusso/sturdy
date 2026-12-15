defmodule Sturdy.HookStore do
  @moduledoc """
  A `Sturdy.Store.Memory` wrapper that runs `hooks.claim.()` before a claim
  and `hooks.append.(records)` after a successful append, in the calling
  process, to place another event at that point.
  """

  alias Sturdy.Store.Memory

  def load({memory, _hooks}, run, cursor), do: Memory.load(memory, run, cursor)

  def claim({memory, hooks}, run, generation) do
    Map.get(hooks, :claim, fn -> :ok end).()
    Memory.claim(memory, run, generation)
  end

  def append({memory, hooks}, run, records, epoch) do
    with {:ok, _epoch} = ok <- Memory.append(memory, run, records, epoch) do
      Map.get(hooks, :append, fn _records -> :ok end).(records)
      ok
    end
  end
end
