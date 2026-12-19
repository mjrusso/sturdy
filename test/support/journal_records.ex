defmodule Sturdy.JournalRecords do
  @moduledoc false

  def key(name, args, opts \\ []) do
    fingerprint = Sturdy.Key.fingerprint(name, args)
    deps = MapSet.new(opts[:deps] || [])
    {key, _} = Sturdy.Key.key_and_deps(opts[:branch] || [], fingerprint, deps, opts[:n] || 0)
    key
  end

  def call(key, name, args, fields \\ %{}) do
    Map.merge(
      %{
        "type" => "call",
        "segment" => 1,
        "key" => key,
        "name" => name,
        "args" => args,
        "branch" => [],
        "position" => 0,
        "deps" => [],
        "at" => 0,
        "timeout" => nil,
        "exclusive" => nil
      },
      fields
    )
  end
end
