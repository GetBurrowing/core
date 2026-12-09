defmodule Platform.Agents.CrossOrgReport do
  @moduledoc """
  A read-only inventory, for install operators, of agents sitting in channels
  their organisation does not own (task 01a23366 stage 4). Nothing here
  writes; nothing is removed automatically.

  Rows come from `Platform.Chat.list_agent_participations/0` (agent
  participants of non-archived `channel` and `group` spaces) and fall into
  two sections:

    * `outside_org/0`: rows the agent/space org rule does NOT admit
      (`Platform.Chat.agent_org_admissible?/2`). That rule, defined in
      `Platform.Chat.AgentOrgRule`, is the only test applied. On an install
      where every placement went through the org-scoped roster and summon
      paths this section is empty; a row here came from something that
      bypassed them.
    * `unrecorded/0`: rows whose agent has no recorded org (`agents.org_id`
      nil, a legacy agent). The rule admits every one of these. Each row
      carries a separately labelled, DERIVED value, the owner's organisation,
      from `Platform.Access.Caps.owner/1`, and the section lists only the
      rows where it differs from the channel's organisation. This is a
      comparison with the owner, not a placement rule: nothing else reads it.

  `summary/0` counts both. It is meant for a release console; nothing in
  this module runs it automatically.
  """

  alias Platform.Access.Caps
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Federation

  @type row :: %{
          agent: Agent.t(),
          space: Chat.Space.t(),
          joined_at: DateTime.t() | nil
        }

  @type unrecorded_row :: %{
          agent: Agent.t(),
          space: Chat.Space.t(),
          joined_at: DateTime.t() | nil,
          owner_org_id: binary() | nil
        }

  @doc "Participations the agent/space org rule does not admit."
  @spec outside_org() :: [row()]
  def outside_org do
    Enum.reject(Chat.list_agent_participations(), &admissible?/1)
  end

  @doc """
  Participations of agents with no recorded org whose owner's organisation
  (derived, `Caps.owner/1`) differs from the channel's organisation. Each
  row adds `:owner_org_id`.
  """
  @spec unrecorded() :: [unrecorded_row()]
  def unrecorded do
    rows = Enum.filter(Chat.list_agent_participations(), &is_nil(&1.agent.org_id))

    owner_orgs =
      rows
      |> Enum.map(& &1.agent)
      |> Enum.uniq_by(& &1.id)
      |> Map.new(&{&1.id, owner_org_id(&1)})

    rows
    |> Enum.map(&Map.put(&1, :owner_org_id, Map.fetch!(owner_orgs, &1.agent.id)))
    |> Enum.reject(&(&1.owner_org_id == &1.space.org_id))
  end

  @doc """
  Counts per section: distinct agents and distinct channels, plus the total
  over both sections.
  """
  @spec summary() :: %{
          outside_org: %{agents: non_neg_integer(), channels: non_neg_integer()},
          unrecorded: %{agents: non_neg_integer(), channels: non_neg_integer()},
          total: %{agents: non_neg_integer(), channels: non_neg_integer()}
        }
  def summary do
    outside = outside_org()
    unrecorded = unrecorded()

    %{
      outside_org: counts(outside),
      unrecorded: counts(unrecorded),
      total: counts(outside ++ unrecorded)
    }
  end

  @doc "Counts of distinct agents and channels in a list of rows."
  @spec counts([map()]) :: %{agents: non_neg_integer(), channels: non_neg_integer()}
  def counts(rows) do
    %{
      agents: rows |> Enum.uniq_by(& &1.agent.id) |> length(),
      channels: rows |> Enum.uniq_by(& &1.space.id) |> length()
    }
  end

  defp admissible?(%{agent: agent, space: space}),
    do: Chat.agent_org_admissible?(agent.org_id, space.org_id)

  defp owner_org_id(%Agent{} = agent) do
    case Federation.get_runtime_for_agent(agent) do
      nil -> nil
      runtime -> Caps.owner(runtime).org_id
    end
  end
end
