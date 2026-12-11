defmodule ApprovalExample.QuoteHandler do
  @behaviour Sturdy.Handler

  # A call key is unique only within its run, so the quote ID includes the run ID.
  @impl true
  def prepare(%Sturdy.Call{name: "quote", run_id: run_id, key: key, args: args}, _config) do
    Map.merge(args, %{"id" => "#{run_id}:#{key}", "amount_cents" => 1250})
  end

  @impl true
  def dispatch(%Sturdy.Call{name: "quote", data: quote}, _config) do
    IO.puts("Generated quote: " <> JSON.encode!(quote))
    {:ok, quote}
  end
end
