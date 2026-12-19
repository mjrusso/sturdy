defmodule Sturdy.Journal.Record do
  @moduledoc false

  alias Sturdy.Branches
  alias Sturdy.Call
  alias Sturdy.Journal.InvalidRecord
  alias Sturdy.Key

  # The record types that set the current segment's version or input. Each
  # advances the selection generation (see `Sturdy.Store`).
  def selects?(record), do: record["type"] in ~w(start edit continued)

  def call(fields, at), do: Map.merge(fields, %{"type" => "call", "at" => at})

  def result(segment, key, {status, value}, deps) do
    %{
      "type" => "result",
      "segment" => segment,
      "key" => key,
      Atom.to_string(status) => value,
      "deps" => deps
    }
  end

  def completion(call, outcome, opts), do: handler_result(call, outcome, opts, :complete)

  def dispatch_result(_call, :pending), do: :pending

  def dispatch_result(call, {status, value, opts}) when is_list(opts),
    do: handler_result(call, {status, value}, opts, :dispatch)

  def dispatch_result(call, outcome), do: handler_result(call, outcome, [], :dispatch)

  defp handler_result(call, {status, value}, opts, source) when status in [:ok, :error] do
    deps = opts |> Keyword.validate!(deps: []) |> Keyword.fetch!(:deps)

    unless Key.dependency_ids?(deps) do
      label = if source == :dispatch, do: "handler dispatch/2", else: "completion"
      raise ArgumentError, "#{label} dependencies must be a list of strings"
    end

    result(call.segment, call.key, {status, handler_json(value, source)}, deps)
  end

  defp handler_result(_call, _other, _opts, :complete),
    do: raise(ArgumentError, "completion must be {:ok, value} or {:error, reason}")

  defp handler_result(_call, other, _opts, :dispatch) do
    raise ArgumentError,
          "handler dispatch/2 must return {:ok, value}, {:error, reason}, either with " <>
            "options, or :pending, got: #{inspect(other)}"
  end

  def data(segment, key, data),
    do: %{
      "type" => "data",
      "segment" => segment,
      "key" => key,
      "data" => handler_json(data, :put_data)
    }

  defp handler_json(value, source) do
    Key.json(value)
  rescue
    error in ArgumentError ->
      message =
        if source == :dispatch,
          do: "handler dispatch/2 returned an invalid payload",
          else: "invalid handler payload"

      reraise ArgumentError, "#{message} (#{Exception.message(error)})", __STACKTRACE__
  end

  def wait_resumed(segment, key),
    do: %{"type" => "wait_resumed", "segment" => segment, "key" => key}

  def timeout(segment, key), do: %{"type" => "timeout", "segment" => segment, "key" => key}

  def returned(value),
    do: %{"type" => "returned", "value" => value}

  def continued(segment, state),
    do: %{"type" => "continued", "segment" => segment, "state" => state}

  def edit(version), do: %{"type" => "edit", "program_version" => version}

  @format 1
  def start(version, input),
    do: %{"type" => "start", "format" => @format, "program_version" => version, "input" => input}

  def validate_format!(%{"format" => @format}), do: :ok

  def validate_format!(%{"format" => other}),
    do: raise(InvalidRecord, "unsupported journal format #{inspect(other)}")

  def validate_format!(_record), do: raise(InvalidRecord, "start record has no format")

  def next_version(segment, generation, version, id, replaces) do
    %{
      "type" => "next_version",
      "segment" => segment,
      "generation" => generation,
      "program_version" => version,
      "id" => id,
      "replaces" => replaces
    }
  end

  def valid_program_version?(version), do: nonempty_string?(version)

  # For a version a host passes in, checked before it's written.
  def check_program_version!(version) do
    unless valid_program_version?(version) do
      raise ArgumentError, "the preview's program_version must be a nonempty string"
    end
  end

  def segment!(%{"segment" => segment}) when is_integer(segment) and segment > 0, do: segment

  def segment!(%{"type" => type}),
    do: raise(InvalidRecord, "#{type} record has invalid segment")

  def validate_next_version!(record) do
    segment!(record)

    unless valid_program_version?(record["program_version"]) and
             non_negative?(record["generation"]) and nonempty_string?(record["id"]) and
             Map.has_key?(record, "replaces") and
             (is_nil(record["replaces"]) or nonempty_string?(record["replaces"])) do
      raise InvalidRecord, "invalid next_version record"
    end
  end

  def key!(%{"key" => key}) when is_binary(key), do: key
  def key!(%{"type" => type}), do: raise(InvalidRecord, "invalid #{type} record")

  def validate_call!(call) do
    name = call["name"]
    timeout = call["timeout"]
    exclusive = call["exclusive"]

    for {field, valid?} <- [
          {"name", string?(name)},
          {"args",
           Map.has_key?(call, "args") and Call.valid_args?(Call.kind(name), call["args"])},
          {"branch", Branches.valid_id?(call["branch"])},
          {"position", non_negative?(call["position"])},
          {"deps", Key.dependency_ids?(call["deps"])},
          {"timeout",
           Map.has_key?(call, "timeout") and (timeout == nil or non_negative?(timeout))},
          {"exclusive",
           Map.has_key?(call, "exclusive") and (exclusive == nil or string?(exclusive))},
          {"at", is_integer(call["at"])}
        ] do
      unless valid? do
        raise InvalidRecord, "call record for call #{inspect(call["key"])} has invalid #{field}"
      end
    end
  end

  def validate_data!(data, _key, _type) when is_map(data), do: data

  def validate_data!(_data, key, type),
    do: raise(InvalidRecord, "#{type} record for call #{inspect(key)} has non-map data")

  def invalid_result!(key) do
    raise InvalidRecord,
          "result record for call #{inspect(key)} must have exactly one of ok or error"
  end

  def string?(value), do: is_binary(value) and String.valid?(value)

  defp nonempty_string?(value), do: string?(value) and value != ""

  defp non_negative?(value), do: is_integer(value) and value >= 0
end
