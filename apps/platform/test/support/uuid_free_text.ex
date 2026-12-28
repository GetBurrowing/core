defmodule Platform.UuidFreeText do
  @moduledoc """
  Test support: takes whole UUIDs out of a text before a test refutes a
  short forbidden text in it.

  A random UUID is made of digits and the letters a to f, so it can contain
  a short text such as "5521" or "beef" by chance. A check like
  `refute text =~ "5521"` then goes red although nothing leaked. Removing
  the ids first keeps the check and takes the chance away.

  Only whole UUIDs (8-4-4-4-12 lowercase hex) are removed, nothing shorter.
  A test that uses this must first check, by its own means, anything it
  needs to know about the ids themselves.
  """

  @uuid ~r/[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}/

  @doc """
  `text` with every whole UUID removed, except the ids listed under
  `:keep` (ids the test itself chose and wants the check to see).
  """
  @spec strip(String.t(), keep: [String.t()]) :: String.t()
  def strip(text, opts \\ []) when is_binary(text) do
    keep = Keyword.get(opts, :keep, [])
    Regex.replace(@uuid, text, fn id -> if id in keep, do: id, else: "" end)
  end
end
