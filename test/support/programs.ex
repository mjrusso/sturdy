defmodule Sturdy.Programs do
  @moduledoc "Programs for the tests. Each reports its main process to `input.test`."

  import Sturdy.Program

  def writers_and_judge(%{test: test}) do
    send(test, {:program, self()})
    drafts = parallel_map(["a", "b", "c"], &ok!(call("prompt", %{"agent" => "writer-" <> &1})))
    ok!(call("prompt", %{"agent" => "judge", "drafts" => drafts}))
  end

  def wait(%{test: test, timeout: timeout}) do
    send(test, {:program, self()})
    first = next_signal("approval", timeout: timeout)
    second = next_signal("approval", timeout: timeout)
    [first, second]
  end

  def same_calls_twice(%{test: test}) do
    send(test, {:program, self()})
    first = parallel_map([1, 2], fn _item -> ok!(call("prompt", %{"agent" => "same"})) end)
    second = parallel_map([1, 2], fn _item -> ok!(call("prompt", %{"agent" => "same"})) end)
    first ++ second
  end

  def chain(%{test: test}) do
    send(test, {:program, self()})
    a = ok!(call("prompt", %{"agent" => "a"}))
    b = ok!(call("prompt", %{"agent" => "b"}))
    [a, b]
  end

  # `chain` as an edit might leave it: the first prompt reworded.
  def chain_reworded(%{test: test}) do
    send(test, {:program, self()})
    a = ok!(call("prompt", %{"agent" => "a", "careful" => true}))
    b = ok!(call("prompt", %{"agent" => "b"}))
    [a, b]
  end

  def chain_longer(input) do
    [a, b] = chain(input)
    [a, b, ok!(call("prompt", %{"agent" => "c"}))]
  end

  def sleeper(%{test: test, ms: ms}) do
    send(test, {:program, self()})
    started = now()
    sleep(ms)
    send(test, {:slept, started})
    :done
  end

  def raises(%{test: test}) do
    send(test, {:program, self()})
    raise "program bug"
  end

  def call_from_spawned(%{test: test}) do
    send(test, {:program, self()})
    task = Task.async(fn -> call("prompt", %{}) end)
    Task.await(task)
  end

  def shared_agent(%{test: test}) do
    send(test, {:program, self()})

    parallel_map([0, 1], fn
      0 ->
        ok!(call("prompt", %{"agent" => "gate"}))
        ok!(call("prompt", %{"agent" => "shared", "from" => 0}, exclusive: "agent:shared"))

      1 ->
        ok!(call("prompt", %{"agent" => "shared", "from" => 1}, exclusive: "agent:shared"))
    end)
  end

  def ask_twice(%{test: test, timeout: timeout}) do
    send(test, {:program, self()})
    first = call("ask", %{"n" => 1}, timeout: timeout)
    {:ok, second} = call("ask", %{"n" => 2}, timeout: 5_000)
    [first, second]
  end

  def return_on_message(%{test: test}) do
    send(test, {:program, self()})

    receive do
      {:return, value} -> value
    end
  end

  defp ok!({:ok, value}), do: value
end
