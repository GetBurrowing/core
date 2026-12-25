defmodule PlatformWeb.RuntimeCatchUpController do
  @moduledoc """
  `GET /api/runtime/catch_up`: the messages the runtime's agent had already
  received and still owes an answer, as plain text (task 01a2ac7d,
  `Platform.Chat.CatchUp`). Called by the agent host's hook after a Claude
  agent's conversation was shortened; an address and not a tool, because a tool
  would be in every request and cost tokens.

  Behind the `:mcp` pipeline (`PlatformWeb.Plugs.RuntimeBearerAuth`), so it is
  about the agent whose own token asks. No parameter selects another. Read-only.
  """

  use PlatformWeb, :controller

  alias Platform.Agents.AgentRuntime
  alias Platform.Chat.CatchUp

  def show(%Plug.Conn{assigns: %{runtime: %AgentRuntime{} = runtime}} = conn, _params),
    do: text(conn, CatchUp.text(runtime))
end
