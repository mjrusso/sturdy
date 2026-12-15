defmodule SturdyPlaygroundWeb.SegmentComponents do
  @moduledoc """
  Shows each segment's calls in the live tree or in an edit preview.
  """

  use Phoenix.Component

  alias Sturdy.Call
  alias SturdyPlayground.Tree

  import SturdyPlayground.Format

  attr :segment, :map, required: true
  attr :selected, :any, required: true

  attr :overlay, :map,
    default: nil,
    doc: "The preview's version label, ending, and layout for this segment."

  attr :run_status, :atom, required: true

  def segment(assigns) do
    assigns =
      assign(assigns,
        layout: if(assigns.overlay, do: assigns.overlay.layout, else: assigns.segment.layout),
        note: !assigns.overlay && assigns.segment.layout_note
      )

    ~H"""
    <article class="rounded-lg border border-stone-200 bg-white">
      <header
        phx-click="select"
        phx-value-segment={@segment.number}
        class={[
          "flex flex-wrap items-center gap-x-3 gap-y-1 border-b border-stone-200 px-3 py-2 cursor-pointer hover:bg-stone-50 rounded-t-lg",
          @selected == {@segment.number, nil} && "bg-stone-100"
        ]}
      >
        <h3 class="font-medium">Segment {@segment.number}</h3>
        <span class="text-xs font-mono text-stone-500">
          {@segment.versions |> Enum.map(&elem(&1, 0)) |> Enum.join(" → ")}
        </span>
        <span class="text-xs text-stone-500 truncate max-w-64 font-mono">
          input {compact(@segment.input)}
        </span>
        <div class="flex-1" />
        <.ended_badge ended={@segment.ended} run_status={@run_status} />
        <span
          :if={@overlay}
          class="rounded bg-violet-100 px-1.5 py-0.5 text-xs text-violet-800"
          title="How the previewed code would end this segment"
        >
          {@overlay.label}: {ending(@overlay.ending)}
        </span>
      </header>

      <div class="p-2">
        <p :if={@overlay} class="px-2 pb-1 text-xs text-violet-800">
          Calls in preview order
        </p>
        <p :if={@note == :previewing} class="px-2 pb-1 text-xs text-stone-500">
          Showing calls in journal order while the preview runs.
        </p>
        <p :if={match?({:error, _}, @note)} class="px-2 pb-1 text-xs text-rose-700">
          Preview failed ({error_text(@note)}). Showing calls in journal order.
        </p>
        <.items items={@layout.items} segment={@segment.number} selected={@selected} />
        <p :if={@layout.items == []} class="px-2 py-1 text-sm text-stone-400">No calls yet.</p>
      </div>

      <div
        :if={@layout.not_reached != []}
        class="border-t border-violet-200 bg-violet-50/60 p-2"
      >
        <p class="px-2 pb-1 text-xs text-violet-800">
          Recorded calls the preview didn't reach
        </p>
        <.items items={@layout.not_reached} segment={@segment.number} selected={@selected} />
      </div>

      <footer :if={@segment.signals != []} class="border-t border-stone-200 px-3 py-2 text-xs">
        <span class="text-stone-500">
          {signal_label(@segment.ended)}
        </span>
        <span
          :for={signal <- @segment.signals}
          class="ml-2 inline-flex items-center gap-1 rounded bg-amber-50 px-1.5 py-0.5 font-mono text-amber-900"
          title={"Journal record ##{signal.index}"}
        >
          {signal.topic} = {compact(signal.value)}
          <span :if={signal.segment != @segment.number} class="text-amber-700">
            (from segment {signal.segment})
          </span>
        </span>
      </footer>
    </article>
    """
  end

  defp signal_label(nil), do: "Buffered signals"
  defp signal_label({:continued, _state}), do: "Signals carried into the next segment"
  defp signal_label({:returned, _value}), do: "Unused signals"

  attr :items, :list, required: true
  attr :segment, :integer, required: true
  attr :selected, :any, required: true
  attr :nested, :boolean, default: false

  defp items(assigns) do
    ~H"""
    <ul class="space-y-0.5">
      <li :for={item <- @items}>
        <%= case item do %>
          <% {:call, call, annotation} -> %>
            <.call_row
              call={call}
              annotation={annotation}
              segment={@segment}
              selected={@selected == {@segment, call.key}}
              stacked={@nested}
            />
          <% {:parallel_map, parallel, branches} -> %>
            <div class="my-1 rounded border border-dashed border-stone-300 p-1.5">
              <div class="px-1 pb-1 text-xs text-stone-500">parallel_map #{parallel}</div>
              <div
                class="grid gap-1.5"
                style={"grid-template-columns: repeat(#{length(branches)}, minmax(0, 1fr))"}
              >
                <div :for={{i, branch_items} <- branches} class="rounded bg-stone-50 p-1 min-w-0">
                  <div class="px-1 text-[11px] text-stone-400">item {i}</div>
                  <.items items={branch_items} segment={@segment} selected={@selected} nested />
                </div>
              </div>
            </div>
        <% end %>
      </li>
    </ul>
    """
  end

  attr :call, Call, required: true
  attr :annotation, :any, required: true, doc: "A `t:SturdyPlayground.Tree.annotation/0`."
  attr :segment, :integer, required: true
  attr :selected, :boolean, required: true
  attr :stacked, :boolean, default: false

  # A new call in a preview isn't in the journal, so it can't be selected.
  defp call_row(assigns) do
    assigns =
      assign(assigns,
        status: Tree.call_status(assigns.call),
        struck?:
          match?({:replaced, _}, assigns.annotation) or
            assigns.annotation == {:status, :not_reached}
      )

    ~H"""
    <button
      type="button"
      phx-click={@call.index && "select"}
      phx-value-segment={@segment}
      phx-value-key={@call.key}
      title={call_label(@call)}
      class={[
        "flex w-full min-w-0 rounded px-2 py-1 text-left text-sm",
        @call.index && "hover:bg-stone-100",
        !@call.index && "cursor-default border border-dashed border-violet-300",
        @stacked && "flex-col gap-0.5",
        !@stacked && "items-center gap-2",
        @selected && "bg-stone-100 ring-1 ring-stone-300",
        @struck? && "opacity-50"
      ]}
    >
      <span class={["flex min-w-0 items-center gap-2", @stacked && "w-full", !@stacked && "shrink"]}>
        <span class={["shrink-0 size-2 rounded-full", dot_class(@status)]} />
        <span class={["min-w-0 truncate font-mono", @struck? && "line-through"]}>
          {if @stacked, do: short_label(@call), else: call_label(@call)}
        </span>
        <span
          :if={@stacked && @call.index}
          class="ml-auto shrink-0 font-mono text-[11px] text-stone-400"
        >
          #{@call.index}
        </span>
      </span>
      <span class={[
        "flex min-w-0 items-center gap-2",
        @stacked && "w-full pl-4",
        !@stacked && "min-w-[30%] flex-1"
      ]}>
        <span class="min-w-0 flex-1 truncate font-mono text-xs text-stone-500">
          {replaced_text(@annotation) || outcome(@call)}
        </span>
        <span
          :if={match?({:version, _}, @annotation)}
          class="shrink-0 rounded bg-violet-50 px-1 text-[11px] text-violet-700"
          title={"Recorded by #{elem(@annotation, 1)}, after the edit"}
        >
          {elem(@annotation, 1)}
        </span>
        <span
          :if={badge(@annotation)}
          class={["shrink-0 rounded px-1 text-[11px]", preview_class(badge(@annotation))]}
        >
          {preview_text(badge(@annotation))}
        </span>
        <span :if={!@stacked && @call.index} class="shrink-0 font-mono text-[11px] text-stone-400">
          #{@call.index}
        </span>
      </span>
    </button>
    """
  end

  attr :preview, :map, required: true

  attr :editable, :boolean, required: true

  def preview_summary(assigns) do
    assigns = assign(assigns, current: List.last(assigns.preview.report.segments))

    ~H"""
    <div class="rounded-lg border border-violet-200 bg-violet-50 p-3 text-sm space-y-2">
      <div class="flex items-center gap-2">
        <h3 class="font-medium text-violet-950">Preview of {@preview.version.label}</h3>
        <span class="text-violet-800">
          {segment_range(@preview.report)}
        </span>
        <div class="flex-1" />
        <button phx-click="clear_preview" class="text-xs text-violet-700 hover:underline">
          Close
        </button>
      </div>
      <p class="text-violet-900">
        Current segment: {segment_outcome(@current.outcome)}. {length(@current.reused)} reused, {length(
          @current.new_calls
        )} new, {length(@current.pending)} pending, {length(@current.not_reached)} not reached.
      </p>
      <p :if={@preview.report.diverges_at} class="text-violet-900">
        The first different ending was in segment {@preview.report.diverges_at}.
      </p>
      <p :if={@preview.report.unknown_at} class="text-violet-900">
        The preview couldn't determine how segment {@preview.report.unknown_at} would end.
      </p>
      <div :if={@editable} class="flex gap-2 pt-1">
        <button
          phx-click="commit_edit"
          class="rounded bg-violet-700 px-2.5 py-1 text-sm font-medium text-white hover:bg-violet-600"
          title="Stop the worker, replace this segment's code, and start a worker with it"
        >
          Commit as an edit
        </button>
        <button
          phx-click="select_next_version"
          class="rounded border border-violet-300 bg-white px-2.5 py-1 text-sm font-medium text-violet-800 hover:bg-violet-100"
          title="Keep the current code for this segment and switch at the next continue_as_new"
        >
          Use from the next segment
        </button>
      </div>
    </div>
    """
  end

  attr :ended, :any, required: true
  attr :run_status, :atom, required: true

  # A raise isn't recorded in the journal, so a failed run's last segment
  # has no ending; the run's status says it failed.
  defp ended_badge(assigns) do
    ~H"""
    <span
      :if={@ended == nil and @run_status == :failed}
      class="rounded bg-rose-50 px-1.5 py-0.5 text-xs text-rose-800"
    >
      failed
    </span>
    <span
      :if={@ended == nil and @run_status != :failed}
      class="rounded bg-emerald-50 px-1.5 py-0.5 text-xs text-emerald-800"
    >
      current
    </span>
    <span
      :if={match?({:continued, _}, @ended)}
      class="rounded bg-stone-100 px-1.5 py-0.5 text-xs text-stone-600"
    >
      continued as new
    </span>
    <span
      :if={match?({:returned, _}, @ended)}
      class="rounded bg-sky-50 px-1.5 py-0.5 text-xs text-sky-800"
    >
      returned
    </span>
    """
  end

  defp error_text({:error, reason}), do: inspect(reason)

  defp segment_range(%{segments: [_], current: n}), do: "Segment #{n}"

  defp segment_range(%{segments: [first | _], current: n}),
    do: "Segments #{first.recorded.segment}–#{n}"

  defp dot_class(:ok), do: "bg-emerald-500"
  defp dot_class(:error), do: "bg-rose-500"
  defp dot_class(:timeout), do: "bg-orange-400"
  defp dot_class(:pending), do: "bg-amber-400 animate-pulse"
  defp dot_class(:suspended), do: "bg-violet-400"

  defp preview_class(:reused), do: "bg-emerald-50 text-emerald-800"
  defp preview_class(:pending), do: "bg-amber-50 text-amber-800"
  defp preview_class(:new), do: "bg-violet-100 text-violet-800"

  defp preview_class(status) when status in [:not_reached, :replaced],
    do: "bg-stone-200 text-stone-600"

  defp replaced_text({:replaced, label}) when is_binary(label), do: "replaced by #{label}"
  defp replaced_text(_annotation), do: nil

  defp badge({:status, status}), do: status
  defp badge({:replaced, :preview}), do: :replaced
  defp badge(_annotation), do: nil

  defp preview_text(:reused), do: "reused"
  defp preview_text(:pending), do: "pending"
  defp preview_text(:new), do: "new"
  defp preview_text(:not_reached), do: "not reached"
  defp preview_text(:replaced), do: "replaced"
end
