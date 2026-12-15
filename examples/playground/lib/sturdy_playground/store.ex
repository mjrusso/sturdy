defmodule SturdyPlayground.Store do
  @moduledoc """
  The playground's journal store: `Sturdy.Store.Memory`, registered under
  this module's name so every process can reach it. Journals last until
  the server stops. Recovery across restarts would also require saving
  the code for each version and restoring the list of runs.
  """

  @doc "The store to pass to workers, previews, and the `Sturdy` functions."
  @spec store() :: Sturdy.Store.t()
  def store, do: {Sturdy.Store.Memory, __MODULE__}

  @doc """
  The run's records in store order. `Sturdy.Journal` describes each
  record type.
  """
  @spec records(String.t()) :: [Sturdy.Store.journal_record()]
  def records(run_id) do
    {:ok, records, _cursor} = Sturdy.Store.load(store(), run_id, nil)
    records
  end

  @doc false
  def child_spec(_arg), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  @doc false
  def start_link do
    with {:ok, pid} <- Sturdy.Store.Memory.start_link() do
      Process.register(pid, __MODULE__)
      {:ok, pid}
    end
  end
end
