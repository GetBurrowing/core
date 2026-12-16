defmodule Platform.Meetings.DmCallSurfacesTest do
  @moduledoc """
  Task 01a2391c stage 3 (ADR 0067): a DM call is in NO meeting list a person
  reads. Stage 1 put the kind predicate (`Meeting.only_meetings/1`) under the
  listing functions; this file renders the surfaces themselves, through the
  router, for a live and for an ended DM call:

    * the meetings index on the `meet.` host and its archive (meeting
      summaries and the per-meeting transcript and canvas chips),
    * the calendar week (`/calendar`, which the app-host `/meetings` now
      redirects to),
    * `GET /api/app/meetings`, the iOS app's meeting list,
    * the inbox (no `meeting_*` row of any kind for either member),
    * the transcript bridge (`Meetings.meeting_id_for_space/2`), which is
      what attaches a transcript to a meeting.

  Every absence has a positive control on the same page: a real meeting the
  same viewer DOES see there. A page that listed nothing would otherwise pass
  every refute. No rendered page may read `Untitled` or `Call with`, the
  stored name of a DM call.

  The DM call is created the way production creates it, by pressing call
  (`Meetings.join_for_user/3`); transports go to a recorder, never to APNs.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Inbox.Item
  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Mobile
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tenancy.OrgMembership

  defmodule Recorder do
    @moduledoc false
    def deliver_voip_to_user(_user_id, _payload), do: :ok
    def fan_out_to_humans(_ids, _payload, _opts \\ []), do: :ok
    def fan_out_to_user(_user_id, _payload, _opts \\ []), do: :ok
  end

  setup do
    livekit = Application.get_env(:platform, :livekit, [])
    meetings_enabled = Application.get_env(:platform, :meetings_enabled)

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: "test-livekit-secret-0123456789abcdef",
      url: "wss://livekit.test"
    )

    Application.put_env(:platform, :meetings_enabled, true)
    Application.put_env(:platform, :notifications_module, Recorder)
    Application.put_env(:platform, :voip_push_module, Recorder)

    on_exit(fn ->
      Application.put_env(:platform, :livekit, livekit)
      Application.put_env(:platform, :meetings_enabled, meetings_enabled)
      Application.delete_env(:platform, :notifications_module)
      Application.delete_env(:platform, :voip_push_module)
    end)

    acme = Platform.TenancyFixtures.acme_org_id()
    alice = user!("Alice Park") |> member!(acme)
    bob = user!("Bob Lee") |> member!(acme)
    {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

    {:ok, project} =
      Tasks.create_project(%{
        name: "DM Surfaces #{System.unique_integer([:positive])}",
        org_id: acme
      })

    now = DateTime.utc_now()

    {:ok, upcoming} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Roadmap Sync Upcoming",
        scheduled_start_at: DateTime.add(now, 60, :second),
        scheduled_end_at: DateTime.add(now, 3600, :second)
      })

    {:ok, ran} =
      Meetings.create_meeting(%{project_id: project.id, name: "Roadmap Sync Archived"})

    ran = ran!(ran, DateTime.add(now, -7200, :second), DateTime.add(now, -3600, :second))

    assert {:ok, _} = Meetings.join_for_user(dm.id, alice.id, alice.name)
    assert [call] = dm_calls(dm)
    assert call.name == "Call with Bob Lee", "fixture: the stored, caller-relative name"

    %{alice: alice, bob: bob, dm: dm, call: call, upcoming: upcoming, ran: ran}
  end

  # ── Fixtures ───────────────────────────────────────────────────────────────

  defp user!(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "dm-surfaces-#{n}@example.com",
      name: name,
      oidc_sub: "oidc-dm-surfaces-#{n}"
    })
  end

  defp member!(user, org_id) do
    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org_id, role: "member"})
    |> Repo.insert!()

    user
  end

  defp ran!(%Meeting{} = meeting, started_at, ended_at) do
    {:ok, live} =
      meeting |> Meeting.status_changeset("live", %{started_at: started_at}) |> Repo.update()

    {:ok, ended} =
      live |> Meeting.status_changeset("ended", %{ended_at: ended_at}) |> Repo.update()

    ended
  end

  defp dm_calls(space) do
    Repo.all(from(m in Meeting, where: m.chat_space_id == ^space.id and m.kind == "dm_call"))
  end

  defp end_call!(call) do
    assert {:ok, %Meeting{status: "ended"}} = Meetings.end_meeting(call)
  end

  defp meet_conn(conn, user),
    do: %{Plug.Test.init_test_session(conn, current_user_id: user.id) | host: "meet.example.com"}

  defp app_conn(conn, user), do: Plug.Test.init_test_session(conn, current_user_id: user.id)

  defp bearer!(conn, user) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    {:ok, code} = Mobile.issue_exchange_code(user, challenge)
    {:ok, %{token: token}} = Mobile.exchange_code(code, verifier, %{app_install_id: "dm-surf"})
    Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token)
  end

  # The DM call is absent from a rendered page: no id, no slug, no stored
  # name, and none of the strings an unnamed or stored DM call would show.
  defp refute_dm_call(html, call, surface) do
    refute html =~ call.id, "#{surface}: lists the DM call's id"
    refute html =~ "Call with", "#{surface}: shows a DM call's stored name"
    refute html =~ "Untitled", "#{surface}: shows an untitled meeting"
  end

  defp assert_surfaces(conn, viewer, call, upcoming, ran) do
    # The meetings index on the meet host, with the upcoming real meeting as
    # its positive control.
    {:ok, _view, index} = live(meet_conn(conn, viewer), ~p"/meetings")
    assert index =~ upcoming.name, "positive control: the index lists a real meeting"
    refute_dm_call(index, call, "meetings index")

    # Its archive: the summaries of ended meetings and their chips.
    {:ok, _view, archive} = live(meet_conn(conn, viewer), ~p"/meetings?view=archive")
    assert archive =~ ran.name, "positive control: the archive lists an ended real meeting"
    refute_dm_call(archive, call, "meetings archive")

    # The calendar week. The app-host /meetings lands here.
    assert {:error, {:live_redirect, %{to: "/calendar"}}} =
             live(app_conn(conn, viewer), "/meetings")

    {:ok, _view, calendar} = live(app_conn(conn, viewer), "/calendar")
    assert calendar =~ upcoming.name, "positive control: the calendar shows a real meeting"
    refute_dm_call(calendar, call, "calendar")

    # The iOS app's meeting list.
    listed = conn |> bearer!(viewer) |> get("/api/app/meetings") |> json_response(200)
    ids = Enum.map(listed["meetings"], & &1["id"])
    assert upcoming.id in ids, "positive control: the app lists a real meeting"
    refute call.id in ids
    refute Enum.any?(listed["meetings"], &String.starts_with?(&1["name"] || "", "Call with"))
  end

  defp meeting_inbox_rows(user) do
    Repo.all(
      from(i in Item,
        where: i.user_id == ^user.id and (like(i.kind, "meeting%") or i.source_type == "meeting")
      )
    )
  end

  # ── Surfaces ───────────────────────────────────────────────────────────────

  describe "a live DM call" do
    test "appears on no meetings page, calendar or app list, for the caller or the callee",
         %{conn: conn} = ctx do
      assert ctx.call.status == "live"

      for viewer <- [ctx.alice, ctx.bob] do
        assert_surfaces(conn, viewer, ctx.call, ctx.upcoming, ctx.ran)
      end
    end

    test "writes no inbox row and attaches no transcript to a meeting", ctx do
      assert meeting_inbox_rows(ctx.alice) == []
      assert meeting_inbox_rows(ctx.bob) == []

      assert Meetings.meeting_id_for_space(ctx.dm.id) == nil
      assert Meetings.meeting_id_for_space(ctx.dm.id, DateTime.utc_now()) == nil

      assert Meetings.meeting_id_for_space(ctx.ran.chat_space_id, ctx.ran.started_at) ==
               ctx.ran.id,
             "positive control: the bridge does attach a real meeting's transcript"
    end

    # Task 01a27cea stage 1, the falsifier: the in-call "Open full meeting"
    # button opened /meetings/<slug>, and a DM call has no meeting page.
    # As the callee, a member of the DM space, both the slug and the id
    # route refuse it and bounce to the meetings list.
    test "has no meeting page: its slug and its id redirect the callee with not found",
         %{conn: conn} = ctx do
      assert ctx.call.status == "live"
      assert is_binary(ctx.call.slug) and ctx.call.slug != ""
      assert Enum.any?(Chat.list_participants(ctx.dm.id), &(&1.participant_id == ctx.bob.id))

      for ref <- [ctx.call.slug, ctx.call.id] do
        assert {:error,
                {:live_redirect, %{to: "/meetings", flash: %{"error" => "Meeting not found."}}}} =
                 live(app_conn(conn, ctx.bob), "/meetings/#{ref}")
      end

      # Positive control: the same viewer on the same route opens a real
      # meeting's page rather than bouncing.
      assert {:ok, _view, html} = live(app_conn(conn, ctx.bob), "/meetings/#{ctx.upcoming.slug}")
      assert html =~ ctx.upcoming.name
    end
  end

  describe "an ended DM call" do
    test "appears on no meetings page, calendar or app list, for the caller or the callee",
         %{conn: conn} = ctx do
      end_call!(ctx.call)

      for viewer <- [ctx.alice, ctx.bob] do
        assert_surfaces(conn, viewer, ctx.call, ctx.upcoming, ctx.ran)
      end
    end

    test "writes no inbox row (no meeting_cancelled or ended notice)", ctx do
      end_call!(ctx.call)

      assert meeting_inbox_rows(ctx.alice) == []
      assert meeting_inbox_rows(ctx.bob) == []
      assert Meetings.meeting_id_for_space(ctx.dm.id) == nil
    end
  end
end
