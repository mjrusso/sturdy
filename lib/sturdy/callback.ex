defmodule Sturdy.Callback do
  @moduledoc false

  def start_runtime({adapter, opts}, entry, input) do
    checked(fn -> adapter.start(self(), entry, input, opts) end, fn
      {:ok, _handle} = result -> result
      {:error, _reason} = result -> result
      _other -> {:error, "runtime start/4 must return {:ok, handle} or {:error, reason}"}
    end)
  end

  def checked(callback, validate) do
    with {:ok, result} <- invoke(callback), do: validate.(result)
  end

  def ok(callback, name) do
    checked(callback, fn
      :ok -> :ok
      _ -> {:error, "#{name} must return :ok"}
    end)
  end

  def invoke(callback) do
    {:ok, callback.()}
  catch
    kind, reason -> {:error, Exception.format(kind, reason, __STACKTRACE__)}
  end
end
