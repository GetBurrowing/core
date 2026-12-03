defmodule PlatformWeb.CalendarLiveMeetNowTest do
  @moduledoc """
  Task 01a23a8a: Calendar's Meet now. One press starts an instant room
  through `PlatformWeb.MeetingLive.start_instant_room/3` and takes the
  viewer into it; no event form opens and no calendar event is written.

  Every "creates" and "creates nothing" claim reads the `meetings` table,
  not the page.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Meetings.Meeting
  alias Platform.Repo

  setup %{conn: conn} do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%Platform.Accounts.User{
        email: "calendar-meet-now-#{n}@example.test",
        name: "Meet Now User #{n}",
        oidc_sub: "calendar-meet-now-#{n}"
      })

    Repo.insert!(%Platform.Tenancy.OrgMembership{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })

    %{conn: init_test_session(conn, current_user_id: user.id), user: user}
  end

  defp project! do
    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Meet Now Project #{System.unique_integer([:positive])}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    project
  end

  defp meetings_by(user),
    do: Repo.all(from(m in Meeting, where: m.created_by_user_id == ^user.id))

  defp event_count, do: Repo.aggregate(Platform.Calendar.Event, :count)

  test "Meet now is drawn beside each New event control, desktop and phone", %{conn: conn} do
    {:ok, view, _html} = live(conn, "/calendar")

    # Desktop: the list pane's header and the main pane's header.
    assert has_element?(
             view,
             "[data-role=calendar-list-pane] #calendar-list-meet-now",
             "Meet now"
           )

    assert has_element?(view, "[data-role=calendar-list-pane] #calendar-new")
    assert has_element?(view, "[data-role=calendar-header] #calendar-meet-now", "Meet now")
    assert has_element?(view, "[data-role=calendar-header] #calendar-new-event")

    # Phone: the New sheet, with its New event button.
    assert has_element?(view, "[data-role=m-create] #calendar-m-meet-now", "Meet now")
    assert has_element?(view, "[data-role=m-create] [data-role=m-new-event]")

    for id <- ~w(calendar-list-meet-now calendar-meet-now calendar-m-meet-now) do
      assert has_element?(view, "##{id}[phx-click=meet_now][phx-disable-with]")
    end
  end

  test "one press creates exactly one room for the viewer and takes them into it", %{
    conn: conn,
    user: user
  } do
    project = project!()
    {:ok, view, _html} = live(conn, "/calendar")
    events_before = event_count()

    assert {:error, {:live_redirect, %{to: to}}} =
             view |> element("#calendar-meet-now") |> render_click()

    assert [%Meeting{} = meeting] = meetings_by(user)
    assert to == "/meetings/#{meeting.slug}"
    assert meeting.project_id == project.id
    assert String.starts_with?(meeting.name, "Meeting · ")

    # No event form was involved and no calendar event was authored.
    assert event_count() == events_before
  end

  test "the room goes to the project of the viewer's most recent meeting", %{
    conn: conn,
    user: user
  } do
    # Projects list by name, so the first project is not the recent one.
    _first = project!()
    recent = project!()

    {:ok, _meeting} =
      Platform.Meetings.create_meeting(%{
        project_id: recent.id,
        name: "Earlier meeting",
        created_by_user_id: user.id
      })

    {:ok, view, _html} = live(conn, "/calendar")

    assert {:error, {:live_redirect, %{to: "/meetings/" <> slug}}} =
             view |> element("#calendar-m-meet-now") |> render_click()

    assert Repo.get_by!(Meeting, slug: slug).project_id == recent.id
  end

  test "with no project it flashes and creates nothing", %{conn: conn, user: user} do
    assert Platform.Tasks.list_projects_for_user(user) == []
    before = Repo.aggregate(Meeting, :count)

    {:ok, view, _html} = live(conn, "/calendar")
    html = view |> element("#calendar-meet-now") |> render_click()

    assert html =~ "Create a project before starting a meeting."
    assert Repo.aggregate(Meeting, :count) == before
    assert meetings_by(user) == []
  end

  test "default_meeting_project_id/1 is nil for no user and for a user with no project", %{
    user: user
  } do
    assert Platform.Mobile.AppEntities.default_meeting_project_id(nil) == nil
    assert Platform.Mobile.AppEntities.default_meeting_project_id(user) == nil

    project = project!()
    assert Platform.Mobile.AppEntities.default_meeting_project_id(user) == project.id
  end
end
