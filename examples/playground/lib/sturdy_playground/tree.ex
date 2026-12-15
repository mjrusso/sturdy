defmodule SturdyPlayground.Tree do
  @moduledoc """
  Groups calls by segment and branch. The latest preview supplies the
  order of calls, including `parallel_map` operations. The live tree reads
  outcomes from the journal so they stay current during a background
  preview. The edit preview shows its own outcomes.
  """

  alias Sturdy.Call

  @typedoc """
  How a call's row is marked:

    * `{:version, label}`: recorded by `label`, after an edit.
    * `{:replaced, label}`: paired with a new call recorded under `label`.
    * `{:replaced, :preview}`: paired with a new call in an edit preview.
    * `{:status, status}`: the call's status in a preview of edited code,
      or `:not_reached` for a recorded call the code doesn't reach.
  """
  @type annotation ::
          nil
          | {:version, String.t()}
          | {:replaced, String.t() | :preview}
          | {:status, :reused | :pending | :new | :not_reached}

  @typedoc """
  A segment's calls in program order (`items`), and the recorded calls the
  code doesn't reach (`not_reached`), in the order they were recorded.
  """
  @type layout :: %{items: [item()], not_reached: [item()]}

  @type item ::
          {:call, Call.t(), annotation()}
          | {:parallel_map, non_neg_integer(), [{non_neg_integer(), [item()]}]}

  @typedoc """
  The parts of a `Sturdy.Preview.Segment` a layout needs (see
  `preview/1`).
  """
  @type preview :: %{
          steps: %{Sturdy.Key.branch() => [Sturdy.Preview.Segment.step()]},
          reused: [Call.t()],
          pending: [Call.t()],
          new_calls: [Call.t()],
          not_reached: [Call.t()]
        }

  @typedoc """
  `calls` lists recorded calls in journal order. `layout` arranges them
  by branch, with recently recorded calls at the end. If no preview is
  available, the tree uses journal order and `layout_note` explains why.
  For waits resolved by signals from earlier segments, `answered_from`
  maps each wait's key to the segment that received the signal.
  """
  @type segment :: %{
          number: pos_integer(),
          input: term(),
          ended: {:continued, term()} | {:returned, term()} | nil,
          versions: [{String.t(), non_neg_integer()}],
          calls: [Call.t()],
          layout: layout(),
          layout_note: :previewing | {:error, term()} | nil,
          signals: [Sturdy.Signal.t()],
          answered_from: %{String.t() => pos_integer()}
        }

  @doc """
  Builds one node per journal returned by `Sturdy.journals/2`. Each
  entry in `previews` maps a segment number to its cached preview or
  the error from the last attempt.
  """
  @spec build([Sturdy.Journal.t()], %{pos_integer() => preview() | {:error, term()}}) ::
          [segment()]
  def build(journals, previews) do
    # Signals can arrive before the first worker writes the start record.
    starts = for %{segment: n, versions: [{_version, index} | _]} <- tl(journals), do: {n, index}
    starts = [{1, 0} | starts]

    for journal <- journals do
      calls = Enum.sort_by(Sturdy.Journal.calls(journal), & &1.index)

      {layout, note} =
        case previews[journal.segment] do
          %{steps: _} = preview -> {layout(preview, {:running, journal.versions}, calls), nil}
          nil -> {unplaced(calls), :previewing}
          {:error, _reason} = error -> {unplaced(calls), error}
        end

      %{
        number: journal.segment,
        input: journal.input,
        ended: journal.ended,
        versions: journal.versions,
        calls: calls,
        layout: layout,
        layout_note: note,
        signals: Sturdy.Journal.signals(journal),
        answered_from: answered_from(calls, journal.segment, starts)
      }
    end
  end

  defp unplaced(calls), do: %{items: Enum.map(calls, &{:call, &1, nil}), not_reached: []}

  @doc "The parts of a preview segment `layout/3` reads."
  @spec preview(Sturdy.Preview.Segment.t()) :: preview()
  def preview(segment),
    do: Map.take(segment, [:steps, :reused, :pending, :new_calls, :not_reached])

  defp answered_from(calls, number, starts) do
    for %Call{kind: :next_signal, outcome_index: index} = call <- calls,
        is_integer(index),
        from = segment_at(starts, index),
        from != number,
        into: %{},
        do: {call.key, from}
  end

  defp segment_at(starts, index) do
    {number, _start} = starts |> Enum.filter(fn {_n, start} -> start <= index end) |> List.last()
    number
  end

  @doc """
  Arranges calls by the preview's `steps`.

  For `{:running, versions}`, pass the segment's recorded calls and
  version history. Calls recorded after an edit show the version that
  recorded them. Calls missing from the cached preview appear at the end.

  For `:edited`, pass the preview's `reused`, `pending`, and `not_reached`
  calls. Each row shows its status in the preview.

  The journal doesn't say which call an edit replaced. The tree pairs
  each candidate with the nearest unmatched call of the same name in
  the same branch, using the original positions. It shows the old call
  above its likely replacement and lists unmatched calls in `not_reached`.
  """
  @spec layout(
          preview(),
          {:running, [{String.t(), non_neg_integer()}]} | :edited,
          [Call.t()]
        ) :: layout()
  def layout(preview, mode, calls) do
    {annotations, replacements} = annotations(preview, mode)
    {replaced, not_reached} = pair(replacements, preview.not_reached)
    # A recorded call wins over the preview's new call with its key.
    found = Map.new(preview.new_calls ++ calls, &{&1.key, &1})
    lookup = &Map.fetch!(found, &1)

    not_reached = Enum.sort_by(not_reached, & &1.index)

    placed =
      MapSet.new(
        step_keys(preview.steps) ++
          Enum.map(not_reached, & &1.key) ++ Enum.map(Map.values(replaced), & &1.key)
      )

    replaced =
      Map.new(replaced, fn {key, old} ->
        {key, {:call, lookup.(old.key), {:replaced, replaced_by(annotations[key])}}}
      end)

    %{
      items:
        step_items(preview.steps, [], annotations, replaced, lookup) ++
          for(call <- calls, call.key not in placed, do: {:call, call, nil}),
      not_reached: Enum.map(not_reached, &{:call, lookup.(&1.key), {:status, :not_reached}})
    }
  end

  @doc "Builds the tree for an edit preview using its snapshot of the calls."
  @spec preview_layout(Sturdy.Preview.Segment.t()) :: layout()
  def preview_layout(segment),
    do: layout(segment, :edited, segment.reused ++ segment.pending ++ segment.not_reached)

  defp step_keys(steps) do
    for {_branch, branch_steps} <- steps, {:call, key} <- branch_steps, do: key
  end

  defp annotations(segment, :edited) do
    annotations =
      for {status, calls} <- [
            reused: segment.reused,
            pending: segment.pending,
            new: segment.new_calls
          ],
          call <- calls,
          into: %{},
          do: {call.key, {:status, status}}

    {annotations, segment.new_calls}
  end

  defp annotations(segment, {:running, [_first | edits]}) do
    reached = segment.reused ++ segment.pending

    annotations =
      for call <- reached,
          {label, _index} <- edits |> Enum.filter(&(elem(&1, 1) < call.index)) |> Enum.take(-1),
          into: %{},
          do: {call.key, {:version, label}}

    {annotations, Enum.filter(reached, &Map.has_key?(annotations, &1.key))}
  end

  defp annotations(_segment, {:running, []}), do: {%{}, []}

  defp replaced_by({:version, label}), do: label
  defp replaced_by({:status, :new}), do: :preview

  defp pair(replacements, not_reached) do
    Enum.reduce(replacements, {%{}, not_reached}, fn new, {pairs, unpaired} ->
      case nearest(new, unpaired) do
        nil -> {pairs, unpaired}
        old -> {Map.put(pairs, new.key, old), List.delete(unpaired, old)}
      end
    end)
  end

  defp nearest(new, calls) do
    calls
    |> Enum.filter(&(&1.branch == new.branch and &1.name == new.name))
    |> Enum.min_by(&abs(&1.position - new.position), fn -> nil end)
  end

  defp step_items(steps, branch, annotations, replaced, lookup) do
    steps
    |> Map.get(branch, [])
    |> Enum.flat_map(fn
      {:call, key} ->
        row = {:call, lookup.(key), annotations[key]}
        if old = replaced[key], do: [old, row], else: [row]

      {:parallel_map, parallel, count} ->
        items =
          for i <- 0..(count - 1),
              do: {i, step_items(steps, branch ++ [[parallel, i]], annotations, replaced, lookup)}

        [{:parallel_map, parallel, items}]
    end)
  end

  @doc "The status a call's dot shows."
  @spec call_status(Call.t()) :: :ok | :error | :timeout | :pending | :suspended
  def call_status(%Call{outcome: {:ok, _value}}), do: :ok
  def call_status(%Call{outcome: {:error, _reason}}), do: :error
  def call_status(%Call{outcome: :timeout}), do: :timeout
  def call_status(%Call{suspended?: true}), do: :suspended
  def call_status(%Call{}), do: :pending
end
