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

  def data(segment, key, data),
    do: %{"type" => "data", "segment" => segment, "key" => key, "data" => data}

  def wait_resumed(segment, key),
    do: %{"type" => "wait_resumed", "segment" => segment, "key" => key}

  def timeout(segment, key), do: %{"type" => "timeout", "segment" => segment, "key" => key}

  def returned(value, unused_calls),
    do: %{"type" => "returned", "value" => value, "unused_calls" => unused_calls}

  def continued(segment, state),
    do: %{"type" => "continued", "segment" => segment, "state" => state}

  def edit(version), do: %{"type" => "edit", "program_version" => version}

  def start(version, input),
    do: %{"type" => "start", "program_version" => version, "input" => input}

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

  def valid_program_version?(version), do: string?(version) and version != ""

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

    unless valid_program_version?(record["program_version"]) and is_binary(record["id"]),
      do: raise(InvalidRecord, "invalid next_version record")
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

  defp non_negative?(value), do: is_integer(value) and value >= 0
end
