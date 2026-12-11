defmodule Approval do
  alias Sturdy.Program

  def run(%{"item" => item}) do
    requested_at = Program.now()
    {:ok, quote} = Program.call("quote", %{"item" => item, "requested_at" => requested_at})
    decision = Program.next_signal("approval")
    %{"quote" => quote, "decision" => decision, "program_version" => "v2"}
  end
end
