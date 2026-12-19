defmodule SturdyPlaygroundWeb.PlaygroundLive do
  use SturdyPlaygroundWeb, :live_view

  alias SturdyPlayground.Format
  alias SturdyPlayground.Runs
  alias SturdyPlayground.Services
  alias SturdyPlayground.Tree
  alias SturdyPlayground.Versions
  alias SturdyPlaygroundWeb.InspectorComponents
  alias SturdyPlaygroundWeb.RecordsComponents
  alias SturdyPlaygroundWeb.SegmentComponents

  @default_input ~s({"doc": "launch-post", "round": 1})
  # Worker events and handler completions don't notify the page, so it
  # reloads the run list and the journal on this interval.
  @poll_ms 500

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: :timer.send_interval(@poll_ms, :poll)

    [{_name, source} | _rest] = presets = Versions.presets()

    {:ok,
     assign(socket,
       presets: presets,
       source: source,
       compiled: nil,
       busy: nil,
       input: @default_input,
       runs: Runs.list(),
       services: Services.list(),
       run_id: nil,
       run: nil,
       view: :tree,
       preview: nil,
       selected: nil,
       signals_sent: 0,
       error: nil
     )}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    run_id = params["id"]

    socket =
      if socket.assigns.run_id == run_id,
        do: socket,
        else: assign(socket, run_id: run_id, preview: nil, selected: nil, error: nil)

    {:noreply, load_run(socket)}
  end

  @impl true
  def handle_event("source_changed", %{"value" => source}, socket) do
    preview = socket.assigns.preview
    preview = if preview && preview.version.source == source, do: preview
    {:noreply, assign(socket, source: source, preview: preview)}
  end

  def handle_event("load_preset", %{"preset" => name}, socket) do
    case List.keyfind(socket.assigns.presets, name, 0) do
      {_name, source} ->
        {:noreply,
         socket
         |> assign(source: source, preview: nil)
         |> LiveMonacoEditor.set_value(source, to: "program.ex")}

      nil ->
        {:noreply, socket}
    end
  end

  def handle_event("check", _params, socket), do: {:noreply, start_job(socket, :check)}

  def handle_event("input_changed", %{"input" => input}, socket),
    do: {:noreply, assign(socket, input: input)}

  def handle_event("start_run", _params, socket) do
    case Jason.decode(socket.assigns.input) do
      {:ok, input} -> {:noreply, start_job(socket, {:start_run, input})}
      {:error, _reason} -> {:noreply, assign(socket, error: "The input isn't valid JSON.")}
    end
  end

  def handle_event("preview", %{"scope" => scope}, socket) when scope in ["current", "all"],
    do: {:noreply, start_job(socket, {:preview, String.to_existing_atom(scope)})}

  def handle_event("clear_preview", _params, socket), do: {:noreply, assign(socket, preview: nil)}

  # A second click on Commit or Use from the next segment arrives after the
  # first one has cleared the preview.
  def handle_event(event, _params, %{assigns: %{preview: nil}} = socket)
      when event in ["commit_edit", "select_next_version"],
      do: {:noreply, socket}

  def handle_event("commit_edit", _params, socket) do
    %{preview: %{report: report}} = socket.assigns
    {:noreply, socket |> assign(preview: nil) |> result(Runs.commit_edit(report)) |> load_run()}
  end

  def handle_event("select_next_version", _params, socket) do
    %{preview: %{report: report}} = socket.assigns

    {:noreply,
     socket |> assign(preview: nil) |> result(Runs.select_next_version(report)) |> load_run()}
  end

  def handle_event("kill", _params, socket), do: {:noreply, run_action(socket, &Runs.kill/1)}
  def handle_event("resume", _params, socket), do: {:noreply, run_action(socket, &Runs.resume/1)}

  def handle_event("signal", %{"topic" => topic, "value" => value}, socket) do
    socket = run_action(socket, &Runs.signal(&1, topic, json_or_text(value)))
    sent = socket.assigns.signals_sent + if(socket.assigns.error, do: 0, else: 1)
    {:noreply, assign(socket, signals_sent: sent)}
  end

  def handle_event("complete", %{"segment" => segment, "key" => key} = params, socket) do
    outcome =
      {if(params["status"] == "error", do: :error, else: :ok), json_or_text(params["value"])}

    segment = String.to_integer(segment)
    {:noreply, run_action(socket, &Runs.complete(&1, segment, key, outcome))}
  end

  def handle_event("toggle_service", %{"service" => service}, socket) do
    Services.toggle(service)
    {:noreply, assign(socket, services: Services.list())}
  end

  def handle_event("select", %{"segment" => segment, "key" => key}, socket),
    do: {:noreply, assign(socket, selected: {String.to_integer(segment), key})}

  def handle_event("select", %{"segment" => segment}, socket),
    do: {:noreply, assign(socket, selected: {String.to_integer(segment), nil})}

  def handle_event("show", %{"view" => view}, socket) when view in ["tree", "records"],
    do: {:noreply, assign(socket, view: String.to_existing_atom(view))}

  def handle_event("dismiss_error", _params, socket), do: {:noreply, assign(socket, error: nil)}

  @impl true
  def handle_info(:poll, socket), do: {:noreply, load_run(socket)}

  # The user can edit the source or switch runs while a job is running.
  # Check the request again before starting a run or showing its preview.
  @impl true
  def handle_async(:job, {:ok, {request, compiled, previewed}}, socket) do
    case stale(request, socket.assigns) do
      nil ->
        socket
        |> assign(compiled: {request.source, compiled}, busy: nil)
        |> push_event("editor_markers", %{markers: markers(compiled)})
        |> finish(request.action, compiled, previewed)
        |> then(&{:noreply, &1})

      why ->
        {:noreply, assign(socket, busy: nil, error: "#{why}. Try again.")}
    end
  end

  def handle_async(:job, {:exit, reason}, socket),
    do: {:noreply, assign(socket, busy: nil, error: "Failed: #{inspect(reason)}")}

  defp markers({:error, diagnostics}), do: diagnostics
  defp markers({:ok, _version}), do: []

  defp stale(%{source: source}, %{source: current}) when source != current,
    do: "The source changed before the result arrived"

  defp stale(%{run_id: id}, %{run_id: current}) when id != current,
    do: "The page moved to another run before the preview finished"

  defp stale(_request, _assigns), do: nil

  defp finish(socket, _action, {:error, _diagnostics}, nil), do: socket
  defp finish(socket, :check, {:ok, _version}, nil), do: socket

  defp finish(socket, {:start_run, input}, {:ok, version}, nil) do
    case Runs.start(version, input) do
      {:ok, id} -> push_patch(socket, to: ~p"/runs/#{id}")
      {:error, reason} -> assign(socket, error: "Couldn't start the run: #{inspect(reason)}")
    end
  end

  defp finish(socket, {:preview, _scope}, {:ok, version}, {:ok, report}) do
    overlays =
      Map.new(report.segments, fn segment ->
        overlay = %{
          label: version.label,
          ending: Format.ending(segment),
          layout: Tree.preview_layout(segment)
        }

        {segment.recorded.segment, overlay}
      end)

    socket
    |> assign(view: :tree, preview: %{version: version, report: report, overlays: overlays})
    |> load_run()
  end

  defp finish(socket, {:preview, _scope}, {:ok, _version}, {:error, reason}),
    do: assign(socket, error: "Preview failed: #{inspect(reason)}")

  # Only previews depend on which run the page shows.
  defp start_job(socket, action) do
    request = %{source: socket.assigns.source, action: action}

    request =
      if match?({:preview, _scope}, action),
        do: Map.put(request, :run_id, socket.assigns.run_id),
        else: request

    socket
    |> assign(busy: busy_label(action), error: nil)
    |> start_async(:job, fn -> run_job(request) end)
  end

  defp run_job(%{action: {:preview, scope}} = request) do
    case Versions.compile(request.source) do
      {:ok, version} = compiled ->
        {request, compiled, Runs.preview(request.run_id, version, scope)}

      compiled ->
        {request, compiled, nil}
    end
  end

  defp run_job(request), do: {request, Versions.compile(request.source), nil}

  defp busy_label(:check), do: "Compiling…"
  defp busy_label({:start_run, _input}), do: "Compiling and starting…"
  defp busy_label({:preview, _scope}), do: "Compiling and previewing…"

  defp run_action(socket, fun),
    do: socket |> result(fun.(socket.assigns.run_id)) |> load_run()

  defp result(socket, :ok), do: assign(socket, error: nil)
  defp result(socket, {:error, reason}), do: assign(socket, error: describe_error(reason))

  # Signal values and completions are JSON when they parse, and text otherwise.
  defp json_or_text(value) do
    case Jason.decode(value) do
      {:ok, decoded} -> decoded
      {:error, _reason} -> value
    end
  end

  defp describe_error(:stale_preview), do: "The journal changed after the preview. Preview again."

  defp describe_error(:stale_selection),
    do: "The input or version selection changed. Preview again."

  defp describe_error(:segment_ended),
    do: "The segment ended before the selection. Preview again."

  defp describe_error(:same_program_version),
    do: "This version is already selected for that segment."

  defp describe_error(reason), do: inspect(reason)

  defp load_run(%{assigns: %{run_id: nil}} = socket),
    do: assign(socket, runs: Runs.list(), run: nil)

  defp load_run(socket) do
    case Runs.snapshot(socket.assigns.run_id) do
      {:ok, run} ->
        previous = socket.assigns.run
        current = List.last(run.segments)
        same? = previous && List.last(previous.segments).number == current.number
        preview = socket.assigns.preview

        preview =
          if preview &&
               Sturdy.Preview.current(preview.report).recorded.count == length(run.records),
             do: preview

        assign(socket,
          runs: Runs.list(),
          run: run,
          selected: if(same?, do: socket.assigns.selected),
          preview: preview
        )

      # handle_params resets the page for the new path.
      _missing ->
        push_patch(socket, to: ~p"/")
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="h-screen flex flex-col bg-stone-50 text-stone-900">
      <header class="flex items-center gap-6 border-b border-stone-200 bg-white px-4 h-12 shrink-0">
        <.link patch={~p"/"} class="font-semibold tracking-tight">Sturdy playground</.link>
        <div class="flex items-center gap-2 text-xs text-stone-500">
          <span>Simulated services (click to take one down):</span>
          <button
            :for={{service, up} <- @services}
            phx-click="toggle_service"
            phx-value-service={service}
            class={[
              "rounded-full border px-2 py-0.5 font-mono transition-colors",
              up && "border-emerald-300 bg-emerald-50 text-emerald-800 hover:bg-emerald-100",
              !up && "border-rose-300 bg-rose-50 text-rose-800 hover:bg-rose-100"
            ]}
            title={if up, do: "Up. Click to make calls fail.", else: "Down. Click to restore."}
          >
            {service} {if up, do: "up", else: "down"}
          </button>
        </div>
        <div class="flex-1" />
        <p :if={@busy} class="text-xs text-stone-500 animate-pulse">{@busy}</p>
      </header>

      <div
        :if={@error}
        class="flex items-center gap-3 border-b border-rose-200 bg-rose-50 px-4 py-2 text-sm text-rose-900"
      >
        <span class="flex-1">{@error}</span>
        <button phx-click="dismiss_error" class="text-rose-700 hover:underline">Dismiss</button>
      </div>

      <div class="flex-1 min-h-0 grid grid-cols-[12rem_minmax(0,1fr)_minmax(0,1.15fr)_19rem]">
        <nav class="border-r border-stone-200 bg-white overflow-y-auto">
          <h2 class="px-3 pt-3 pb-1 text-xs font-medium uppercase tracking-wide text-stone-500">
            Runs
          </h2>
          <p :if={@runs == []} class="px-3 py-2 text-sm text-stone-500">
            No runs yet. Start one from the editor.
          </p>
          <.link
            :for={run <- @runs}
            patch={~p"/runs/#{run.id}"}
            class={[
              "flex items-center gap-2 px-3 py-1.5 text-sm hover:bg-stone-100",
              run.id == @run_id && "bg-stone-100 font-medium"
            ]}
          >
            <.status_dot status={run.status} />
            <span class="flex-1 font-mono">{run.id}</span>
            <span class="text-xs text-stone-500">{run.version}</span>
          </.link>
        </nav>

        <section class="flex flex-col min-h-0 border-r border-stone-200">
          <div class="flex items-center gap-2 border-b border-stone-200 bg-white px-3 py-2">
            <form id="preset-form" phx-change="load_preset">
              <select
                name="preset"
                class="rounded border border-stone-300 bg-white py-1 pl-2 pr-7 text-sm"
              >
                <option value="" selected disabled>Load a program…</option>
                <option :for={{name, _source} <- @presets} value={name}>{name}</option>
              </select>
            </form>
            <div class="flex-1" />
            <span :if={version = compiled(@compiled, @source, :ok)} class="text-xs text-emerald-700">
              Compiled as {version.label}
            </span>
            <span
              :if={diagnostics = compiled(@compiled, @source, :error)}
              class="text-xs text-rose-700"
            >
              {length(diagnostics)} {if length(diagnostics) == 1, do: "problem", else: "problems"}
            </span>
            <.button_small phx-click="check" disabled={@busy != nil}>Check</.button_small>
          </div>

          <div class="flex-1 min-h-0 overflow-y-auto bg-[#282c34]">
            <LiveMonacoEditor.code_editor
              path="program.ex"
              value={@source}
              change="source_changed"
              style="min-height: 100%; width: 100%;"
              opts={
                Map.merge(LiveMonacoEditor.default_opts(), %{
                  "language" => "elixir",
                  "fontSize" => 13,
                  "minimap" => %{"enabled" => false},
                  "wordWrap" => "on",
                  "scrollBeyondLastLine" => false
                })
              }
            />
          </div>

          <ul
            :if={diagnostics = compiled(@compiled, @source, :error)}
            class="max-h-32 overflow-y-auto border-t border-rose-200 bg-rose-50 px-3 py-2 text-xs text-rose-900 space-y-1"
          >
            <li :for={d <- diagnostics} class="font-mono">Line {d.line}: {d.message}</li>
          </ul>

          <div class="border-t border-stone-200 bg-white p-3 space-y-3">
            <form
              id="start-form"
              phx-change="input_changed"
              phx-submit="start_run"
              class="flex items-end gap-2"
            >
              <label class="flex-1 text-xs text-stone-500">
                Input
                <input
                  name="input"
                  value={@input}
                  class="mt-1 block w-full rounded border border-stone-300 px-2 py-1 font-mono text-sm text-stone-900"
                />
              </label>
              <.button_small type="submit" disabled={@busy != nil} primary>Start a run</.button_small>
            </form>
            <div :if={@run_id} class="flex items-center gap-2 text-sm">
              <span class="text-stone-500">Preview against {@run_id}:</span>
              <.button_small phx-click="preview" phx-value-scope="current" disabled={@busy != nil}>
                This segment
              </.button_small>
              <.button_small phx-click="preview" phx-value-scope="all" disabled={@busy != nil}>
                All segments
              </.button_small>
            </div>
          </div>
        </section>

        <section class="min-h-0 overflow-y-auto">
          <.scenarios :if={@run_id == nil} />

          <div :if={@run} class="p-4 space-y-4">
            <.run_header summary={@run.summary} />
            <.signal_form
              :if={@run.summary.status in [:running, :stopped]}
              key={"#{@run_id}-#{@signals_sent}"}
            />
            <div class="flex gap-1 border-b border-stone-200 text-sm">
              <.tab view={:tree} current={@view}>Tree</.tab>
              <.tab view={:records} current={@view}>Records ({length(@run.records)})</.tab>
            </div>
            <RecordsComponents.records
              :if={@view == :records}
              records={@run.records}
              segments={@run.segments}
              selected={@selected}
            />
            <SegmentComponents.preview_summary
              :if={@view == :tree && @preview}
              preview={@preview}
              editable={List.last(@run.segments).ended == nil}
            />
            <SegmentComponents.segment
              :for={segment <- @run.segments}
              :if={@view == :tree}
              segment={segment}
              selected={@selected}
              overlay={@preview && @preview.overlays[segment.number]}
              run_status={@run.summary.status}
            />
          </div>
        </section>

        <aside class="border-l border-stone-200 bg-white min-h-0 flex flex-col">
          <div class="flex-1 min-h-0 overflow-y-auto">
            <InspectorComponents.inspector
              selected={@selected}
              segments={if @run, do: @run.segments, else: []}
            />
          </div>
          <div :if={@run} class="h-56 shrink-0 border-t border-stone-200 overflow-y-auto">
            <h2 class="sticky top-0 bg-white px-3 pt-3 pb-1 text-xs font-medium uppercase tracking-wide text-stone-500">
              Events
            </h2>
            <ol class="px-3 pb-3 space-y-1 text-xs">
              <li :for={event <- @run.summary.events} class="flex gap-2">
                <time class="shrink-0 font-mono text-stone-400">
                  {Calendar.strftime(event.at, "%H:%M:%S")}
                </time>
                <span class="text-stone-700 break-words min-w-0">{event.text}</span>
              </li>
            </ol>
          </div>
        </aside>
      </div>
    </div>
    """
  end

  defp compiled({source, {status, result}}, source, status), do: result
  defp compiled(_compiled, _source, _status), do: nil

  defp scenarios(assigns) do
    ~H"""
    <div class="p-8 max-w-lg space-y-3 text-sm text-stone-600">
      <p>
        The <i>review</i>
        program drafts a document, lints three sections in
        parallel, and waits for a <code>review</code>
        signal. The value <code>approve</code> publishes the draft. Any other value is feedback,
        and the program starts another round as a new segment.
      </p>
      <p>Try these examples with <i>review</i> selected.</p>
      <ol class="list-decimal pl-5 space-y-2">
        <li>
          <b>Continue as new.</b>
          Start a run and send feedback such as <code>Tighten the intro</code>.
          Segment 2 starts the program again with <code>round: 2</code>.
        </li>
        <li>
          <b>Signal before the program asks.</b> Send two pieces of feedback
          while the lints are pending. The second is carried into segment 2.
        </li>
        <li>
          <b>Restart a worker.</b> Kill the worker while the lints are pending,
          then resume it. The new worker reuses the recorded outcomes.
        </li>
        <li>
          <b>Repair a failed run.</b> Click <code>publish</code> above to take it
          down, then send <code>approve</code>. Wait for the run to fail. Bring the service back up, load <i>retry publish</i>, click <i>This segment</i>, and commit the preview as an edit.
        </li>
        <li>
          <b>Change the code at the next segment.</b>
          Send feedback and wait for segment 2 to ask for review.
          Load <i>carry feedback</i>, click <i>All segments</i>, then click <i>Use from the next segment</i>. Send more feedback. Segment 3 starts
          with an empty feedback list because <i>review</i> discarded the earlier
          comments. Send feedback again to see it in segment 4's draft request.
        </li>
        <li>
          <b>Replace a call with an edit.</b> On a run waiting for review,
          load <i>carry feedback</i>, click <i>This segment</i>, and commit it.
          The old draft stays, struck through, above the new one.
        </li>
        <li>
          <b>Let the review time out.</b>
          Add <code>"review_timeout": 10000</code>
          to the input. Ten seconds after the wait starts, the run returns.
        </li>
        <li>
          <b>Fail the replay check.</b>
          Replace <code>now()</code>
          with <code>DateTime.utc_now()</code>
          and click <i>Check</i>.
        </li>
        <li>
          <b>Complete a call by hand.</b>
          Change <code>call("draft"</code>
          to <code>call("ask"</code> and start a run. Select the pending call
          and record its outcome.
        </li>
      </ol>
      <p>
        The <i>Records</i> tab lists what Sturdy stored for a run, in store order.
        The playground README has the full steps for each scenario.
      </p>
    </div>
    """
  end

  attr :summary, :map, required: true

  defp run_header(assigns) do
    ~H"""
    <div class="flex items-center gap-3">
      <h1 class="font-mono text-lg font-semibold">{@summary.id}</h1>
      <span class={["rounded-full px-2 py-0.5 text-xs font-medium", status_class(@summary.status)]}>
        {status_text(@summary)}
      </span>
      <span class="text-sm text-stone-500">version {@summary.version}</span>
      <div class="flex-1" />
      <.button_small :if={@summary.status == :running} phx-click="kill">Kill worker</.button_small>
      <.button_small :if={@summary.status == :stopped} phx-click="resume" primary>
        Resume
      </.button_small>
    </div>
    """
  end

  attr :view, :atom, required: true
  attr :current, :atom, required: true
  slot :inner_block, required: true

  defp tab(assigns) do
    ~H"""
    <button
      phx-click="show"
      phx-value-view={@view}
      class={[
        "-mb-px border-b-2 px-3 py-1.5",
        @view == @current && "border-stone-900 font-medium",
        @view != @current && "border-transparent text-stone-500 hover:text-stone-800"
      ]}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end

  attr :key, :string, required: true

  # The value input's ID changes after each send and with the run, so
  # LiveView replaces the input and the browser drops what was typed.
  defp signal_form(assigns) do
    ~H"""
    <form
      id="signal-form"
      phx-submit="signal"
      class="flex items-end gap-2 rounded border border-stone-200 bg-white p-3"
    >
      <label class="text-xs text-stone-500">
        Topic
        <input
          name="topic"
          value="review"
          class="mt-1 block w-28 rounded border border-stone-300 px-2 py-1 font-mono text-sm text-stone-900"
        />
      </label>
      <label class="flex-1 text-xs text-stone-500">
        Value (JSON, or plain text)
        <input
          id={"signal-value-#{@key}"}
          name="value"
          required
          placeholder="approve, or feedback"
          class="mt-1 block w-full rounded border border-stone-300 px-2 py-1 font-mono text-sm text-stone-900"
        />
      </label>
      <.button_small type="submit" primary>Send signal</.button_small>
    </form>
    """
  end

  attr :status, :atom, required: true

  defp status_dot(assigns) do
    ~H"""
    <span class={[
      "size-2 rounded-full",
      @status == :returned && "bg-sky-500",
      @status == :failed && "bg-rose-500",
      @status == :running && "bg-emerald-500",
      @status == :stopped && "bg-stone-300"
    ]} />
    """
  end

  defp status_class(:running), do: "bg-emerald-100 text-emerald-800"
  defp status_class(:returned), do: "bg-sky-100 text-sky-800"
  defp status_class(:failed), do: "bg-rose-100 text-rose-800"
  defp status_class(:stopped), do: "bg-stone-200 text-stone-700"

  defp status_text(%{status: :running}), do: "worker running"
  defp status_text(%{status: :stopped}), do: "no worker"
  defp status_text(%{status: :returned}), do: "returned"
  defp status_text(%{status: :failed}), do: "failed"

  attr :primary, :boolean, default: false
  attr :rest, :global, include: ~w(disabled type)
  slot :inner_block, required: true

  defp button_small(assigns) do
    ~H"""
    <button
      class={[
        "rounded px-2.5 py-1 text-sm font-medium transition-colors disabled:opacity-50 disabled:cursor-not-allowed",
        @primary && "bg-stone-900 text-white hover:bg-stone-700",
        !@primary && "border border-stone-300 bg-white text-stone-800 hover:bg-stone-100"
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </button>
    """
  end
end
