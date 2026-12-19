defmodule Sturdy.Programs do
  @moduledoc """
  Programs for the tests. Each reports its main process to the test process
  named by `input["test"]` (see `Sturdy.TestProcess`).
  """

  import Sturdy.Program

  def writers_and_judge(input) do
    report(input)
    drafts = parallel_map(["a", "b", "c"], &ok!(call("prompt", %{"agent" => "writer-" <> &1})))
    ok!(call("prompt", %{"agent" => "judge", "drafts" => drafts}))
  end

  def wait(input) do
    report(input)
    timeout = timeout(input)
    first = next_signal("approval", timeout: timeout)
    second = next_signal("approval", timeout: timeout)
    [first, second]
  end

  def wait_after_timeout(input) do
    report(input)
    [next_signal("approval", timeout: 0), next_signal("approval")]
  end

  # Calls before and after a parallel_map, in the main branch and in each
  # item.
  def nested_fan_outs(input) do
    report(input)
    ok!(call("prompt", %{"agent" => "before"}))

    parallel_map([0, 1], fn item ->
      ok!(call("prompt", %{"agent" => "before-#{item}"}))
      parallel_map([0, 1], &ok!(call("prompt", %{"agent" => "inner-#{item}-#{&1}"})))
      ok!(call("prompt", %{"agent" => "after-#{item}"}))
    end)

    ok!(call("prompt", %{"agent" => "after"}))
  end

  # A parallel_map with an item that makes no calls, then one whose items
  # make none, then one over an empty list.
  def empty_items(input) do
    report(input)

    parallel_map([0, 1], fn item ->
      if item == 1, do: ok!(call("prompt", %{"agent" => "only"}))
    end)

    parallel_map([0, 1], fn _item -> nil end)
    parallel_map([], fn _item -> nil end)
    ok!(call("prompt", %{"agent" => "after"}))
  end

  # `writers_and_judge` as an edit might leave it: a wait before the
  # parallel_map and at the start of each item.
  def waits_before_writers(input) do
    report(input)
    "go" = next_signal("go")

    drafts =
      parallel_map(["a", "b", "c"], fn writer ->
        "go" = next_signal("go")
        ok!(call("prompt", %{"agent" => "writer-" <> writer}))
      end)

    ok!(call("prompt", %{"agent" => "judge", "drafts" => drafts}))
  end

  def same_calls_twice(input) do
    report(input)
    first = parallel_map([1, 2], fn _item -> ok!(call("prompt", %{"agent" => "same"})) end)
    second = parallel_map([1, 2], fn _item -> ok!(call("prompt", %{"agent" => "same"})) end)
    first ++ second
  end

  def chain(input) do
    report(input)
    a = ok!(call("prompt", %{"agent" => "a"}))
    b = ok!(call("prompt", %{"agent" => "b"}))
    [a, b]
  end

  # `chain` as an edit might leave it: the first prompt reworded.
  def chain_reworded(input) do
    report(input)
    a = ok!(call("prompt", %{"agent" => "a", "careful" => true}))
    b = ok!(call("prompt", %{"agent" => "b"}))
    [a, b]
  end

  def chain_longer(input) do
    [a, b] = chain(input)
    [a, b, ok!(call("prompt", %{"agent" => "c"}))]
  end

  def sleeper(%{"ms" => ms} = input) do
    report(input)
    sleep(ms)
    :done
  end

  def raises(input) do
    report(input)
    raise "program bug"
  end

  def call_from_spawned(input) do
    report(input)
    task = Task.async(fn -> call("prompt", %{}) end)
    Task.await(task)
  end

  def shared_agent(input) do
    report(input)

    parallel_map([0, 1], fn
      0 ->
        ok!(call("prompt", %{"agent" => "gate"}))
        ok!(call("prompt", %{"agent" => "shared", "from" => 0}, exclusive: "agent:shared"))

      1 ->
        ok!(call("prompt", %{"agent" => "shared", "from" => 1}, exclusive: "agent:shared"))
    end)
  end

  def ask_twice(input) do
    report(input)
    timeout = timeout(input)
    first = call("ask", %{"n" => 1}, timeout: timeout)
    {:ok, second} = call("ask", %{"n" => 2}, timeout: 5_000)
    [first, second]
  end

  def return_on_message(input) do
    report(input)

    receive do
      {:return, value} -> value
    end
  end

  @doc "Sends `{:program, self()}` to the test process and returns its PID."
  def report(%{"test" => name}) do
    test = Sturdy.TestProcess.whereis(name)
    send(test, {:program, self()})
    test
  end

  @doc "The input's `\"timeout\"`, where `\"infinity\"` stands for `:infinity`."
  def timeout(%{"timeout" => "infinity"}), do: :infinity
  def timeout(%{"timeout" => timeout}), do: timeout

  defp ok!({:ok, value}), do: value
end
