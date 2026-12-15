defmodule SturdyPlaygroundWeb.ConnCase do
  @moduledoc false

  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint SturdyPlaygroundWeb.Endpoint

      use SturdyPlaygroundWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
    end
  end

  setup _tags do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
