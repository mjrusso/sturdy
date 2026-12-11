defmodule ApprovalExample.Store do
  @behaviour Sturdy.Store

  alias Slap.Streams

  @producer "sturdy"
  @write_attempts 8

  @impl true
  def load(nil, run, cursor), do: read(run, cursor || :start, [])

  defp read(run, offset, records) do
    with {:ok, %{messages: messages, next_offset: next, up_to_date: up_to_date?}} <-
           Streams.read(run, offset) do
      records =
        Enum.reduce(messages, records, fn {_offset, json}, acc -> [JSON.decode!(json) | acc] end)

      if up_to_date? do
        {:ok, Enum.reverse(records), next}
      else
        read(run, next, records)
      end
    end
  end

  @impl true
  def claim(nil, run, generation), do: claim_at_head(run, generation, @write_attempts)

  defp claim_at_head(_run, _generation, 0), do: {:error, :contention}

  defp claim_at_head(run, generation, attempts) do
    with {:ok, records, cursor} <- load(nil, run, nil),
         :ok <- check_generation(records, generation) do
      claim = %{"type" => "claim", "epoch" => cursor}

      case write(run, [claim], cursor, {@producer, cursor, 0}) do
        {:ok, %{result: :appended}} -> {:ok, {cursor, 1}}
        {:error, :stream_seq_conflict} -> claim_at_head(run, generation, attempts - 1)
        {:ok, %{result: :duplicate}} -> lost_claim(run, generation)
        {:error, {:stale_epoch, _}} -> lost_claim(run, generation)
        {:error, _reason} = error -> error
      end
    end
  end

  defp lost_claim(run, generation) do
    with {:ok, records, _cursor} <- load(nil, run, nil),
         :ok <- check_generation(records, generation),
         do: {:error, :claimed_elsewhere}
  end

  defp check_generation(records, generation) do
    selected =
      records
      |> Enum.take_while(&(&1["type"] != "returned"))
      |> Enum.count(&(&1["type"] == "edit"))

    if selected == generation, do: :ok, else: {:error, :stale_selection}
  end

  @impl true
  def append(nil, run, records, nil) do
    with {:ok, %{result: :appended}} <- append_at_head(run, records, nil, @write_attempts),
         do: {:ok, nil}
  end

  def append(nil, run, records, {epoch, seq}) do
    case append_at_head(run, records, {@producer, epoch, seq}, @write_attempts) do
      {:ok, %{result: result}} when result in [:appended, :duplicate] -> {:ok, {epoch, seq + 1}}
      {:error, {:stale_epoch, _}} -> {:error, :fenced}
      {:error, _reason} = error -> error
    end
  end

  defp append_at_head(_run, _records, _producer, 0), do: {:error, :contention}

  defp append_at_head(run, records, producer, attempts) do
    with {:ok, %{next_offset: cursor}} <- Streams.head(run) do
      case write(run, records, cursor, producer) do
        {:error, :stream_seq_conflict} -> append_at_head(run, records, producer, attempts - 1)
        result -> result
      end
    end
  end

  @impl true
  def commit_edit(nil, run, cursor, edit) do
    case Streams.head(run) do
      {:ok, %{next_offset: ^cursor}} ->
        case write(run, [edit], cursor, {@producer, cursor, 0}) do
          {:ok, %{result: :appended}} -> :ok
          {:ok, %{result: :duplicate}} -> {:error, :stale_preview}
          {:error, {:stale_epoch, _}} -> {:error, :stale_preview}
          {:error, :stream_seq_conflict} -> {:error, :stale_preview}
          {:error, _reason} = error -> error
        end

      {:ok, _head} ->
        {:error, :stale_preview}

      {:error, _reason} = error ->
        error
    end
  end

  defp write(run, records, cursor, producer) do
    # Each append uses its starting offset. A competing append at that offset
    # consumes the sequence, so Slap rejects another write based on that head.
    seq = cursor |> Integer.to_string() |> String.pad_leading(20, "0")
    Streams.append(run, JSON.encode!(records), stream_seq: seq, producer: producer)
  end
end
