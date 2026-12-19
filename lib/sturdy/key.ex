defmodule Sturdy.Key do
  @moduledoc """
  Identifies a call within a segment so replay can find its outcome.

  Matching keys identify recorded outcomes. Editing only `timeout:` or
  `exclusive:` keeps the same key. A pending call keeps the deadline
  recorded when it first ran. Sturdy rejects the request if the recorded
  call's `exclusive:` value changes. Version 1 hashes these parts:

    * `branch`: the branch that made the call. The program's main process is
      `[]`. Item `i` of the branch's `p`-th nonempty `parallel_map` runs in
      `branch ++ [[p, i]]`. Both indexes start at 0.
    * `fingerprint`: the SHA-256 of the canonical JSON of `[name, args]`, in
      lowercase hex.
    * `deps`: the dependency IDs of every result the branch has received,
      sorted and deduplicated. Each branch inherits its parent's IDs.
      When `parallel_map` returns, the parent collects every branch's IDs.
    * `n`: how many calls with the same fingerprint the branch made before
      this one.

  The key is `"1."` followed by the unpadded base64url SHA-256 of the
  canonical JSON of `%{"v" => 1, "branch" => ..., "fingerprint" => ...,
  "deps" => ..., "n" => ...}`.

  Changes to the version 1 encoding can prevent replay from finding stored
  outcomes. Preserve version 1 encoding and lookup when adding a new version.

  ## Canonical JSON

  Sturdy sorts object keys by UTF-8 byte order, omits whitespace, escapes
  strings with `JSON.encode!/1`, and writes floats in their shortest
  round-trip form. Atom keys become strings, so `%{a: 1}` and `%{"a" => 1}`
  have the same fingerprint. Atom values also become strings except for
  `nil`, `true`, and `false`.
  """

  @version 1

  @doc false
  @spec dependency_ids?(term()) :: boolean()
  def dependency_ids?([]), do: true

  def dependency_ids?([id | rest]) when is_binary(id),
    do: String.valid?(id) and dependency_ids?(rest)

  def dependency_ids?(_other), do: false

  @typedoc "A branch: one `[parallel_map call number, item index]` pair per level."
  @type branch :: [[non_neg_integer()]]

  @doc false
  @spec fingerprint(String.t(), term()) :: String.t()
  def fingerprint(name, args) when is_binary(name) do
    [name, args] |> encode() |> sha256() |> Base.encode16(case: :lower)
  end

  @doc false
  @spec key_and_deps(branch(), String.t(), MapSet.t(String.t()), non_neg_integer()) ::
          {String.t(), [String.t()]}
  def key_and_deps(branch, fingerprint, deps, n) do
    deps = deps |> MapSet.to_list() |> Enum.sort()

    parts = %{
      "v" => @version,
      "branch" => branch,
      "fingerprint" => fingerprint,
      "deps" => deps,
      "n" => n
    }

    key = "#{@version}." <> Base.url_encode64(sha256(encode(parts)), padding: false)
    {key, deps}
  end

  # Returns `value` after a round trip through canonical JSON, so the first
  # run and every replay see the same value.
  @doc false
  @spec json(term()) :: term()
  def json(value) do
    value |> encode() |> JSON.decode!()
  rescue
    error in JSON.DecodeError -> reraise ArgumentError, Exception.message(error), __STACKTRACE__
  end

  @doc false
  @spec encode(term()) :: String.t()
  def encode(value), do: value |> canonical() |> IO.iodata_to_binary()

  defp canonical(nil), do: "null"
  defp canonical(true), do: "true"
  defp canonical(false), do: "false"
  defp canonical(value) when is_atom(value), do: JSON.encode!(Atom.to_string(value))
  defp canonical(value) when is_binary(value), do: json_string(value)
  defp canonical(value) when is_integer(value), do: Integer.to_string(value)
  defp canonical(value) when is_float(value), do: :erlang.float_to_binary(value, [:short])

  defp canonical([]), do: "[]"
  defp canonical([first | rest]), do: ["[", canonical(first) | array_tail(rest)]

  defp canonical(value) when is_map(value) and not is_struct(value) do
    {members, _last_key} =
      value
      |> Enum.map(fn {key, member} -> {key_string(key), member} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map_reduce(nil, fn {key, member}, last_key ->
        if key == last_key do
          raise ArgumentError, "duplicate JSON object key #{inspect(key)}"
        end

        {[json_string(key), ":", canonical(member)], key}
      end)

    ["{", Enum.intersperse(members, ","), "}"]
  end

  defp canonical(value) do
    raise ArgumentError, "unsupported JSON value #{inspect(value)}"
  end

  defp array_tail([]), do: ["]"]
  defp array_tail([value | rest]), do: [",", canonical(value) | array_tail(rest)]
  defp array_tail(_tail), do: raise(ArgumentError, "JSON arrays must be proper lists")

  defp key_string(key) when is_binary(key), do: key
  defp key_string(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)

  defp key_string(key) do
    raise ArgumentError, "a JSON object's keys must be strings, got: #{inspect(key)}"
  end

  defp json_string(value) do
    unless String.valid?(value), do: raise(ArgumentError, "JSON strings must be valid UTF-8")
    JSON.encode!(value)
  end

  defp sha256(data), do: :crypto.hash(:sha256, data)
end
