defmodule Sturdy.UnconfirmedWriteStore do
  @moduledoc """
  A `Sturdy.Store.Memory` wrapper whose append of a batch starting with a
  record of `type` keeps only the first `prefix` records and returns
  `{:error, :timeout}`, as an append whose commit status is unknown.
  """

  alias Sturdy.Store.Memory

  def claim({memory, _type, _prefix}, run, generation), do: Memory.claim(memory, run, generation)

  def load({memory, _type, _prefix}, run, cursor), do: Memory.load(memory, run, cursor)

  def append({memory, type, prefix}, run, [%{"type" => type} | _] = records, epoch) do
    case Memory.append(memory, run, Enum.take(records, prefix), epoch) do
      {:ok, _epoch} -> {:error, :timeout}
      {:error, _reason} = error -> error
    end
  end

  def append({memory, _type, _prefix}, run, records, epoch),
    do: Memory.append(memory, run, records, epoch)
end
