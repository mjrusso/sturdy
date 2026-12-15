defmodule SturdyPlaygroundWeb.InspectorComponents do
  @moduledoc """
  Renders the details of a selected call or segment.
  """

  use Phoenix.Component

  import SturdyPlayground.Format

  attr :selected, :any, required: true
  attr :segments, :list, required: true

  def inspector(%{selected: {number, nil}} = assigns) do
    assigns = assign(assigns, segment: Enum.find(assigns.segments, &(&1.number == number)))

    ~H"""
    <div :if={@segment} class="p-3 space-y-3 text-sm">
      <h2 class="font-medium">Segment {@segment.number}</h2>
      <.field label="Input"><.json value={@segment.input} /></.field>
      <.field label="Versions">
        <ul class="font-mono text-xs space-y-0.5">
          <li :for={{label, index} <- @segment.versions}>{label} from record #{index}</li>
        </ul>
      </.field>
      <.field label="Ended">
        <%= case @segment.ended do %>
          <% {:continued, state} -> %>
            <p class="text-xs">Continued as new with</p>
            <.json value={state} />
          <% {:returned, value} -> %>
            <p class="text-xs">Returned</p>
            <.json value={value} />
          <% nil -> %>
            <p class="text-xs text-stone-500">
              No ending is recorded. This is the run's last segment.
            </p>
        <% end %>
      </.field>
    </div>
    """
  end

  def inspector(%{selected: {number, key}} = assigns) do
    segment = Enum.find(assigns.segments, &(&1.number == number))
    call = segment && Enum.find(segment.calls, &(&1.key == key))

    assigns =
      assign(assigns,
        call: call,
        current?: segment && segment.ended == nil,
        answered_from: segment && segment.answered_from[key]
      )

    ~H"""
    <div :if={@call} class="p-3 space-y-3 text-sm">
      <h2 class="font-mono font-medium">{call_label(@call)}</h2>
      <dl class="grid grid-cols-[6rem_1fr] gap-x-2 gap-y-1 text-xs">
        <dt class="text-stone-500">Kind</dt>
        <dd class="font-mono">{@call.kind}</dd>
        <dt class="text-stone-500">Segment</dt>
        <dd class="font-mono">{@call.segment}</dd>
        <dt class="text-stone-500">Branch</dt>
        <dd class="font-mono">{inspect(@call.branch)}</dd>
        <dt class="text-stone-500">Position</dt>
        <dd class="font-mono">{@call.position}</dd>
        <dt class="text-stone-500">Record</dt>
        <dd class="font-mono">#{@call.index}</dd>
        <dt class="text-stone-500">Recorded at</dt>
        <dd class="font-mono">{time(@call.at)}</dd>
        <dt :if={@call.timeout} class="text-stone-500">Timeout</dt>
        <dd :if={@call.timeout} class="font-mono">{@call.timeout} ms</dd>
        <dt class="text-stone-500">Outcome from</dt>
        <dd class="font-mono">
          {if @call.outcome_index, do: "record ##{@call.outcome_index}", else: "—"}
          <span :if={@answered_from} class="text-amber-700">
            (signal sent during segment {@answered_from})
          </span>
        </dd>
      </dl>
      <.field label="Key">
        <p class="font-mono text-[11px] break-all text-stone-600">{@call.key}</p>
      </.field>
      <.field label="Arguments"><.json value={@call.args} /></.field>
      <.field label="Outcome">
        <%= case @call.outcome do %>
          <% {:ok, value} -> %>
            <.json value={value} />
          <% {:error, reason} -> %>
            <p class="text-xs text-rose-700">Error</p>
            <.json value={reason} />
          <% :timeout -> %>
            <p class="text-xs">Timed out</p>
          <% nil -> %>
            <p :if={@call.suspended?} class="text-xs text-stone-600">
              Suspended by an edit until the edited code reaches this wait.
            </p>
            <p :if={!@call.suspended?} class="text-xs text-stone-600">Pending.</p>
        <% end %>
      </.field>
      <.field :if={@call.data != %{}} label="Handler data"><.json value={@call.data} /></.field>
      <.field label="Dependency IDs">
        <p class="font-mono text-[11px] text-stone-600 break-all">
          {if @call.deps == [], do: "none", else: Enum.join(@call.deps, ", ")}
        </p>
      </.field>

      <form
        :if={@current? and @call.kind == :call and @call.outcome == nil}
        id="complete-form"
        phx-submit="complete"
        class="space-y-2 rounded border border-stone-200 p-2"
      >
        <p class="text-xs text-stone-600">Record this call's outcome with Sturdy.complete/3:</p>
        <input type="hidden" name="segment" value={@call.segment} />
        <input type="hidden" name="key" value={@call.key} />
        <select name="status" class="rounded border border-stone-300 py-0.5 pl-1 pr-6 text-xs">
          <option value="ok">ok</option>
          <option value="error">error</option>
        </select>
        <input
          name="value"
          placeholder="JSON or text"
          class="block w-full rounded border border-stone-300 px-2 py-1 font-mono text-xs"
        />
        <button class="rounded bg-stone-900 px-2 py-0.5 text-xs font-medium text-white hover:bg-stone-700">
          Complete
        </button>
      </form>
    </div>
    """
  end

  def inspector(assigns) do
    ~H"""
    <p class="p-3 text-sm text-stone-500">Select a call or a segment to see its details.</p>
    """
  end

  attr :label, :string, required: true
  slot :inner_block, required: true

  defp field(assigns) do
    ~H"""
    <div>
      <h3 class="mb-1 text-xs font-medium text-stone-500">{@label}</h3>
      {render_slot(@inner_block)}
    </div>
    """
  end

  attr :value, :any, required: true

  defp json(assigns) do
    ~H"""
    <pre class="overflow-x-auto rounded bg-stone-50 p-2 font-mono text-[11px] leading-snug text-stone-800">{pretty(@value)}</pre>
    """
  end

  defp pretty(:unrecorded), do: "not recorded yet"
  defp pretty(value), do: Jason.encode!(value, pretty: true)
end
