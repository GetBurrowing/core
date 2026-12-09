defmodule PlatformWeb.MeetingLiveStartRoomSeatTest do
  @moduledoc """
  Task 01a23ce3 stage 2: the meetings list's "Start a room now"
  (`start_room`) seats its creator in the new room's chat space before
  navigating, through `Platform.Meetings.Membership.seat_creator/1`, so the
  meeting chat is writable on first render. Calendar's Meet now is pinned in
  `calendar_live_meet_now_test.exs`; the native app's in
  `app_intents_controller_test.exs`.
  """
  # LiveKit credentials are application-global; serialize setup and cleanup.
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query, only: [from: 2]

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Repo
  alias Platform.Tasks.Project

  setup do
    original = Application.get_env(:platform, :livekit, [])

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    on_exit(fn -> Application.put_env(:platform, :livekit, original) end)

    n = System.unique_integer([:positive])

    {:ok, project} =
      %Project{}
      |> Project.changeset(%{
        name: "Start Room #{n}",
        slug: "start-room-#{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })
      |> Repo.insert()

    %{project: project, creator: user!("Creator"), other: user!("Other")}
  end

  defp user!(label) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "start-room-#{n}@example.com",
      name: "#{label} #{n}",
      oidc_sub: "oidc-start-room-#{n}"
    })
    |> Platform.TenancyFixtures.member_of_all_orgs!()
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  defp user_rows(space_id) do
    Repo.all(
      from(p in Chat.Participant,
        where: p.space_id == ^space_id and p.participant_type == "user"
      )
    )
  end

  defp chat_panel_html(conn, meeting) do
    {:ok, view, _html} = live(conn, ~p"/meetings/#{meeting.slug}?no_autojoin=true")
    panel = find_live_child(view, "meeting-chat-panel-#{meeting.id}")
    assert panel, "the meeting page renders its embedded chat panel"
    {panel, render(panel)}
  end

  defp send_blocked(html) do
    case Regex.run(~r/class="compose-pill-send"[^>]*data-send-blocked="(true|false)"/s, html) do
      [_, value] -> value
      nil -> flunk("no Send button with data-send-blocked in the chat panel")
    end
  end

  test "start_room seats exactly the creator, who can post before joining; others stay read-only",
       %{conn: conn, project: project, creator: creator, other: other} do
    {:ok, view, _html} =
      live(%{login(conn, creator) | host: "meet.example.com"}, ~p"/meetings")

    assert {:error, {:live_redirect, %{to: "/meetings/" <> slug}}} =
             render_click(view, "start_room", %{
               "title" => "Seated room",
               "project_id" => project.id
             })

    meeting = Repo.get_by!(Meeting, slug: slug)

    assert [%Chat.Participant{participant_id: creator_id, display_name: name} = row] =
             user_rows(meeting.chat_space_id)

    assert creator_id == creator.id
    assert name == creator.name

    {panel, html} = chat_panel_html(login(build_conn(), creator), meeting)
    refute html =~ "Unable to join space"
    assert send_blocked(html) == "false"

    panel
    |> element("#compose-form")
    |> render_submit(%{"compose" => %{"text" => "started it"}})

    assert Repo.all(
             from(m in Chat.Message,
               where: m.space_id == ^meeting.chat_space_id and m.content == "started it",
               select: m.participant_id
             )
           ) == [row.id]

    # A later join by the creator reuses the row.
    assert {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, creator.id, creator.name)
    assert [%{id: same}] = user_rows(meeting.chat_space_id)
    assert same == row.id

    # Another member who has not joined is still read-only.
    {_panel, other_html} = chat_panel_html(login(build_conn(), other), meeting)
    assert other_html =~ "Unable to join space"
    assert send_blocked(other_html) == "true"
    assert [_only_creator] = user_rows(meeting.chat_space_id)
  end
end
