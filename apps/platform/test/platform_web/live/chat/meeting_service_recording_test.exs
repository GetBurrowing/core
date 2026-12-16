defmodule PlatformWeb.ChatLive.MeetingServiceRecordingTest do
  @moduledoc """
  The down strap's recording wording follows a live recording on BOTH call
  surfaces (task 01a223a2 v3 stage 3; canvas 01a223a8, revision 1, node
  `md`): the chat quick-meet (`ChatLive`) and `/meetings` (`MeetingLive`).

  `MeetingServiceHooks` owns `:meeting_service_recording?`, re-read from
  `Meetings.live_recording_for_room/1` on enter and on every refresh, and
  woken by `{:meeting_service_recording, room_id}` on the room's service
  topic, so the strap flips with no remount. Also: the `/meetings` recording
  pill lights for a room whose status is `"recording"`.

  `async: false`: LiveKit settings and the render names are application env,
  and `ServiceState` is one node-wide table.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.Recording
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.State, as: MeetingState
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  @down "Transcription stopped. Audio and video continue. Retry"
  @down_recording "Transcription stopped. Audio, video and recording continue. Retry"
  @strap ~s([data-role="meeting-service-notice"])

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

  # Transcription down for a reason other than the transcriber leaving: the
  # device tier, then every device recognizer reported unavailable.
  defp transcription_down!(room) do
    :ok = ServiceState.segment_source(room, "device")
    :ok = ServiceState.device_unavailable(room)
    assert ServiceState.get(room.id).transcription.tier == :down
  end

  # Each strap's full line as a person reads it: the notice text, then its
  # action button ("Retry"), which the canvas line ends with.
  defp strap_texts(view) do
    doc = view |> render() |> LazyHTML.from_fragment()

    doc
    |> LazyHTML.query(@strap)
    |> Enum.map(fn strap ->
      text = strap |> LazyHTML.query("[data-notice-text]") |> LazyHTML.text() |> String.trim()

      action =
        strap
        |> LazyHTML.query(~s([data-role="meeting-service-notice-action"]))
        |> LazyHTML.text()
        |> String.trim()

      String.trim("#{text} #{action}")
    end)
    |> Enum.uniq()
  end

  defp strap_live(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(~s(#{@strap}[data-tier="down"]))
    |> LazyHTML.attribute("aria-live")
    |> Enum.uniq()
  end

  # ── Both call surfaces ────────────────────────────────────────────────

  for kind <- [:chat, :meetings] do
    describe "#{kind} call surface" do
      @describetag surface: kind

      test "down with no recording renders the plain line", %{conn: conn, surface: kind} do
        {path, room} = surface(kind)
        view = join!(member_conn(conn), path)
        transcription_down!(room)

        assert @down in strap_texts(view)
        refute @down_recording in strap_texts(view)
        assert strap_live(view) == ["assertive"]
      end

      test "starting a recording while down flips the strap with no remount; stopping flips back",
           %{conn: conn, surface: kind} do
        {path, room} = surface(kind)
        view = join!(member_conn(conn), path)
        transcription_down!(room)
        assert @down in strap_texts(view)

        {:ok, recording} = Meetings.start_recording(room.id)
        assert @down_recording in strap_texts(view)
        refute @down in strap_texts(view)
        assert strap_live(view) == ["assertive"]

        {:ok, _} = Meetings.stop_recording(recording.id)
        assert @down in strap_texts(view)
        refute @down_recording in strap_texts(view)
      end

      test "a fresh mount with a live recording renders the recording line",
           %{conn: conn, surface: kind} do
        {path, room} = surface(kind)
        {:ok, _recording} = Meetings.start_recording(room.id)
        transcription_down!(room)

        view = join!(member_conn(conn), path)
        assert @down_recording in strap_texts(view)
        refute @down in strap_texts(view)
      end

      test "a recording message for another room is ignored", %{conn: conn, surface: kind} do
        {path, room} = surface(kind)
        view = join!(member_conn(conn), path)
        transcription_down!(room)
        # Drain the down-state broadcast first, so nothing queued refreshes
        # the strap after the row below is written.
        assert @down in strap_texts(view)

        # A live row written with no broadcast: nothing has woken the hooks.
        Repo.insert!(%Recording{room_id: room.id, space_id: room.space_id, status: "recording"})
        assert @down in strap_texts(view)

        Phoenix.PubSub.broadcast(
          Platform.PubSub,
          MeetingsPubSub.service_topic(room.id),
          {:meeting_service_recording, Ecto.UUID.generate()}
        )

        assert @down in strap_texts(view)

        Phoenix.PubSub.broadcast(
          Platform.PubSub,
          MeetingsPubSub.service_topic(room.id),
          {:meeting_service_recording, room.id}
        )

        assert @down_recording in strap_texts(view)
      end
    end
  end

  # ── The /meetings pill ────────────────────────────────────────────────

  test "the recording pill lights for a room whose status is \"recording\"", %{conn: conn} do
    {path, room} = surface(:meetings)
    {:ok, _recording} = Meetings.start_recording(room.id)
    assert Repo.reload(room).status == "recording"
    assert Meetings.get_active_room(room.space_id).id == room.id

    {:ok, view, _html} = live(member_conn(conn), path)
    assert has_element?(view, ~s([data-role="meeting-recording-pill"]))
  end
end
