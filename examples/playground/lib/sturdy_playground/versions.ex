defmodule SturdyPlayground.Versions do
  @moduledoc """
  Compiles each distinct source once. Presets keep their names. Edits
  get numbered labels such as `custom 1`. Compiling the same source again
  returns the existing version.

  The entry point is `run/1` of the source's first module. Bundles live in
  a temporary directory removed when the server stops.

  Compiling is serialized in the server. `fetch/1` reads a table the
  server writes, so a lookup doesn't wait for a compile.
  """

  use GenServer

  defmodule Version do
    @moduledoc false
    @type t :: %__MODULE__{
            label: String.t(),
            source: String.t(),
            bundle: Path.t(),
            entry: Sturdy.Runtime.entry()
          }
    @enforce_keys [:label, :source, :bundle, :entry]
    defstruct [:label, :source, :bundle, :entry]
  end

  @type diagnostic :: %{line: pos_integer(), message: String.t()}

  def start_link(_arg), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc """
  The programs the playground ships with, as `{name, source}`, from
  `priv/programs`.
  """
  @spec presets() :: [{String.t(), String.t()}]
  def presets do
    pattern = Application.app_dir(:sturdy_playground, "priv/programs/*.ex")

    for path <- Enum.sort(Path.wildcard(pattern)) do
      name =
        path |> Path.basename(".ex") |> String.replace(~r/^\d+_/, "") |> String.replace("_", " ")

      {name, File.read!(path)}
    end
  end

  @doc "Compiles `source`, or returns its version if it compiled before."
  @spec compile(String.t()) :: {:ok, Version.t()} | {:error, [diagnostic()]}
  def compile(source), do: GenServer.call(__MODULE__, {:compile, source}, :infinity)

  @spec fetch(String.t()) :: {:ok, Version.t()} | {:error, {:unknown_version, String.t()}}
  def fetch(label) do
    case :ets.lookup(__MODULE__, label) do
      [{^label, version}] -> {:ok, version}
      [] -> {:error, {:unknown_version, label}}
    end
  end

  @doc "The worker and preview options that run `version`."
  @spec runtime_options(Version.t()) :: keyword()
  def runtime_options(%Version{} = version) do
    [
      entry: version.entry,
      runtime: {Sturdy.Runtime.Kettlecorn, app: version.bundle},
      program_version: version.label
    ]
  end

  @impl true
  def init(nil) do
    Process.flag(:trap_exit, true)
    dir = build_directory()
    {:ok, library} = Sturdy.Runtime.Kettlecorn.compile_library(out: Path.join(dir, "library"))
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    {:ok, %{dir: dir, library: library}}
  end

  defp build_directory do
    suffix = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    dir = Path.join(System.tmp_dir!(), "sturdy-playground-" <> suffix)

    case File.mkdir(dir) do
      :ok -> dir
      {:error, :eexist} -> build_directory()
      {:error, reason} -> raise File.Error, reason: reason, action: "create directory", path: dir
    end
  end

  @impl true
  def handle_call({:compile, source}, _from, state) do
    versions = for {_label, version} <- :ets.tab2list(__MODULE__), do: version

    with nil <- Enum.find(versions, &(&1.source == source)),
         {:ok, version} <- build(source, label(source, versions), state) do
      :ets.insert(__MODULE__, {version.label, version})
      {:reply, {:ok, version}, state}
    else
      %Version{} = version -> {:reply, {:ok, version}, state}
      {:error, _diagnostics} = error -> {:reply, error, state}
    end
  end

  defp label(source, versions) do
    presets = presets()

    case List.keyfind(presets, source, 1) do
      {name, _source} ->
        name

      nil ->
        names = Enum.map(presets, &elem(&1, 0))
        "custom #{Enum.count(versions, &(&1.label not in names)) + 1}"
    end
  end

  # Trapping exits, to clean up in terminate/2, also delivers the exits of
  # the ports the compiler opens.
  @impl true
  def handle_info({:EXIT, _port, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state), do: File.rm_rf(state.dir)

  defp build(source, label, state) do
    with {:ok, module} <- entry_module(source) do
      entry = {module, :run}
      out = Path.join(state.dir, label)

      case Sturdy.Runtime.Kettlecorn.compile(%{"lib/program.ex" => source},
             app: :program,
             out: out,
             entry: entry,
             library: state.library
           ) do
        {:ok, bundle} ->
          {:ok, %Version{label: label, source: source, bundle: bundle, entry: entry}}

        {:error, reason} ->
          File.rm_rf(out)
          {:error, diagnostics(reason)}
      end
    end
  end

  # The module's name as a string, so editor input creates no atoms.
  defp entry_module(source) do
    case Regex.run(~r/^\s*defmodule\s+([A-Z][\w.]*)\s+do/m, source) do
      [_match, name] -> {:ok, "Elixir." <> name}
      nil -> {:error, [%{line: 1, message: "Define a module with a run/1 function."}]}
    end
  end

  defp diagnostics({:check, refusals}) do
    for refusal <- refusals, line <- if(refusal.lines == [], do: [1], else: refusal.lines) do
      %{line: line, message: Sturdy.Check.format(refusal)}
    end
  end

  defp diagnostics({:compile, errors}) do
    for error <- errors do
      %{line: error.line || 1, message: compile_message(error.message)}
    end
  end

  defp diagnostics({:missing_entry, {module, function}}),
    do: [
      %{line: 1, message: "#{String.replace_prefix(module, "Elixir.", "")} has no #{function}/1."}
    ]

  defp diagnostics(message) when is_binary(message), do: [%{line: 1, message: message}]

  # Compiler messages end with a source excerpt and a stacktrace. Keep the
  # error itself.
  defp compile_message(message) do
    message
    |> String.split("\n")
    |> Enum.take_while(&(not String.starts_with?(String.trim_leading(&1), ["│", "└", "(elixir"])))
    |> Enum.map_join(" ", &String.trim/1)
    |> String.replace(~r/^\*\* \(\w+\)\s*/, "")
    |> String.trim()
  end
end
