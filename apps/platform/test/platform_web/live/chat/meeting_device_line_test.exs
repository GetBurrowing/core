defmodule PlatformWeb.ChatLive.MeetingDeviceLineTest do
  @moduledoc """
  An accepted device segment reaches every page's transcript pane, the
  speaker's own included (task 01a223a2 v3 stage 5, review finding F1a), on
  both call surfaces: `DeviceTranscription.accept/2` broadcasts it on the
  room's service topic and `MeetingServiceHooks` pushes
  `meeting:transcript-line` to the MeetingTranscript hook.

  `async: false`: LiveKit settings and the render names are application
  env, and `ServiceState` is one node-wide table.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.DeviceTranscription
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  setup do
    original = Application.get_env(:platform, :livekit, [])
    saved_rendered = Application.fetch_env(:platform, :meetings_rendered)

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "on",
      stt_primary: "local"
    })

    Platform.Meetings.Readiness.Cache.clear()

    on_exit(fn ->
      Application.put_env(:platform, :livekit, original)
      Platform.Meetings.Readiness.Cache.clear()

      case saved_rendered do
        {:ok, v} -> Application.put_env(:platform, :meetings_rendered, v)
        :error -> Application.delete_env(:platform, :meetings_rendered)
      end
    end)

    :ok
  end

  # ── Fixtures ──────────────────────────────────────────────────────────

  defp member_conn(conn) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "svc-rec-#{n}@example.com",
        name: "Recording Viewer #{n}",
        oidc_sub: "oidc-svc-rec-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.acme_org_id(),
      role: "member"
    })
    |> Repo.insert!()

    on_exit(fn -> MeetingState.broadcast_left(user.id) end)
    init_test_session(conn, current_user_id: user.id)
  end

  # A call surface and its room, not yet joined: `{path, room}`.
  defp surface(:chat) do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Rec #{n}", slug: "rec-#{n}", kind: "channel"})
    {:ok, room} = Meetings.ensure_room(space.id)
    on_exit(fn -> ServiceState.reset(room.id) end)
    {~p"/chat/#{space.slug}", room}
  end

  defp surface(:meetings) do
    n = System.unique_integer([:positive])

    {:ok, project} =
      Platform.Tasks.create_project(%{
        name: "Rec project #{n}",
        org_id: Platform.TenancyFixtures.acme_org_id()
      })

    {:ok, meeting} = Meetings.create_meeting(%{project_id: project.id, name: "Rec call #{n}"})
    {:ok, room} = Meetings.ensure_room(meeting.chat_space_id)
    on_exit(fn -> ServiceState.reset(room.id) end)
    {~p"/meetings/#{meeting.slug}?no_autojoin=true", room}
  end

  defp join!(conn, path) do
    {:ok, view, _html} = live(conn, path)
    render_click(view, "meeting_join", %{})
    assert_push_event(view, "join-meeting", %{})
    view
  end

  for kind <- [:chat, :meetings] do
    describe "#{kind} call surface" do
      @describetag surface: kind

      test "a device line reaches the speaker's pane and another viewer's", %{
        conn: conn,
        surface: kind
      } do
        {path, room} = surface(kind)
        DeviceTranscription.reset_rate_limits()

        speaker = join!(member_conn(conn), path)
        other = join!(member_conn(build_conn()), path)

        # The room is on the device tier: server transcription is not normal.
        :ok = ServiceState.segment_source(room, "device")
        _ = render(speaker)
        _ = render(other)

        _ = render_hook(speaker, "meeting_device_segment", %{"text" => "We ship Tuesday."})

        assert_push_event(speaker, "meeting:transcript-line", %{text: "We ship Tuesday."} = line)
        assert_push_event(other, "meeting:transcript-line", %{text: "We ship Tuesday."} = seen)
        assert line.id == seen.id
        assert is_binary(line.speaker) and line.speaker != ""
        assert "user:" <> _ = line.identity
      end
    end
  end
end
