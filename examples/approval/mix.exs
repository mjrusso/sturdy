defmodule ApprovalExample.MixProject do
  use Mix.Project

  def project do
    [
      app: :approval_example,
      version: "0.1.0",
      elixir: "~> 1.20",
      deps: [
        {:sturdy, path: "../.."},
        {:kettlecorn, "~> 0.5.0"},
        {:slap_streams, "~> 0.6.0"}
      ]
    ]
  end
end
