defmodule Sturdy.Key do
  @moduledoc """
  The key a call's result is stored under, and the canonical JSON it is built
  from.

  Matching keys identify recorded outcomes. Editing only `timeout:` or
  `exclusive:` keeps the same key. A pending call keeps the deadline
  recorded when it first ran. Sturdy rejects the request if the recorded
  call's `exclusive:` value changes. Version 1 hashes these parts:

    * `branch`: the branch that made the call. The program's main process is
      `[]`. The items of a branch's `p`-th `parallel_map` call (counting from
      0) are `branch ++ [[p, i]]`, `i` being the item's index.
    * `fingerprint`: the SHA-256 of the canonical JSON of `[name, args]`, in
      lowercase hex.
    * `deps`: the dependency IDs of every result the branch has received,
      sorted and without duplicates. A branch starts with its parent's, and
      the parent takes on its branches' when `parallel_map` returns.
    * `n`: how many calls with the same fingerprint the branch made before
      this one.

  The key is `"1."` followed by the unpadded base64url SHA-256 of the
  canonical JSON of `%{"v" => 1, "branch" => ..., "fingerprint" => ...,
  "deps" => ..., "n" => ...}`.

  Changes to the version 1 encoding can prevent replay from finding stored
  outcomes. Preserve version 1 encoding and lookup when adding a new version.

  ## Canonical JSON

  Object keys are sorted by their UTF-8 bytes, there is no whitespace,
  strings are escaped as `JSON.encode!/1` escapes them, and floats are written
  in their shortest round-trip form. Atom keys and atom values other than
  `nil`, `true`, and `false` are written as strings, as `JSON` writes them, so
  `%{a: 1}` and `%{"a" => 1}` have the same fingerprint; `n` keeps two such
  calls apart.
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
  @spec key(branch(), String.t(), [String.t()], non_neg_integer()) :: String.t()
  def key(branch, fingerprint, deps, n) do
    parts = %{
      "v" => @version,
      "branch" => branch,
      "fingerprint" => fingerprint,
      "deps" => deps |> Enum.uniq() |> Enum.sort(),
      "n" => n
    }

    "#{@version}." <> Base.url_encode64(sha256(encode(parts)), padding: false)
  end

  # Returns `value` after a round trip through canonical JSON, so the first
  # run and every replay see the same value.
  @doc false
  @spec json(term()) :: term()
  def json(value), do: value |> encode() |> JSON.decode!()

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
