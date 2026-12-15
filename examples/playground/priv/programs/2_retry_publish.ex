defmodule Review do
  import Sturdy.Program

  # The review program, but a failed publish waits and tries again instead of
  # raising. Commit it as an edit to repair a run whose publish failed.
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
        url = publish(doc, draft, 1)
        %{"url" => url, "rounds" => round, "notes" => notes, "started_at" => started_at}

      :timeout ->
        %{"status" => "no review", "rounds" => round}

      _feedback ->
        continue_as_new(%{input | "round" => round + 1})
    end
  end

  defp publish(doc, draft, attempt) do
    case call("publish", %{"doc" => doc, "draft" => draft}) do
      {:ok, url} ->
        url

      {:error, _reason} when attempt < 5 ->
        sleep(5_000)
        publish(doc, draft, attempt + 1)

      {:error, reason} ->
        raise "publish failed #{attempt} times: #{reason}"
    end
  end
end
