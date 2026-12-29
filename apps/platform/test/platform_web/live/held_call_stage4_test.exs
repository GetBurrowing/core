defmodule PlatformWeb.HeldCallStage4Test do
  @moduledoc """
  Task 01a2bd9f stage 4, the e2e review's findings with Moore's rulings.

    * F1 (case 7003): after a server restart wipes the call state, the
      meeting page's first (static) render showed Join, with the mic reading
      "Mic on" while the phone held it off. A held call (an open participant
      row and no call state naming another space) reads "Checking call
      status" from the first render, with no Join and no claim about the mic.
    * F2, the meeting page (case 7004): a new tab with no marker keeps the
      Rejoin panel, but says "You're not in this call on this tab"; "Call
      status unavailable" stays for the cap (no report in 15 s).
    * F2, the strip: it says whether THIS tab's LiveView is in or joining the
      call (`data-tab-call`), which the strip's watcher needs to say unknown
      at once in a tab that holds nothing (assets/test/meeting_bar_conn.test.js).
    * F4 (case 7006): the disabled mic control carries its reason in
      `title`, on a node the device panel never owned.

  `async: false`: application env and the process-global call state table.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tenancy.OrgMembership

  setup do
    original = Application.get_env(:platform, :livekit, [])

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    on_exit(fn -> Application.put_env(:platform, :livekit, original) end)

    user = member!()
    on_exit(fn -> MeetingState.broadcast_left(user.id) end)
    %{user: user, meeting: live_meeting!()}
  end

  defp member! do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "held-s4-#{n}@example.com",
        name: "HeldS4 #{n}",
        oidc_sub: "oidc-held-s4-#{n}"
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp live_meeting! do
    n = System.unique_integer([:positive])

    {:ok, project} =
      Tasks.create_project(%{
        name: "Held S4 #{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Held S4 #{n}",
        slug: "held-s4-#{n}"
      })

    {:ok, live} = Meetings.start_meeting(meeting)
    live
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  # The person is in the call: their open participant row. No call state row
  # at all: a server restart wiped the in-memory table.
  defp in_call_after_restart!(user, meeting) do
    {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)
    MeetingState.broadcast_left(user.id)
    assert MeetingState.get_for_user(user.id) == nil
  end

  defp dead_render(conn, user, meeting) do
    conn |> login(user) |> get("/meetings/#{meeting.slug}") |> html_response(200)
  end

  defp q(html, selector), do: html |> LazyHTML.from_document() |> LazyHTML.query(selector)
  defp has?(html, selector), do: html |> q(selector) |> Enum.any?()

  defp text(html, selector),
    do: html |> q(selector) |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()

  defp attr(html, selector, name),
    do: html |> q(selector) |> LazyHTML.attribute(name) |> List.first()

  describe "F1: the static first render of a held call" do
    test "after a restart (no call state): Checking call status, no Join, no mic claim",
         %{conn: conn, user: user, meeting: meeting} do
      in_call_after_restart!(user, meeting)
      html = dead_render(conn, user, meeting)

      assert text(html, "[data-role=meeting-call-status]") == "Checking call status"
      refute has?(html, "[data-role=meeting-join]")
      assert attr(html, "[data-role=meeting-mic]", "data-on") == "unknown"
      refute text(html, "[data-role=meeting-mic]") =~ "Mic on"
    end

    test "with the call state row: the same, and the mic is not claimed either",
         %{conn: conn, user: user, meeting: meeting} do
      {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)

      MeetingState.broadcast_joined(
        user.id,
        meeting.chat_space_id,
        "Call",
        nil,
        meeting.slug,
        :meeting,
        native: true
      )

      html = dead_render(conn, user, meeting)

      assert text(html, "[data-role=meeting-call-status]") == "Checking call status"
      refute has?(html, "[data-role=meeting-join]")
      assert attr(html, "[data-role=meeting-mic]", "data-on") == "unknown"
    end

    test "a plain visit (no call held) gets Join at once, with the mic's own state",
         %{conn: conn, user: user, meeting: meeting} do
      html = dead_render(conn, user, meeting)

      assert has?(html, "[data-role=meeting-join]")
      refute has?(html, "[data-role=meeting-call-status]")
      refute attr(html, "[data-role=meeting-mic]", "data-on") == "unknown"
    end

    test "a call state naming another space is that call's: Join here, no checking",
         %{conn: conn, user: user, meeting: meeting} do
      {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)
      other = live_meeting!()
      MeetingState.broadcast_joined(user.id, other.chat_space_id, "Other", nil, other.slug)

      html = dead_render(conn, user, meeting)

      refute has?(html, "[data-role=meeting-call-status]")
    end

    test "connected, the restart case still restores on the page's report: not Join meanwhile",
         %{conn: conn, user: user, meeting: meeting} do
      in_call_after_restart!(user, meeting)
      {:ok, view, html} = conn |> login(user) |> live("/meetings/#{meeting.slug}")

      refute has?(html, "[data-role=meeting-join]")
      refute has?(render(view), "[data-role=meeting-join]")
      assert text(render(view), "[data-role=meeting-call-status]") == "Checking call status"
    end
  end

  describe "F2: the meeting page's Rejoin panel says why" do
    test "no marker and no plugin (call_not_held): You're not in this call on this tab",
         %{conn: conn, user: user, meeting: meeting} do
      in_call_after_restart!(user, meeting)
      {:ok, view, _} = conn |> login(user) |> live("/meetings/#{meeting.slug}")

      render_hook(view, "call_not_held", %{})
      html = render(view)

      assert text(html, "[data-role=meeting-call-status]") ==
               "You're not in this call on this tab"

      assert text(html, "[data-role=meeting-rejoin]") == "Rejoin meeting"
      assert has?(html, "[data-role=meeting-call-status-close]")
    end

    test "no report within 15 s: Call status unavailable",
         %{conn: conn, user: user, meeting: meeting} do
      in_call_after_restart!(user, meeting)
      {:ok, view, _} = conn |> login(user) |> live("/meetings/#{meeting.slug}")

      send(view.pid, :call_status_cap)
      html = render(view)

      assert text(html, "[data-role=meeting-call-status]") == "Call status unavailable"
      assert has?(html, "[data-role=meeting-rejoin]")
    end
  end

  describe "F2: the strip says whether this tab is in the call" do
    defp chat_page(conn, user, meeting) do
      space = Chat.get_space(meeting.chat_space_id)
      {:ok, view, _} = conn |> login(user) |> live("/chat/#{Chat.space_path_segment(space)}")
      view
    end

    test "a new tab while the call is held elsewhere: data-tab-call false",
         %{conn: conn, user: user, meeting: meeting} do
      {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, user.id, user.name)
      MeetingState.broadcast_joined(user.id, meeting.chat_space_id, "Call", nil, meeting.slug)

      view = chat_page(conn, user, meeting)

      assert attr(render(view), "#meeting-top-bar", "data-tab-call") == "false"
    end

    test "the tab that joins: data-tab-call true in the same render as the strip",
         %{conn: conn, user: user, meeting: meeting} do
      {:ok, _} =
        Platform.Meetings.Membership.ensure_chat_space_participant(
          meeting.chat_space_id,
          user.id,
          user.name
        )

      view = chat_page(conn, user, meeting)
      refute has?(render(view), "#meeting-top-bar")
      render_click(view, "meeting_join", %{})

      assert attr(render(view), "#meeting-top-bar", "data-tab-call") == "true"
    end
  end

  describe "F4: the disabled mic control's reason" do
    test "an unknown mic is a fresh node with its reason in title, not owned by the device panel",
         %{conn: conn, user: user, meeting: meeting} do
      in_call_after_restart!(user, meeting)
      html = dead_render(conn, user, meeting)

      title = attr(html, "[data-role=meeting-mic]", "title")
      assert is_binary(title) and title =~ "Microphone status unavailable"
      assert attr(html, "[data-role=meeting-mic]", "id") =~ "-mic-unknown"
      assert attr(html, "[data-role=meeting-mic]", "phx-mounted") == nil
      assert attr(html, "[data-role=meeting-mic]", "data-devices-toggle") == nil
    end

    test "a known mic stays the device panel's toggle", %{
      conn: conn,
      user: user,
      meeting: meeting
    } do
      html = dead_render(conn, user, meeting)

      assert attr(html, "[data-role=meeting-mic]", "id") == nil
      assert is_binary(attr(html, "[data-role=meeting-mic]", "data-devices-toggle"))
    end
  end
end
