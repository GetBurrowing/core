defmodule PlatformWeb.MeetingLiveChatParticipantRefreshTest do
  @moduledoc """
  Task 01a23ce3 stage 1: the meeting page's chat composer lights up when the
  viewer's OWN chat row lands, without a reload.

  On `/meetings/<slug>` the composer lives in the nested
  `PlatformWeb.ChatLive.Embedded` LiveView (`meeting-chat-panel-<id>`). It
  resolves `:current_participant` once, read-only, at mount, and the join
  assigns the row on the PARENT socket only. The row insert broadcasts
  `{:participant_joined, p}` on the space topic the embed is subscribed to;
  `PresenceHooks` adopts that row as `:current_participant` when it is the
  viewer's own user row in the active space and the embed had none.

  The non-writer tests pin that the adoption never widens who may post:
  someone else's join, a refused join, a row in another space, and a repeat
  broadcast for a viewer already seated all leave the embed as it was.
  """
  # LiveKit credentials are application-global; serialize setup and cleanup.
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Ecto.Query, only: [from: 2]

  alias Platform.{Chat, Meetings, Repo}
  alias Platform.Accounts.User
  alias Platform.Chat.Participant
  alias Platform.Meetings.Meeting
  alias Platform.Tasks.Project
  alias Platform.Tenancy.OrgMembership

  @read_only "Unable to join space"

  setup do
    original = Application.get_env(:platform, :livekit, [])

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    on_exit(fn -> Application.put_env(:platform, :livekit, original) end)

    creator = member_user!("creator")
    viewer = member_user!("viewer")
    other = member_user!("other")
    meeting = create_meeting!(creator)

    %{creator: creator, viewer: viewer, other: other, meeting: meeting}
  end

  defp member_user!(label) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "refresh-#{label}-#{n}@example.com",
        name: "Refresh #{String.capitalize(label)} #{n}",
        oidc_sub: "oidc-refresh-#{label}-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    user
  end

  defp create_space! do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{
        name: "Refresh Space #{n}",
        slug: "refresh-space-#{n}",
        kind: "channel"
      })

    space
  end

  defp create_meeting!(creator, extra \\ %{}) do
    n = System.unique_integer([:positive])
    space = create_space!()

    project =
      %Project{}
      |> Project.changeset(%{
        name: "Refresh Project #{n}",
        slug: "refresh-project-#{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })
      |> Repo.insert!()

    meeting_id = Platform.Types.UUIDv7.generate()

    meeting =
      %Meeting{id: meeting_id}
      |> Meeting.changeset(%{
        project_id: project.id,
        chat_space_id: space.id,
        slug: "refresh-#{n}",
        name: "Refresh #{n}",
        livekit_room_name: "meeting-#{meeting_id}",
        created_by_user_id: creator.id
      })
      |> Repo.insert!()

    case extra do
      %{call_enabled: false} ->
        from(m in Meeting, where: m.id == ^meeting.id)
        |> Repo.update_all(set: [call_enabled: false])

        Repo.get!(Meeting, meeting.id)

      _ ->
        meeting
    end
  end

  defp user_rows(space_id, user_id) do
    Repo.all(
      from(p in Participant,
        where:
          p.space_id == ^space_id and p.participant_type == "user" and
            p.participant_id == ^user_id
      )
    )
  end

  defp open_page(conn, user, meeting) do
    conn = init_test_session(conn, current_user_id: user.id)
    {:ok, view, _html} = live(conn, ~p"/meetings/#{meeting.slug}?no_autojoin=true")
    panel = find_live_child(view, "meeting-chat-panel-#{meeting.id}")
    assert panel, "the meeting page renders its embedded chat panel"
    {view, panel}
  end

  defp send_blocked(html) do
    case Regex.run(~r/class="compose-pill-send"[^>]*data-send-blocked="(true|false)"/s, html) do
      [_, value] -> value
      nil -> flunk("no Send button with data-send-blocked in the chat panel")
    end
  end

  defp assert_read_only(panel) do
    html = render(panel)
    assert html =~ @read_only
    assert send_blocked(html) == "true"
  end

  defp send_from_panel(panel, text) do
    panel
    |> element("#compose-form")
    |> render_submit(%{"compose" => %{"text" => text}})
  end

  defp messages_with(space_id, text) do
    Repo.all(
      from(m in Chat.Message,
        where: m.space_id == ^space_id and m.content == ^text,
        select: m.participant_id
      )
    )
  end

  test "1. the viewer's own join lights the embedded composer without a reload",
       %{conn: conn, viewer: viewer, meeting: meeting} do
    assert user_rows(meeting.chat_space_id, viewer.id) == []

    {view, panel} = open_page(conn, viewer, meeting)
    assert_read_only(panel)

    # The real join path: the parent's MeetingHooks join -> Meetings.join_for_user
    # -> Membership -> Chat.add_participant, which broadcasts on the space topic.
    render_hook(view, "meeting_join", %{})

    assert [row] = user_rows(meeting.chat_space_id, viewer.id)

    html = render(panel)
    refute html =~ @read_only
    assert send_blocked(html) == "false"

    send_from_panel(panel, "hello after joining")

    assert messages_with(meeting.chat_space_id, "hello after joining") == [row.id]
  end

  test "2. someone else's join leaves the viewer read-only",
       %{conn: conn, viewer: viewer, other: other, meeting: meeting} do
    {_view, panel} = open_page(conn, viewer, meeting)
    assert_read_only(panel)

    assert {:ok, _} = Meetings.join_for_user(meeting.chat_space_id, other.id, "Other")
    assert [_] = user_rows(meeting.chat_space_id, other.id)

    assert_read_only(panel)
    assert user_rows(meeting.chat_space_id, viewer.id) == []
  end

  test "3. a refused join (call disabled) writes no row and leaves the viewer read-only",
       %{conn: conn, viewer: viewer, creator: creator} do
    meeting = create_meeting!(creator, %{call_enabled: false})

    {view, panel} = open_page(conn, viewer, meeting)
    assert_read_only(panel)

    assert Meetings.join_for_user(meeting.chat_space_id, viewer.id, "Viewer") ==
             {:error, :call_disabled}

    render_hook(view, "meeting_join", %{})

    assert user_rows(meeting.chat_space_id, viewer.id) == []
    assert_read_only(panel)
  end

  test "4. the viewer's row in a DIFFERENT space does not light the composer",
       %{conn: conn, viewer: viewer, meeting: meeting} do
    {_view, panel} = open_page(conn, viewer, meeting)
    assert_read_only(panel)

    elsewhere = create_space!()

    {:ok, foreign_row} =
      Chat.add_participant(elsewhere.id, %{
        participant_type: "user",
        participant_id: viewer.id,
        display_name: "Viewer Elsewhere",
        joined_at: DateTime.utc_now()
      })

    # The embed is not subscribed to `elsewhere`, so deliver the broadcast
    # straight to its process: the guard, not the subscription, must refuse it.
    send(panel.pid, {:participant_joined, foreign_row})

    assert_read_only(panel)
  end

  test "5. a repeat broadcast for an already-seated viewer keeps the original row",
       %{conn: conn, viewer: viewer, meeting: meeting} do
    {:ok, original} =
      Chat.add_participant(meeting.chat_space_id, %{
        participant_type: "user",
        participant_id: viewer.id,
        display_name: "Viewer",
        joined_at: DateTime.utc_now()
      })

    {_view, panel} = open_page(conn, viewer, meeting)
    html = render(panel)
    refute html =~ @read_only

    # A reconnect or second tab re-delivering the viewer's own row.
    send(panel.pid, {:participant_joined, Repo.get!(Participant, original.id)})

    assert :sys.get_state(panel.pid).socket.assigns.current_participant.id == original.id

    send_from_panel(panel, "still the original row")

    assert messages_with(meeting.chat_space_id, "still the original row") == [original.id]
  end
end
