defmodule Sturdy.KeyTest do
  use ExUnit.Case, async: true

  alias Sturdy.Key

  # Keep these version 1 values when adding a new key format.
  test "version 1 keys are unchanged" do
    fingerprint = Key.fingerprint("prompt", %{"agent" => "reviewer", "message" => "Review it"})
    assert fingerprint == "38e86f3fbb577ecc5195497105efeb870c34cc4943b13c946863422abd86b6e3"

    {key, deps} = Key.key_and_deps([[0, 2]], fingerprint, MapSet.new(["turn-b", "turn-a"]), 1)
    assert deps == ["turn-a", "turn-b"]

    assert key ==
             "1.HwVQS7Y2mJE5uX4MUFbKNRU5LRpPxLtlDjq_o2AlBZY"
  end

  test "canonical JSON sorts object keys and writes atoms as strings" do
    assert Key.encode(%{"b" => 1, :a => [true, nil, :x, 1.5]}) ==
             ~s({"a":[true,null,"x",1.5],"b":1})
  end

  test "values JSON can't hold are refused" do
    assert_raise ArgumentError, fn -> Key.fingerprint("prompt", {:tuple}) end
  end

  test "improper arrays are rejected at the JSON boundary" do
    assert_raise ArgumentError, "JSON arrays must be proper lists", fn ->
      Key.json(%{"items" => [1 | :invalid]})
    end
  end

  test "duplicate JSON keys after atom conversion are refused in nested objects" do
    assert_raise ArgumentError, ~s(duplicate JSON object key "item"), fn ->
      Key.json(%{"items" => [%{"item" => 2, item: 1}]})
    end
  end
end
