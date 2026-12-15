defmodule Sturdy.JournalRecords do
  @moduledoc false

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
