defmodule Sturdy.Preview.Segment do
  @moduledoc """
  The preview of one segment, in a `Sturdy.Preview` or from
  `Sturdy.preview_segment/3`.

  `recorded` is a read-only copy of the segment's `Sturdy.Journal`. The preview's
  `outcome` is `{:returned, value}`, `{:continued, state}`, `{:raised, message}`,
  `{:crashed, reason}`, or `{:waiting, calls}`. The waiting outcome lists
  the calls that blocked the preview, in branch and position order.

  The preview suspends queued waits as an edit would. A new or resumed
  wait can consume a buffered signal in the private copy of the journal.
  Any call without an outcome stops its branch.
  A new `Sturdy.Program.now/0` call stops its branch and appears in `new_calls`.
  A `now/0` call that an earlier attempt recorded without a result reuses
  the call record's `at` time and lets the branch continue.

  The preview uses the journal snapshot and does not simulate deadline expiry.
  An overdue external call can appear in `pending`. On resume, a timeout
  or another outcome can let the worker reach calls beyond this report.

  The report groups `Sturdy.Call` structs into four lists.

    * `reused`: calls that used a recorded outcome or a clock read's
      recorded timestamp.
    * `new_calls`: calls the preview reached that had neither an outcome
      nor a `call` record.
    * `pending`: recorded calls that lacked an outcome when the preview
      reached them, such as recorded external calls or suspended waits.
    * `not_reached`: stored calls the preview did not reach.

  Each call includes its outcome if the preview knows it. A new or suspended
  wait that takes a buffered signal shows the signal's value in `outcome`
  and stays in `new_calls` or `pending`, respectively. The journal doesn't
  show whether a pending call's external work is still active.

  Each list is ordered by branch and position. Recorded calls retain
  their original metadata. Calls without a `call` record use the current
  request, with `at: nil` and empty `data`.

  ## Ending

  `ending` compares `outcome` with how the recorded segment ended:

    * `:current`: the segment hasn't ended.
    * `:same`: the new code continues with the recorded state, or returns
      the recorded value.
    * `{:different_state, state}`: it continues with a different state or
      continues where the original program returned.
    * `{:returned, value}`: it returns where the run continued.
    * `{:different_value, value}`: it returns another value where the run
      returned.
    * `{:raised, message}`: the replacement raised during the preview.
    * `:not_reached`: it stopped at a call with no recorded outcome,
      usually a changed request, so its ending is unknown.
    * `{:crashed, reason}`: the runtime failed, for example by running
      out of memory, so its ending is unknown.

  ## Steps

  `steps` maps each branch the preview ran to the steps it took there, in
  order:

    * `{:call, key}` for each call the branch made, including waits,
      sleeps, and clock reads. The key names a call in `reused`,
      `new_calls`, or `pending`. A call refused because a sibling branch
      uses its exclusive resource isn't a step.
    * `{:parallel_map, parallel, count}` for each
      `Sturdy.Program.parallel_map/2` call, where `count` is the number of
      items. Item `i` runs in branch `branch ++ [[parallel, i]]`, which
      appears in `steps` even if it made no calls. A `parallel_map` over
      an empty list makes no request, so it isn't a step and doesn't take
      a `parallel` number.

  After an edit, recorded calls keep their original `position` and
  `index` (see `Sturdy.Call`). The preview's `steps` follow the new code
  up to the point where each branch stopped.

  To reconstruct a segment's call order, pass its selected version to
  `Sturdy.preview_segment/3` and read `steps`. Cache the report until the
  journal changes.
  """

  alias Sturdy.Call
  alias Sturdy.Runtime

  @type ending ::
          :current
          | :same
          | {:different_state, Runtime.json_value()}
          | {:returned, Runtime.json_value()}
          | {:different_value, Runtime.json_value()}
          | {:raised, String.t()}
          | :not_reached
          | {:crashed, term()}

  @type step ::
          {:call, key :: String.t()}
          | {:parallel_map, parallel :: non_neg_integer(), count :: pos_integer()}

  @type t :: %__MODULE__{
          recorded: Sturdy.Journal.t(),
          outcome:
            Runtime.program_outcome()
            | {:continued, Runtime.json_value()}
            | {:waiting, [Call.t()]},
          ending: ending(),
          reused: [Call.t()],
          new_calls: [Call.t()],
          pending: [Call.t()],
          not_reached: [Call.t()],
          steps: %{Sturdy.Key.branch() => [step()]}
        }

  @enforce_keys [:recorded, :outcome, :ending]
  defstruct [
    :recorded,
    :outcome,
    :ending,
    reused: [],
    new_calls: [],
    pending: [],
    not_reached: [],
    steps: %{}
  ]
end
