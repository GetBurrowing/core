defmodule PlatformWeb.AgentSignInPath do
  @moduledoc """
  Where "Log in" goes for a native agent, one rule for every place that offers
  it: the agent list, the reply-failure row in chat, the Inbox notice and the
  login panel on the agent's page (task 01a29f4c).

    * the Burrow agent: Connect your AI (`/setup/connect-ai`), which signs it
      in with either subscription;
    * any other Codex agent: its own ChatGPT sign-in page
      (`PlatformWeb.AgentChatgptLoginLive`);
    * everyone else: the agent's page, whose login steps are Claude's.

  The path only. Each page checks who may be there.
  """
  use PlatformWeb, :verified_routes

  alias Platform.Agents.{Agent, AgentRuntime, Burrow, NativeAgents}

  @doc "The path for `agent`, whose harness is read from its runtime."
  @spec path(Agent.t()) :: String.t()
  def path(%Agent{} = agent) do
    case NativeAgents.get_managed_runtime(agent) do
      %AgentRuntime{harness: harness} -> path(agent, harness)
      nil -> path(agent, nil)
    end
  end

  @doc "`path/1` for a caller that already knows the harness."
  @spec path(Agent.t(), String.t() | nil) :: String.t()
  def path(%Agent{} = agent, harness) do
    cond do
      Burrow.burrow?(agent) -> ~p"/setup/connect-ai"
      harness == "codex" -> ~p"/control/#{agent.slug}/chatgpt-login"
      true -> ~p"/control/#{agent.slug}"
    end
  end
end
