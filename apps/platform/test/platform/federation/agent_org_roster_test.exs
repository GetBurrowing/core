defmodule Platform.Federation.AgentOrgRosterTest do
  @moduledoc """
  Provisioning stamps the agent's org and the auto-roster stays inside it
  (task 01a23366 stage 2).

  The rule itself (which org pairs are admissible) is pinned by the test
  "agent org rule nil table" in `Platform.Chat.AgentOrgRuleTest`; this file
  only proves the wiring: provisioning resolves and stamps the org, the
  roster reads its channels through `Chat.list_spaces/1`, `roster: :none`
  skips it, and an org the actor does not belong to is refused.
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.Access.Scope
  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat
  alias Platform.Chat.{Participant, Space}
  alias Platform.Federation
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias Platform.TenancyFixtures

  setup do
    n = System.unique_integer([:positive])
    org_a = TenancyFixtures.tenant_org_id("roster-org-a-#{n}")
    org_b = TenancyFixtures.tenant_org_id("roster-org-b-#{n}")

    %{
      org_a: org_a,
      org_b: org_b,
      a_channels: [channel!(org_a, "a-one"), channel!(org_a, "a-two")],
      b_channel: channel!(org_b, "b-one"),
      no_org_channel: channel!(nil, "no-org"),
      member_a: member!(org_a)
    }
  end

  test "an agent created in org A is not rostered into org B's channels", ctx do
    {:ok, agent, _runtime, _token} =
      Federation.provision_agent_runtime(scope_for(ctx.member_a), agent_attrs(), runtime_attrs())

    assert agent.org_id == ctx.org_a

    # Positive control: the roster ran, and placed the agent in A's channels.
    for space <- ctx.a_channels do
      assert Chat.get_space_agent(space.id, agent.id), "missing from A channel #{space.slug}"
    end

    refute Chat.get_space_agent(ctx.b_channel.id, agent.id)
    refute Chat.get_space_agent(ctx.no_org_channel.id, agent.id)
  end

  test "with roster: :none the agent is rostered nowhere", ctx do
    {:ok, quiet, _runtime, _token} =
      Federation.provision_agent_runtime(
        scope_for(ctx.member_a),
        agent_attrs(),
        runtime_attrs(),
        roster: :none
      )

    # Positive control: a sibling provisioned by default in the same org IS
    # in A's channels.
    {:ok, loud, _runtime, _token} =
      Federation.provision_agent_runtime(scope_for(ctx.member_a), agent_attrs(), runtime_attrs())

    assert quiet.org_id == ctx.org_a
    assert participant_rows(quiet.id) == []

    assert Enum.sort(Enum.map(participant_rows(loud.id), & &1.space_id)) ==
             Enum.sort(Enum.map(ctx.a_channels, & &1.id))
  end

  test "an explicit org the actor is not a member of is refused and leaves no rows", ctx do
    attrs = agent_attrs()
    runtime = runtime_attrs()

    assert {:error, :org_not_permitted} =
             Federation.provision_agent_runtime(scope_for(ctx.member_a), attrs, runtime,
               org_id: ctx.org_b
             )

    assert Repo.all(from(r in AgentRuntime, where: r.runtime_id == ^runtime.runtime_id)) == []
    refute Repo.get_by(Agent, slug: attrs.slug)

    # A malformed org id is refused the same way, not raised on.
    assert {:error, :org_not_permitted} =
             Federation.provision_agent_runtime(scope_for(ctx.member_a), attrs, runtime,
               org_id: "not-a-uuid"
             )

    assert Repo.all(from(r in AgentRuntime, where: r.runtime_id == ^runtime.runtime_id)) == []

    # Positive control: the same call naming the actor's own org succeeds.
    assert {:ok, agent, _runtime, _token} =
             Federation.provision_agent_runtime(
               ctx.member_a.id,
               agent_attrs(),
               runtime_attrs(),
               org_id: ctx.org_a
             )

    assert agent.org_id == ctx.org_a
  end

  test "an org_id inside agent_attrs does not bypass the membership check", ctx do
    {:ok, agent, _runtime, _token} =
      Federation.provision_agent_runtime(
        scope_for(ctx.member_a),
        Map.put(agent_attrs(), :org_id, ctx.org_b),
        runtime_attrs()
      )

    assert agent.org_id == ctx.org_a
    refute Chat.get_space_agent(ctx.b_channel.id, agent.id)
  end

  test "an owner with no org gets no channels (fail closed)", ctx do
    lone = user!()

    {:ok, agent, _runtime, _token} =
      Federation.provision_agent_runtime(lone.id, agent_attrs(), runtime_attrs())

    assert agent.org_id == nil
    assert participant_rows(agent.id) == []
    refute Chat.get_space_agent(ctx.no_org_channel.id, agent.id)
  end

  test "list_spaces and count_spaces agree on org_id, and org_id: nil is the no-org spaces",
       ctx do
    a_listed = Chat.list_spaces(kind: "channel", org_id: ctx.org_a)

    assert Enum.sort(Enum.map(a_listed, & &1.id)) ==
             Enum.sort(Enum.map(ctx.a_channels, & &1.id))

    assert Chat.count_spaces(kind: "channel", org_id: ctx.org_a) == 2
    assert Federation.roster_channel_count(ctx.org_a) == 2
    assert Federation.roster_channel_count(ctx.org_b) == 1

    nil_listed = Chat.list_spaces(kind: "channel", org_id: nil)
    nil_ids = Enum.map(nil_listed, & &1.id)

    assert ctx.no_org_channel.id in nil_ids
    assert Enum.all?(nil_listed, &is_nil(&1.org_id))
    refute ctx.b_channel.id in nil_ids
    refute Enum.any?(ctx.a_channels, &(&1.id in nil_ids))
    assert Chat.count_spaces(kind: "channel", org_id: nil) == length(nil_listed)
  end

  defp channel!(org_id, label) do
    %Space{}
    |> Space.changeset(%{
      name: "Roster #{label}",
      slug: "roster-#{label}-#{System.unique_integer([:positive])}",
      kind: "channel",
      org_id: org_id
    })
    |> Repo.insert!()
  end

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "org-roster-#{n}@example.com",
      name: "Org Roster #{n}",
      oidc_sub: "oidc-org-roster-#{n}"
    })
  end

  defp member!(org_id) do
    user = user!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: "admin"})
    |> Repo.insert!()

    user
  end

  defp scope_for(user), do: user.id |> Accounts.get_user() |> Scope.for_user()

  defp agent_attrs do
    n = System.unique_integer([:positive])
    %{slug: "org-roster-agent-#{n}", name: "Org Roster Agent #{n}", status: "active"}
  end

  defp runtime_attrs do
    %{runtime_id: "org-roster-rt-#{System.unique_integer([:positive])}", transport: "websocket"}
  end

  defp participant_rows(agent_id) do
    Repo.all(
      from(p in Participant,
        where: p.participant_type == "agent" and p.participant_id == ^agent_id
      )
    )
  end
end
