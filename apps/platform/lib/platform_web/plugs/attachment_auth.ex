defmodule PlatformWeb.Plugs.AttachmentAuth do
  @moduledoc """
  Dual-auth plug for attachment reads (ADR 0039 phase 3).

  A request is authorized as one of two principals:

    - Bearer token matching an active `AgentRuntime` bound to an agent →
      `{:runtime, runtime}`
    - Session cookie with `current_user_id` → `{:user, user_id}`

  The resolved principal is assigned to `conn.assigns.principal`. Downstream
  controllers use it to check space membership against the attachment's
  `space_id`. Bearer failures return `401 JSON`; session failures redirect
  to `/auth/login` (preserving the pre-ADR-0039 browser behaviour).
  """

  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  alias Platform.Accounts
  alias Platform.Agents.AgentRuntime
  alias Platform.Repo

  def init(opts), do: opts

  def call(conn, _opts) do
    case authorization_header(conn) do
      "Bearer " <> token when token != "" ->
        authenticate_bearer(conn, token)

      _ ->
        authenticate_session(conn)
    end
  end

  defp authorization_header(conn) do
    case get_req_header(conn, "authorization") do
      [header | _] -> header
      _ -> nil
    end
  end

  defp authenticate_bearer(conn, token) do
    case lookup_runtime(token) do
      # An active runtime with no agent (task 01a1b34b) is refused.
      %AgentRuntime{status: "active", agent_id: agent_id} = runtime
      when is_binary(agent_id) ->
        conn
        |> assign(:runtime, runtime)
        |> assign(:principal, {:runtime, runtime})

      _ ->
        unauthorized_json(conn)
    end
  end

  defp authenticate_session(conn) do
    with user_id when is_binary(user_id) <- get_session(conn, :current_user_id),
         %_{archived_at: nil} = user <- Accounts.get_user(user_id),
         # Vendor support user (task 01a1b362 stage 1, ADR 0059).
         true <-
           Platform.SupportAccess.session_allows?(user, get_session(conn, :support_session_id)) do
      conn
      |> assign(:current_user, user)
      |> assign(:principal, {:user, user.id})
    else
      %_{archived_at: %DateTime{}} ->
        # Stage 5: an in-flight attachment fetch from a session whose
        # user was archived mid-flight must not keep pulling bytes.
        # Drop the session and redirect same as any missing user.
        conn
        |> configure_session(drop: true)
        |> redirect(to: "/auth/login")
        |> halt()

      _ ->
        conn
        |> redirect(to: "/auth/login")
        |> halt()
    end
  end

  defp lookup_runtime(token) do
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

  defp unauthorized_json(conn) do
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
