defmodule SturdyPlayground.Handler do
  @moduledoc """
  Answers the program's calls with simulated work.

  `draft`, `lint`, and `publish` finish after a delay, so they stay pending
  long enough to see in the tree or to kill the worker. Each fails while
  its service is switched off (see `SturdyPlayground.Services`). Any other
  call name stays pending until someone completes it from the call's
  details in the browser.

  The handler config is a delay multiplier, read from the
  `:call_delay_scale` application setting: `1` by default, `0` in tests.
  """

  @behaviour Sturdy.Handler

  alias SturdyPlayground.Runs
  alias SturdyPlayground.Services

  @impl true
  def dispatch(%Sturdy.Call{name: name} = call, scale)
      when name in ["draft", "lint", "publish"] do
    delay = round(delay(name) * scale)

    Runs.log(
      call.run_id,
      "Dispatched #{label(call)}" <> if(call.resumed?, do: " again", else: "")
    )

    Task.start(fn ->
      Process.sleep(delay)
      outcome = outcome(call)
      Sturdy.complete(call, outcome)

      Runs.log(call.run_id, "#{label(call)} finished: #{inspect(outcome)}")
    end)

    :pending
  end

  def dispatch(%Sturdy.Call{} = call, _scale) do
    Runs.log(call.run_id, "#{label(call)} waits for an outcome from the call's details")
    :pending
  end

  defp label(%Sturdy.Call{name: name, args: %{"section" => section}}),
    do: "#{name} #{text(section)}"

  defp label(%Sturdy.Call{name: name}), do: name

  defp delay("draft"), do: 1_500
  defp delay("lint"), do: Enum.random(3_000..6_000)
  defp delay("publish"), do: 800

  defp outcome(%Sturdy.Call{name: name, args: args}) do
    if Services.up?(name),
      do: {:ok, result(name, args)},
      else: {:error, "#{name} service unavailable"}
  end

  defp result("draft", %{"doc" => doc, "round" => round} = args) do
    case args |> Map.get("feedback") |> List.wrap() do
      [] ->
        "#{text(doc)}, draft #{text(round)}"

      feedback ->
        "#{text(doc)}, draft #{text(round)}, addressing: #{Enum.map_join(feedback, "; ", &text/1)}"
    end
  end

  defp result("lint", %{"section" => section}),
    do: text(section) <> Enum.random([": no issues", ": 1 warning", ": 2 warnings"])

  defp result("publish", %{"doc" => doc}), do: "https://docs.example.com/#{text(doc)}"
  defp result(_name, args), do: args

  # Programs and signals can pass any JSON value where a string is expected.
  defp text(value) when is_binary(value), do: value
  defp text(value), do: Jason.encode!(value)
end
