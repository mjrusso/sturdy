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
    Agent.get(agent, fn state ->
      %{newest_first: records, count: count} = runs(state, run)
      tail = if cursor, do: Enum.take(records, max(count - cursor, 0)), else: records
      {:ok, Enum.reverse(tail), count}
    end)
  end

  @impl true
  def append(agent, run, records, epoch) do
    Agent.get_and_update(agent, fn state ->
      current = runs(state, run)

      if epoch in [nil, current.epoch],
        do: {{:ok, epoch}, Map.put(state, run, add(current, records))},
        else: {{:error, :fenced}, state}
    end)
  end

  @impl true
  def commit_edit(agent, run, cursor, record) do
    Agent.get_and_update(agent, fn state ->
      current = runs(state, run)

      if current.count == cursor do
        edited = add(%{current | epoch: current.epoch + 1}, [record])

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

      if match?({^generation, _}, current.selection),
        do: take_claim(state, run, current),
        else: {{:error, :stale_selection}, state}
    end)
  end

  defp take_claim(state, run, current) do
    epoch = current.epoch + 1
    {{:ok, epoch}, Map.put(state, run, %{current | epoch: epoch})}
  end

  defp add(current, records) do
    %{
      current
      | newest_first: Enum.reverse(records, current.newest_first),
        count: current.count + length(records),
        selection: Sturdy.Store.advance_selection(current.selection, records)
    }
  end

  defp runs(state, run),
    do: Map.get(state, run, %{newest_first: [], count: 0, epoch: 0, selection: {0, false}})
end
