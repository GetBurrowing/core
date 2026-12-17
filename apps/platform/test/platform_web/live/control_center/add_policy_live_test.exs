defmodule PlatformWeb.ControlCenter.AddPolicyLiveTest do
  @moduledoc """
  The Agents page under the install's "who can add agents" setting.

  Mutants these name:

    * map `"submit_native"` / `"submit_federate"` back to `may_federate?/1`
      in the event policy → the "refused before the handler runs" cases go
      red (the handler would answer "Agent host not connected" or "Runtime
      ID is required." instead of the restriction);
    * render the live Add button regardless of `@can_add_agents?` → the
      locked-Add case goes red.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.InsightFixtures

  alias Platform.Access.Agents, as: AccessAgents
  alias Platform.Agents.{AddPolicy, Agent, AgentRuntime}
  alias Platform.Repo

  @restricted "Only admins can add agents on this install."
  @revoked "Only admins can add agents on this install now, so this agent wasn"

  defp as(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp restrict!, do: {:ok, _} = AddPolicy.update(person!("admin"), %{who_can_add: "admins"})

  test "everyone (the default): a member sees the live Add button", %{conn: conn} do
    {:ok, view, _html} = live(as(conn, person!("member")), ~p"/control")

    assert has_element?(view, ~s(#add-agent-btn-sidebar[phx-click="open_onboarding_chooser"]))
    refute has_element?(view, "#add-agent-restricted-line")
  end

  test "admins only: a member sees Add locked, with the one-line reason", %{conn: conn} do
    member = person!("member")
    restrict!()
    {:ok, view, _html} = live(as(conn, member), ~p"/control")

    assert has_element?(view, ~s(#add-agent-btn-sidebar[aria-disabled="true"][data-locked]))
    refute has_element?(view, "#add-agent-btn-sidebar[phx-click]")

    assert has_element?(
             view,
             ~s(#add-agent-btn-sidebar[aria-describedby="add-agent-restricted-line"])
           )

    assert view |> element("#add-agent-restricted-line") |> render() =~ @restricted
  end

  test "admins only: the chooser locks Federate for a member", %{conn: conn} do
    member = person!("member")
    restrict!()
    {:ok, view, _html} = live(as(conn, member), ~p"/control")

    # A member's ownerless pick falls back to the chooser (task 01a1ae4b).
    render_click(view, "choose_onboarding", %{"flow" => "import"})

    assert has_element?(view, "#add-agent-chooser")
    assert has_element?(view, ~s(#choose-federate[aria-disabled="true"]))
    refute has_element?(view, "#choose-federate[phx-click]")
    assert view |> element("#add-chooser-restricted-line") |> render() =~ @restricted
  end

  test "admins only: an admin still sees the live Add button", %{conn: conn} do
    admin = person!("admin")
    {:ok, _} = AddPolicy.update(admin, %{who_can_add: "admins"})
    {:ok, view, _html} = live(as(conn, admin), ~p"/control")

    assert has_element?(view, ~s(#add-agent-btn-sidebar[phx-click="open_onboarding_chooser"]))
  end

  test "admins only: a member's submit_native is refused before the handler runs", %{
    conn: conn
  } do
    member = person!("member")
    restrict!()
    {:ok, view, _html} = live(as(conn, member), ~p"/control")

    html =
      render_hook(view, "submit_native", %{
        "native" => %{"name" => "Member Native", "harness" => "claude_code"}
      })

    assert html =~ @revoked
    refute html =~ "Agent host not connected"
    refute Repo.get_by(Agent, name: "Member Native")
  end

  test "admins only: a member's submit_federate is refused before the handler runs", %{
    conn: conn
  } do
    member = person!("member")
    restrict!()
    {:ok, view, _html} = live(as(conn, member), ~p"/control")

    html = render_hook(view, "submit_federate", %{"federate" => %{"runtime_id" => ""}})
    assert html =~ @revoked
    refute html =~ "Runtime ID is required."

    n = System.unique_integer([:positive])

    html =
      render_hook(view, "submit_federate", %{
        "federate" => %{"runtime_id" => "member-fed-#{n}", "agent_name" => "Member Fed #{n}"}
      })

    assert html =~ @revoked
    refute Repo.get_by(AgentRuntime, runtime_id: "member-fed-#{n}")
    refute Repo.get_by(Agent, name: "Member Fed #{n}")
  end

  test "everyone: the same member federate goes through (control)", %{conn: conn} do
    member = person!("member")
    {:ok, view, _html} = live(as(conn, member), ~p"/control")
    n = System.unique_integer([:positive])

    render_hook(view, "submit_federate", %{
      "federate" => %{"runtime_id" => "open-fed-#{n}", "agent_name" => "Open Fed #{n}"}
    })

    assert Repo.get_by(AgentRuntime, runtime_id: "open-fed-#{n}")
    assert AccessAgents.add_restricted_message() == @restricted
  end
end
