defmodule Sturdy.StoreTest do
  use ExUnit.Case, async: true

  test "completion validates a stored outcome without a live worker" do
    assert {:ok, %{"segment" => 3, "key" => "k", "error" => "lost"}} =
             Sturdy.Store.completion(3, "k", {:error, "lost"})

    assert {:error, :invalid_completion} = Sturdy.Store.completion(3, "k", {:ok, self()})
  end

  test "claims ignore selections after the first return, even across batches" do
    {:ok, memory} = Sturdy.Store.Memory.start_link()
    edit = %{"type" => "edit", "program_version" => "v2"}
    returned = %{"type" => "returned", "value" => nil}
    assert {:ok, nil} = Sturdy.Store.Memory.append(memory, "run", [edit, returned, edit], nil)
    assert {:ok, nil} = Sturdy.Store.Memory.append(memory, "run", [edit], nil)
    assert {:ok, _epoch} = Sturdy.Store.Memory.claim(memory, "run", 1)
  end

  test "the memory store implements the journal contract" do
    {:ok, memory} = Sturdy.Store.Memory.start_link()
    Sturdy.StoreContract.check({Sturdy.Store.Memory, memory}, "run")
  end
end
