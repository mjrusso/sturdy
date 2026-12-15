defmodule Sturdy.Replay do
  @moduledoc false

  alias Sturdy.{Branches, Call, Journal, Key}
  alias Sturdy.Journal.Record

  @enforce_keys [:branch, :entry, :origin, :report, :transition]
  defstruct [:branch, :entry, :origin, :report, :transition]

  def plan(journal, branches, request) do
    if valid_request?(request),
      do: plan_request(journal, branches, request),
      else: {:error, "invalid runtime request"}
  end

  defp valid_request?({:call, branch, name, _args, opts}),
    do:
      Branches.valid_id?(branch) and is_binary(name) and String.valid?(name) and
        Keyword.keyword?(opts)

  defp valid_request?({:fork, branch, count}),
    do: Branches.valid_id?(branch) and is_integer(count) and count > 0

  defp valid_request?({:join, branch, children}),
    do: Branches.valid_id?(branch) and valid_children?(children)

  defp valid_request?({:done, branch}), do: Branches.valid_id?(branch)
  defp valid_request?({:continue, branch, _state}), do: Branches.valid_id?(branch)
  defp valid_request?(_request), do: false

  defp valid_children?([]), do: true
  defp valid_children?([branch | rest]), do: Branches.valid_id?(branch) and valid_children?(rest)
  defp valid_children?(_children), do: false

  defp plan_request(journal, branches, {:call, branch, name, args, opts}) do
    with {:ok, timeout} <- timeout(opts[:timeout]),
         {:ok, resource} <- resource(opts[:exclusive]),
         {:ok, args} <- normalize_args(args),
         :ok <- validate_args(Call.kind(name), args),
         {:ok, key, position, deps, next_branches} <- Branches.call(branches, branch, name, args),
         stored = Journal.recorded(journal, key),
         :ok <- validate_resource(stored, name, resource) do
      fields = %{
        "segment" => journal.segment,
        "key" => key,
        "name" => name,
        "args" => args,
        "branch" => branch,
        "position" => position,
        "deps" => deps,
        "timeout" => timeout,
        "exclusive" => resource
      }

      plan_call(journal, branches, next_branches, fields, stored)
    end
  end

  defp plan_request(_journal, branches, {:fork, branch, count}) do
    with {:ok, children, parallel, branches} <- Branches.fork(branches, branch, count),
         do: {:fork, children, parallel, branches}
  end

  defp plan_request(_journal, branches, {:join, branch, children}) do
    with {:ok, branches} <- Branches.join(branches, branch, children),
         do: {:reply, :ok, branches}
  end

  defp plan_request(_journal, _branches, {:continue, [], state}) do
    case normalize_args(state) do
      {:ok, state} -> {:continued, state}
      {:error, message} -> {:error, "invalid continue_as_new state: " <> message}
    end
  end

  defp plan_request(_journal, _branches, {:continue, _branch, _state}),
    do: {:error, "continue_as_new can be called only from the program's main process"}

  defp plan_request(_journal, branches, {:done, branch}) do
    with {:ok, branches} <- Branches.done(branches, branch),
         do: {:reply, :ok, branches}
  end

  defp plan_call(
         journal,
         branches,
         next_branches,
         %{"key" => key, "branch" => branch, "exclusive" => resource} = fields,
         stored
       ) do
    case Journal.refusal(journal, resource, branch) do
      nil ->
        entry = stored || Map.put(fields, "type", "call")
        {transition, report} = transition(journal, key, stored, fields)
        origin = if stored, do: :recorded, else: :new

        plan = %__MODULE__{
          branch: branch,
          entry: entry,
          origin: origin,
          report: report,
          transition: transition
        }

        {:call, plan, next_branches}

      message ->
        {:reply, {:sturdy_refused, message}, branches}
    end
  end

  defp transition(journal, key, stored, fields) do
    cond do
      Journal.outcome(journal, key) ->
        {:unchanged, :reused}

      stored == nil ->
        {{:new_call, fields, Call.kind(fields["name"]) == :call}, :new_calls}

      Journal.suspended?(journal, key) ->
        {{:records, [Record.wait_resumed(journal.segment, key)]}, :pending}

      Call.kind(stored["name"]) == :now ->
        {{:records, [clock_result(journal.segment, stored)]}, :reused}

      Call.kind(stored["name"]) == :call ->
        {{:catch_up, key}, :pending}

      true ->
        {:unchanged, :pending}
    end
  end

  def resolve(%__MODULE__{branch: branch, entry: %{"key" => key}}, journal, branches) do
    case Journal.outcome(journal, key) do
      nil -> {:wait, Branches.waiting(branches, branch)}
      outcome -> answer(branches, branch, outcome)
    end
  end

  def answer(branches, branch, {outcome, deps}),
    do: {:reply, outcome, Branches.received(branches, branch, deps)}

  def new_records(%{"name" => name} = record) do
    if Call.kind(name) == :now,
      do: [record, clock_result(record["segment"], record)],
      else: [record]
  end

  def activation(%Call{key: key, kind: kind, resumed?: resumed?} = call, now) do
    case {kind, resumed?, Call.deadline(call)} do
      {:call, true, at} when is_integer(at) and at <= now ->
        {:expire, deadline_record(call.segment, key, :timeout)}

      {_kind, _resumed?, nil} ->
        {:activate, nil}

      {:sleep, _resumed?, at} ->
        {:activate, {:sleep, at}}

      {_kind, _resumed?, at} ->
        {:activate, {:timeout, at}}
    end
  end

  def deadline_record(segment, key, :sleep),
    do: Record.result(segment, key, {:ok, nil}, [])

  def deadline_record(segment, key, :timeout), do: Record.timeout(segment, key)

  defp clock_result(segment, %{"key" => key, "at" => at}),
    do: Record.result(segment, key, {:ok, at}, [])

  defp timeout(value) when value in [nil, :infinity], do: {:ok, nil}
  defp timeout(value) when is_integer(value) and value >= 0, do: {:ok, value}

  defp timeout(value),
    do: {:error, "timeout must be a non-negative integer or :infinity, got: #{inspect(value)}"}

  defp resource(nil), do: {:ok, nil}

  defp resource(value) do
    if is_binary(value) and String.valid?(value),
      do: {:ok, value},
      else: {:error, "exclusive must be a resource name as a string, got: #{inspect(value)}"}
  end

  defp validate_resource(nil, _name, _resource), do: :ok
  defp validate_resource(%{"exclusive" => resource}, _name, resource), do: :ok

  defp validate_resource(stored, name, resource) do
    {:error,
     "cannot change exclusive resource for recorded call #{inspect(name)} " <>
       "from #{inspect(stored["exclusive"])} to #{inspect(resource)}"}
  end

  defp normalize_args(args) do
    {:ok, Key.json(args)}
  rescue
    exception in ArgumentError -> {:error, Exception.message(exception)}
  end

  defp validate_args(kind, args) do
    if Call.valid_args?(kind, args), do: :ok, else: invalid_args(kind)
  end

  defp invalid_args(:next_signal), do: {:error, "a signal wait requires a string topic"}
  defp invalid_args(:sleep), do: {:error, "sleep requires a non-negative integer duration"}
end
