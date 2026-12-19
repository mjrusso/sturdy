defmodule Sturdy.Runtime.Kettlecorn do
  @moduledoc """
  Runs a program in a Kettlecorn sandbox and forwards its durable calls
  to the host worker.

  Build the program with `compile/2`. It compiles Sturdy's guest library,
  compiles the program against it, and checks the result with
  `Sturdy.Check`. To build with your own pipeline, compile
  `guest_sources/0` as a library, compile the program against it with
  `calls: true`, and pass the call report to `Sturdy.Check.check/3`.

  The input must fit in a Kettlecorn host frame (64 MiB including framing).
  Inputs rejected by the transport are reported as startup failures.

  ## Options

    * `:app` (required): the compiled program bundle's directory.
    * `:vm`: more options for `Kettlecorn.start/1`, such as `:max_fuel`.
      Sturdy reserves `:app`, `:stop_with`, `:handler`, and `:handlers`.
      A run can wait on its calls for hours, so the VM has no lifetime
      limit unless one is given. Sturdy defaults `:max_host_calls` to 1,024
      outstanding host calls across all branches. Override it in `:vm`.
  """

  @behaviour Sturdy.Runtime
  require Logger

  unless Code.ensure_loaded?(Kettlecorn) do
    @compile {:no_warn_undefined,
              [Kettlecorn, Kettlecorn.ETF, Kettlecorn.HostHandler, Kettlecorn.Source]}
  end

  @root Path.expand("../../..", __DIR__)
  @guest_files %{
    "lib/program.ex" => "lib/sturdy/program.ex",
    "lib/key.ex" => "lib/sturdy/key.ex",
    "lib/runtime.ex" => "priv/guest/runtime.ex",
    "lib/runtime_contract.ex" => "lib/sturdy/runtime.ex",
    "lib/runtime_program.ex" => "lib/sturdy/runtime/program.ex"
  }

  for {_guest, file} <- @guest_files, do: @external_resource(Path.join(@root, file))

  @library_sources Map.new(
                     @guest_files,
                     fn {guest, file} -> {guest, File.read!(Path.join(@root, file))} end
                   )

  @library_digest @library_sources
                  |> Enum.sort()
                  |> Enum.map(fn {path, source} ->
                    [<<byte_size(path)::32>>, path, <<byte_size(source)::32>>, source]
                  end)
                  |> then(&:crypto.hash(:sha256, &1))
                  |> Base.encode16(case: :lower)

  @digest_module "Elixir.Sturdy.GuestLibrary"
  @guest_sources Map.put(@library_sources, "lib/guest_library.ex", """
                 defmodule Sturdy.GuestLibrary do
                   @moduledoc false
                   Module.register_attribute(__MODULE__, :sturdy_library_digest, persist: true)
                   @sturdy_library_digest "#{@library_digest}"
                 end
                 """)

  @max_host_calls 1024
  @kettlecorn_missing "the :kettlecorn dependency is required for this runtime"
  @check_export """
  case :beam_lib.chunks(beam, [:exports]) do
    {:ok, {_, [exports: exports]}} ->
      if Enum.any?(exports, fn {name, arity} -> arity == 1 and Atom.to_string(name) == function end),
        do: 1,
        else: 0
  end
  """

  @read_digest """
  case :beam_lib.chunks(beam, [:attributes]) do
    {:ok, {_, [attributes: attributes]}} ->
      case Keyword.get(attributes, :sturdy_library_digest) do
        [digest] when is_binary(digest) -> digest
        _ -> ""
      end
  end
  """

  @doc """
  The source files of the guest library, by path. They include a module
  that records a digest of the other files, which `compile/2` checks for
  its `:library` option.
  """
  @spec guest_sources() :: %{String.t() => String.t()}
  def guest_sources, do: @guest_sources

  @doc """
  Compiles `guest_sources/0` into a library bundle for `compile/2`'s
  `:library` option. Build it once and reuse it across program builds, or
  compile your own guest library against it and pass that library in
  `compile: [deps: ...]`.

  ## Options

    * `:out` (required): a build directory the caller owns. Each call
      builds in a new directory inside it, as `compile/2` does.
    * `:compile`: more options for `Kettlecorn.Source.compile/2`. The
      helper sets `:app` and `:out` itself.

  Returns `{:ok, bundle}`, the path of the new bundle, or the build errors
  of `compile/2`.
  """
  @spec compile_library(keyword()) :: {:ok, Path.t()} | {:error, {:compile, list()} | String.t()}
  def compile_library(opts) do
    opts = Keyword.validate!(opts, [:out, compile: []])
    extra = Keyword.fetch!(opts, :compile)
    reject_reserved!(extra, [:app, :out], "compile_library/1")

    with :ok <- kettlecorn_loaded(),
         {:ok, dir} <- build_dir(opts |> Keyword.fetch!(:out) |> Path.expand()) do
      in_candidate(dir, fn -> build_library(Path.join(dir, "library"), extra) end)
    end
  end

  @doc """
  Compiles `sources`, a map of relative paths to Elixir source, into a new
  program bundle. Bind the program version to the returned bundle path and
  pass that path as the runtime's `:app` option for previews and workers
  using that version.

      version = "v1"
      out = Path.join("build", version)

      {:ok, bundle} =
        Sturdy.Runtime.Kettlecorn.compile(%{"lib/program.ex" => source},
          app: :program,
          out: out,
          entry: {Program, :run}
        )

      runtime = {Sturdy.Runtime.Kettlecorn, app: bundle}

  ## Options

    * `:app` (required): the program's application name, an atom.
    * `:out` (required): a build directory the caller owns. Use a separate
      directory for each version you keep. Save it alongside the returned
      bundle path so you can remove the entire directory once no run can
      select any bundle it contains.
    * `:entry` (required): the worker's `:entry`. The program must export
      the named function at arity one.
    * `:allow`: more modules the program may call, for
      `Sturdy.Check.check/3`.
    * `:compile`: more options for `Kettlecorn.Source.compile/2`, such as
      `:max_fuel`, used for both compilations and entry validation.
      `:deps` adds bundles the program compiles against, after Sturdy's
      guest library. The helper sets `:app`, `:out`, and `:calls` itself.
    * `:library`: a bundle that contains Sturdy's guest library, built from
      this version's `guest_sources/0`, such as one from `compile_library/1`.
      The helper compiles against it instead of building the library. The
      bundle can contain other applications, including one that merges the
      guest sources into its own sources. The check reads the source digest
      from the generated module in `guest_sources/0`. Build that module
      and the other guest modules from the same source map. If the path
      contains symbolic links, the check and build use the same resolved path.

  ## Errors

    * `{:compile, diagnostics}` or a message: a build could not complete.
    * `{:check, refusals}`: the program failed `Sturdy.Check.check/3`.
      Format each refusal with `Sturdy.Check.format/1`.
    * `{:missing_entry, {module, function}}`: the program lacks the entry
      function at arity one. The module name is a string.
    * `{:library, :missing}`: the `:library` bundle doesn't contain
      Sturdy's guest library, or contains it more than once.
    * `{:library, :mismatch}`: the `:library` bundle was built from another
      version's `guest_sources/0`.
  """
  @spec compile(%{String.t() => String.t()}, keyword()) ::
          {:ok, Path.t()}
          | {:error,
             {:compile, list()}
             | String.t()
             | {:check, [Sturdy.Check.refusal()]}
             | {:missing_entry, {String.t(), atom()}}
             | {:library, :missing | :mismatch}}
  def compile(sources, opts) do
    opts = Keyword.validate!(opts, [:app, :out, :entry, :library, allow: [], compile: []])
    out = opts |> Keyword.fetch!(:out) |> Path.expand()
    app = Keyword.fetch!(opts, :app)
    entry = normalize_entry(Keyword.fetch!(opts, :entry))
    {deps, extra} = opts |> Keyword.fetch!(:compile) |> Keyword.pop(:deps, [])

    reject_reserved!(extra, [:app, :out, :calls], "compile/2")

    with :ok <- kettlecorn_loaded(),
         {:ok, library} <- pin_library(opts[:library]),
         :ok <- check_library(library, extra),
         {:ok, dir} <- build_dir(out) do
      in_candidate(dir, fn ->
        compile_candidate(dir, sources, app, entry, library, opts[:allow], deps, extra)
      end)
    end
  end

  defp reject_reserved!(extra, reserved, function) do
    if key = Enum.find(reserved, &Keyword.has_key?(extra, &1)) do
      raise ArgumentError,
            "#{inspect(key)} in :compile is set by Sturdy.Runtime.Kettlecorn.#{function}"
    end
  end

  defp build_library(out, extra) do
    opts = Keyword.merge(extra, app: :sturdy_guest, out: out)

    with {:ok, %{dir: link}} <- Kettlecorn.Source.compile(@guest_sources, opts),
         do: resolve_link(link)
  end

  # Resolves every symbolic link in the path once, so that the check and the
  # build both read the same bundle even if the caller republishes the path
  # or one of its parent directories.
  defp pin_library(nil), do: {:ok, nil}

  defp pin_library(library) do
    [root | parts] = library |> Path.absname() |> Path.split()
    real_path(root, parts, 40)
  end

  defp real_path(path, [], _hops), do: {:ok, path}
  defp real_path(path, ["." | rest], hops), do: real_path(path, rest, hops)
  defp real_path(path, [".." | rest], hops), do: real_path(Path.dirname(path), rest, hops)

  defp real_path(path, [part | rest], hops) do
    next = Path.join(path, part)

    case File.read_link(next) do
      {:ok, target} -> follow_link(path, next, target, rest, hops)
      {:error, :einval} -> real_path(next, rest, hops)
      error -> file_result(error, next, "read library link")
    end
  end

  defp follow_link(_path, link, _target, _rest, 0),
    do: {:error, "too many symbolic links: #{link}"}

  defp follow_link(path, _link, target, rest, hops) do
    case Path.split(target) do
      ["/" | parts] -> real_path("/", parts ++ rest, hops - 1)
      parts -> real_path(path, parts ++ rest, hops - 1)
    end
  end

  defp check_library(nil, _extra), do: :ok

  defp check_library(library, extra) do
    lib = Path.join(library, "lib")

    apps =
      case File.ls(lib) do
        {:ok, apps} -> apps
        {:error, _reason} -> []
      end

    beams =
      for app <- apps,
          beam = Path.join([lib, app, "ebin", @digest_module <> ".beam"]),
          File.regular?(beam),
          do: beam

    with [beam] <- beams,
         {:ok, bytes} <- file_result(File.read(beam), beam, "read guest library"),
         {:ok, digest} <- guest_run(@read_digest, [beam: bytes], extra, "check guest library") do
      if digest == @library_digest, do: :ok, else: {:error, {:library, :mismatch}}
    else
      beams when is_list(beams) -> {:error, {:library, :missing}}
      {:error, _reason} = error -> error
    end
  end

  defp normalize_entry({module, function}) when is_atom(function),
    do: {to_string(module), function}

  defp build_dir(out) do
    suffix = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)
    dir = Path.join(out, "build-" <> suffix)

    with :ok <- file_result(File.mkdir_p(out), out, "create build directory"),
         :ok <- file_result(File.mkdir(dir), dir, "create candidate directory"),
         do: {:ok, dir}
  end

  defp in_candidate(dir, build) do
    build.()
  catch
    kind, reason ->
      remove_candidate(dir)
      :erlang.raise(kind, reason, __STACKTRACE__)
  else
    {:ok, _bundle} = success ->
      success

    {:error, _reason} = error ->
      remove_candidate(dir)
      error
  end

  defp remove_candidate(dir) do
    case File.rm_rf(dir) do
      {:ok, _paths} ->
        :ok

      {:error, reason, path} ->
        error = %File.Error{reason: reason, path: path, action: "remove"}

        Logger.warning(
          "Could not clean up Kettlecorn build #{inspect(dir)}: #{Exception.message(error)}"
        )
    end
  end

  defp compile_candidate(dir, sources, app, entry, library, allow, deps, extra) do
    program_opts = Keyword.merge(extra, app: app, out: Path.join(dir, "program"), calls: true)

    with {:ok, library} <- candidate_library(dir, library, extra),
         {:ok, %{dir: link, calls: report}} <-
           Kettlecorn.Source.compile(sources, [{:deps, [library | deps]} | program_opts]),
         :ok <- check(report, app, allow),
         {:ok, bundle} <- resolve_link(link),
         :ok <- entry_defined(report, app, entry, bundle, extra) do
      {:ok, bundle}
    end
  end

  defp candidate_library(dir, nil, extra), do: build_library(Path.join(dir, "library"), extra)
  defp candidate_library(_dir, library, _extra), do: {:ok, library}

  defp resolve_link(link) do
    with {:ok, target} <- file_result(File.read_link(link), link, "read bundle link"),
         do: {:ok, Path.expand(target, Path.dirname(link))}
  end

  defp kettlecorn_loaded do
    if Code.ensure_loaded?(Kettlecorn), do: :ok, else: {:error, @kettlecorn_missing}
  end

  defp check(report, app, allow) do
    with {:error, refusals} <- Sturdy.Check.check(report, app, allow),
         do: {:error, {:check, refusals}}
  end

  defp entry_defined(report, app, {module, function} = entry, bundle, extra) do
    app = Atom.to_string(app)
    modules = for %{application: ^app, modules: modules} <- report, m <- modules, do: m.module
    beam = Path.join([bundle, "lib", app, "ebin", module <> ".beam"])

    with true <- module in modules and Path.basename(module) == module,
         {:ok, bytes} <- file_result(File.read(beam), beam, "read entry module"),
         true <- exported?(bytes, function, extra) do
      :ok
    else
      false -> {:error, {:missing_entry, entry}}
      {:error, _reason} = error -> error
    end
  end

  defp exported?(bytes, function, extra) do
    binding = [beam: bytes, function: Atom.to_string(function)]

    case guest_run(@check_export, binding, extra, "check entry exports") do
      {:ok, value} when value in [0, 1] -> value == 1
      {:ok, _value} -> {:error, "could not check entry exports: unexpected success reply"}
      {:error, _reason} = error -> error
    end
  end

  defp guest_run(code, binding, extra, action) do
    limits = Keyword.take(extra, [:runtime, :max_fuel, :max_lifetime, :max_memory])

    case Kettlecorn.run(code, [binding: binding] ++ limits) do
      {:ok, %{"value" => value}} -> {:ok, value}
      {:ok, _reply} -> {:error, "could not #{action}: unexpected success reply"}
      {:error, reason} -> {:error, "could not #{action}: #{inspect(reason)}"}
    end
  end

  defp file_result({:error, reason}, path, action),
    do: {:error, Exception.message(%File.Error{reason: reason, path: path, action: action})}

  defp file_result(result, _path, _action), do: result

  @impl true
  def start(worker, {_module, _function} = entry, input, opts) do
    with :ok <- validate_options(opts) do
      vm = Keyword.put(Keyword.get(opts, :vm, []), :app, Keyword.fetch!(opts, :app))
      {:ok, spawn(fn -> run_attempt(worker, entry, input, vm) end)}
    end
  end

  @doc false
  def validate_options(opts) do
    case Keyword.validate(opts, [:app, vm: []]) do
      {:ok, opts} ->
        validate_bundle(opts[:app], opts[:vm])

      {:error, keys} ->
        {:error, "duplicate or unknown keys #{inspect(keys)}. Pass VM options under :vm"}
    end
  end

  defp validate_bundle(app, vm) when is_binary(app) and byte_size(app) > 0 do
    cond do
      not Keyword.keyword?(vm) ->
        {:error, "the :vm option must be a keyword list"}

      key = Enum.find(Keyword.keys(vm), &(&1 in [:app, :stop_with, :handler, :handlers])) ->
        {:error, "#{inspect(key)} is reserved by the Sturdy runtime"}

      true ->
        :ok
    end
  end

  defp validate_bundle(_app, _vm), do: {:error, "the :app option must be a bundle path"}

  @impl true
  def reply(_handle, from, result) do
    Kettlecorn.HostHandler.reply(from, {:ok, result})
  end

  @impl true
  def stop(handle) do
    send(handle, :sturdy_stop)
    :ok
  end

  defp run_attempt(worker, {module, function}, input, vm) do
    handle = self()
    owner = Process.monitor(worker)

    options =
      Keyword.merge(
        [
          max_lifetime: :infinity,
          max_host_calls: @max_host_calls,
          stop_with: handle,
          handler: {__MODULE__.Handler, {worker, handle}}
        ],
        vm
      )

    {evaluator, monitor} =
      spawn_monitor(fn ->
        send(handle, {:outcome, self(), run_program(options, module, function, input)})
      end)

    receive do
      {:outcome, ^evaluator, outcome} ->
        send(worker, {:sturdy_exit, handle, outcome})

      {:DOWN, ^monitor, :process, ^evaluator, reason} ->
        send(worker, {:sturdy_exit, handle, {:crashed, reason}})

      {:DOWN, ^owner, :process, ^worker, _reason} ->
        Process.exit(evaluator, :kill)

      :sturdy_stop ->
        Process.exit(evaluator, :kill)
    end
  end

  defp run_program(options, module, function, input) do
    case start_vm(options) do
      {:ok, vm} ->
        # The guest has the module; the host need not have its atom.
        code =
          "Sturdy.Runtime.Kettlecorn.Guest.run(" <>
            "{String.to_existing_atom(#{inspect(to_string(module))}), #{inspect(function)}}, input)"

        evaluate(vm, code, input)

      {:error, reason} ->
        {:start, reason}
    end
  end

  defp start_vm(options) do
    with :ok <- kettlecorn_loaded(), do: Kettlecorn.start(options)
  rescue
    error in ArgumentError -> {:error, Exception.message(error)}
  end

  defp evaluate(vm, code, input) do
    try do
      Kettlecorn.eval(vm, code, binding: [input: input], timeout: :infinity)
    rescue
      error in ArgumentError -> {:start, Exception.message(error)}
    else
      result -> outcome(result)
    end
  end

  # The value is the guest's, decoded without creating atoms on the host.
  defp outcome({:ok, %{"value" => value}}) do
    case Kettlecorn.ETF.to_json(value) do
      {:ok, json} -> {:returned, json}
      {:error, reason} -> {:crashed, {:not_json, reason}}
    end
  end

  defp outcome({:ok, %{"inspected" => inspected}}), do: {:crashed, {:not_data, inspected}}
  defp outcome({:error, %{"kind" => "error", "message" => message}}), do: {:raised, message}
  defp outcome({:error, reason}), do: {:crashed, reason}

  defmodule Handler do
    @moduledoc false

    if Code.ensure_loaded?(Kettlecorn.HostHandler), do: @behaviour(Kettlecorn.HostHandler)

    def init(state), do: {:ok, state}

    def handle_host_call("sturdy", %{"request" => request}, from, {worker, handle} = state) do
      send(worker, {:sturdy_call, handle, from, request})
      {:noreply, state}
    end

    def handle_host_call(name, _args, _from, state),
      do: {:reply, {:error, "no host call #{name}"}, state}
  end
end
