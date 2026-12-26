defmodule Sturdy.Store do
  @moduledoc """
  Stores a run's journal. Choose storage that retains the records across
  the failures your application needs to recover from.

  A store is `{module, config}`. Each callback takes `config` first.
  Records are maps with string keys and JSON values, and a store keeps them
  exactly as appended. Callback exceptions and exits are returned as
  `{:error, diagnostic}`. Every reader must see the same order, which
  determines which wait gets a signal and whether a signal or a timeout
  record resolves a wait first.

  ## Epochs and fencing

  A worker writes with an epoch it gets from a claim. A later claim or edit
  commit *fences* earlier epochs: the store then rejects their appends with
  `{:error, :fenced}`, so only one worker writes at a time.

  The worker calls `c:claim/3` in its own process after checking the
  journal, version, input, and built-in runtime options. Use `self()`
  to identify the worker. The claim can happen before
  `Sturdy.Worker.start_link/1` returns the PID. On
  `{:error, :stale_selection}`, the worker may reread the journal and retry.

  ## Reserved epochs

  A host can reserve an epoch when it takes a scheduled wake-up. The
  reservation must fence earlier epochs immediately. If the worker never
  claims it, the host must release it or let it expire.

  In the same operation that checks the program selection generation,
  verify that the reservation is live and belongs to this worker, then
  mark it as used. If it's missing, expired, fenced, or already used,
  return `{:error, :fenced}`. Granting a fresh epoch could let a delayed
  worker fence its replacement.

  ## Store metadata

  A store can update private metadata, such as an index of runs to resume,
  atomically with an append, claim, or edit. Exclude that metadata from
  `c:load/3` results. Updating it alone must leave the journal head unchanged.

  ## Program selection generation

  The *program selection generation* counts every `start`, `edit`, and
  `continued` record before the first `returned` record. Each can change
  the input or version a worker must use. Other records, including
  `next_version`, leave the generation unchanged.

  Every store must check this count in `claim/3` so a worker can't take
  over with an outdated input or version. Compute the count with
  `selection_generation/1` or update it atomically with each write.

  ## Edits

  A store supports edits (`Sturdy.commit_edit/1`) when it implements the
  optional `commit_edit/4` callback.
  """

  alias Sturdy.Callback
  alias Sturdy.Journal
  alias Sturdy.Journal.Record

  @type t :: {module(), term()}
  @type journal_record :: %{required(String.t()) => Sturdy.Runtime.json_value()}
  @type epoch :: term()

  @doc """
  The run's records after `cursor`, oldest first, and the cursor to read
  from next. A `nil` cursor reads from the first record. Return `nil` only
  for an empty read from the beginning. A nonempty read must advance the
  cursor. The store can use a record count or a position in a stream.

  If your store supports edits, repeated reads from the beginning must
  return the same cursor while the journal head is unchanged.
  """
  @callback load(config :: term(), run_id :: term(), cursor :: term() | nil) ::
              {:ok, [journal_record()], cursor :: term()} | {:error, term()}

  @doc """
  Appends `records`, in order, after everything already stored. Sturdy
  writes `edit` records with `commit_edit/4` instead.

    * **With an epoch** (a worker): serialize the epoch check and the write
      with claims and edit commits. Fail if a claim or edit has fenced the
      epoch. On success, return the epoch to append with next. A store may
      advance the epoch to count its writes. Worker epochs are never `nil`.
    * **With `nil`** (an outside writer): append independently of the
      current claim and return `{:ok, nil}`.
    * **Visibility:** after success, a load from an earlier cursor must see
      the entire append. An interrupted append can leave a prefix of complete
      records. A reader must never see a partial record or advance its cursor
      past it.
    * **Errors:** return `{:error, :fenced}` when the epoch is no longer
      current, or `{:error, reason}` for a storage failure. A failure can
      leave the commit status unknown. The worker then stops, and a later
      worker reloads the journal before replaying. Outside writers should use
      an idempotent operation or check the journal before retrying a write
      whose commit status is unknown.
  """
  @callback append(config :: term(), run_id :: term(), [journal_record()], epoch() | nil) ::
              {:ok, epoch() | nil} | {:error, term()}

  @doc """
  Grants the worker a non-nil epoch. Compare `generation` with the run's
  [program selection generation](#module-program-selection-generation)
  and grant the epoch in one operation serialized with appends, edits,
  and other claims. On a mismatch, return `{:error, :stale_selection}`
  and leave the current epoch intact. For a restored journal, initialize
  the generation from its records before accepting claims.

  A fresh claim advances the epoch and fences earlier workers. If the host
  uses [reserved epochs](#module-reserved-epochs), return the worker's
  reservation without advancing the epoch again.

  Return `{:error, :claimed_elsewhere}` or `{:error, :fenced}` if another
  worker won the claim. Other errors are reported as claim failures.
  """
  @callback claim(config :: term(), run_id :: term(), generation :: non_neg_integer()) ::
              {:ok, epoch()} | {:error, term()}

  @doc """
  Optional. Saves the calls blocking the run so the worker can stop.

  In one atomic operation, check that `epoch` is current and `cursor` still
  points to the journal head, save the blocking calls, and release the claim.
  Return `:ok` to have the worker report `:parked` and exit. Reject subsequent
  appends with that epoch.

  If the worker lost its claim, return `{:error, :fenced}`. If only the head
  changed, return `{:error, :stale_cursor}` and leave the claim intact.
  The worker reads the new records and retries if it's still waiting.

  The host must wake a parked run on outside appends. If any blocking
  calls have a deadline, also schedule a wake-up for the earliest one.
  Use `Sturdy.Call.deadline/1` to read each deadline. The host must be able
  to recover these wake-ups even if it crashes before receiving `:parked`.
  """
  @callback park(
              config :: term(),
              run_id :: term(),
              epoch :: epoch(),
              cursor :: term(),
              calls :: [Sturdy.Call.t()]
            ) :: :ok | {:error, term()}
  @optional_callbacks commit_edit: 4, park: 5

  @doc """
  Builds a result record for an external call without writing it to the
  journal. Use this to save the outcome and update application data in
  one transaction.

  Pass the recorded call's segment and key and either `{:ok, value}` or
  `{:error, reason}` with a [journal payload](Sturdy.Program.html#module-journal-payloads).
  Optionally supply `deps:` with a list of [dependency IDs](Sturdy.Handler.html#module-dependency-ids).
  Sturdy includes them in the keys of later calls in the same branch.

  Invalid arguments return `{:error, :invalid_completion}`. This function
  doesn't check whether the call exists or notify a worker.

  Append the record in the same order and with the same visibility as
  an outside append. For ordinary completions, use `Sturdy.complete/3`.
  """
  @spec completion(pos_integer(), String.t(), term(), keyword()) ::
          {:ok, journal_record()} | {:error, :invalid_completion}
  def completion(segment, key, outcome, opts \\ [])

  def completion(segment, key, outcome, opts)
      when is_integer(segment) and segment > 0 and is_binary(key) do
    if String.valid?(key) and Keyword.keyword?(opts) do
      {:ok, Record.completion(%{segment: segment, key: key}, outcome, opts)}
    else
      {:error, :invalid_completion}
    end
  rescue
    ArgumentError -> {:error, :invalid_completion}
  end

  def completion(_, _, _, _), do: {:error, :invalid_completion}

  @doc """
  Optional. Appends the `edit` record if the journal head equals `cursor`,
  a cursor returned by `c:load/3`. Compare the cursor, append the record,
  fence all earlier epochs, and advance the
  [program selection generation](#module-program-selection-generation) in one operation
  serialized with every write and claim. On a mismatch, return
  `{:error, :stale_cursor}` and leave the journal and claim intact.
  Storage errors can leave the commit status unknown, as with `c:append/4`.
  """
  @callback commit_edit(config :: term(), run_id :: term(), cursor :: term(), journal_record()) ::
              :ok | {:error, term()}

  @doc """
  Computes the [program selection generation](#module-program-selection-generation).
  Pass the run's records in store order.
  """
  @spec selection_generation([journal_record()]) :: non_neg_integer()
  def selection_generation(records) do
    {generation, _returned?} = advance_selection({0, false}, records)
    generation
  end

  @doc false
  def advance_selection({_generation, true} = selection, _records), do: selection

  def advance_selection(selection, records) do
    Enum.reduce_while(records, selection, fn record, {generation, false} = current ->
      cond do
        record["type"] == "returned" -> {:halt, {generation, true}}
        Record.selects?(record) -> {:cont, {generation + 1, false}}
        true -> {:cont, current}
      end
    end)
  end

  @doc false
  @spec commit_edit(t(), term(), term(), String.t()) :: :ok | {:error, term()}
  def commit_edit({module, config} = store, run, cursor, program_version) do
    Record.check_program_version!(program_version)

    with :ok <- supports_edits(module),
         :ok <- editable_snapshot(store, run, cursor, program_version) do
      record = Record.edit(program_version)

      Callback.checked(
        fn -> module.commit_edit(config, run, cursor, record) end,
        &edit_result/1
      )
    end
  end

  defp edit_result(:ok), do: :ok
  defp edit_result({:error, :stale_cursor}), do: {:error, :stale_preview}
  defp edit_result({:error, _reason} = error), do: error
  defp edit_result(_result), do: {:error, :invalid_edit_result}

  defp supports_edits(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :commit_edit, 4),
      do: :ok,
      else: {:error, :unsupported}
  end

  defp editable_snapshot(store, run, cursor, program_version) do
    case load(store, run, nil) do
      {:ok, records, ^cursor} -> editable(records, program_version)
      {:ok, _records, _cursor} -> {:error, :stale_preview}
      {:error, reason} -> {:error, reason}
    end
  end

  defp editable(records, program_version) do
    case Journal.fold(Journal.new(), records) do
      {:ok, %{ended: {:returned, _value}}} -> {:error, :already_returned}
      {:ok, %{program_version: ^program_version}} -> {:error, :same_program_version}
      {:ok, _journal} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc false
  @spec load(t(), term(), term() | nil) :: {:ok, [journal_record()], term()} | {:error, term()}
  def load({module, config}, run_id, cursor) do
    Callback.checked(fn -> module.load(config, run_id, cursor) end, &load_result(&1, cursor))
  end

  defp load_result({:ok, [], nil} = result, nil), do: result
  defp load_result({:ok, _records, nil}, _cursor), do: {:error, :invalid_load_result}
  defp load_result({:ok, [_ | _], cursor}, cursor), do: {:error, :invalid_load_result}

  defp load_result({:ok, records, _next} = result, _cursor) do
    if entries?(records), do: result, else: {:error, :invalid_load_result}
  end

  defp load_result({:error, _reason} = error, _cursor), do: error
  defp load_result(_result, _cursor), do: {:error, :invalid_load_result}

  defp entries?([]), do: true
  defp entries?([record | rest]) when is_map(record), do: entries?(rest)
  defp entries?(_records), do: false

  @doc false
  @spec append(t(), term(), [journal_record()], epoch() | nil) ::
          {:ok, epoch() | nil} | {:error, term()}
  def append({module, config}, run, records, epoch) do
    if Enum.any?(records, &match?(%{"type" => "edit"}, &1)) do
      {:error, :edit_requires_commit}
    else
      Callback.checked(
        fn -> module.append(config, run, records, epoch) end,
        &append_result(&1, epoch)
      )
    end
  end

  defp append_result({:ok, nil}, nil), do: {:ok, nil}

  defp append_result({:ok, next}, epoch) when not is_nil(epoch) and not is_nil(next),
    do: {:ok, next}

  defp append_result({:error, _reason} = error, _epoch), do: error
  defp append_result(_result, _epoch), do: {:error, :invalid_append_result}

  @doc false
  @spec claim(t(), term(), non_neg_integer()) ::
          {:ok, epoch()} | {:error, term()}
  def claim({module, config}, run, generation) do
    Callback.checked(fn -> module.claim(config, run, generation) end, &claim_result/1)
  end

  defp claim_result({:ok, nil}), do: {:error, :invalid_epoch}
  defp claim_result({:ok, _epoch} = ok), do: ok
  defp claim_result({:error, _reason} = error), do: error
  defp claim_result(_result), do: {:error, :invalid_claim_result}
end
