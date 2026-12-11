defmodule Sturdy.Store.Memory do
  @moduledoc """
  A store held in an `Agent`, for tests. Its records last as long as the
  agent does.

      {:ok, pid} = Sturdy.Store.Memory.start_link()
      store = {Sturdy.Store.Memory, pid}
  """

  @behaviour Sturdy.Store

  @spec start_link() :: Agent.on_start()
  def start_link, do: Agent.start_link(fn -> %{} end)

  @impl true
  def load(agent, run, cursor) do
    records = Agent.get(agent, &runs(&1, run).records)
    {:ok, Enum.drop(records, cursor || 0), length(records)}
  end

  @impl true
  def append(agent, run, records, epoch) do
    Agent.get_and_update(agent, fn state ->
      current = runs(state, run)

      if epoch in [nil, current.epoch],
        do: {{:ok, epoch}, Map.put(state, run, %{current | records: current.records ++ records})},
        else: {{:error, :fenced}, state}
    end)
  end

  @impl true
  def commit_edit(agent, run, cursor, record) do
    Agent.get_and_update(agent, fn state ->
      current = runs(state, run)

      if length(current.records) == cursor do
        edited = %{
          current
          | records: current.records ++ [record],
            epoch: current.epoch + 1,
            selection_generation: current.selection_generation + 1
        }

        {:ok, Map.put(state, run, edited)}
      else
        {{:error, :stale_preview}, state}
      end
    end)
  end

  @impl true
  def claim(agent, run, generation) do
    Agent.get_and_update(agent, fn state ->
      current = runs(state, run)

      if current.selection_generation == generation,
        do: take_claim(state, run, current),
        else: {{:error, :stale_selection}, state}
    end)
  end

  defp take_claim(state, run, current) do
    epoch = current.epoch + 1
    {{:ok, epoch}, Map.put(state, run, %{current | epoch: epoch})}
  end

  defp runs(state, run),
    do: Map.get(state, run, %{records: [], epoch: 0, selection_generation: 0})
end
