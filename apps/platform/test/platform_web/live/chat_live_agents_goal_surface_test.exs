defmodule PlatformWeb.ChatLiveAgentsGoalSurfaceTest do
  @moduledoc """
  Render coverage for the stage-4 agents surface (task
  `01a0b491-0718-7001-8bba-bf50f119bb13`): the rail block above Pinned. The
  space's own goal is the Goal page's (`chat_live_space_goal_test.exs`).

  Burrow redesign 22 stage 2 deleted the desktop channel rail and its agents
  block; the surviving list surface is the Chat list's Agents row
  (`a[data-row-kind="agents"]` at the head of Pinned), which renders beside
  the conversation at lg. "Rail block" below asserts that row.

  Every absence is paired with the presence that proves the absence was
  the condition under test and not a broken render.

  `async: false` — the feature flag is application env, global to the node.
  """

  use PlatformWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Sidebar
  alias Platform.Repo
  alias Platform.Roles

  @flag_key :agents_goal_surface

  setup do
    previous = Application.get_env(:platform, @flag_key)
    on_exit(fn -> Application.put_env(:platform, @flag_key, previous) end)
    :ok
  end

  defp enable_flag, do: Application.put_env(:platform, @flag_key, true)
  defp disable_flag, do: Application.put_env(:platform, @flag_key, false)

  defp authenticated_conn(conn) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "agents_goal_#{n}@example.com",
        name: "Agents Goal Test User",
        oidc_sub: "oidc-agents-goal-#{n}"
      })

    {init_test_session(conn, current_user_id: user.id), user}
  end

  defp insert_agent(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Agent{
      slug: "agents-goal-#{n}",
      name: name,
      status: "active"
    })
  end

  defp create_space(attrs) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(
        Map.merge(
          %{name: "Agents #{n}", slug: "agents-goal-space-#{n}", kind: "channel"},
          Map.new(attrs)
        )
      )

    Platform.SpaceGoalFixtures.rail!(space)
  end

  defp add_user(space, user) do
    {:ok, _} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    :ok
  end

  # The Chat list's Agents row (the rail block's replacement), scoped to the
  # list scroller so a search or popover row can never stand in for it.
  defp agents_row?(html, space \\ nil) do
    space_sel = if space, do: ~s([data-space-id="#{space.id}"]), else: ""

    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(
      ~s(#chat-list-scroller [data-role="chat-list-pinned"] a[data-role="chat-list-row"][data-row-kind="agents"]#{space_sel})
    )
    |> Enum.any?()
  end

  defp live_at(conn, path) do
    {:ok, view, _html} =
      case live(conn, path) do
        {:error, {:live_redirect, %{to: redirect}}} -> live(conn, redirect)
        ok -> ok
      end

    {:ok, view, render_click(view, "details_open", %{"page" => "goal"})}
  end

  # Who the Agents row shows: its avatar spells no name on a dense row.
  defp face(view), do: :sys.get_state(view.pid).socket.assigns.agents_block.leader.name

  describe "the flag gates the rail row, not the space's own goal" do
    setup %{conn: conn} do
      {conn, user} = authenticated_conn(conn)
      agent = insert_agent("Lead")
      space = create_space(goal: "Close backlog items in Suite", leader_agent_id: agent.id)
      add_user(space, user)
      %{conn: conn, space: space}
    end

    test "with the flag unset the rail row is gone and the Goal page still shows the goal", ctx do
      disable_flag()
      {:ok, _view, html} = live_at(ctx.conn, "/chat/#{ctx.space.slug}")

      refute agents_row?(html)
      assert html =~ ~s(data-role="space-goal-text")
      assert html =~ "Close backlog items in Suite"
    end

    test "with the flag set the same space renders both: the control for the case above", ctx do
      enable_flag()
      {:ok, _view, html} = live_at(ctx.conn, "/chat/#{ctx.space.slug}")

      assert agents_row?(html, ctx.space)
      assert html =~ ~s(data-role="space-goal-text")
    end
  end

  test "the row is in every space's list, and an ordinary channel keeps its topic", %{conn: conn} do
    {conn, user} = authenticated_conn(conn)
    enable_flag()
    goal_space = create_space(goal: "Close backlog items in Suite")
    plain = create_space(name: "control", topic: "ordinary topic")
    for space <- [goal_space, plain], do: add_user(space, user)

    {:ok, _view, html} = live_at(conn, "/chat/#{plain.slug}")
    refute html =~ ~s(data-role="space-goal-text")
    assert html =~ "ordinary topic"
    assert agents_row?(html, goal_space)
  end

  test "a role swap repaints the row's face with no reload", %{conn: conn} do
    {conn, user} = authenticated_conn(conn)
    enable_flag()
    first = insert_agent("Firstleader")
    second = insert_agent("Secondleader")

    # No leader chosen in the space: the role answers for the rail space.
    space = create_space(goal: "Close backlog items in Suite")
    add_user(space, user)
    {:ok, _} = Roles.assign_role(Sidebar.agents_leader_role(), first.id)
    {:ok, view, html} = live_at(conn, "/chat/#{space.slug}")
    assert agents_row?(html, space)
    assert face(view) == "Firstleader"

    # `role_assignments.role_key` is unique and `assign_role/2` is an INSERT,
    # so moving a role is release-then-pin.
    :ok = Roles.unassign_role(Sidebar.agents_leader_role())
    {:ok, _} = Roles.assign_role(Sidebar.agents_leader_role(), second.id)
    assert view |> render() |> agents_row?(space)
    assert face(view) == "Secondleader"
  end

  # An agents row whose space has just been given its goal, and lost it again.
  test "the row follows a goal set and cleared elsewhere", %{conn: conn} do
    {conn, user} = authenticated_conn(conn)
    enable_flag()
    space = create_space(name: "agents-first-goal")
    add_user(space, user)
    {:ok, view, html} = live_at(conn, "/chat/#{space.slug}")
    refute agents_row?(html)

    admin = Platform.TenancyFixtures.root_admin!()
    add_user(space, admin)
    {:ok, _} = Platform.SpaceGoals.set({:user, admin.id}, space.id, %{text: "Close the backlog"})
    assert agents_row?(render(view), space)
    :ok = Platform.SpaceGoals.clear({:user, admin.id}, space.id)
    refute agents_row?(render(view))
  end
end
