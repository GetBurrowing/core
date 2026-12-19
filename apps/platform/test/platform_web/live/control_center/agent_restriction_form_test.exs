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
