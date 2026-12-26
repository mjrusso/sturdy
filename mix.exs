defmodule Sturdy.MixProject do
  use Mix.Project

  @version "0.1.0"
  @source_url "https://github.com/mjrusso/sturdy"
  @homepage_url "https://mjrusso.github.io/sturdy/"

  def project do
    [
      app: :sturdy,
      version: @version,
      elixir: "~> 1.20",
      elixirc_paths: elixirc_paths(Mix.env()),
      dialyzer: [plt_add_apps: [:ex_unit]],
      start_permanent: Mix.env() == :prod,
      deps: deps(),
      description: "Durable Elixir programs with journal replay and edit previews.",
      package: package(),
      docs: &docs/0,
      name: "Sturdy",
      source_url: @source_url,
      homepage_url: @homepage_url
    ]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  def application do
    [
      mod: {Sturdy.Application, []},
      extra_applications: [:logger, :crypto]
    ]
  end

  defp package do
    [
      licenses: ["Apache-2.0"],
      links: %{"GitHub" => @source_url, "Website" => @homepage_url},
      files: ~w(lib priv mix.exs .formatter.exs README.md CHANGELOG.md LICENSE)
    ]
  end

  defp docs do
    readme_path = Path.join(Mix.Project.build_path(), "docs/README.md")
    banner = ~r{\A!\[[^\n]*\]\(site/assets/sturdy\.png\)\n\n\[!\[Hex\][^\n]*}
    readme = File.read!("README.md")

    unless readme =~ banner do
      Mix.raise(
        "README.md must start with the Sturdy banner and badges. Update docs/0 in mix.exs if they change."
      )
    end

    readme =
      readme
      |> String.replace(banner, "")
      |> String.replace("https://hexdocs.pm/sturdy/", "")

    File.mkdir_p!(Path.dirname(readme_path))
    File.write!(readme_path, readme)

    [
      main: "readme",
      extras: [{readme_path, [source: "README.md"]}, "CHANGELOG.md", "LICENSE"],
      source_ref: "v#{@version}",
      groups_for_modules: [
        Programs: [Sturdy.Program],
        Hosts: [
          Sturdy,
          Sturdy.Worker,
          Sturdy.Call,
          Sturdy.Signal,
          Sturdy.Journal,
          Sturdy.Preview,
          Sturdy.Preview.Segment
        ],
        Adapters: [
          Sturdy.Store,
          Sturdy.Store.Memory,
          Sturdy.StoreContract,
          Sturdy.Handler,
          Sturdy.Runtime,
          Sturdy.Runtime.Process,
          Sturdy.Runtime.Kettlecorn,
          Sturdy.Runtime.Program
        ],
        Tools: [Sturdy.Check],
        "Data formats": [Sturdy.Key]
      ]
    ]
  end

  defp deps do
    [
      {:kettlecorn, "~> 0.5.0", optional: true},
      {:dialyxir, "~> 1.4", only: [:dev, :test], runtime: false},
      {:credo, "~> 1.7", only: [:dev, :test], runtime: false},
      {:ex_dna, "~> 1.5", only: [:dev, :test], runtime: false},
      {:ex_slop, "~> 0.4", only: [:dev, :test], runtime: false},
      {:reach, "~> 2.8", only: [:dev, :test], runtime: false},
      {:ex_doc, "~> 0.40", only: :dev, runtime: false}
    ]
  end
end
