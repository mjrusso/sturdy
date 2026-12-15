defmodule SturdyPlaygroundWeb.RecordsComponents do
  @moduledoc """
  Lists records in store order and links them to calls when available.
  """

  use Phoenix.Component

  alias Sturdy.Call

  import SturdyPlayground.Format

  attr :records, :list, required: true
  attr :segments, :list, required: true
  attr :selected, :any, required: true

  def records(assigns) do
    calls =
      for segment <- assigns.segments,
          call <- segment.calls,
          into: %{},
          do: {{call.segment, call.key}, call}

    taken =
      for {_id, call} <- calls, call.outcome_index, into: %{}, do: {call.outcome_index, call}

    current = List.last(assigns.segments)
    unused = if current.ended, do: "Unused.", else: "Buffered."
    signals = Map.new(current.signals, &{&1.index, unused})

    rows =
      assigns.records
      |> Enum.with_index()
      |> Enum.map(fn {record, index} -> record_row(record, index, calls, taken, signals) end)

    assigns = assign(assigns, rows: rows)

    ~H"""
    <div class="rounded-lg border border-stone-200 bg-white">
      <p class="border-b border-stone-200 px-3 py-2 text-xs text-stone-600">
        Every record stored for this run, in store order. Sturdy decides which wait
        takes a signal, and whether a signal or a timeout comes first, from this order.
        Select a call or one of its outcomes to see the call details.
      </p>
      <ol class="divide-y divide-stone-100 text-xs">
        <li
          :for={row <- @rows}
          phx-click={row.call && "select"}
          phx-value-segment={row.call && row.call.segment}
          phx-value-key={row.call && row.call.key}
          class={[
            "grid grid-cols-[2.5rem_6rem_minmax(0,1fr)] items-baseline gap-2 px-3 py-1",
            row.type in ["start", "continued"] && "border-t-2 border-t-sky-200 bg-sky-50/40",
            row.call && "cursor-pointer hover:bg-stone-50",
            row.call && @selected == {row.call.segment, row.call.key} && "bg-stone-100"
          ]}
        >
          <span class="font-mono text-stone-400">#{row.index}</span>
          <span class={["justify-self-start rounded px-1.5 font-mono", record_class(row.type)]}>
            {row.type}
          </span>
          <span class="min-w-0">
            <span class="font-mono text-stone-800 break-words">{row.text}</span>
            <span :if={row.note} class="ml-1 text-stone-500">{row.note}</span>
          </span>
        </li>
      </ol>
    </div>
    """
  end

  defp record_row(%{"type" => type} = record, index, calls, taken, signals) do
    call =
      if type == "signal",
        do: taken[index],
        else: calls[{record["segment"], record["key"]}]

    {text, note} = record_text(type, record, index, call)
    %{index: index, type: type, text: text, note: note || signals[index], call: call}
  end

  defp record_text("start", record, _index, _call),
    do:
      {"segment 1 with version #{record["program_version"]}, input #{compact(record["input"])}",
       nil}

  defp record_text("call", record, _index, nil), do: {record["name"], nil}

  defp record_text("call", _record, index, %Call{kind: :next_signal} = call)
       when is_integer(call.outcome_index) and call.outcome_index < index,
       do: {call_label(call), "Took signal ##{call.outcome_index}, stored before this call."}

  defp record_text("call", _record, _index, call), do: {call_label(call), nil}

  defp record_text("result", record, index, call) do
    outcome =
      case record do
        %{"ok" => value} -> "ok #{if call, do: value(call, value), else: compact(value)}"
        %{"error" => reason} -> "error #{compact(reason)}"
      end

    {"#{record_call_name(call)} → #{outcome}", ignored(call, index)}
  end

  defp record_text("signal", record, _index, call) do
    note =
      if call,
        do: "Taken by next_signal in segment #{call.segment}.",
        else: nil

    {"#{record["topic"]} = #{compact(record["value"])}", note}
  end

  defp record_text("timeout", _record, index, call),
    do: {"#{record_call_name(call)} → timed out", ignored(call, index)}

  defp record_text("data", record, _index, call),
    do: {"#{record_call_name(call)} handler data #{compact(record["data"])}", nil}

  defp record_text("wait_resumed", _record, _index, call),
    do: {record_call_name(call), "The edited code reached this wait."}

  defp record_text("continued", record, _index, _call),
    do: {"segment #{record["segment"]} with input #{compact(record["state"])}", nil}

  defp record_text("returned", record, _index, _call),
    do: {compact(record["value"]), nil}

  defp record_text("edit", record, _index, _call),
    do: {"version #{record["program_version"]}", nil}

  defp record_text("next_version", record, _index, _call),
    do:
      {"version #{record["program_version"]}",
       "Requests a version change for the next segment. Check that segment’s version to see which request took effect."}

  defp ignored(%Call{outcome_index: outcome_index}, index) when outcome_index != index,
    do: "This record didn't determine the call's outcome."

  defp ignored(_call, _index), do: nil

  defp record_call_name(nil), do: "call"
  defp record_call_name(call), do: short_label(call)

  defp record_class("call"), do: "bg-stone-100 text-stone-700"
  defp record_class("result"), do: "bg-emerald-50 text-emerald-800"
  defp record_class("signal"), do: "bg-amber-50 text-amber-900"
  defp record_class("timeout"), do: "bg-orange-50 text-orange-800"
  defp record_class(type) when type in ~w(edit next_version), do: "bg-violet-50 text-violet-800"
  defp record_class(_type), do: "bg-sky-50 text-sky-800"
end
