defmodule Platform.Access.Tools do
  @moduledoc """
  One permission decision for the MCP catalogue and direct tool calls.

  The runtime's ordered profile is stored in `access_runtime_profiles`.
  A missing profile row fails closed.

  A vendor support agent's runtime (task 01a232d8 stage 3, ADR 0064) holds
  no tool at all once its session has ended or passed `not_after`, and
  never the tools `Platform.SupportAccess.AgentTools` withholds.
  """

  alias Platform.Access
  alias Platform.Access.{RuntimeProfiles, Scope, ToolPermissions}
  alias Platform.Agents.AgentRuntime
  alias Platform.Experiments.{Subject, Surfaces}
  alias Platform.Federation.ToolSurface

  @profile_surface "agents.tool_profile"

  @spec effective_tools(AgentRuntime.t()) :: [map()]
  def effective_tools(%AgentRuntime{} = runtime) do
    profile = RuntimeProfiles.get(runtime)
    scope = Scope.for_runtime(runtime, profile)

    runtime
    |> RuntimeProfiles.tool_profile(profile)
    |> profile_arm(runtime)
    |> ToolSurface.list_tools()
    |> Enum.filter(fn tool ->
      discoverable?(scope, tool.name)
    end)
    |> support_agent_filter(runtime)
  end

  defp support_agent_filter(tools, runtime) do
    case Platform.SupportAccess.runtime_session(runtime) do
      nil ->
        tools

      session ->
        if Platform.SupportAccess.Session.active?(session, DateTime.utc_now()),
          do: Enum.reject(tools, &Platform.SupportAccess.AgentTools.excluded?(&1.name)),
          else: []
    end
  end

  defp discoverable?(scope, name) do
    primary = ToolPermissions.for_tool(name)
    delegated = ToolPermissions.delegated_for_tool(name)

    Access.holds_anywhere?(scope, primary) or delegated?(scope, primary, delegated)
  end

  defp delegated?(
         %Scope{own_cap: %Scope{} = own, owner_cap: %Scope{} = owner} = scope,
         primary,
         delegated
       )
       when is_binary(primary) and is_binary(delegated) do
    not Scope.guest?(owner) and not Access.locked?(scope, delegated) and
      Access.holds_anywhere?(own, delegated) and
      (Access.holds_anywhere?(owner, delegated) or Access.holds_anywhere?(owner, primary))
  end

  defp delegated?(_, _, _), do: false

  @spec tool_names(AgentRuntime.t()) :: [String.t()]
  def tool_names(runtime), do: runtime |> effective_tools() |> Enum.map(& &1.name)

  @spec authorize(String.t(), AgentRuntime.t()) :: :ok | {:error, :forbidden}
  def authorize(name, %AgentRuntime{} = runtime) when is_binary(name) do
    if name in tool_names(runtime), do: :ok, else: {:error, :forbidden}
  end

  def authorize(_name, _runtime), do: {:error, :forbidden}

  defp profile_arm(stored, %AgentRuntime{agent_id: agent_id}) when is_binary(agent_id) do
    case Surfaces.resolve(@profile_surface, @profile_surface, Subject.new("agent", agent_id)) do
      {:variant, _, _, %{"modules" => modules}} ->
        Enum.filter(stored, &(&1 in modules))

      {:default, %{"modules" => modules}} ->
        Enum.filter(stored, &(&1 in modules))

      _ ->
        stored
    end
  end

  defp profile_arm(stored, _runtime), do: stored
end
