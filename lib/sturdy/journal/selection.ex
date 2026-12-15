defmodule Sturdy.Journal.Selection do
  @moduledoc false

  alias Sturdy.Journal
  alias Sturdy.Journal.InvalidRecord
  alias Sturdy.Journal.Record

  @type decision ::
          :selected
          | :already_returned
          | :segment_ended
          | :stale_selection
          | :same_program_version

  @opaque request :: %{
            segment: pos_integer(),
            generation: non_neg_integer(),
            nonce: String.t(),
            replaces: String.t() | nil
          }

  @spec request(Journal.t()) :: request()
  def request(journal) do
    %{
      segment: journal.segment,
      generation: journal.selection_generation,
      nonce: 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false),
      replaces: id(journal)
    }
  end

  # Retry decisions depend on the records before the first matching ID,
  # even if the segment has since ended. Including the version in the ID
  # keeps a different selection from reusing that decision.
  @spec select(Sturdy.Store.t(), term(), request(), String.t()) ::
          :ok | {:error, term()}
  def select(store, run_id, request, version) do
    Record.check_program_version!(version)
    id = request.nonce <> "/" <> version

    record =
      Record.next_version(request.segment, request.generation, version, id, request.replaces)

    with {:ok, nil} <- Sturdy.Store.append(store, run_id, [record], nil),
         {:ok, records, _cursor} <- Journal.load_records(store, run_id),
         {before, [recorded | _later]} <-
           Enum.split_while(records, &(&1["id"] != id or &1["type"] != "next_version")),
         {:ok, journal} <- fold(before) do
      Record.validate_next_version!(recorded)

      case decide(journal, recorded) do
        :selected -> :ok
        reason -> {:error, reason}
      end
    else
      {_before, []} -> {:error, {:journal, "the next_version record #{id} is missing"}}
      error -> error
    end
  rescue
    error in InvalidRecord -> {:error, {:journal, error.message}}
  end

  defp fold(records) do
    case Journal.try_fold(Journal.new(), records) do
      {:ok, journal} -> {:ok, journal}
      {:error, message} -> {:error, {:journal, message}}
    end
  end

  @spec decide(Journal.t(), map()) :: decision()
  def decide(journal, record) do
    cond do
      match?({:returned, _value}, journal.ended) -> :already_returned
      record["segment"] !== journal.segment -> :segment_ended
      record["generation"] !== journal.selection_generation -> :stale_selection
      record["replaces"] != id(journal) -> :stale_selection
      record["program_version"] == Journal.next_version(journal) -> :same_program_version
      true -> :selected
    end
  end

  defp id(%{selection: {_version, id}}), do: id
  defp id(_journal), do: nil
end
