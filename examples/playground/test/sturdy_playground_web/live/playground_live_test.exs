defmodule SturdyPlaygroundWeb.PlaygroundLiveTest do
  use SturdyPlaygroundWeb.ConnCase

  import Phoenix.LiveViewTest

  @moduletag timeout: 120_000

  test "starts a run from the editor and shows its journal", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("form[phx-submit=start_run]") |> render_submit()
    render_async(view, 30_000)
    "/runs/" <> id = assert_patch(view)
    assert render(view) =~ id
    assert has_element?(view, "h3", "Segment 1")

    view |> form("form[phx-submit=signal]", %{"value" => "approve"}) |> render_submit()
    assert_eventually(fn -> render(view) =~ "returned" end)
  end

  test "shows unused signals when a run returns", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("#start-form") |> render_submit()
    render_async(view, 30_000)
    assert_patch(view)

    view |> form("#signal-form", %{"topic" => "other", "value" => "unused"}) |> render_submit()
    assert has_element?(view, "footer", "Buffered signals")
    view |> element("button", "Records") |> render_click()
    assert has_element?(view, "li", "Buffered.")
    view |> element("button", "Tree") |> render_click()
    view |> form("#signal-form", %{"topic" => "review", "value" => "approve"}) |> render_submit()

    assert_eventually(fn -> has_element?(view, "footer", "Unused signals") end)
    assert has_element?(view, "footer", "other")
    view |> element("button", "Records") |> render_click()
    assert has_element?(view, "li", "Unused.")
  end

  test "clears a preview at a segment boundary and allows inspection after return", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("#start-form") |> render_submit()
    render_async(view, 30_000)
    assert_patch(view)
    assert_eventually(fn -> render(view) =~ "Waiting on next_signal" end)

    render_click(view, "preview", %{"scope" => "current"})
    render_async(view, 30_000)
    assert has_element?(view, "button", "Commit as an edit")
    assert render(view) =~ "1 pending"
    refute render(view) =~ "1–1"

    view |> form("#signal-form", %{"value" => "Revise"}) |> render_submit()
    assert_eventually(fn -> has_element?(view, "h3", "Segment 2") end)
    refute has_element?(view, "h3", "Preview of")

    view |> form("#signal-form", %{"value" => "approve"}) |> render_submit()
    assert_eventually(fn -> render(view) =~ "returned" end)
    render_click(view, "preview", %{"scope" => "all"})
    render_async(view, 30_000)
    assert render(view) =~ "Segments 1–2"
    refute has_element?(view, "button", "Commit as an edit")
    refute has_element?(view, "button", "Use from the next segment")
  end

  test "clears a preview when a call completes or the run returns in the same segment", %{
    conn: conn
  } do
    {:ok, view, _html} = live(conn, ~p"/")

    source = """
    defmodule Review do
      def run(_input) do
        {:ok, _draft} = Sturdy.Program.call("ask", %{})
        Sturdy.Program.next_signal("review")
      end
    end
    """

    render_hook(view, "source_changed", %{"value" => source})
    view |> form("#start-form") |> render_submit()
    render_async(view, 30_000)
    "/runs/" <> id = assert_patch(view)
    assert_eventually(fn -> render(view) =~ "Waiting on ask" end)

    render_click(view, "preview", %{"scope" => "current"})
    render_async(view, 30_000)
    assert has_element?(view, "h3", "Preview of")

    {:ok, journal} = Sturdy.journal(SturdyPlayground.Store.store(), id)
    [call] = Sturdy.Journal.pending(journal)
    :ok = Sturdy.complete(call, {:ok, "draft"})
    assert_eventually(fn -> render(view) =~ "Waiting on next_signal" end)
    refute has_element?(view, "h3", "Preview of")

    render_click(view, "preview", %{"scope" => "current"})
    render_async(view, 30_000)
    assert has_element?(view, "h3", "Preview of")
    view |> form("#signal-form", %{"value" => "approve"}) |> render_submit()
    assert_eventually(fn -> render(view) =~ "returned" end)
    refute has_element?(view, "h3", "Preview of")
  end

  test "lists the records and the wait that took each signal", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("form[phx-submit=start_run]") |> render_submit()
    render_async(view, 30_000)
    assert_patch(view)

    view |> form("form[phx-submit=signal]", %{"value" => "approve"}) |> render_submit()
    view |> element("button", "Records") |> render_click()

    assert_eventually(fn -> render(view) =~ "Taken by next_signal in segment 1." end)
  end

  test "shows replay check refusals only for the source they were found in", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    {_name, source} = hd(SturdyPlayground.Versions.presets())

    render_hook(view, "source_changed", %{
      "value" => String.replace(source, "now()", "DateTime.utc_now()")
    })

    view |> element("button", "Check") |> render_click()
    render_async(view, 30_000)

    line = source |> String.split("\n") |> Enum.find_index(&(&1 =~ "now()")) |> Kernel.+(1)
    assert render(view) =~ "Line #{line}"
    assert render(view) =~ "DateTime.utc_now/0"
    assert render(view) =~ "1 problem"

    render_hook(view, "source_changed", %{"value" => source})
    refute render(view) =~ "1 problem"
    refute render(view) =~ "DateTime.utc_now/0"
  end

  test "drops a compile result for source the editor no longer holds", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    {_name, source} = hd(SturdyPlayground.Versions.presets())
    # Source no test compiled before, so the compile is still running below.
    source = source <> "\n# #{System.unique_integer([:positive])}\n"

    render_hook(view, "source_changed", %{"value" => source})
    view |> element("button", "Check") |> render_click()
    render_hook(view, "source_changed", %{"value" => source <> "# edited\n"})
    render_async(view, 30_000)

    assert render(view) =~ "The source changed before the result arrived. Try again."
    refute render(view) =~ "Compiled as"
  end

  test "keeps a check's result when the page moves to another run", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("form[phx-submit=start_run]") |> render_submit()
    render_async(view, 30_000)
    "/runs/" <> id = assert_patch(view)

    {:ok, view, _html} = live(conn, ~p"/")
    {_name, source} = hd(SturdyPlayground.Versions.presets())
    source = source <> "\n# #{System.unique_integer([:positive])}\n"

    render_hook(view, "source_changed", %{"value" => source})
    view |> element("button", "Check") |> render_click()
    render_patch(view, ~p"/runs/#{id}")
    render_async(view, 30_000)

    assert render(view) =~ "Compiled as custom"
    refute render(view) =~ "Try again."
  end

  test "ignores a second commit after the first one cleared the preview", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("form[phx-submit=start_run]") |> render_submit()
    render_async(view, 30_000)
    assert_patch(view)
    assert_eventually(fn -> render(view) =~ "Waiting on next_signal" end)

    render_click(view, "preview", %{"scope" => "current"})
    render_async(view, 30_000)
    assert has_element?(view, "button", "Commit as an edit")
    render_click(view, "commit_edit", %{})
    render_click(view, "commit_edit", %{})

    assert Process.alive?(view.pid)
  end

  test "clears the page when its run stops existing", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")
    view |> form("form[phx-submit=start_run]") |> render_submit()
    render_async(view, 30_000)
    "/runs/" <> id = assert_patch(view)

    view |> form("#start-form", %{"input" => "{"}) |> render_change()
    view |> form("#start-form") |> render_submit()
    assert render(view) =~ "valid JSON."

    [{pid, _value}] = Registry.lookup(SturdyPlayground.Runs.Registry, id)
    DynamicSupervisor.terminate_child(SturdyPlayground.Runs.Supervisor, pid)
    send(view.pid, :poll)

    assert_patch(view, ~p"/")
    refute render(view) =~ "valid JSON."
  end

  defp assert_eventually(check, attempts \\ 100) do
    cond do
      check.() -> :ok
      attempts == 0 -> flunk("condition never held")
      true -> Process.sleep(100) && assert_eventually(check, attempts - 1)
    end
  end
end
