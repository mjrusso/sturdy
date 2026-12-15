defmodule Sturdy.Check do
  @moduledoc """
  Checks Kettlecorn's call report for operations that can change replay
  behavior. Compile with `Kettlecorn.Source.compile/2` and `calls: true`
  to generate the report.

  A program can call its own modules, `Sturdy.Program`, and modules the caller
  allows. The default policy lists individual functions and arities,
  including common collection operations, `:timer` unit conversions,
  and the `:erlang` operations emitted for operators and patterns. It flags
  operations such as reading the clock, making references, or accessing
  processes, ports, or the process dictionary.

  The check flags dynamic `apply` and `x.field`, which can call a function
  when `x` is a module. It also flags direct message sends and receives.
  Use `Sturdy.Program.parallel_map/2` for concurrent durable calls.

  Run untrusted source inside the Kettlecorn sandbox.
  """

  @enum_random [{"random", 1}, {"shuffle", 1}, {"take_random", 2}]

  @erlang_runtime_state ~w(
    binary_to_existing_atom/1 binary_to_existing_atom/2 list_to_existing_atom/1
    date/0 localtime/0 monotonic_time/0 monotonic_time/1 now/0 system_time/0 system_time/1
    time/0 time_offset/0 time_offset/1 timestamp/0 universaltime/0
    make_ref/0 self/0 unique_integer/0 unique_integer/1
  )

  @builtins %{
    "erlang" => ~w(
      +/1 +/2 -/1 -/2 */2 //2 ++/2 --/2 </2 =</2 >/2 >=/2 ==/2 /=/2 =:=/2 =/=/2
      abs/1 and/2 band/2 bnot/1 bor/2 bsl/2 bsr/2 bxor/2 div/2 rem/2 round/1
      not/1 or/2 xor/2 min/2 max/2 ceil/1 floor/1 trunc/1 float/1
      atom_to_binary/1 atom_to_binary/2 atom_to_list/1
      binary_part/2 binary_part/3 bit_size/1 byte_size/1 size/1
      binary_to_float/1 binary_to_integer/1 binary_to_integer/2 binary_to_list/1 binary_to_list/3
      element/2 setelement/3 tuple_size/1 list_to_tuple/1 tuple_to_list/1 make_tuple/2
      append_element/2 delete_element/2 insert_element/3 hd/1 tl/1 length/1
      integer_to_binary/1 integer_to_binary/2 integer_to_list/1 integer_to_list/2
      float_to_binary/1 float_to_binary/2 float_to_list/1 float_to_list/2
      list_to_binary/1 list_to_bitstring/1 list_to_float/1 list_to_integer/1 list_to_integer/2
      iolist_to_binary/1 iolist_size/1 map_get/2 map_size/1 is_map_key/2
      is_atom/1 is_binary/1 is_bitstring/1 is_boolean/1 is_float/1 is_function/1 is_function/2
      is_integer/1 is_list/1 is_map/1 is_number/1 is_pid/1 is_port/1 is_reference/1 is_tuple/1
      error/1 error/2 error/3 raise/3 throw/1 get_module_info/1 get_module_info/2
    ),
    "binary" => ~w(at/2 copy/1 copy/2 first/1 last/1 list_to_bin/1 longest_common_prefix/1
      longest_common_suffix/1 match/2 match/3 matches/2 matches/3 part/2 part/3
      replace/3 replace/4 split/2 split/3),
    "lists" => ~w(all/2 any/2 append/1 append/2 delete/2 droplast/1 duplicate/2
      filter/2 filtermap/2 flatmap/2 flatten/1 flatten/2 foldl/3 foldr/3
      keyfind/3 keymember/3 keyreplace/4 keysort/2 last/1 map/2 mapfoldl/3
      max/1 member/2 min/1 nth/2 nthtail/2 partition/2 reverse/1 reverse/2
      seq/2 seq/3 sort/1 sort/2 split/2 splitwith/2 sublist/2 sublist/3
      sum/1 takewhile/2 unzip/1 usort/1 usort/2 zip/2 zipwith/3),
    "maps" => ~w(filter/2 find/2 fold/3 from_list/1 from_keys/2 get/2 get/3
      is_key/2 keys/1 map/2 merge/2 merge_with/3 new/0 put/3 remove/2
      size/1 take/2 to_list/1 update/3 update_with/3 update_with/4 values/1 with/2 without/2),
    "math" => ~w(acos/1 asin/1 atan/1 atan2/2 ceil/1 cos/1 cosh/1 exp/1
      floor/1 fmod/2 log/1 log2/1 log10/1 pi/0 pow/2 sin/1 sinh/1 sqrt/1 tan/1 tanh/1),
    "timer" => ~w(hms/3 hours/1 minutes/1 seconds/1),
    "unicode" =>
      ~w(characters_to_binary/1 characters_to_binary/2 characters_to_binary/3
      characters_to_list/1 characters_to_list/2 characters_to_nfc_binary/1 characters_to_nfd_binary/1),
    "Elixir.Access" => ~w(all/0 at/1 at!/1 elem/1 fetch/2 filter/1 get/2 get/3
      get_and_update/3 key/1 key/2 key!/1 pop/2),
    "Elixir.Base" => ~w(decode16/1 decode16/2 decode32/1 decode32/2 decode64/1 decode64/2
      encode16/1 encode16/2 encode32/1 encode32/2 encode64/1 encode64/2
      url_decode64/1 url_decode64/2 url_encode64/1 url_encode64/2),
    "Elixir.Enum" => ~w(__in__/2 all?/1 all?/2 any?/1 any?/2 at/2 at/3 chunk_by/2 chunk_every/2
      chunk_every/3 chunk_every/4 concat/1 concat/2 count/1 count/2 dedup/1 dedup_by/2
      drop/2 drop_every/2 drop_while/2 each/2 empty?/1 fetch/2 fetch!/2 filter/2 find/2
      find/3 find_index/2 find_value/2 find_value/3 flat_map/2 flat_map_reduce/3 frequencies/1
      frequencies_by/2 group_by/2 group_by/3 intersperse/2 into/2 into/3 join/1 join/2
      map/2 map_every/3 map_intersperse/3 map_join/2 map_join/3 map_reduce/3 max/1 max/2
      max/3 max_by/2 max_by/3 max_by/4 member?/2 min/1 min/2 min/3 min_by/2 min_by/3 min_by/4
      min_max/1 min_max/2 min_max_by/2 min_max_by/3 min_max_by/4 product/1 reduce/2
      reduce/3 reduce_while/3 reject/2 reverse/1 reverse/2 reverse_slice/3 scan/2 scan/3
      slice/2 slice/3 sort/1 sort/2 sort_by/2 sort_by/3 split/2 split_while/2 split_with/2
      sum/1 take/2 take_every/2 take_while/2 to_list/1 uniq/1 uniq_by/2 unzip/1
      with_index/1 with_index/2 zip/1 zip/2 zip_reduce/3 zip_reduce/4 zip_with/2 zip_with/3),
    "Elixir.Float" =>
      ~w(ceil/1 ceil/2 floor/1 floor/2 parse/1 pow/2 ratio/1 round/1 round/2 to_string/1),
    "Elixir.Integer" => ~w(digits/1 digits/2 gcd/2 mod/2 parse/1 parse/2 pow/2
      to_string/1 to_string/2 undigits/1 undigits/2),
    "Elixir.JSON" => ~w(decode/1 decode!/1 encode/1 encode!/1 encode_to_iodata!/1),
    "Elixir.Kernel" => ~w(get_in/2 get_and_update_in/3 inspect/1 inspect/2
      pop_in/2 put_in/3 struct/1 struct/2 struct!/1 struct!/2 update_in/3),
    "Elixir.Keyword" => ~w(delete/2 drop/2 fetch/2 fetch!/2 get/2 get/3 get_values/2
      has_key?/2 keys/1 keyword?/1 merge/2 merge/3 new/0 new/1 new/2 pop/2 pop/3
      put/3 put_new/3 take/2 update/4 update!/3 values/1),
    "Elixir.List" => ~w(delete/2 delete_at/2 duplicate/2 first/1 first/2 flatten/1 flatten/2
      insert_at/3 keyfind/3 keyfind/4 keymember?/3 keyreplace/4 last/1 last/2
      pop_at/2 pop_at/3 replace_at/3 to_string/1 to_tuple/1 update_at/3 wrap/1),
    "Elixir.Map" =>
      ~w(delete/2 drop/2 equal?/2 fetch/2 fetch!/2 filter/2 from_struct/1
      get/2 get/3 get_and_update/3 get_and_update!/3 get_lazy/3 has_key?/2 intersect/2
      intersect/3 keys/1 merge/2 merge/3 new/0 new/1 new/2 pop/2 pop/3 put/3 put_new/3
      put_new_lazy/3 reject/2 replace/3 replace!/3 split/2 take/2 to_list/1 update/4 update!/3 values/1),
    "Elixir.MapSet" =>
      ~w(delete/2 difference/2 disjoint?/2 equal?/2 filter/2 intersection/2
      member?/2 new/0 new/1 new/2 put/2 reject/2 size/1 subset?/2 symmetric_difference/2 to_list/1 union/2),
    "Elixir.Range" => ~w(disjoint?/2 new/2 new/3 shift/2 size/1 split/2),
    "Elixir.Regex" =>
      ~w(compile/1 compile/2 compile!/1 compile!/2 escape/1 match?/2
      named_captures/2 named_captures/3 replace/3 replace/4 run/2 run/3 scan/2 scan/3 split/2 split/3),
    "Elixir.Stream" => ~w(chunk_by/2 chunk_every/2 chunk_every/3 chunk_every/4 concat/1 concat/2
      cycle/1 dedup/1 drop/2 drop_while/2 filter/2 flat_map/2 iterate/2 map/2 reject/2
      repeatedly/1 run/1 scan/2 scan/3 take/2 take_while/2 transform/3 transform/4 transform/5
      unfold/2 uniq/1 uniq_by/2 with_index/1 with_index/2 zip/1 zip/2),
    "Elixir.String" =>
      ~w(at/2 capitalize/1 capitalize/2 codepoints/1 contains?/2 downcase/1 downcase/2
      duplicate/2 ends_with?/2 first/1 graphemes/1 last/1 length/1 match?/2 normalize/2
      pad_leading/2 pad_leading/3 pad_trailing/2 pad_trailing/3 printable?/1 printable?/2
      replace/3 replace/4 replace_leading/3 replace_prefix/3 replace_suffix/3 replace_trailing/3
      reverse/1 slice/2 slice/3 split/1 split/2 split/3 split_at/2 splitter/2 splitter/3
      starts_with?/2 to_charlist/1 to_float/1 to_integer/1 to_integer/2 trim/1 trim/2
      trim_leading/1 trim_leading/2 trim_trailing/1 trim_trailing/2 upcase/1 upcase/2 valid?/1),
    "Elixir.String.Chars" => ~w(to_string/1),
    "Elixir.Tuple" => ~w(append/2 delete_at/2 duplicate/2 insert_at/3 product/1 sum/1 to_list/1),
    "Elixir.URI" => ~w(append_path/2 append_query/2 decode/1 decode_query/1 decode_query/2
      decode_query/3 decode_www_form/1 encode/1 encode/2 encode_query/1 encode_query/2
      encode_www_form/1 merge/2 new/1 new!/1 parse/1 to_string/1),
    "Elixir.Version" => ~w(compare/2 match?/2 match?/3 parse/1 parse!/1 parse_requirement/1
      parse_requirement!/1 to_string/1),
    "Elixir.ArgumentError" => ~w(exception/1),
    "Elixir.ArithmeticError" => ~w(exception/1),
    "Elixir.KeyError" => ~w(exception/1),
    "Elixir.RuntimeError" => ~w(exception/1),
    "Elixir.Sturdy.Program" =>
      ~w(call/2 call/3 continue_as_new/1 next_signal/1 next_signal/2 now/0 parallel_map/2 sleep/1)
  }

  @instructions %{
    "apply" => "uses apply, which calls a function chosen as it runs",
    "apply_last" => "uses apply, which calls a function chosen as it runs",
    "send" => "sends a message",
    "loop_rec" => "receives messages, whose order can differ between runs",
    "wait" => "receives messages, whose order can differ between runs",
    "wait_timeout" => "receives messages, whose order can differ between runs"
  }

  @typedoc """
  A flagged operation. `module` is `nil` when the report has no modules
  for the application.
  """
  @type refusal :: %{module: String.t() | nil, lines: [pos_integer()], reason: String.t()}

  @doc """
  Checks the modules of `app`, an atom or string, in the call report.
  `allow` also permits calls to the listed modules and their nested
  modules.

  Returns `:ok` if the check passes or `{:error, refusals}` if it flags
  operations or the report contains no modules for `app`. Format each
  refusal with `format/1`.
  """
  @spec check([map()], atom() | String.t(), [module()]) :: :ok | {:error, [refusal()]}
  def check(report, app, allow \\ [])

  def check(report, app, allow) when is_atom(app), do: check(report, Atom.to_string(app), allow)

  def check(report, app, allow) when is_binary(app) do
    modules = for %{application: ^app, modules: modules} <- report, module <- modules, do: module

    case modules do
      [] ->
        {:error, [refusal(nil, [], "the call report contains no modules for #{inspect(app)}")]}

      modules ->
        check_modules(modules, allow)
    end
  end

  defp check_modules(modules, allow) do
    own = MapSet.new(modules, & &1.module)
    allowed = Enum.map(allow, &Atom.to_string/1)

    refusals =
      for module <- modules,
          refusal <- calls(module, own, allowed) ++ instructions(module),
          do: refusal

    if refusals == [], do: :ok, else: {:error, refusals}
  end

  @doc "Formats a refusal as a diagnostic."
  @spec format(refusal()) :: String.t()
  def format(%{module: nil, reason: reason}), do: reason

  def format(%{module: module, lines: lines, reason: reason}) do
    where = if lines == [], do: "", else: " (line #{Enum.join(lines, ", ")})"
    "#{display(module)}#{where}: #{reason}"
  end

  defp calls(%{module: module} = report, own, allowed) do
    for call <- report.imports ++ report.funs,
        not allowed?(call, own, allowed) do
      refusal(module, call.lines, call_reason(call))
    end
  end

  defp call_reason(%{module: "elixir_erl_pass", function: "no_parens_remote", arity: 2}) do
    "uses `x.field`, which can call a function when `x` is a module. " <>
      "Match on the map or use `Map.fetch!/2` to read a field"
  end

  defp call_reason(%{module: module, function: name, arity: arity}) do
    function = "#{name}/#{arity}"

    detail =
      cond do
        module == "erlang" and function in @erlang_runtime_state ->
          "which can differ between runs"

        module == "Elixir.Enum" and {name, arity} in @enum_random ->
          "which uses randomness"

        true ->
          "which isn't on the allowlist"
      end

    "calls #{display(module)}.#{function}, #{detail}"
  end

  defp instructions(%{module: module, instructions: instructions}) do
    for %{name: name, lines: lines} <- instructions,
        reason = @instructions[name],
        do: refusal(module, lines, reason)
  end

  defp refusal(module, lines, reason), do: %{module: module, lines: lines, reason: reason}

  defp allowed?(%{module: "Elixir.Enum", function: name, arity: arity}, _own, _allowed)
       when {name, arity} in @enum_random,
       do: false

  defp allowed?(%{module: "erlang"} = call, _own, _allowed), do: builtin?(call)

  defp allowed?(%{module: module} = call, own, allowed) do
    MapSet.member?(own, module) or builtin?(call) or
      Enum.any?(allowed, &(module == &1 or String.starts_with?(module, &1 <> ".")))
  end

  defp builtin?(%{module: module, function: name, arity: arity}),
    do: "#{name}/#{arity}" in Map.get(@builtins, module, [])

  defp display("Elixir." <> name), do: name
  defp display(module), do: ":" <> module
end
