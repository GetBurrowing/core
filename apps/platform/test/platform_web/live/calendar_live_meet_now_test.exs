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

  # Projects list by name, and several tests rely on the first project made
  # sorting first. A bare integer suffix breaks that when the counter crosses
  # a digit boundary ("... 100" sorts before "... 99"), so pad it.
  defp project! do
    n = System.unique_integer([:positive, :monotonic])

    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Meet Now Project #{String.pad_leading(Integer.to_string(n), 20, "0")}",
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

  describe "choosing the project (task 01a23c2b)" do
    @placements ~w(calendar-list-meet-now calendar-meet-now calendar-m-meet-now)

    test "two projects: each placement has a caret and a menu of both, the default marked",
         %{conn: conn} do
      # Projects list by name, so `first` is the default with no prior meeting.
      first = project!()
      second = project!()

      {:ok, view, _html} = live(conn, "/calendar")

      for id <- @placements do
        assert has_element?(
                 view,
                 "##{id}[phx-click=meet_now][title='Meet now in #{first.name}']" <>
                   "[aria-label='Meet now in #{first.name}']",
                 "Meet now"
               )

        assert has_element?(
                 view,
                 "button##{id}-caret[aria-label='Choose a project for Meet now']" <>
                   "[aria-expanded=false][aria-controls=#{id}-menu]"
               )

        menu = "##{id}-menu[role=menu]"

        assert has_element?(
                 view,
                 "#{menu} [role=menuitem][data-project-id='#{first.id}']",
                 first.name
               )

        assert has_element?(
                 view,
                 "#{menu} [role=menuitem][data-project-id='#{second.id}']",
                 second.name
               )

        # Exactly one row is marked, and it is the default project's.
        assert has_element?(
                 view,
                 "#{menu} [data-project-id='#{first.id}'][data-default=true][aria-current=true]",
                 "Default"
               )

        assert has_element?(view, "#{menu} [data-project-id='#{second.id}'][data-default=false]")
        refute has_element?(view, "#{menu} [data-project-id='#{second.id}'][aria-current]")
        refute has_element?(view, "#{menu} [data-project-id='#{second.id}']", "Default")
      end

      # One element per id: the phone sheet draws one of its two layouts.
      html = render(view)

      for id <- @placements, suffix <- ["", "-caret", "-menu"] do
        assert length(String.split(html, ~s(id="#{id}#{suffix}"))) == 2
      end
    end

    test "the default mark follows the viewer's most recent meeting", %{conn: conn, user: user} do
      first = project!()
      recent = project!()

      {:ok, _meeting} =
        Platform.Meetings.create_meeting(%{
          project_id: recent.id,
          name: "Earlier meeting",
          created_by_user_id: user.id
        })

      {:ok, view, _html} = live(conn, "/calendar")

      assert has_element?(view, "#calendar-meet-now[title='Meet now in #{recent.name}']")

      assert has_element?(
               view,
               "#calendar-meet-now-menu [data-project-id='#{recent.id}'][data-default=true]"
             )

      assert has_element?(
               view,
               "#calendar-meet-now-menu [data-project-id='#{first.id}'][data-default=false]"
             )
    end

    for id <- ~w(calendar-list-meet-now calendar-meet-now calendar-m-meet-now) do
      test "#{id}: choosing the other project creates exactly one room there", %{
        conn: conn,
        user: user
      } do
        default = project!()
        other = project!()
        {:ok, view, _html} = live(conn, "/calendar")
        events_before = event_count()

        assert {:error, {:live_redirect, %{to: to}}} =
                 view
                 |> element("##{unquote(id)}-menu [data-project-id='#{other.id}']")
                 |> render_click()

        assert [%Meeting{} = meeting] = meetings_by(user)
        assert to == "/meetings/#{meeting.slug}"
        assert meeting.project_id == other.id
        refute meeting.project_id == default.id
        assert event_count() == events_before
      end
    end

    test "the plain press still lands in the default project", %{conn: conn, user: user} do
      default = project!()
      _other = project!()
      {:ok, view, _html} = live(conn, "/calendar")

      assert {:error, {:live_redirect, %{to: to}}} =
               view |> element("#calendar-meet-now") |> render_click()

      assert [%Meeting{} = meeting] = meetings_by(user)
      assert to == "/meetings/#{meeting.slug}"
      assert meeting.project_id == default.id
    end

    test "a project the viewer cannot see: flash and no meeting" do
      # The shared user sits in the root org and sees every project, so this
      # viewer belongs to one tenant org and the hidden project to another.
      n = System.unique_integer([:positive])
      mine_org = Platform.TenancyFixtures.tenant_org_id("meet-now-mine-#{n}")
      other_org = Platform.TenancyFixtures.tenant_org_id("meet-now-other-#{n}")

      user =
        Repo.insert!(%Platform.Accounts.User{
          email: "calendar-meet-now-tenant-#{n}@example.test",
          name: "Meet Now Tenant User #{n}",
          oidc_sub: "calendar-meet-now-tenant-#{n}"
        })

      Repo.insert!(%Platform.Tenancy.OrgMembership{
        user_id: user.id,
        org_id: mine_org,
        role: "member"
      })

      {:ok, mine} = Platform.Tasks.create_project(%{name: "Mine #{n}", org_id: mine_org})
      {:ok, hidden} = Platform.Tasks.create_project(%{name: "Hidden #{n}", org_id: other_org})

      assert Enum.map(Platform.Tasks.list_projects_for_user(user), & &1.id) == [mine.id]
      before = Repo.aggregate(Meeting, :count)

      conn = init_test_session(Phoenix.ConnTest.build_conn(), current_user_id: user.id)
      {:ok, view, _html} = live(conn, "/calendar")

      for forged <- [hidden.id, Ecto.UUID.generate(), "", "not-a-uuid", %{"a" => "b"}] do
        html = render_click(view, "meet_now", %{"project_id" => forged})
        assert html =~ "You can&#39;t start a meeting in that project."
      end

      assert Repo.aggregate(Meeting, :count) == before
      assert meetings_by(user) == []

      # The same event with the viewer's own project does create a room, so
      # the refusals above are about the project and not the event.
      assert {:error, {:live_redirect, %{to: "/meetings/" <> slug}}} =
               render_click(view, "meet_now", %{"project_id" => mine.id})

      assert Repo.get_by!(Meeting, slug: slug).project_id == mine.id
    end

    test "one project: the plain button names it, with no caret and no menu", %{conn: conn} do
      project = project!()
      {:ok, view, _html} = live(conn, "/calendar")

      for id <- @placements do
        assert has_element?(view, "##{id}[title='Meet now in #{project.name}']", "Meet now")
        refute has_element?(view, "##{id}-caret")
        refute has_element?(view, "##{id}-menu")
      end

      refute has_element?(view, "[data-role=calendar-meet-now-caret]")
      refute has_element?(view, "[data-role=calendar-meet-now-menu]")
    end

    test "no project: the plain button, no caret, no project in its label", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/calendar")

      for id <- @placements do
        assert has_element?(view, "##{id}[title='Meet now']", "Meet now")
        refute has_element?(view, "##{id}-caret")
      end
    end

    test "a project name is escaped in the label and the menu", %{conn: conn} do
      {:ok, risky} =
        Platform.Tasks.create_project(%{
          name: ~s|A<script>alert(1)</script>"x|,
          org_id: Platform.TenancyFixtures.acme_org_id()
        })

      _other = project!()
      {:ok, view, _html} = live(conn, "/calendar")
      html = render(view)

      refute html =~ "<script>alert(1)</script>"
      assert html =~ "A&lt;script&gt;alert(1)&lt;/script&gt;&quot;x"
      assert has_element?(view, "#calendar-meet-now-menu [data-project-id='#{risky.id}']")
    end
  end

  defp user_rows(space_id, user_id) do
    Repo.all(
      from(p in Platform.Chat.Participant,
        where:
          p.space_id == ^space_id and p.participant_type == "user" and
            p.participant_id == ^user_id
      )
    )
  end

  defp chat_panel(conn, meeting) do
    {:ok, view, _html} = live(conn, ~p"/meetings/#{meeting.slug}?no_autojoin=true")
    panel = find_live_child(view, "meeting-chat-panel-#{meeting.id}")
    assert panel, "the meeting page renders its embedded chat panel"
    panel
  end

  defp send_blocked(html) do
    case Regex.run(~r/class="compose-pill-send"[^>]*data-send-blocked="(true|false)"/s, html) do
      [_, value] -> value
      nil -> flunk("no Send button with data-send-blocked in the chat panel")
    end
  end

  describe "the creator is seated in the room's chat (task 01a23ce3)" do
    # The meeting page joins nothing here (`no_autojoin`), but mounting it
    # and `Meetings.join_for_user/3` read the LiveKit config.
    setup do
      original = Application.get_env(:platform, :livekit, [])

      Application.put_env(:platform, :livekit,
        api_key: "test-livekit-key",
        api_secret: "test-livekit-secret-0123456789abcdef",
        url: "wss://livekit.test"
      )

      on_exit(fn -> Application.put_env(:platform, :livekit, original) end)
      :ok
    end

    test "Meet now seats exactly the creator, who can post before joining", %{
      conn: conn,
      user: user
    } do
      _project = project!()
      {:ok, view, _html} = live(conn, "/calendar")

      assert {:error, {:live_redirect, %{to: "/meetings/" <> slug}}} =
               view |> element("#calendar-meet-now") |> render_click()

      meeting = Repo.get_by!(Meeting, slug: slug)

      assert [%{display_name: display_name} = row] = user_rows(meeting.chat_space_id, user.id)
      assert display_name == user.name

      # Nobody else was seated.
      assert [row.id] ==
               Repo.all(
                 from(p in Platform.Chat.Participant,
                   where: p.space_id == ^meeting.chat_space_id and p.participant_type == "user",
                   select: p.id
                 )
               )

      panel = chat_panel(conn, meeting)
      html = render(panel)
      refute html =~ "Unable to join space"
      assert send_blocked(html) == "false"

      panel
      |> element("#compose-form")
      |> render_submit(%{"compose" => %{"text" => "creator here"}})

      assert Repo.all(
               from(m in Platform.Chat.Message,
                 where: m.space_id == ^meeting.chat_space_id and m.content == "creator here",
                 select: m.participant_id
               )
             ) == [row.id]

      # A later join reuses the creator's row.
      assert {:ok, _} =
               Platform.Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)

      assert [%{id: same}] = user_rows(meeting.chat_space_id, user.id)
      assert same == row.id
    end

    test "another member opening the creator's room stays read-only", %{
      conn: conn,
      user: user
    } do
      _project = project!()
      {:ok, view, _html} = live(conn, "/calendar")

      assert {:error, {:live_redirect, %{to: "/meetings/" <> slug}}} =
               view |> element("#calendar-meet-now") |> render_click()

      meeting = Repo.get_by!(Meeting, slug: slug)
      n = System.unique_integer([:positive])

      other =
        Repo.insert!(%Platform.Accounts.User{
          email: "calendar-meet-now-other-#{n}@example.test",
          name: "Meet Now Other #{n}",
          oidc_sub: "calendar-meet-now-other-#{n}"
        })

      Repo.insert!(%Platform.Tenancy.OrgMembership{
        user_id: other.id,
        org_id: Platform.TenancyFixtures.acme_org_id(),
        role: "member"
      })

      other_conn = init_test_session(Phoenix.ConnTest.build_conn(), current_user_id: other.id)
      html = other_conn |> chat_panel(meeting) |> render()

      assert html =~ "Unable to join space"
      assert send_blocked(html) == "true"
      assert user_rows(meeting.chat_space_id, other.id) == []
      assert [_] = user_rows(meeting.chat_space_id, user.id)
    end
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
