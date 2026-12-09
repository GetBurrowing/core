defmodule Platform.Chat.AgentOrgRule do
  @moduledoc """
  The one rule for whether an agent may be in, or be brought into, a space,
  judged by the two organisations (task 01a23366).

  Every caller that places or offers an agent in a space (the auto-roster,
  summon-by-mention, the @ picker, the cross-org report) asks this module.
  None of them compares org ids itself. The public entry points are
  `Platform.Chat.agent_org_admissible?/2` and
  `Platform.Chat.scope_agents_to_space_org/2`, which delegate here.

  The nil table is the whole rule:

  | agent org                         | space org          | admissible |
  |-----------------------------------|--------------------|------------|
  | nil (legacy, predates the column) | any org            | true       |
  | nil                               | nil (no-org space) | true       |
  | A                                 | A                  | true       |
  | A                                 | B                  | false      |
  | A                                 | nil (no-org space) | false      |

  The match is exact: an agent of the root org is NOT admissible in a tenant
  org's space. A legacy agent (`agents.org_id` nil) stays unscoped
  everywhere, so nothing that existed before the column changes.

  The agent's org is `agents.org_id` only. Two other derivations are
  deliberately not consulted: the owner's primary membership
  (`Platform.Access.Caps.owner/1`), which moves and is ambiguous across orgs,
  and the tool-surface tenant pin in `agents.metadata["org_id"]`, which
  governs tool filters, not placement.

  The boolean form and the query form are pinned to each other by the test
  "agent org rule nil table", which runs every row above through both.
  """

  import Ecto.Query, only: [where: 3]

  @doc """
  Whether an agent whose org is `agent_org_id` may be in a space whose org is
  `space_org_id`. See the nil table in the moduledoc.
  """
  @spec admissible?(binary() | nil, binary() | nil) :: boolean()
  def admissible?(nil, _space_org_id), do: true
  def admissible?(agent_org_id, agent_org_id) when is_binary(agent_org_id), do: true
  def admissible?(_agent_org_id, _space_org_id), do: false

  @doc """
  Narrow an agents query (whose first binding is the agent) to the agents
  admissible in a space whose org is `space_org_id`.

    * space org X: `is_nil(a.org_id) or a.org_id == ^X`
    * space org nil: `is_nil(a.org_id)`
  """
  @spec scope_agents(Ecto.Queryable.t(), binary() | nil) :: Ecto.Query.t()
  def scope_agents(query, nil), do: where(query, [a], is_nil(a.org_id))

  def scope_agents(query, space_org_id) when is_binary(space_org_id),
    do: where(query, [a], is_nil(a.org_id) or a.org_id == ^space_org_id)
end
