defmodule Sturdy.Options do
  @moduledoc false

  alias Sturdy.Journal.Record

  @required [:run_id, :store, :entry, :program_version]
  @options @required ++ [:input, runtime: {Sturdy.Runtime.Process, []}, handler: nil]

  def child_spec!(options) do
    opts = worker_options!(options)

    unless Map.has_key?(opts, :owner) do
      raise ArgumentError, "a supervised Sturdy.Worker needs an :owner option"
    end

    opts
  end

  def preview!(options, defaults) do
    opts = validate!(options, [{:timeout, 30_000} | defaults])
    timeout = opts.timeout

    unless timeout == :infinity or (is_integer(timeout) and timeout >= 0) do
      raise ArgumentError, ":timeout must be a non-negative integer or :infinity"
    end

    opts
  end

  def worker!(options) do
    opts = options |> worker_options!() |> Map.put_new(:owner, self())

    unless is_pid(opts.owner), do: raise(ArgumentError, ":owner must be a PID")
    unless adapter?(opts.store), do: raise(ArgumentError, ":store must be {module, config}")

    unless is_nil(opts.handler) or adapter?(opts.handler),
      do: raise(ArgumentError, ":handler must be {module, config}")

    unless runtime?(opts.runtime),
      do: raise(ArgumentError, ":runtime must be {module, keyword_options}")

    unless valid_entry?(opts.entry, opts.runtime),
      do: raise(ArgumentError, ":entry must be {module, function}")

    unless Record.valid_program_version?(opts.program_version) do
      raise ArgumentError, ":program_version must be a nonempty string"
    end

    Map.put(opts, :input, input(opts))
  end

  defp worker_options!(options) do
    opts = validate!(options, [:owner | @options])

    for key <- @required, not Map.has_key?(opts, key) do
      raise ArgumentError, "the #{inspect(key)} option is required"
    end

    opts
  end

  defp validate!(options, allowed) do
    unless Keyword.keyword?(options), do: raise(ArgumentError, "expected a keyword list")

    case Keyword.validate(options, allowed) do
      {:ok, validated} -> Map.new(validated)
      {:error, keys} -> raise ArgumentError, "duplicate or unknown keys #{inspect(keys)}"
    end
  end

  defp module_name?(module), do: is_atom(module) and module not in [nil, true, false]

  defp adapter?({module, _config}), do: module_name?(module)
  defp adapter?(_other), do: false

  defp runtime?({module, opts}), do: module_name?(module) and Keyword.keyword?(opts)
  defp runtime?(_other), do: false

  defp valid_entry?({module, function}, {runtime, _opts}) when is_atom(function) do
    module_name?(module) or
      (runtime != Sturdy.Runtime.Process and is_binary(module) and String.valid?(module) and
         module != "")
  end

  defp valid_entry?(_entry, _runtime), do: false

  defp input(%{input: value}) do
    {:supplied, Sturdy.Key.json(value)}
  rescue
    ArgumentError ->
      reraise ArgumentError, "invalid :input, expected a journal payload", __STACKTRACE__
  end

  defp input(_opts), do: :none
end
