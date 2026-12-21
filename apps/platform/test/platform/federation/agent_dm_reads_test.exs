defmodule Platform.Federation.AgentDmReadsTest do
  @moduledoc """
  An agent reads the DMs it is in, whoever opened them (legacypie,
  2026-12-21). A runtime's Scope is capped by its owner's, and a person only
  reaches the DMs they are a party to, so before this test every DM between
  the agent and anyone but its owner read as `restricted: true` in
  `space_list`, `space_get_messages` refused it and `Platform.Access.check/3`
  denied the attachments in it, while the channel still pushed the text.
  """
  use Platform.DataCase, async: false
  import Platform.ExternalUserFixtures
  import Platform.TenancyFixtures
  alias Platform.Access
  alias Platform.Access.{RuntimeProfiles, Scope}
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat
  alias Platform.Federation.ToolSurface
  alias Platform.Repo

  setup do
    owner = create_user!()
    other = create_user!()
    org = Platform.Tenancy.get_org!(acme_org_id())
    plain_member!(owner, org)
    plain_member!(other, org)

    agent =
      Repo.insert!(%Agent{
        slug: "dm-reads-#{System.unique_integer([:positive])}",
        name: "Agent",
        status: "active"
      })

    rt =
      Repo.insert!(%AgentRuntime{
        agent_id: agent.id,
        owner_user_id: owner.id,
        runtime_id: "dm-reads-#{System.unique_integer([:positive])}",
        status: "active"
      })

    {:ok, _profile} =
      RuntimeProfiles.create_for_runtime(rt, AgentRuntime.default_tool_profile(), nil)

    {:ok, dm} = Chat.find_or_create_dm(other.id, "agent", agent.id)
    [p] = Chat.list_participants(dm.id, participant_type: "user")
    marker = "dmreadsmarker#{System.unique_integer([:positive])}"
    post!(dm.id, p.id, marker)

    %{context: %{agent_id: agent.id, runtime_id: rt.runtime_id}, rt: rt, dm: dm, marker: marker}
  end

  test "a DM with someone other than the owner is readable", %{
    context: context,
    rt: rt,
    dm: dm,
    marker: marker
  } do
    scope = Scope.for_runtime(rt)
    assert Access.can?(scope, "chat.read", dm.id)
    assert :ok = Access.check(scope, "chat.read", {:space, dm.id})

    assert {:ok, %{spaces: rows}} = ToolSurface.execute("space_list", %{}, context)
    row = Enum.find(rows, &(&1.id == dm.id))
    assert row, "the DM is on the agent's roster"
    refute Map.get(row, :restricted), "the DM must not read as restricted"

    assert {:ok, got} = ToolSurface.execute("space_get_messages", %{"space_id" => dm.id}, context)
    assert inspect(got) =~ marker
  end

  test "a space the agent is not in stays out of reach", %{context: context, rt: rt} do
    org = Platform.Tenancy.get_org!(acme_org_id())
    elsewhere = channel!(%{org_id: org.id, description: "not the agent's"})
    scope = Scope.for_runtime(rt)
    refute Access.can?(scope, "chat.read", elsewhere.id)

    assert {:error, _} =
             ToolSurface.execute("space_get_messages", %{"space_id" => elsewhere.id}, context)
  end
end
