defmodule Platform.Federation.ScriptResults do
  @moduledoc """
  Tells a Codex agent how to read Burrow's results in a script (task 01a2adc5).

  Codex can let its model call tools from JavaScript. The script gets the plain
  MCP result, and ours is JSON text in `content[0].text`; there is no
  `structuredContent`. A script that looked there found nothing, without an
  error, and its agent answered the same message twice. An `isError` result
  doesn't throw there either, so it reads as "nothing" too.

  The hint goes out in the answer to MCP `initialize`
  (`PlatformWeb.MCPController`), as part of its `instructions`. Codex puts those
  in front of the description of every tool of the server that a script can look
  up (measured with Codex 0.162.0). It is not in the first request when the
  tools are loaded on demand.

  Codex names itself in `initialize`, whoever pays for it and wherever it runs:
  it connects to Burrow directly, not through burrow-cli. Every other program is
  answered as before.
  """

  @codex "codex-mcp-client"

  @hint "In a script, Burrow's results are JSON text: check `r.isError` first, " <>
          "then `JSON.parse(r.content[0].text)`."

  @doc "The sentence itself."
  @spec hint() :: String.t()
  def hint, do: @hint

  @doc """
  The sentence for a client that said it is Codex in the `params` of
  `initialize`, else nil.
  """
  @spec instructions(term()) :: String.t() | nil
  def instructions(%{"clientInfo" => %{"name" => @codex}}), do: @hint
  def instructions(_params), do: nil
end
