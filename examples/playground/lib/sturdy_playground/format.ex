defmodule SturdyPlayground.Format do
  @moduledoc "Text for calls, outcomes, and JSON values, shared by the page and the run log."

  alias Sturdy.Call

  def call_label(%Call{kind: :next_signal, args: %{"topic" => topic}}),
    do: "next_signal #{topic}"

  def call_label(%Call{kind: :sleep, args: %{"ms" => ms}}), do: "sleep #{ms} ms"
  def call_label(%Call{kind: :now}), do: "now"
  def call_label(%Call{name: name, args: args}), do: "#{name}(#{args_text(args)})"

  def short_label(%Call{kind: :call, name: name}), do: name
  def short_label(call), do: call_label(call)

  defp args_text(args) when is_map(args) do
    args
    |> Enum.sort()
    |> Enum.map_join(", ", fn {key, value} -> "#{key}: #{compact(value, 24)}" end)
  end

  defp args_text(args), do: compact(args, 40)

  @doc "A call's outcome, or why it has none."
  def outcome(%Call{outcome: {:ok, value}} = call), do: value(call, value)
  def outcome(%Call{outcome: {:error, reason}}), do: "error: " <> compact(reason)
  def outcome(%Call{outcome: :timeout}), do: "timed out"
  def outcome(%Call{suspended?: true}), do: "suspended by edit"
  def outcome(%Call{index: nil}), do: "not requested yet"
  def outcome(%Call{}), do: "pending"

  @doc "A call's successful result."
  def value(%Call{kind: :now}, ms), do: time(ms)
  def value(%Call{kind: :sleep}, _value), do: "done"
  def value(_call, value), do: compact(value)

  @doc "How a previewed segment's code ended (`Sturdy.Preview.Segment` `outcome`)."
  def segment_outcome({:returned, value}), do: "returns #{compact(value)}"
  def segment_outcome({:continued, state}), do: "continues as new with #{compact(state)}"

  def segment_outcome({:waiting, calls}),
    do: "waits on #{Enum.map_join(calls, ", ", &call_label/1)}"

  def segment_outcome({:raised, message}), do: "raises #{message}"
  def segment_outcome({:crashed, reason}), do: "crashes: #{inspect(reason)}"

  @doc "A previewed segment's ending compared with the recorded one (`Sturdy.Preview.Segment` `ending`)."
  def ending(:current), do: "current segment"
  def ending(:same), do: "same ending"
  def ending({:different_state, state}), do: "continues with #{compact(state)}"
  def ending({:returned, value}), do: "returns #{compact(value)}"
  def ending({:different_value, value}), do: "returns #{compact(value)} instead"
  def ending({:raised, message}), do: "raises #{message}"
  def ending(:not_reached), do: "unknown — waiting for an outcome"
  def ending({:crashed, reason}), do: "crashes: #{inspect(reason)}"

  def time(nil), do: "—"

  def time(ms) when is_integer(ms),
    do:
      ms
      |> DateTime.from_unix!(:millisecond)
      |> Calendar.strftime("%H:%M:%S.%f")
      |> String.slice(0..11)

  def compact(value, max \\ 80) do
    text = if is_binary(value), do: inspect(value), else: Jason.encode!(value)
    if String.length(text) > max, do: String.slice(text, 0, max - 1) <> "…", else: text
  end
end
