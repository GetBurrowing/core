defmodule PlatformWeb.RuntimeSocket do
  @moduledoc """
  Phoenix Socket for external agent runtimes.

  Authenticates via runtime_id + token, then allows the runtime
  to join its channel for bidirectional communication.
  """
  use Phoenix.Socket

  alias Platform.Federation
  alias Platform.Agents.AgentRuntime

  channel "runtime:*", PlatformWeb.RuntimeChannel
  channel "runtime_host:*", PlatformWeb.RuntimeHostChannel
  # Opt-in remote terminal (task 01a17b17). Its own topic: terminal bytes never
  # ride `runtime:*`.
  channel "terminal:*", PlatformWeb.TerminalCliChannel

  # Only an active runtime bound to an agent may connect. A runtime whose
  # agent_id is NULL lost its agent (task 01a1b34b) and its token is refused.
  @impl true
  def connect(%{"runtime_id" => runtime_id, "token" => token}, socket, _connect_info) do
    with %AgentRuntime{status: "active", agent_id: agent_id} = runtime
         when is_binary(agent_id) <-
           Federation.get_runtime_by_runtime_id(runtime_id),
         true <- AgentRuntime.verify_token(token, runtime.auth_token_hash),
         # A vendor support agent's runtime only while its session is active
         # (task 01a232d8 stage 3, ADR 0064).
         true <- Platform.SupportAccess.runtime_allowed?(runtime) do
      socket =
        socket
        |> assign(:runtime_id, runtime.runtime_id)
        |> assign(:runtime_pk, runtime.id)
        |> assign(:agent_id, runtime.agent_id)

      {:ok, socket}
    else
      _ -> :error
    end
  end

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "runtime:#{socket.assigns.runtime_id}"
end
