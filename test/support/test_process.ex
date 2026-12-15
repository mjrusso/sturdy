defmodule Sturdy.TestProcess do
  @moduledoc """
  Lets a program find its test process. A program's input is a journal
  payload and can't hold a PID, so a test passes `name/0` instead.
  """

  @doc "Registers the calling test process and returns its name."
  def name do
    name = inspect(self())

    case Registry.register(__MODULE__, name, nil) do
      {:ok, _owner} -> name
      {:error, {:already_registered, _pid}} -> name
    end
  end

  def whereis(name) do
    [{pid, nil}] = Registry.lookup(__MODULE__, name)
    pid
  end
end
