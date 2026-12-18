defmodule PlatformWeb.AdminAgentsSettingsLiveTest do
  @moduledoc """
  `/admin/agents-settings`: who on this install may add agents. Admin-only
  by the `:admin` live_session, and `AddPolicy.update/2` re-checks the
  install admin.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.InsightFixtures

  alias Platform.Agents.AddPolicy

  @form "#admin-agents-settings-form"

  defp conn_for(conn, user), do: init_test_session(conn, %{"current_user_id" => user.id})

  test "a non-admin is refused by the route gate", %{conn: conn} do
    assert {:error, {_, %{to: "/access-denied?module=admin"}}} =
             conn |> conn_for(person!("member")) |> live(~p"/admin/agents-settings")

    {:ok, _view, html} = conn |> conn_for(person!("admin")) |> live(~p"/admin/agents-settings")
    assert html =~ "Who can add agents"
  end

  test "defaults to All members; choosing Admins only saves, and back", %{conn: conn} do
    admin = person!("admin")
    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin/agents-settings")

    assert has_element?(view, ~s([data-role="who-can-add-everyone"][checked]))
    refute has_element?(view, ~s([data-role="who-can-add-admins"][checked]))
    assert has_element?(view, "#who-can-add-constant")

    view |> form(@form, agents: %{who_can_add: "admins"}) |> render_change()
    assert AddPolicy.get() == "admins"

    {:ok, view, _html} = conn |> conn_for(admin) |> live(~p"/admin/agents-settings")
    assert has_element?(view, ~s([data-role="who-can-add-admins"][checked]))

    view |> form(@form, agents: %{who_can_add: "everyone"}) |> render_change()
    assert AddPolicy.get() == "everyone"
  end

  test "a failed save puts the saved value back and says what still holds", %{conn: conn} do
    {:ok, view, _html} = conn |> conn_for(person!("admin")) |> live(~p"/admin/agents-settings")

    html = render_change(view, "save", %{"agents" => %{"who_can_add" => "nobody"}})

    assert html =~ "Couldn&#39;t save. Members can still add their own agents."
    assert has_element?(view, ~s([data-role="who-can-add-everyone"][checked]))
    assert AddPolicy.get() == "everyone"
  end

  test "the admin index links here", %{conn: conn} do
    {:ok, view, _html} = conn |> conn_for(person!("admin")) |> live(~p"/admin")

    assert has_element?(
             view,
             ~s(a[data-role="admin-agents-settings-link"][href="/admin/agents-settings"])
           )
  end
end
