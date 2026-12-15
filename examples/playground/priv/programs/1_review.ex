defmodule Review do
  import Sturdy.Program

  # Drafts a document, lints each section in parallel, and waits for a
  # reviewer. Feedback starts another round as a new segment. The wait ends
  # after "review_timeout" milliseconds from the input, or five minutes.
  def run(%{"doc" => doc, "round" => round} = input) do
    started_at = now()
    {:ok, draft} = call("draft", %{"doc" => doc, "round" => round})

    notes =
      parallel_map(["intro", "body", "summary"], fn section ->
        {:ok, note} = call("lint", %{"doc" => doc, "round" => round, "section" => section})
        note
      end)

    case next_signal("review", timeout: Map.get(input, "review_timeout", 300_000)) do
      "approve" ->
        {:ok, url} = call("publish", %{"doc" => doc, "draft" => draft})
        %{"url" => url, "rounds" => round, "notes" => notes, "started_at" => started_at}

      :timeout ->
        %{"status" => "no review", "rounds" => round}

      _feedback ->
        continue_as_new(%{input | "round" => round + 1})
    end
  end
end
