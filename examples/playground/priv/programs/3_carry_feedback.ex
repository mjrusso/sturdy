defmodule Review do
  import Sturdy.Program

  # The retry publish program, but each round passes the reviewers'
  # feedback to the next draft. The draft request changes, so committing
  # this as an edit would draft the current round again. Select it for the
  # next segment instead.
  def run(%{"doc" => doc, "round" => round} = input) do
    feedback = Map.get(input, "feedback", [])
    started_at = now()
    {:ok, draft} = call("draft", %{"doc" => doc, "round" => round, "feedback" => feedback})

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

      comment ->
        continue_as_new(
          Map.merge(input, %{"round" => round + 1, "feedback" => feedback ++ [comment]})
        )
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
