defmodule Sturdy.StoreTest do
  use ExUnit.Case, async: true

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
