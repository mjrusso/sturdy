defmodule Sturdy.Runtime.ProcessTest do
  use ExUnit.Case, async: true

  test "stop and a normal owner exit end a blocked program" do
    Sturdy.RuntimeContract.check_cleanup(
      Sturdy.Runtime.Process,
      [],
      {__MODULE__, :blocked},
      fn {pid, _ref} -> pid end
    )
  end

  def blocked(_input) do
    Process.flag(:trap_exit, true)
    Sturdy.Program.call("blocked", %{})
  end
end
