defmodule Sturdy.Branches do
  @moduledoc false

  alias Sturdy.Key

  @type t :: %{Key.branch() => map()}

  @spec new() :: t()
  def new, do: %{[] => fresh(MapSet.new(), nil)}

  @doc false
  def valid_id?([]), do: true

  def valid_id?([[parallel, item] | rest])
      when is_integer(parallel) and parallel >= 0 and is_integer(item) and item >= 0,
      do: valid_id?(rest)

  def valid_id?(_branch), do: false

  @doc "Pass `args` in their stored JSON form."
  @spec call(t(), Key.branch(), String.t(), term()) ::
          {:ok, String.t(), non_neg_integer(), [String.t()], t()} | {:error, String.t()}
  def call(branches, branch, name, args) do
    with {:ok, current} <- running(branches, branch) do
      register_call(branches, branch, name, args, current)
    end
  end

  defp register_call(branches, branch, name, args, current) do
    fingerprint = Key.fingerprint(name, args)
    n = Map.get(current.counts, fingerprint, 0)
    deps = current.deps |> MapSet.to_list() |> Enum.sort()

    current = %{
      current
      | counts: Map.put(current.counts, fingerprint, n + 1),
        position: current.position + 1
    }

    {:ok, Key.key(branch, fingerprint, deps, n), current.position - 1, deps,
     %{branches | branch => current}}
  end

  @spec received(t(), Key.branch(), [String.t()]) :: t()
  def received(branches, branch, deps),
    do:
      Map.update!(branches, branch, fn current ->
        %{current | status: :running, deps: MapSet.union(current.deps, MapSet.new(deps))}
      end)

  @doc false
  def waiting(branches, branch), do: put_in(branches[branch].status, :waiting)

  @doc false
  def stopped?(branches) do
    Enum.all?(branches, fn
      {_branch, %{status: :running}} -> false
      {_branch, %{status: {:joining, _children, 0}}} -> false
      _ -> true
    end)
  end

  @spec fork(t(), Key.branch(), pos_integer()) ::
          {:ok, [Key.branch()], non_neg_integer(), t()} | {:error, String.t()}
  def fork(branches, branch, count) when is_integer(count) and count > 0 do
    with {:ok, current} <- running(branches, branch) do
      children = for index <- 0..(count - 1), do: branch ++ [[current.parallel, index]]
      branches = Map.merge(branches, Map.new(children, &{&1, fresh(current.deps, branch)}))
      parent = %{current | parallel: current.parallel + 1, status: {:joining, children, count}}
      {:ok, children, current.parallel, %{branches | branch => parent}}
    end
  end

  @doc false
  def done(_branches, []), do: {:error, "the root branch cannot report done"}

  def done(branches, branch) do
    with {:ok, %{parent: parent}} <- running(branches, branch) do
      %{^parent => %{status: {:joining, children, remaining}}} = branches

      branches =
        branches
        |> put_in([branch, :status], :done)
        |> put_in([parent, :status], {:joining, children, remaining - 1})

      {:ok, branches}
    end
  end

  @spec join(t(), Key.branch(), [Key.branch()]) :: {:ok, t()} | {:error, String.t()}
  def join(branches, branch, reported) do
    case Map.fetch(branches, branch) do
      {:ok, %{status: {:joining, ^reported, 0}} = current} ->
        {:ok, join_children(branches, branch, current, reported)}

      {:ok, %{status: {:joining, children, _remaining}}} when children != reported ->
        {:error, "join must name the children of its fork"}

      {:ok, %{status: {:joining, _children, _remaining}}} ->
        {:error, "join requires all children to be done"}

      {:ok, _current} ->
        {:error, "branch #{inspect(branch)} has no fork to join"}

      :error ->
        unknown_branch(branch)
    end
  end

  defp join_children(branches, branch, current, children) do
    {joined, branches} = Map.split(branches, children)

    deps =
      Enum.reduce(joined, current.deps, fn {_child, state}, deps ->
        MapSet.union(deps, state.deps)
      end)

    %{branches | branch => %{current | status: :running, deps: deps}}
  end

  defp running(branches, branch) do
    case Map.fetch(branches, branch) do
      {:ok, %{status: :running} = current} -> {:ok, current}
      {:ok, _current} -> {:error, "branch #{inspect(branch)} is not running"}
      :error -> unknown_branch(branch)
    end
  end

  defp unknown_branch(branch), do: {:error, "unknown branch #{inspect(branch)}"}

  defp fresh(deps, parent),
    do: %{parallel: 0, position: 0, counts: %{}, deps: deps, status: :running, parent: parent}
end
