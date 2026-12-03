defmodule PlatformWeb.Plugs.RuntimeBearerAuth do
  @moduledoc """
  Authenticates a request against a federated `AgentRuntime` via a Bearer token.

  The raw token is SHA256-hashed and compared against `AgentRuntime.auth_token_hash`.
  Only runtimes in the `active` status that are bound to an agent are
  accepted; an active runtime whose `agent_id` is NULL lost its agent (task
  01a1b34b) and is refused. On success the runtime is
  assigned to `conn.assigns.runtime`. On failure the connection is halted with
  `401 Unauthorized` and a JSON-RPC style error body.
  """

  import Plug.Conn

  alias Platform.Agents.AgentRuntime
  alias Platform.Repo

  def init(opts), do: opts

  def call(conn, _opts) do
    with [auth_header] <- get_req_header(conn, "authorization"),
         "Bearer " <> token <- auth_header,
         %AgentRuntime{status: "active", agent_id: agent_id} = runtime
         when is_binary(agent_id) <- lookup_runtime(token) do
      assign(conn, :runtime, runtime)
    else
      _ -> unauthorized(conn)
    end
  end

  defp lookup_runtime(token) when is_binary(token) and token != "" do
    hash = AgentRuntime.hash_token(token)

    # A vendor support agent's runtime only while its session is active
    # (task 01a232d8 stage 3, ADR 0064), whether or not the sweeper has run.
    case Repo.get_by(AgentRuntime, auth_token_hash: hash) do
      %AgentRuntime{} = runtime ->
        if Platform.SupportAccess.runtime_allowed?(runtime), do: runtime, else: nil

      nil ->
        nil
    end
  end

  defp lookup_runtime(_), do: nil

  defp unauthorized(conn) do
    body =
      Jason.encode!(%{
        jsonrpc: "2.0",
        error: %{code: -32000, message: "unauthorized"}
      })

    conn
    |> put_resp_content_type("application/json")
    |> send_resp(401, body)
    |> halt()
  end
end
