defmodule Sturdy.RuntimeContract do
  @moduledoc false

  import ExUnit.Assertions

  def check_cleanup(adapter, options, entry, target) do
    for action <- [:stop, :owner_exit] do
      test = self()

      {owner, owner_monitor} =
        spawn_monitor(fn ->
          {:ok, handle} = adapter.start(self(), entry, nil, options)

          receive do
            {:sturdy_call, ^handle, ref, {:call, [], "blocked", %{}, []}} ->
              send(test, {:blocked, self(), handle, ref})
          end

          receive do
            :finish -> :ok
          end
        end)

      ExUnit.Callbacks.on_exit(fn -> Process.exit(owner, :kill) end)
      assert_receive {:blocked, ^owner, handle, ref}, 10_000
      runtime = target.(ref)
      assert is_pid(runtime)
      handle_monitor = Process.monitor(handle)
      runtime_monitor = Process.monitor(runtime)

      if action == :stop do
        assert adapter.stop(handle) == :ok
      else
        send(owner, :finish)
        assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}
      end

      assert_receive {:DOWN, ^handle_monitor, :process, ^handle, _}, 5_000
      assert_receive {:DOWN, ^runtime_monitor, :process, ^runtime, _}, 5_000
      assert adapter.stop(handle) == :ok

      if action == :stop do
        send(owner, :finish)
        assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :normal}
      end
    end
  end
end
