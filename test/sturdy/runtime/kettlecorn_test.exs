defmodule Sturdy.Runtime.KettlecornTest do
  # Compiles programs in a Kettlecorn guest and runs them in a VM, so it
  # needs the runtime: `mix kettlecorn.install`, then
  # `mix test --only kettlecorn`.
  use ExUnit.Case, async: true

  alias Sturdy.Store.Memory

  @moduletag :kettlecorn
  @moduletag timeout: 120_000

  @program """
  defmodule Program do
    import Sturdy.Program

    def run(%{"agents" => agents}) do
      parallel_map(agents, fn agent ->
        args = Map.put_new(%{}, "agent", agent)
        {:ok, reply} = call("prompt", args)
        String.upcase(reply)
      end)
    end

    def fail(_input), do: raise(ArgumentError, "no")
    def blocked(_input) do
      {:ok, value} = call("blocked", %{})
      value
    end

    def bits(parts), do: :erlang.list_to_bitstring(parts)
    def echo(input), do: input
    def tuple(_input), do: {:ok, "done"}

    def rounds(%{"round" => round, "last" => last} = input) do
      {:ok, reply} = call("prompt", %{"agent" => "reviewer"})
      replies = Map.get(input, "replies", []) ++ [reply]

      if round < last,
        do: continue_as_new(Map.merge(input, %{"round" => round + 1, "replies" => replies})),
        else: replies
    end
  end

  defmodule VolatileProgram do
    def stamp(_input), do: DateTime.utc_now()
    def pick(items), do: Enum.random(items)
    def shuffle(items), do: Enum.map([items], &Enum.shuffle/1)
    def sample(items), do: Enum.take_random(items, 1)
  end
  """

  setup_all do
    dir = Path.join(System.tmp_dir!(), "sturdy-kettlecorn-#{System.unique_integer([:positive])}")

    {:ok, %{dir: library}} =
      Kettlecorn.Source.compile(Sturdy.Runtime.Kettlecorn.guest_sources(),
        app: :sturdy_guest,
        out: Path.join(dir, "library")
      )

    {:ok, %{dir: app, calls: calls}} =
      Kettlecorn.Source.compile(
        %{"lib/program.ex" => @program},
        app: :program,
        out: Path.join(dir, "program"),
        deps: [library],
        calls: true
      )

    on_exit(fn -> File.rm_rf!(dir) end)
    %{app: app, calls: calls}
  end

  setup do
    {:ok, agent} = Memory.start_link()
    %{store: {Memory, agent}}
  end

  defp start(ctx, function, input) do
    Sturdy.Worker.start_link(
      program_version: "v1",
      run_id: "run",
      store: ctx.store,
      runtime: {Sturdy.Runtime.Kettlecorn, app: ctx.app},
      handler: {Sturdy.TestHandler, self()},
      owner: self(),
      entry: {Program, function},
      input: input
    )
  end

  test "a program in a VM makes its calls through the run, in parallel branches", ctx do
    {:ok, _run} = start(ctx, :run, %{"agents" => ["a", "b"]})

    for _branch <- 1..2 do
      assert_receive {:dispatched, call}, 30_000
      Sturdy.complete(call, {:ok, "reply " <> call.args["agent"]}, deps: [call.data["turn"]])
    end

    assert_receive {:sturdy, _, "run", {:returned, ["REPLY A", "REPLY B"]}}, 30_000
  end

  test "a program in a VM continues as new, and each segment's VM stops when it ends", ctx do
    {:ok, worker} = start(ctx, :rounds, %{"round" => 1, "last" => 3})

    for {round, next} <- [{1, 2}, {2, 3}, {3, nil}] do
      assert_receive {:dispatched, %{segment: ^round} = call}, 30_000
      vm = Process.monitor(:sys.get_state(worker).attempt.handle)
      Sturdy.complete(call, {:ok, "reply #{round}"})

      if next do
        assert_receive {:sturdy, _, "run", {:continued, ^next, %{"round" => ^next}}}, 30_000
        assert_receive {:DOWN, ^vm, :process, _pid, _reason}, 30_000
      end
    end

    assert_receive {:sturdy, _, "run", {:returned, ["reply 1", "reply 2", "reply 3"]}}, 30_000
  end

  @tag :tmp_dir
  test "a missing bundle is reported as a startup failure by runs and previews", ctx do
    missing = Path.join(ctx.tmp_dir, "missing")
    runtime = {Sturdy.Runtime.Kettlecorn, app: missing}

    assert {:error, {:start, reason}} =
             Sturdy.preview_edit(
               [
                 program_version: "v2",
                 store: ctx.store,
                 run_id: "preview",
                 runtime: runtime,
                 entry: {Program, :run},
                 input: nil
               ],
               timeout: 5_000
             )

    assert reason =~ missing

    {:ok, _run} = start(%{ctx | app: missing}, :run, nil)
    assert_receive {:sturdy, _, "run", {:failed, {:start, ^reason}}}, 5_000
  end

  test "an exception in the program ends the run as raised", ctx do
    {:ok, _run} = start(ctx, :fail, %{})
    assert_receive {:sturdy, _, "run", {:failed, {:raised, message}}}, 30_000
    assert message =~ "no"
  end

  test "stop and a normal owner exit end a blocked VM", ctx do
    name = {__MODULE__, make_ref()}

    Sturdy.RuntimeContract.check_cleanup(
      Sturdy.Runtime.Kettlecorn,
      [app: ctx.app, vm: [name: {:global, name}]],
      {Program, :blocked},
      fn _ref -> :global.whereis_name(name) end
    )
  end

  test "an evaluator exit reaches the worker and restarts the attempt", ctx do
    {:ok, worker} = start(ctx, :blocked, nil)
    assert_receive {:dispatched, call}, 30_000

    first = :sys.get_state(worker).attempt.handle
    {:monitors, monitors} = Process.info(first, :monitors)
    assert [{:process, evaluator}] = Enum.reject(monitors, &(&1 == {:process, worker}))
    Process.exit(evaluator, :kill)

    monitor = Process.monitor(first)
    assert_receive {:DOWN, ^monitor, :process, ^first, _reason}, 5_000

    Sturdy.complete(call, {:ok, "recovered"})
    assert_receive {:sturdy, _, "run", {:returned, "recovered"}}, 30_000
    refute_received {:dispatched, _other}
  end

  test "VM options cannot replace the bundle, lifetime owner or host handlers", ctx do
    for key <- [:app, :stop_with, :handler, :handlers] do
      runtime = {Sturdy.Runtime.Kettlecorn, app: ctx.app, vm: [{key, self()}]}

      assert {:error, {:start, "#{inspect(key)} is reserved by the Sturdy runtime"}} ==
               Sturdy.preview_edit(
                 program_version: "v2",
                 store: ctx.store,
                 run_id: "preview",
                 runtime: runtime,
                 entry: {Program, :echo},
                 input: %{}
               )
    end
  end

  test "the default check accepts the parallel-call guest", ctx do
    reports =
      Enum.map(ctx.calls, fn app ->
        %{app | modules: Enum.reject(app.modules, &(&1.module == "Elixir.VolatileProgram"))}
      end)

    assert :ok = Sturdy.Check.check(reports, "program")
  end

  test "the check refuses clock and random calls, including function captures", ctx do
    assert {:error, refusals} = Sturdy.Check.check(ctx.calls, "program", [Enum])

    assert Enum.sort(Enum.map(refusals, & &1.reason)) == [
             "calls DateTime.utc_now/0, which isn't on the allowlist",
             "calls Enum.random/1, which uses randomness",
             "calls Enum.shuffle/1, which uses randomness",
             "calls Enum.take_random/2, which uses randomness"
           ]
  end

  @tag :tmp_dir
  test "compile/2 builds a checked program that runs in the runtime", ctx do
    sources = %{
      "lib/greeting.ex" => """
      defmodule Greeting do
        def run([name | greetings]) do
          {:ok, reply} = Sturdy.Program.call("prompt", %{"agent" => name})
          if "hello" in greetings, do: "hello " <> reply, else: reply
        end
      end
      """
    }

    entry = {"Elixir.Greeting", :run}
    opts = [app: :greeting, out: ctx.tmp_dir, entry: entry]

    assert {:ok, bundle} = Sturdy.Runtime.Kettlecorn.compile(sources, opts)

    {:ok, _run} =
      Sturdy.Worker.start_link(
        program_version: "v1",
        run_id: "run",
        store: ctx.store,
        runtime: {Sturdy.Runtime.Kettlecorn, app: bundle},
        handler: {Sturdy.TestHandler, self()},
        entry: entry,
        input: ["a", "hello"]
      )

    assert_receive {:dispatched, call}, 30_000
    :ok = Sturdy.complete(call, {:ok, "A"})
    assert_receive {:sturdy, _, "run", {:returned, "hello A"}}, 30_000

    assert {:error, {:missing_entry, {"Elixir.Other", :run}}} =
             Sturdy.Runtime.Kettlecorn.compile(sources, Keyword.put(opts, :entry, {Other, :run}))

    assert {:error, {:check, [refusal]}} =
             Sturdy.Runtime.Kettlecorn.compile(
               %{"lib/greeting.ex" => "defmodule Greeting, do: def(run(_), do: self())"},
               opts
             )

    assert Sturdy.Check.format(refusal) =~ "self/0"

    assert {:error, {:compile, _diagnostics}} =
             Sturdy.Runtime.Kettlecorn.compile(%{"lib/greeting.ex" => "defmodule"}, opts)
  end

  @tag :tmp_dir
  test "compile/2 compiles against a prebuilt guest library", ctx do
    guest = Sturdy.Runtime.Kettlecorn.guest_sources()
    out = &Path.join(ctx.tmp_dir, &1)

    {:ok, library} = Sturdy.Runtime.Kettlecorn.compile_library(out: out.("build[1]/library"))
    assert String.starts_with?(library, out.("build[1]/library/"))

    {:ok, _merged} =
      Kettlecorn.Source.compile(
        Map.put(guest, "lib/recipe.ex", """
        defmodule Recipe do
          def greet(name) do
            {:ok, reply} = Sturdy.Program.call("prompt", %{"agent" => name})
            "hello " <> reply
          end
        end
        """),
        app: :recipe_guest,
        out: out.("nest/merged")
      )

    sources = %{
      "lib/greeting.ex" => "defmodule Greeting, do: def(run(name), do: Recipe.greet(name))"
    }

    entry = {"Elixir.Greeting", :run}
    opts = [app: :greeting, out: out.("program"), entry: entry, allow: [Recipe]]

    # `link/..` is `nest` only if the link is resolved before `..`.
    File.mkdir_p!(out.("nest/inner"))
    File.ln_s!("nest/inner", out.("link"))
    merged = out.("link/../merged")

    assert {:ok, bundle} =
             Sturdy.Runtime.Kettlecorn.compile(sources, Keyword.put(opts, :library, merged))

    {:ok, _run} =
      Sturdy.Worker.start_link(
        program_version: "v1",
        run_id: "run",
        store: ctx.store,
        runtime: {Sturdy.Runtime.Kettlecorn, app: bundle},
        handler: {Sturdy.TestHandler, self()},
        entry: entry,
        input: "a"
      )

    assert_receive {:dispatched, call}, 30_000
    :ok = Sturdy.complete(call, {:ok, "A"})
    assert_receive {:sturdy, _, "run", {:returned, "hello A"}}, 30_000

    stale_digest =
      String.replace(
        guest["lib/guest_library.ex"],
        ~r/"[0-9a-f]{64}"/,
        ~s("#{String.duplicate("0", 64)}")
      )

    {:ok, %{dir: forged}} =
      Kettlecorn.Source.compile(Map.put(guest, "lib/guest_library.ex", stale_digest),
        app: :sturdy_guest,
        out: out.("forged")
      )

    {:ok, %{dir: plain}} =
      Kettlecorn.Source.compile(%{"lib/plain.ex" => "defmodule Plain, do: nil"},
        app: :plain,
        out: out.("plain")
      )

    greeting = %{"lib/greeting.ex" => "defmodule Greeting, do: def(run(_), do: :ok)"}

    assert {:ok, _bundle} =
             Sturdy.Runtime.Kettlecorn.compile(greeting, Keyword.put(opts, :library, library))

    assert {:error, {:library, :mismatch}} =
             Sturdy.Runtime.Kettlecorn.compile(greeting, Keyword.put(opts, :library, forged))

    assert {:error, {:library, :missing}} =
             Sturdy.Runtime.Kettlecorn.compile(greeting, Keyword.put(opts, :library, plain))
  end

  @tag :tmp_dir
  test "compile/2 keeps earlier bundles after successful and rejected builds", ctx do
    module = "Elixir.SturdyEntryIsolation"
    entry = {module, :run}
    opts = [app: :greeting, out: ctx.tmp_dir, entry: entry]

    source = fn body ->
      %{"lib/greeting.ex" => "defmodule SturdyEntryIsolation do\n#{body}\nend"}
    end

    assert {:ok, first} =
             Sturdy.Runtime.Kettlecorn.compile(source.(~s|def run(_), do: "first"|), opts)

    assert_raise ArgumentError, fn -> String.to_existing_atom(module) end

    assert {:ok, second} =
             Sturdy.Runtime.Kettlecorn.compile(source.(~s|def run(_), do: "second"|), opts)

    assert [_, _] = retained = File.ls!(ctx.tmp_dir)
    refute first == second

    assert {:error, {:missing_entry, ^entry}} =
             Sturdy.Runtime.Kettlecorn.compile(source.(~s|def run(_, _), do: "third"|), opts)

    assert {:error, {:check, [_refusal]}} =
             Sturdy.Runtime.Kettlecorn.compile(source.("def run(_), do: self()"), opts)

    assert Enum.sort(File.ls!(ctx.tmp_dir)) == Enum.sort(retained)

    for {bundle, value} <- [{first, "first"}, {second, "second"}] do
      assert {:ok, _worker} =
               Sturdy.Worker.start_link(
                 run_id: value,
                 program_version: value,
                 store: ctx.store,
                 runtime: {Sturdy.Runtime.Kettlecorn, app: bundle},
                 entry: entry
               )

      assert_receive {:sturdy, _, ^value, {:returned, ^value}}, 30_000
    end
  end

  @tag :tmp_dir
  test "compile/2 compiles against extra bundles and owns its output options", ctx do
    {:ok, %{dir: helper}} =
      Kettlecorn.Source.compile(
        %{"lib/helper.ex" => "defmodule Helper, do: def(shout(text), do: text <> \"!\")"},
        app: :helper,
        out: Path.join(ctx.tmp_dir, "helper")
      )

    sources = %{"lib/loud.ex" => "defmodule Loud, do: def(run(text), do: Helper.shout(text))"}

    opts = [
      app: :loud,
      out: Path.join(ctx.tmp_dir, "build"),
      entry: {"Elixir.Loud", :run},
      allow: [Helper],
      compile: [deps: [helper]]
    ]

    assert {:ok, bundle} = Sturdy.Runtime.Kettlecorn.compile(sources, opts)

    {:ok, _run} =
      Sturdy.Worker.start_link(
        program_version: "v1",
        run_id: "run",
        store: ctx.store,
        runtime: {Sturdy.Runtime.Kettlecorn, app: bundle},
        entry: opts[:entry],
        input: "hi"
      )

    assert_receive {:sturdy, _, "run", {:returned, "hi!"}}, 30_000

    assert_raise ArgumentError, ~r/:calls in :compile is set by/, fn ->
      Sturdy.Runtime.Kettlecorn.compile(sources, Keyword.put(opts, :compile, calls: false))
    end
  end

  test "both runtimes normalize valid returns and reject tuples as program errors", ctx do
    runtimes = [
      {{Sturdy.Runtime.Process, []}, __MODULE__},
      {{Sturdy.Runtime.Kettlecorn, app: ctx.app}, Program}
    ]

    for {runtime, module} <- runtimes do
      opts = [store: ctx.store, runtime: runtime, program_version: "v1"]
      id = make_ref()

      {:ok, _worker} =
        Sturdy.Worker.start_link(
          [run_id: id, entry: {module, :echo}, input: %{status: :ok}] ++ opts
        )

      assert_receive {:sturdy, _, ^id, {:returned, %{"status" => "ok"}}}, 30_000

      id = make_ref()
      {:ok, _worker} = Sturdy.Worker.start_link([run_id: id, entry: {module, :tuple}] ++ opts)
      assert_receive {:sturdy, _, ^id, {:failed, {:raised, message}}}, 30_000
      assert message =~ "invalid program return value"
    end
  end

  def echo(value), do: value
  def tuple(_input), do: {:ok, "done"}
end
