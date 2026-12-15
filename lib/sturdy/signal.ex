defmodule Sturdy.Signal do
  @moduledoc """
  A signal that no wait has consumed. `Sturdy.Journal.signals/1` lists
  these signals in journal order.

    * `index`: the position of the `signal` record in the run's journal,
      counting from 0 across all segments.
    * `segment`: the segment that was current when the signal was
      recorded. Buffered signals carry over into the next segment, so it
      can be earlier than the journal's.
    * `topic`: the topic passed to `Sturdy.signal/5`.
    * `value`: the signal value normalized as a journal payload.
    * `id`: the `id:` passed to `Sturdy.signal/5`, or `nil`.
  """

  @type t :: %__MODULE__{
          index: non_neg_integer(),
          segment: pos_integer(),
          topic: String.t(),
          value: Sturdy.Runtime.json_value(),
          id: String.t() | nil
        }

  @enforce_keys [:index, :segment, :topic, :value]
  defstruct [:index, :segment, :topic, :value, :id]
end
