defmodule Sturdy.Replay do
  @moduledoc false

  alias Sturdy.{Branches, Call, Journal, Key}
  alias Sturdy.Journal.Record

  @type transition ::
          :reuse | :new_call | :catch_up | :wait | {:resume_wait, map()} | {:recover_clock, map()}
  @type t :: %__MODULE__{requester: Key.branch(), entry: map(), transition: transition()}
  @enforce_keys [:requester, :entry, :transition]
  defstruct @enforce_keys

  @spec exit_reason(Branches.t(), term()) :: Sturdy.Runtime.exit_reason()
  def exit_reason(branches, {:returned, value}) do
    case Branches.running(branches, []) do
      {:ok, _root} -> {:returned, Sturdy.Runtime.json_return(value)}
      {:error, message} -> {:raised, message}
    end
  rescue
    error in ArgumentError -> {:raised, Exception.message(error)}
  end

  def exit_reason(_branches, {:raised, message} = reason) do
    if Record.string?(message), do: reason, else: {:raised, "invalid runtime exit reason"}
  end

  def exit_reason(_branches, {tag, _} = reason) when tag in [:start, :crashed], do: reason
  def exit_reason(_branches, _reason), do: {:raised, "invalid runtime exit reason"}

  def plan(journal, branches, request) do
    if valid_request?(request),
      do: plan_request(journal, branches, request),
      else: {:error, "invalid runtime request"}
  end

  defp valid_request?({:call, branch, name, _args, opts}),
    do:
      Branches.valid_id?(branch) and is_binary(name) and String.valid?(name) and
        Keyword.keyword?(opts) and valid_options?(name, opts)

  defp valid_request?({:fork, branch, count}),
    do: Branches.valid_id?(branch) and is_integer(count) and count > 0

  defp valid_request?({:join, branch, children}),
    do: Branches.valid_id?(branch) and valid_children?(children)

  defp valid_request?({:done, branch}), do: Branches.valid_id?(branch)
  defp valid_request?({:continue, branch, _state}), do: Branches.valid_id?(branch)
  defp valid_request?(_request), do: false

  defp valid_options?(name, opts) do
    case Call.kind(name) do
      :call ->
        not String.starts_with?(name, "sturdy.") and
          match?({:ok, _}, Keyword.validate(opts, [:timeout, :exclusive]))

      :next_signal ->
        match?({:ok, _}, Keyword.validate(opts, [:timeout]))

      _ ->
        opts == []
    end
  end

  defp valid_children?([]), do: true
  defp valid_children?([branch | rest]), do: Branches.valid_id?(branch) and valid_children?(rest)
  defp valid_children?(_children), do: false

  defp plan_request(journal, branches, {:call, branch, name, args, opts}) do
    with {:ok, timeout} <- timeout(Keyword.get(opts, :timeout, :infinity)),
         {:ok, resource} <- resource(Keyword.fetch(opts, :exclusive)),
         {:ok, args} <- normalize_payload(args),
         :ok <- validate_args(Call.kind(name), args),
         {:ok, key, position, deps, next_branches} <- Branches.call(branches, branch, name, args),
         stored = Journal.recorded(journal, key),
         :ok <- validate_resource(stored, name, resource),
         nil <- Journal.refusal(journal, resource, branch) do
      entry =
        stored ||
          %{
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

      plan = %__MODULE__{
        requester: branch,
        entry: entry,
        transition: transition(journal, key, stored)
      }

      {:call, plan, next_branches}
    else
      message when is_binary(message) -> {:reply, {:sturdy_refused, message}, branches}
      {:error, _reason} = error -> error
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

  defp plan_request(_journal, branches, {:continue, [], state}) do
    with {:ok, _root} <- Branches.running(branches, []) do
      case normalize_payload(state) do
        {:ok, state} -> {:continued, state}
        {:error, message} -> {:error, "invalid continue_as_new state: " <> message}
      end
    end
  end

  defp plan_request(_journal, _branches, {:continue, _branch, _state}),
    do: {:error, "continue_as_new can be called only from the program's main process"}

  defp plan_request(_journal, branches, {:done, branch}) do
    with {:ok, branches} <- Branches.done(branches, branch),
         do: {:reply, :ok, branches}
  end

  defp transition(journal, key, stored) do
    cond do
      Journal.outcome(journal, key) ->
        :reuse

      is_nil(stored) ->
        :new_call

      Journal.suspended?(journal, key) ->
        {:resume_wait, Record.wait_resumed(journal.segment, key)}

      Call.kind(stored["name"]) == :now ->
        {:recover_clock, clock_result(journal.segment, stored)}

      Call.kind(stored["name"]) == :call ->
        :catch_up

      true ->
        :wait
    end
  end

  @spec resolve(t(), Journal.t(), Branches.t()) ::
          {:wait, Branches.t()} | {:reply, term(), Branches.t()}
  def resolve(%__MODULE__{requester: branch, entry: %{"key" => key}}, journal, branches) do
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

  defp timeout(:infinity), do: {:ok, nil}
  defp timeout(value) when is_integer(value) and value >= 0, do: normalize_payload(value)

  defp timeout(value),
    do: {:error, "timeout must be a non-negative integer or :infinity, got: #{inspect(value)}"}

  defp resource(:error), do: {:ok, nil}

  defp resource({:ok, value}) do
    if Record.string?(value),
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

  defp normalize_payload(value) do
    {:ok, Key.json(value)}
  rescue
    exception in ArgumentError -> {:error, Exception.message(exception)}
  end

  defp validate_args(kind, args) do
    if Call.valid_args?(kind, args), do: :ok, else: invalid_args(kind)
  end

  defp invalid_args(:now), do: {:error, "sturdy.now expects %{}"}

  defp invalid_args(:next_signal),
    do: {:error, "sturdy.next_signal expects %{\"topic\" => topic} with a string topic"}

  defp invalid_args(:sleep),
    do: {:error, "sturdy.sleep expects %{\"ms\" => ms} with a non-negative integer duration"}
end
