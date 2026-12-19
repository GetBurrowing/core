defmodule PlatformWeb.ControlCenter.AgentRestrictionFormTest do
  @moduledoc """
  The "Restrict this agent" form, posted the way a browser posts it (task
  01a285ec). `form(...) |> render_submit()` sends the form's own rendered
  values, so these tests see exactly what Save sends: only the inherit flag is
  overridden, never the permission list.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.TenancyFixtures

  alias Platform.Access.RuntimeProfiles
  alias Platform.Access.Tools
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Federation
  alias Platform.Repo
  alias Platform.Tenancy.Org

  @form "form[phx-submit=save_agent_restrictions]"
  @refusal "Not saved: this agent would not be able to use any tools."

  # agent_runtimes.owner_user_id is NOT NULL, so the "ownerless" panel input
  # only exists as an in-memory runtime. The stored shape that renders the
  # same empty grid is an owner with no org membership.
  test "(a) owner with no membership: default render, inherit off, save never stores an empty set",
       %{conn: conn} do
    admin = user_in_org!("admin")
    stray = World.create_user!()
    {agent, runtime} = agent_with_runtime!(stray.id)
    assert RuntimeProfiles.restrictions(runtime) == nil
    before = length(Tools.effective_tools(runtime))

    {:ok, view, _} = live(as_user(conn, admin), ~p"/control/#{agent.slug}")
    assert has_element?(view, ~s([data-role="agent-restrict-toggle"]))

    posted =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-role="agent-restrict-permission"]))
      |> LazyHTML.attribute("value")

    html = view |> form(@form, %{"inherit" => "false"}) |> render_submit()

    assert {posted, RuntimeProfiles.restrictions(runtime)} == {[], nil}
    assert html =~ @refusal
    assert has_element?(view, ~s([data-role="agent-restrict-empty"]))
    assert length(Tools.effective_tools(runtime)) == before
  end

  test "(a) ownerless runtime: the grid offers the cap the enforcer applies", %{conn: _conn} do
    owner = user_in_org!("member")
    {agent, runtime} = agent_with_runtime!(owner.id)
    ownerless = %{runtime | owner_user_id: nil}

    html =
      render_component(&PlatformWeb.ControlCenter.RuntimePanel.federation_connection_panel/1,
        agent: agent,
        federation_runtime: ownerless,
        can_manage?: true
      )

    offered =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-role="agent-restrict-permission"]))
      |> LazyHTML.attribute("value")

    assert offered != []
    cap = Platform.Access.Scope.runtime_owner_scope(ownerless)
    assert Enum.all?(offered, &Platform.Access.holds_anywhere?(cap, &1))
  end

  test "(b) owned runtime: default render, inherit off, save stores the owner's set", %{
    conn: conn
  } do
    owner = user_in_org!("member")
    {agent, runtime} = agent_with_runtime!(owner.id)
    before = length(Tools.effective_tools(runtime))

    {:ok, view, _} = live(as_user(conn, owner), ~p"/control/#{agent.slug}")

    ticked =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-role="agent-restrict-permission"][checked]))
      |> LazyHTML.attribute("value")

    assert ticked != []

    html = view |> form(@form, %{"inherit" => "false"}) |> render_submit()

    assert html =~ "Agent access updated."
    assert RuntimeProfiles.restrictions(runtime) == Map.new(ticked, &{&1, "all"})
    assert length(Tools.effective_tools(runtime)) == before
    assert length(Tools.effective_tools(runtime)) > 4
  end

  test "(c) everything unticked: the save is refused and nothing is stored", %{conn: conn} do
    owner = user_in_org!("member")
    {agent, runtime} = agent_with_runtime!(owner.id)
    profile = RuntimeProfiles.get(runtime)
    before = length(Tools.effective_tools(runtime))

    {:ok, view, _} = live(as_user(conn, owner), ~p"/control/#{agent.slug}")

    # Every box unticked: a browser then posts no `permissions` key at all.
    html =
      view
      |> form(@form, %{"inherit" => "false", "permissions" => []})
      |> render_submit()

    assert RuntimeProfiles.restrictions(runtime) == nil
    assert html =~ @refusal
    refute html =~ "Agent access updated."
    assert RuntimeProfiles.get(runtime) == profile
    assert length(Tools.effective_tools(runtime)) == before
  end

  describe "access status line (stage 2)" do
    test "an inheriting agent says so, with the enforcer's tool count, to manager and member",
         %{conn: conn} do
      owner = user_in_org!("member")
      viewer = user_in_org!("member")
      {agent, runtime} = agent_with_runtime!(owner.id)
      count = length(Tools.effective_tools(runtime))
      assert count > 4

      for user <- [owner, viewer] do
        {:ok, view, _} = live(as_user(conn, user), ~p"/control/#{agent.slug}")
        status = ~s([data-role="agent-access-status"])

        assert has_element?(view, status, "Inherits owner's access")
        assert has_element?(view, ~s(#{status}[data-tool-count="#{count}"]))
        refute has_element?(view, ~s([data-role="agent-access-restricted"]))
        assert status_count(view) == count
      end
    end

    test "a browser-style partial save shows Restricted and the recomputed, lower count", %{
      conn: conn
    } do
      owner = user_in_org!("member")
      {agent, runtime} = agent_with_runtime!(owner.id)
      before = length(Tools.effective_tools(runtime))

      {:ok, view, _} = live(as_user(conn, owner), ~p"/control/#{agent.slug}")
      assert status_count(view) == before

      offered =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-role="agent-restrict-permission"]))
        |> LazyHTML.attribute("value")

      [p1, p2] = offered |> Enum.reject(&(&1 == "chat.read")) |> Enum.take(2)

      html =
        view
        |> form(@form, %{"inherit" => "false", "permissions" => [p1, p2]})
        |> render_submit()

      assert html =~ "Agent access updated."
      assert RuntimeProfiles.restrictions(runtime) == %{p1 => "all", p2 => "all"}

      after_count = length(Tools.effective_tools(runtime))
      assert after_count < before
      assert status_count(view) == after_count

      status = ~s([data-role="agent-access-status"])
      assert has_element?(view, ~s(#{status} [data-role="agent-access-restricted"]), "Restricted")
      assert has_element?(view, ~s(#{status} [data-role="agent-access-allowed"]), p1)
      assert has_element?(view, ~s(#{status} [data-role="agent-access-allowed"]), p2)
      refute has_element?(view, status, "Inherits owner's access")

      ticked =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-role="agent-restrict-permission"][checked]))
        |> LazyHTML.attribute("value")

      assert Enum.sort(ticked) == Enum.sort([p1, p2])
    end

    test "a near-empty restricted agent is shown in the warning style to every viewer", %{
      conn: conn
    } do
      owner = user_in_org!("member")
      viewer = user_in_org!("member")
      {agent, runtime} = agent_with_runtime!(owner.id)
      {:ok, _} = RuntimeProfiles.restrict(runtime, %{"chat.read" => "all"})
      count = length(Tools.effective_tools(runtime))
      assert count <= 4

      for user <- [owner, viewer] do
        {:ok, view, _} = live(as_user(conn, user), ~p"/control/#{agent.slug}")
        status = ~s([data-role="agent-access-status"])

        assert has_element?(view, ~s(#{status}.text-warning[data-tool-count="#{count}"]))
        assert has_element?(view, ~s(#{status} .badge-warning), "Restricted")
        assert has_element?(view, ~s(#{status} [data-role="agent-access-allowed"]), "chat.read")
      end
    end

    test "an inheriting agent whose owner has no membership is warned, with the reason", %{
      conn: conn
    } do
      stray = World.create_user!()
      admin = user_in_org!("admin")
      {agent, runtime} = agent_with_runtime!(stray.id)
      assert RuntimeProfiles.restrictions(runtime) == nil
      assert length(Tools.effective_tools(runtime)) == 0

      {:ok, view, _} = live(as_user(conn, admin), ~p"/control/#{agent.slug}")
      status = ~s([data-role="agent-access-status"])

      assert has_element?(view, ~s(#{status}.text-warning[data-tool-count="0"]))
      assert has_element?(view, status, "Inherits owner's access")

      assert has_element?(
               view,
               ~s(#{status} [data-role="agent-access-reason"]),
               "Owner has no access to inherit"
             )
    end

    test "an owned inheriting agent with more than 4 tools is not warned", %{conn: conn} do
      owner = user_in_org!("member")
      {agent, runtime} = agent_with_runtime!(owner.id)
      assert RuntimeProfiles.restrictions(runtime) == nil
      count = length(Tools.effective_tools(runtime))
      assert count > 4

      {:ok, view, _} = live(as_user(conn, owner), ~p"/control/#{agent.slug}")
      status = ~s([data-role="agent-access-status"])

      assert has_element?(view, ~s(#{status}.text-subtle[data-tool-count="#{count}"]))
      assert has_element?(view, status, "Inherits owner's access")
      refute has_element?(view, ~s(#{status}.text-warning))
      refute has_element?(view, ~s([data-role="agent-access-reason"]))
    end
  end

  defp status_count(view) do
    [count] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([data-role="agent-access-status"]))
      |> LazyHTML.attribute("data-tool-count")

    String.to_integer(count)
  end

  defp user_in_org!(role) do
    user = World.create_user!()
    World.plain_member!(user, Repo.get!(Org, acme_org_id()), role)
    user
  end

  defp as_user(conn, user), do: Plug.Test.init_test_session(conn, current_user_id: user.id)

  # `owner_id` nil is the install-run shape: an ownerless runtime with a
  # profile row and no restriction.
  defp agent_with_runtime!(owner_id) do
    n = System.unique_integer([:positive])
    {:ok, runtime} = Federation.register_runtime(owner_id, %{runtime_id: "restrict-form-#{n}"})

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{
        slug: "restrict-form-#{n}",
        name: "Restrict Form Agent #{n}",
        runtime_type: "external",
        runtime_id: runtime.id
      })
      |> Repo.insert()

    runtime = runtime |> AgentRuntime.changeset(%{agent_id: agent.id}) |> Repo.update!()
    assert RuntimeProfiles.get(runtime)
    {agent, runtime}
  end
end
