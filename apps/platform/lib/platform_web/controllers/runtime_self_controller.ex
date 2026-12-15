defmodule PlatformWeb.RuntimeSelfController do
  @moduledoc """
  `GET /api/runtime/self`: tells a runtime who owns it (task 01a27a49).

  A runtime joining a local agent harness needs to know whose Burrow user id
  to trust, so that the owner's own messages are framed as trusted rather
  than wrapped as untrusted text. Core is the authority on who owns a
  runtime, so the answer comes from here, keyed on the runtime token the
  caller already holds.

  The route sits behind the `:mcp` pipeline (`PlatformWeb.Plugs.RuntimeBearerAuth`),
  which admits only an active runtime bound to an agent and assigns it to
  `conn.assigns.runtime`. The response is exactly `runtime_id`, `agent_id`
  and `owner_user_id` of THAT runtime; no request parameter can select a
  different one. It never carries the token hash, metadata, display name or
  status. `owner_user_id` is rendered as null when the row has none.

  Read-only.
  """

  use PlatformWeb, :controller

  alias Platform.Agents.AgentRuntime

  def show(%Plug.Conn{assigns: %{runtime: %AgentRuntime{} = runtime}} = conn, _params) do
    json(conn, %{
      runtime_id: runtime.runtime_id,
      agent_id: runtime.agent_id,
      owner_user_id: runtime.owner_user_id
    })
  end
end
