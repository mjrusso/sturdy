defmodule Sturdy.StoreTest do
  use ExUnit.Case, async: true

  test "the memory store implements the journal contract" do
    {:ok, memory} = Sturdy.Store.Memory.start_link()
    Sturdy.StoreContract.check({Sturdy.Store.Memory, memory}, "run")
  end
end
