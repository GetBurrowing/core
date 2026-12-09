defmodule Platform.Chat.AgentOrgRuleTest do
  @moduledoc """
  The agent-to-space org rule (task 01a23366 stage 1). Later stages that
  place or offer agents rely on this test by name, "agent org rule nil
  table", rather than re-deriving the table.
  """
  use Platform.DataCase, async: true

  import Ecto.Query, only: [from: 2]

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Repo
  alias Platform.TenancyFixtures

  # {label, agent org, space org, admissible}; :a and :b stand for two
  # distinct real orgs, nil is nil. Mirrors the moduledoc table of
  # Platform.Chat.AgentOrgRule row for row.
  @nil_table [
    {"legacy agent, org space", nil, :a, true},
    {"legacy agent, no-org space", nil, nil, true},
    {"org agent, same org space", :a, :a, true},
    {"org agent, other org space", :a, :b, false},
    {"org agent, no-org space", :a, nil, false}
  ]

  test "agent org rule nil table" do
    orgs = %{
      a: TenancyFixtures.tenant_org_id("agent-org-rule-a"),
      b: TenancyFixtures.tenant_org_id("agent-org-rule-b")
    }

    resolve = fn
      nil -> nil
      key -> Map.fetch!(orgs, key)
    end

    for {{label, agent_key, space_key, expected}, n} <- Enum.with_index(@nil_table) do
      agent = insert_agent!(resolve.(agent_key), n)
      # The row really carries the org the table names.
      assert Repo.get!(Agent, agent.id).org_id == resolve.(agent_key), label

      space_org_id = resolve.(space_key)

      assert Chat.agent_org_admissible?(agent.org_id, space_org_id) == expected,
             "admissible?/2 disagrees with the table on: #{label}"

      scoped_ids =
        from(a in Agent, where: a.id == ^agent.id)
        |> Chat.scope_agents_to_space_org(space_org_id)
        |> Repo.all()
        |> Enum.map(& &1.id)

      assert scoped_ids == if(expected, do: [agent.id], else: []),
             "scope_agents/2 disagrees with the table on: #{label}"
    end
  end

  defp insert_agent!(org_id, n) do
    %Agent{}
    |> Agent.changeset(%{
      slug: "agent-org-rule-#{n}-#{System.unique_integer([:positive])}",
      name: "Agent Org Rule #{n}",
      status: "active",
      org_id: org_id
    })
    |> Repo.insert!()
  end
end
