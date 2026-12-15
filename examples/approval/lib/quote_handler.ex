defmodule ApprovalExample.QuoteHandler do
  @behaviour Sturdy.Handler

  # A call key is unique only within a segment of a run, so the quote ID
  # includes the run ID and segment.
  @impl true
  def prepare(%Sturdy.Call{name: "quote", args: args} = call, _config) do
    id = "#{call.run_id}:#{call.segment}:#{call.key}"
    Map.merge(args, %{"id" => id, "amount_cents" => 1250})
  end

  @impl true
  def dispatch(%Sturdy.Call{name: "quote", data: quote}, _config) do
    IO.puts("Generated quote: " <> JSON.encode!(quote))
    {:ok, quote}
  end
end
