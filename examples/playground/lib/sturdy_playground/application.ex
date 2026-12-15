defmodule SturdyPlayground.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # Journals in the store name version labels, and a restarted Versions
    # would hand out the same labels for other code. The store, the
    # versions, and the runs restart together.
    runs = [SturdyPlayground.Store, SturdyPlayground.Versions | SturdyPlayground.Runs.children()]

    children = [
      {Phoenix.PubSub, name: SturdyPlayground.PubSub},
      SturdyPlayground.Services,
      %{
        id: :runs,
        type: :supervisor,
        start: {Supervisor, :start_link, [runs, [strategy: :one_for_all]]}
      },
      SturdyPlaygroundWeb.Endpoint
    ]

    opts = [strategy: :one_for_one, name: SturdyPlayground.Supervisor]
    Supervisor.start_link(children, opts)
  end

  @impl true
  def config_change(changed, _new, removed) do
    SturdyPlaygroundWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
