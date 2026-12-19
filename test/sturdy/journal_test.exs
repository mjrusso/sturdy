defmodule Sturdy.JournalTest do
  use ExUnit.Case, async: true

  alias Sturdy.Journal
  alias Sturdy.JournalRecords, as: Records

  defp wait(key, topic \\ "approval"),
    do: Records.call(key, "sturdy.next_signal", %{"topic" => topic})

  defp signal(value, topic \\ "approval"),
    do: %{"type" => "signal", "topic" => topic, "value" => value}

  defp timeout(key), do: %{"type" => "timeout", "segment" => 1, "key" => key}

  defp fold!(journal, records) do
    {:ok, journal} = Journal.fold(journal, records)
    journal
  end

  defp outcomes(records, keys) do
    journal = fold!(Journal.new(), records)
    for key <- keys, do: journal |> Journal.outcome(key) |> then(&(&1 && elem(&1, 0)))
  end

  test "the first return fixes the outcome and untaken signals across incremental reads" do
    journal =
      fold!(Journal.new(), [
        signal("before"),
        %{"type" => "returned", "value" => "first"}
      ])

    journal =
      fold!(journal, [
        wait("later-wait"),
        signal("after"),
        %{"type" => "returned", "value" => "second"}
      ])

    assert journal.ended == {:returned, "first"}

    assert Journal.signals(journal) == [
             %Sturdy.Signal{index: 0, segment: 1, topic: "approval", value: "before", id: nil}
           ]

    assert journal.count == 5
  end

  test "the first start record sets the input, and the version if none was set" do
    start = &%{"type" => "start", "format" => 1, "program_version" => &1, "input" => &2}

    journal = fold!(Journal.new(), [start.("v1", %{"n" => 1}), start.("v2", %{"n" => 2})])
    assert {journal.program_version, journal.input} == {"v1", %{"n" => 1}}

    journal = fold!(Journal.new(), [%{"type" => "edit", "program_version" => "v0"}])
    assert journal.input == :unrecorded

    journal = fold!(journal, [start.("v1", %{"n" => 1})])
    assert {journal.program_version, journal.input} == {"v0", %{"n" => 1}}
  end

  test "a missing or unsupported start format stops replay" do
    start = %{"type" => "start", "program_version" => "v1", "input" => nil}

    assert {:error, {:journal, "start record has no format"}} =
             Journal.fold(Journal.new(), [start])

    assert {:error, {:journal, "unsupported journal format 2"}} =
             Journal.fold(Journal.new(), [Map.put(start, "format", 2)])
  end

  test "malformed selections are errors even when the request is stale" do
    record = Journal.Record.next_version(1, 1, "v2", "id", nil)

    for invalid <- [
          Map.delete(record, "replaces"),
          %{record | "replaces" => 1},
          %{record | "generation" => 1.0},
          %{record | "generation" => -1},
          %{record | "id" => ""}
        ] do
      assert {:error, {:journal, "invalid next_version record"}} =
               Journal.fold(Journal.new(), [invalid])
    end
  end

  test "the fold counts the program selection generation by the store's rule" do
    continued = %{"type" => "continued", "segment" => 2, "state" => nil}
    edit = %{"type" => "edit", "program_version" => "v2"}

    records = [
      %{"type" => "start", "format" => 1, "program_version" => "v1", "input" => nil},
      edit,
      continued,
      continued,
      signal("ignored"),
      %{"type" => "returned", "value" => nil},
      edit,
      continued
    ]

    for count <- 0..length(records) do
      prefix = Enum.take(records, count)

      assert fold!(Journal.new(), prefix).selection_generation ==
               Sturdy.Store.selection_generation(prefix)
    end

    assert Sturdy.Store.selection_generation(records) == 4
  end

  test "a segment boundary keeps signals and ignores records for other segments" do
    continued = &%{"type" => "continued", "segment" => &1, "state" => &2}
    in_segment = &Map.put(&1, "segment", &2)

    journal =
      fold!(Journal.new(), [
        wait("first"),
        signal("taken"),
        signal("buffered", "other"),
        %{"type" => "signal", "topic" => "approval", "value" => "once", "id" => "s"},
        continued.(2, %{"round" => 2}),
        continued.(2, %{"round" => "duplicate"}),
        in_segment.(Sturdy.Journal.Record.result(1, "late", {:ok, "late"}, []), 1),
        %{"type" => "signal", "topic" => "approval", "value" => "once", "id" => "s"},
        in_segment.(wait("late"), 2),
        in_segment.(wait("other"), 2) |> put_in(["args", "topic"], "other")
      ])

    assert {journal.segment, journal.input} == {2, %{"round" => 2}}
    assert Journal.call(journal, "first") == nil
    assert Journal.outcome(journal, "late") == {{:ok, "once"}, []}
    assert Journal.outcome(journal, "other") == {{:ok, "buffered"}, []}

    assert {:error, {:journal, "result record has invalid segment"}} =
             Journal.fold(journal, [
               in_segment.(Sturdy.Journal.Record.result(1, "x", {:ok, 1}, []), 0)
             ])

    for record <- [
          in_segment.(Sturdy.Journal.Record.result(1, "x", {:ok, 1}, []), 2.0),
          %{"type" => "continued", "segment" => 3.0, "state" => nil}
        ] do
      assert {:error, {:journal, message}} = Journal.fold(journal, [record])
      assert message =~ "record has invalid segment"
    end
  end

  test "a buffered signal keeps the segment it was sent in" do
    journal =
      fold!(Journal.new(), [
        signal("carried"),
        %{"type" => "continued", "segment" => 2, "state" => nil},
        signal("new")
      ])

    assert [%{value: "carried", segment: 1}, %{value: "new", segment: 2}] =
             Journal.signals(journal)
  end

  test "calls read from the journal carry their outcomes, apart from incoming dependency IDs" do
    journal =
      fold!(Journal.new(), [
        Records.call("done", "prompt", %{}, %{"deps" => ["earlier"]}),
        Records.call("open", "prompt", %{}, %{"position" => 1}),
        Sturdy.Journal.Record.result(1, "done", {:ok, "reply"}, ["turn"])
      ])

    assert [done, open] = Journal.calls(journal)
    assert {done.outcome, done.outcome_deps, done.deps} == {{:ok, "reply"}, ["turn"], ["earlier"]}
    assert {open.outcome, open.outcome_deps} == {nil, []}
    assert Journal.call(journal, "done") == done
    assert Journal.pending(journal) == [open]
  end

  test "buffered signals carry over into the next segment until a wait takes one" do
    records = [
      Map.put(signal("kept"), "id", "first"),
      signal("taken", "other"),
      signal("later"),
      %{"type" => "continued", "segment" => 2, "state" => nil},
      Map.put(wait("w", "other"), "segment", 2)
    ]

    journal = fold!(Journal.new(), records)
    assert {journal.segment, Journal.outcome(journal, "w")} == {2, {{:ok, "taken"}, []}}

    assert Journal.signals(journal) == [
             %Sturdy.Signal{index: 0, segment: 1, topic: "approval", value: "kept", id: "first"},
             %Sturdy.Signal{index: 2, segment: 1, topic: "approval", value: "later", id: nil}
           ]
  end

  test "a segment's version indexes point to the records that selected its versions" do
    {:ok, memory} = Sturdy.Store.Memory.start_link()
    store = {Sturdy.Store.Memory, memory}
    edit = &%{"type" => "edit", "program_version" => &1}

    records = [
      %{"type" => "start", "format" => 1, "program_version" => "v1", "input" => nil},
      Records.call("a", "prompt", %{}),
      edit.("v2"),
      Sturdy.Journal.Record.result(1, "a", {:ok, 1}, []),
      edit.("v3"),
      %{"type" => "continued", "segment" => 2, "state" => nil},
      Map.put(Records.call("a", "prompt", %{}), "segment", 2)
    ]

    records
    |> Enum.with_index()
    |> Enum.each(fn
      {%{"type" => "edit"} = record, cursor} ->
        :ok = Sturdy.Store.commit_edit(store, "run", cursor, record["program_version"])

      {record, _cursor} ->
        {:ok, nil} = Sturdy.Store.append(store, "run", [record], nil)
    end)

    assert {:ok, [first, second]} = Sturdy.journals(store, "run")
    assert Journal.next_version(first) == "v3"
    assert first.versions == [{"v1", 0}, {"v2", 2}, {"v3", 4}]
    assert second.versions == [{"v3", 5}]
  end

  describe "a call's indexes" do
    defp indexes(records, key) do
      call = Journal.call(fold!(Journal.new(), records), key)
      {call.index, call.outcome_index}
    end

    test "point to its call record and to the result or timeout that ended it" do
      result = Sturdy.Journal.Record.result(1, "a", {:ok, 1}, [])
      timed = Records.call("t", "prompt", %{}, %{"timeout" => 10, "position" => 1})

      assert indexes([Records.call("a", "prompt", %{}), signal("x"), result], "a") == {0, 2}
      assert indexes([timed, signal("x"), timeout("t")], "t") == {0, 2}
      assert indexes([result, signal("x"), Records.call("a", "prompt", %{})], "a") == {2, 0}
    end

    test "point to the signal a wait took, whenever it was sent" do
      edit = %{"type" => "edit", "program_version" => "v2"}
      resumed = Sturdy.Journal.Record.wait_resumed(1, "w")

      assert indexes([wait("w"), signal("yes")], "w") == {0, 1}
      assert indexes([signal("yes"), signal("no", "other"), wait("w")], "w") == {2, 0}
      assert indexes([wait("w"), edit, signal("yes"), resumed], "w") == {0, 2}
    end

    test "leave the outcome index unset for a pending call" do
      journal = fold!(Journal.new(), [signal("x", "other"), wait("w")])
      assert [%{index: 1, outcome: nil, outcome_index: nil}] = Journal.pending(journal)
      assert [%{index: 1, outcome_index: nil}] = Journal.calls(journal)
    end
  end

  test "projected calls apply wait and reservation effects without entering stored calls" do
    stored = Records.call("stored", "prompt", %{})
    journal = fold!(Journal.new(), [stored, signal("approved")])
    branch = [[0, 0]]

    fields =
      wait("projected")
      |> Map.merge(%{"branch" => branch, "exclusive" => "approval"})
      |> Map.drop(["type", "at"])

    projected = Journal.project_call(journal, fields)
    assert [%{key: "stored", index: 0}] = Journal.calls(projected)
    assert Journal.outcome(projected, "projected") == {{:ok, "approved"}, []}
    assert Journal.signals(projected) == []
    assert Journal.owner(projected, "approval", [[0, 1]]) == branch
  end

  test "an internal queue error propagates out of journal validation" do
    journal = %{Journal.new() | signals: %{"approval" => :invalid_queue}}

    assert_raise ArgumentError, fn ->
      Journal.fold(journal, [wait("w")])
    end
  end

  describe "a wait" do
    test "takes a signal sent before it began" do
      assert outcomes([signal("yes"), wait("w")], ["w"]) == [{:ok, "yes"}]
    end

    test "takes a signal appended before its timeout record, and not one after it" do
      assert outcomes([wait("w"), signal("yes"), timeout("w")], ["w"]) == [{:ok, "yes"}]
      assert outcomes([wait("w"), timeout("w"), signal("yes")], ["w"]) == [:timeout]
    end

    test "a timeout removes only its wait and releases the last wait's queue" do
      journal = fold!(Journal.new(), [wait("a"), wait("b"), timeout("a")])
      assert Journal.outcome(fold!(journal, [signal("yes")]), "b") == {{:ok, "yes"}, []}
      assert fold!(journal, [timeout("b")]).queued == %{}
    end

    test "leaves a signal that came after its timeout for the next wait" do
      records = [wait("w1"), timeout("w1"), signal("yes"), wait("w2")]
      assert outcomes(records, ["w1", "w2"]) == [:timeout, {:ok, "yes"}]
    end

    test "leaves a signal sent after a direct answer for the next wait" do
      answer = %{
        "type" => "result",
        "segment" => 1,
        "key" => "w1",
        "ok" => "answered",
        "deps" => []
      }

      records = [wait("w1"), answer, signal("next"), wait("w2")]

      assert outcomes(records, ["w1", "w2"]) == [{:ok, "answered"}, {:ok, "next"}]
    end

    test "gets signals in the order the waits' call records were written" do
      records = [wait("w1"), wait("w2"), signal("first"), signal("second")]
      assert outcomes(records, ["w1", "w2"]) == [{:ok, "first"}, {:ok, "second"}]
    end

    test "takes only signals on its own topic" do
      records = [wait("w"), signal("other", "elsewhere"), signal("mine")]
      assert outcomes(records, ["w"]) == [{:ok, "mine"}]
    end

    test "a delivered signal ID stays claimed across edits and incremental reads" do
      first = Map.put(signal("first"), "id", "request")
      journal = fold!(Journal.new(), [wait("first"), first])

      journal =
        fold!(journal, [
          %{"type" => "edit", "program_version" => "v2"},
          wait("second"),
          first,
          %{first | "topic" => "elsewhere", "value" => "changed"},
          %{"type" => "signal", "id" => "request"},
          signal("next"),
          signal("next"),
          wait("third")
        ])

      assert Journal.outcome(journal, "first") == {{:ok, "first"}, []}
      assert Journal.outcome(journal, "second") == {{:ok, "next"}, []}
      assert Journal.outcome(journal, "third") == {{:ok, "next"}, []}
      assert Journal.signals(journal) == []
    end
  end

  describe "an edit" do
    test "suspends a queued wait: it takes no signal, and its timeout doesn't end it" do
      records = [
        wait("w"),
        %{"type" => "edit", "program_version" => "v2"},
        signal("yes"),
        timeout("w")
      ]

      assert outcomes(records, ["w"]) == [nil]
    end

    test "resumed, the wait takes the oldest untaken signal, or times out as usual" do
      resumed = %{"type" => "wait_resumed", "segment" => 1, "key" => "w"}

      assert outcomes(
               [
                 wait("w"),
                 %{"type" => "edit", "program_version" => "v2"},
                 signal("yes"),
                 resumed
               ],
               ["w"]
             ) == [
               {:ok, "yes"}
             ]

      assert outcomes(
               [wait("w"), %{"type" => "edit", "program_version" => "v2"}, resumed, timeout("w")],
               ["w"]
             ) == [
               :timeout
             ]
    end

    test "keeps a signal the stream assigned before it" do
      assert outcomes(
               [wait("w"), signal("yes"), %{"type" => "edit", "program_version" => "v2"}],
               ["w"]
             ) == [{:ok, "yes"}]
    end

    test "marks a wait suspended until it's resumed or a result resolves it" do
      suspended = [wait("w"), %{"type" => "edit", "program_version" => "v2"}]
      journal = fold!(Journal.new(), suspended)
      assert [%{key: "w", suspended?: true}] = Journal.pending(journal)

      resumed = fold!(journal, [Sturdy.Journal.Record.wait_resumed(1, "w")])
      assert [%{key: "w", suspended?: false}] = Journal.pending(resumed)

      answered =
        fold!(journal, [Sturdy.Journal.Record.result(1, "w", {:ok, "direct"}, [])])

      assert %{suspended?: false, outcome: {:ok, "direct"}, outcome_index: 2} =
               Journal.call(answered, "w")
    end

    test "a resume recorded after a direct answer leaves the next signal available" do
      answer = %{
        "type" => "result",
        "segment" => 1,
        "key" => "w1",
        "ok" => "answered",
        "deps" => []
      }

      resumed = %{"type" => "wait_resumed", "segment" => 1, "key" => "w1"}

      records = [
        wait("w1"),
        %{"type" => "edit", "program_version" => "v2"},
        answer,
        resumed,
        signal("next"),
        wait("w2")
      ]

      assert outcomes(records, ["w1", "w2"]) == [{:ok, "answered"}, {:ok, "next"}]
    end
  end

  test "incomplete records fail current-format validation" do
    call = Records.call("c", "prompt", %{})

    for field <- ~w(name args branch position deps at timeout exclusive) do
      assert {:error, {:journal, message}} =
               Journal.fold(Journal.new(), [Map.delete(call, field)])

      assert message == ~s(call record for call "c" has invalid #{field})
    end

    records = [
      %{"type" => "result", "segment" => 1, "key" => "c", "ok" => "done"},
      %{"type" => "returned"},
      %{"type" => "edit"}
    ]

    for record <- records do
      assert {:error, {:journal, _message}} = Journal.fold(Journal.new(), [record])
    end
  end

  test "a call's first result or timeout is its outcome" do
    call = Records.call("c", "prompt", %{})

    result = %{
      "type" => "result",
      "segment" => 1,
      "key" => "c",
      "ok" => "answer",
      "deps" => ["t1"]
    }

    assert fold!(Journal.new(), [call, result, timeout("c")]) |> Journal.outcome("c") ==
             {{:ok, "answer"}, ["t1"]}

    assert fold!(Journal.new(), [call, timeout("c"), result]) |> Journal.outcome("c") ==
             {:timeout, []}
  end

  test "incremental folding reports newly decided keys once in journal order" do
    first = wait("first")
    second = wait("second")
    journal = fold!(Journal.new(), [first, second])

    assert {:ok, journal, ["first", "second"]} =
             Journal.fold_decisions(journal, [
               signal("one"),
               timeout("first"),
               timeout("second"),
               signal("still buffered")
             ])

    assert {:ok, _, ["third"]} = Journal.fold_decisions(journal, [wait("third")])
  end

  test "records that cannot take effect do not invalidate an earlier decision" do
    call = Records.call("c", "prompt", %{})

    result = %{
      "type" => "result",
      "segment" => 1,
      "key" => "c",
      "ok" => "first",
      "deps" => ["turn"]
    }

    prior = fold!(Journal.new(), [call, result])

    assert {:ok, journal} =
             Journal.fold(prior, [
               Map.put(call, "timeout", 5),
               %{result | "deps" => [42]},
               %{"type" => "data", "segment" => 1, "key" => "missing", "data" => []},
               %{"type" => "returned", "value" => "finished"}
             ])

    assert journal.count == 6
    assert journal.ended == {:returned, "finished"}
    assert Journal.outcome(journal, "c") == {{:ok, "first"}, ["turn"]}
    assert Journal.call(journal, "c") == Journal.call(prior, "c")
  end

  test "a data field keeps the first value recorded for it" do
    call = Records.call("c", "prompt", %{}, %{"data" => %{"key" => "from prepare"}})
    data = &%{"type" => "data", "segment" => 1, "key" => "c", "data" => &1}

    journal =
      fold!(Journal.new("run", :store), [
        call,
        data.(%{"job" => "job-1", "key" => "replaced"}),
        data.(%{"job" => "job-0", "status" => "sent"})
      ])

    assert %Sturdy.Call{data: saved, store: :store, run_id: "run"} = Journal.call(journal, "c")
    assert saved == %{"key" => "from prepare", "job" => "job-1", "status" => "sent"}
  end

  describe "owner/3" do
    defp holding(branches) do
      records =
        for {branch, n} <- Enum.with_index(branches),
            do:
              Records.call("k#{n}", "prompt", %{}, %{"branch" => branch, "exclusive" => "agent:a"})

      fold!(Journal.new(), records)
    end

    test "a sibling of the branch that recorded first may not use the resource" do
      journal = holding([[[0, 1]], [[0, 0]]])
      assert Journal.owner(journal, "agent:a", [[0, 0]]) == [[0, 1]]
      assert Journal.owner(journal, "agent:a", [[0, 1]]) == nil
    end

    test "the parent, and a later parallel_map's branches, may use it" do
      journal = holding([[[0, 1]]])
      assert Journal.owner(journal, "agent:a", []) == nil
      assert Journal.owner(journal, "agent:a", [[1, 0]]) == nil
    end

    test "a branch nested in a sibling's subtree conflicts at the level they split" do
      journal = holding([[[0, 0], [0, 1]]])
      assert Journal.owner(journal, "agent:a", [[0, 0], [0, 0]]) == [[0, 0], [0, 1]]
      assert Journal.owner(journal, "agent:a", [[0, 1]]) == [[0, 0], [0, 1]]
      assert Journal.owner(journal, "agent:a", [[0, 0], [0, 1], [0, 0]]) == nil
    end
  end
end
