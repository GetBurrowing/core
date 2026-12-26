defmodule Platform.LogShape do
  @moduledoc """
  What a value looks like, for a log line that must not hold the value itself.

      Logger.warning("[X] unexpected answer: \#{LogShape.of(answer)}")
      # [X] unexpected answer: map(content=list(2) model=string(9 bytes))

  Tool arguments, model answers and provider errors carry what people and
  agents wrote. `of/1` keeps what helps to find a fault: type, size, the names
  of a map's keys, atoms, the kind of an exception and, inside a tuple, numbers
  such as a status code (`{:http_error, 429, string(52 bytes)}`). It never
  returns a string, a number an argument had, or an exception's message, and it
  never raises.
  """

  # The fixed answers of a sign-in provider (RFC 6749, OpenID Connect): they say
  # whether a person has to sign in again or a setting is wrong.
  @sign_in_codes ~w(invalid_request invalid_client invalid_grant unauthorized_client
                    unsupported_grant_type invalid_scope access_denied server_error
                    temporarily_unavailable login_required consent_required
                    interaction_required)

  @max_keys 20
  @max_depth 3

  @spec of(term()) :: String.t()
  def of(term), do: shape(term, 0)

  defp shape(term, _depth) when is_boolean(term), do: "boolean"
  defp shape(term, _depth) when is_atom(term), do: inspect(term)
  defp shape(term, _depth) when is_binary(term), do: "string(#{byte_size(term)} bytes)"
  defp shape(term, _depth) when is_bitstring(term), do: "bitstring"
  defp shape(term, _depth) when is_integer(term), do: "integer"
  defp shape(term, _depth) when is_float(term), do: "float"

  defp shape(term, _depth) when is_list(term) do
    if List.improper?(term), do: "list(improper)", else: "list(#{length(term)})"
  end

  defp shape(term, depth) when is_tuple(term) do
    if depth < @max_depth and tuple_size(term) <= 6 do
      "{" <> Enum.map_join(Tuple.to_list(term), ", ", &element(&1, depth + 1)) <> "}"
    else
      "tuple(#{tuple_size(term)})"
    end
  end

  # Which fields were refused and by which rule, never what was in them.
  defp shape(%Ecto.Changeset{errors: errors}, _depth) do
    "changeset(" <>
      Enum.map_join(errors, " ", fn {field, {_message, opts}} ->
        rule = opts[:validation] || opts[:constraint]
        "#{field}=#{if is_atom(rule) and rule != nil, do: rule, else: "invalid"}"
      end) <> ")"
  end

  defp shape(%Postgrex.Error{postgres: %{code: code}}, _depth) when is_atom(code),
    do: "Postgrex.Error(#{inspect(code)})"

  # An HTTP client's error with the answer in it: the status.
  defp shape(%module{__exception__: true, response: %{status: status}}, _depth)
       when is_integer(status),
       do: "#{inspect(module)}(#{status})"

  # `:timeout`, `:econnrefused` and the like say what went wrong.
  defp shape(%module{__exception__: true, reason: reason}, _depth)
       when is_atom(reason) and not is_nil(reason),
       do: "#{inspect(module)}(#{inspect(reason)})"

  defp shape(%module{}, _depth), do: inspect(module)

  defp shape(term, 0) when is_map(term) do
    {named, unnamed} =
      term
      |> Enum.map(fn {key, value} -> {key_name(key), value} end)
      |> Enum.split_with(&named?/1)

    shown =
      named
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.take(@max_keys)
      |> Enum.map(fn
        {"error", code} when code in @sign_in_codes -> "error=#{code}"
        {name, value} -> "#{name}=#{shape(value, 1)}"
      end)

    left_out = length(unnamed) + max(length(named) - @max_keys, 0)
    more = if left_out > 0, do: ["+#{left_out} keys"], else: []

    "map(" <> Enum.join(shown ++ more, " ") <> ")"
  end

  defp shape(term, _depth) when is_map(term), do: "map(#{map_size(term)} keys)"
  defp shape(term, _depth) when is_function(term), do: "function"
  defp shape(term, _depth) when is_pid(term), do: "pid"
  defp shape(_term, _depth), do: "other"

  defp element(term, _depth) when is_number(term), do: inspect(term)
  defp element(%{} = term, 1) when not is_struct(term), do: shape(term, 0)
  defp element(term, depth), do: shape(term, depth)

  # The caller picks the keys too, so a key is only named when it reads like one.
  defp key_name(key) when is_atom(key), do: key_name(Atom.to_string(key))

  defp key_name(key) when is_binary(key),
    do: if(key =~ ~r/\A[A-Za-z_][A-Za-z0-9_.-]{0,39}\z/, do: key)

  defp key_name(_key), do: nil

  defp named?({name, _value}), do: name != nil
end
