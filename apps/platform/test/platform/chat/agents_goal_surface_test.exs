defmodule Platform.Chat.AgentsGoalSurfaceTest do
  @moduledoc """
  The context layer behind the stage-4 agents surface (task
  `01a0b491-0718-7001-8bba-bf50f119bb13`).

  Every assertion about an ABSENCE here is paired with the flag-on or
  goal-present case that produces the presence, because "renders nothing"
  is indistinguishable from "is broken" without it. That pairing is the
  point of the module: with `AGENTS_GOAL_SURFACE` unset the stage-1
  columns may hold values and the surface still resolves to nil, and only
  the paired case shows the nil was the flag.

  `async: false` — the feature flag is application env, which is global to
  the node.
  """
  use Platform.DataCase, async: false

  alias Platform.Chat.Sidebar
  alias Platform.Chat.Space
  alias Platform.Repo
  alias Platform.Roles
  alias Platform.SpaceGoals

  @flag_key :agents_goal_surface

  setup do
    previous = Application.get_env(:platform, @flag_key)
    on_exit(fn -> Application.put_env(:platform, @flag_key, previous) end)
    :ok
  end

  defp enable_flag, do: Application.put_env(:platform, @flag_key, true)
  defp disable_flag, do: Application.put_env(:platform, @flag_key, false)

  defp insert_agent(name) do
    Repo.insert!(%Platform.Agents.Agent{
      name: name,
      slug: "#{String.downcase(name)}-#{System.unique_integer([:positive])}",
      status: "active"
    })
  end

  defp insert_space(attrs) do
    slug = "agents-surface-#{System.unique_integer([:positive])}"

    %Space{}
    |> Space.changeset(Map.merge(%{kind: "channel", name: "Agents", slug: slug}, Map.new(attrs)))
    |> Repo.insert!()
    |> Platform.SpaceGoalFixtures.rail!()
  end

  describe "the feature flag gates the rail block and nothing else" do
    test "with the flag off the rail block is nil while the space keeps its goal" do
      agent = insert_agent("Lead")
      space = insert_space(goal: "Close backlog items in Suite", leader_agent_id: agent.id)

      disable_flag()

      refute Sidebar.agents_surface_enabled?()
      assert Sidebar.agents_rail_block() == nil
      assert %{text: "Close backlog items in Suite"} = SpaceGoals.get(space)
    end

    test "with the flag on the SAME row produces both: the control for the case above" do
      agent = insert_agent("Lead")
      space = insert_space(goal: "Close backlog items in Suite", leader_agent_id: agent.id)

      enable_flag()

      assert Sidebar.agents_surface_enabled?()
      assert %{space: %Space{}} = Sidebar.agents_rail_block()
      assert %{text: "Close backlog items in Suite"} = SpaceGoals.get(space)
    end
  end

  describe "agents_leader/1 resolves the space's own leader first" do
    setup do
      enable_flag()
      :ok
    end

    test "the space's leader wins over the role assignee" do
      column_agent = insert_agent("Columnagent")
      role_agent = insert_agent("Roleagent")
      space = insert_space(goal: "Close backlog items in Suite", leader_agent_id: column_agent.id)

      {:ok, _} = Roles.assign_role(Sidebar.agents_leader_role(), role_agent.id)

      assert Sidebar.agents_leader(space).id == column_agent.id
      assert Sidebar.agents_rail_block().leader.id == column_agent.id
    end

    test "with no leader chosen the role answers for the rail space and for no other" do
      role_agent = insert_agent("Roleagent")
      rail = insert_space(goal: "Close backlog items in Suite")
      other = insert_space(goal: "Plan the offsite")
      {:ok, _} = Roles.assign_role(Sidebar.agents_leader_role(), role_agent.id)

      assert Sidebar.agents_leader(rail).id == role_agent.id
      assert Sidebar.agents_rail_block().leader.id == role_agent.id
      assert Sidebar.agents_leader(other) == nil
    end

    test "no role and no column yields nil rather than a placeholder face" do
      space = insert_space(goal: "Close backlog items in Suite")
      assert Sidebar.agents_leader(space) == nil
      assert Sidebar.agents_rail_block().leader == nil
    end
  end
end
