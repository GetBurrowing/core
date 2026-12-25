defmodule Platform.Hosting.ReturnTo do
  @moduledoc """
  Whether a path may be handed out as a way back to this install (task
  01a29583 stage 4): the `return_to` Burrow Cloud leads a buyer back to, and
  the `to` of `/hosting/credits/returned`.

  A path is looked at as it is AND after each decoding, because it is carried
  inside another address: `/%2F/host` is `///host` one step later, and
  `/a?to=%252F%252Fhost` two steps later. At every step it must start with one
  `/` and hold no `//`, no backslash, no whitespace and no control character. More
  than four steps is nobody's path and is refused. At most 512 bytes,
  Burrow Cloud's own limit.
  """

  @max_bytes 512
  @max_steps 4

  @doc "The path when it is safe, else `:error`."
  @spec safe(term()) :: {:ok, String.t()} | :error
  def safe(path) when is_binary(path) and byte_size(path) <= @max_bytes,
    do: if(plain?(path, @max_steps), do: {:ok, path}, else: :error)

  def safe(_path), do: :error

  defp plain?(_path, 0), do: false

  defp plain?(path, steps) do
    local?(path) and
      case URI.decode(path) do
        ^path -> true
        decoded -> plain?(decoded, steps - 1)
      end
  end

  defp local?(path) do
    String.valid?(path) and String.starts_with?(path, "/") and
      not String.contains?(path, ["//", "\\"]) and
      not String.match?(path, ~r/[\p{Cc}\s]/u)
  end

  @doc "`path` with `credits=<word>` in its query, before any fragment; an earlier one is replaced."
  @spec with_credits(String.t(), String.t()) :: String.t()
  def with_credits(path, word) do
    uri = URI.parse(path)

    query =
      (uri.query || "")
      |> URI.query_decoder()
      |> Enum.reject(&match?({"credits", _}, &1))
      |> Kernel.++([{"credits", word}])
      |> URI.encode_query()

    URI.to_string(%{uri | query: query})
  end
end
