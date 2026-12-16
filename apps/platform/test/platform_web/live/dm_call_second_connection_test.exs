defmodule PlatformWeb.DmCallSecondConnectionTest do
  @moduledoc """
  Task 01a2391c stage 6 (ADR 0067 addendum 3): one person, two connections.

  The iOS app and a browser both join LiveKit as `user:<id>`. LiveKit allows
  one participant per identity per room, so the second connection to arrive
  replaces the first with `DUPLICATE_IDENTITY`, and the replaced client then
  reports its leave. `meeting_participants` holds ONE row per (room, user), so
  before this stage that leave closed the row of the connection still in the
  call: the room looked empty, the callee's join ended the call as stale,
  made a new one and rang the caller back.

  The fix: a leave that carries the `DUPLICATE_IDENTITY` disconnect reason
  stamps nothing (`Meetings.mark_live_participant_left/2`). The web client
  sends it on `meeting_left`, the app on its leave POST, the webhook as
  `disconnectReason`. A genuinely empty call still ends; that guard is here
  too, labelled as one.

  Transports go to a recorder, never APNs; payloads are asserted by key and
  id, and no token is ever printed.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Platform.ExternalUserFixtures

  alias Platform.Chat
  alias Platform.Meetings
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Ring
  alias Platform.Mobile
  alias Platform.Repo
  alias Platform.Tenancy

  defmodule Recorder do
    @moduledoc false
    def install(pid), do: :persistent_term.put({__MODULE__, :owner}, pid)
    def uninstall, do: :persistent_term.erase({__MODULE__, :owner})

    def deliver_voip_to_user(user_id, payload), do: notify({:voip, user_id, payload})

    def fan_out_to_humans(participant_ids, payload, opts \\ []),
      do: notify({:notif, participant_ids, payload, opts})

    def fan_out_to_user(user_id, payload, _opts \\ []),
      do: notify({:notif_user, user_id, payload})

    defp notify(msg) do
      case :persistent_term.get({__MODULE__, :owner}, nil) do
        nil -> :ok
        owner -> send(owner, msg)
      end

      :ok
    end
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
    Recorder.install(self())

    on_exit(fn ->
      Application.put_env(:platform, :livekit, livekit)
      Application.put_env(:platform, :meetings_enabled, meetings_enabled)
      Application.delete_env(:platform, :notifications_module)
      Application.delete_env(:platform, :voip_push_module)
      Recorder.uninstall()
    end)

    org = Tenancy.get_org_by_slug!("globex")
    alice = member!(org, "Alice Park")
    bob = member!(org, "Bob Lee")
    {:ok, dm} = Chat.find_or_create_dm(alice.id, "user", bob.id)

    %{alice: alice, bob: bob, dm: dm, app_token: app_token!(alice)}
  end

  # ── Fixtures ───────────────────────────────────────────────────────────────

  defp member!(org, name) do
    user = create_user!()
    plain_member!(user, org)
    {:ok, user} = user |> Ecto.Changeset.change(name: name) |> Repo.update()
    user
  end

  defp app_token!(user) do
    verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
    {:ok, code} = Mobile.issue_exchange_code(user, challenge)
    {:ok, %{token: token}} = Mobile.exchange_code(code, verifier, %{app_install_id: "install-a"})
    token
  end

  defp open_as(user, space) do
    {:ok, view, _html} =
      build_conn()
      |> init_test_session(current_user_id: user.id)
      |> live(~p"/chat/#{space.slug || space.id}")

    view
  end

  # Press call and return the join-meeting payload's meeting id.
  defp press_call(view) do
    render_click(view, "meeting_join", %{})
    assert_push_event(view, "join-meeting", payload)
    payload.meeting_id
  end

  defp app(path, token, params \\ %{}) do
    build_conn()
    |> put_req_header("authorization", "Bearer " <> token)
    |> post(path, params)
  end

  defp native_join!(token, meeting_id) do
    conn = app("/api/app/meetings/#{meeting_id}/join", token)
    assert %{"meeting" => %{"id" => ^meeting_id}} = json_response(conn, 200)
  end

  defp native_leave!(token, meeting_id, params) do
    conn = app("/api/app/meetings/#{meeting_id}/leave", token, params)
    assert response(conn, 204)
  end

  defp dm_calls(space) do
    Repo.all(
      from(m in Meeting,
        where: m.chat_space_id == ^space.id and m.kind == "dm_call",
        order_by: [asc: m.inserted_at]
      )
    )
  end

  defp count_for(schema, user) do
    Repo.aggregate(from(r in schema, where: r.user_id == ^user.id), :count)
  end

  defp voip_to(user_id) do
    receive_voip(user_id, [])
  end

  defp receive_voip(user_id, acc) do
    receive do
      {:voip, ^user_id, payload} -> receive_voip(user_id, [payload | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # A's call from the DM inside the app: the in-app web view presses call
  # (creating the dm_call and ringing B) and hands off to the native join.
  defp a_calls_from_the_app(ctx) do
    meeting_id = ctx.alice |> open_as(ctx.dm) |> press_call()
    assert is_binary(meeting_id)
    native_join!(ctx.app_token, meeting_id)
    meeting_id
  end

  defp assert_one_call_and_nothing_for_a(ctx, meeting_id, b_meeting_id) do
    assert b_meeting_id == meeting_id
    assert [%Meeting{id: ^meeting_id, status: "live"}] = dm_calls(ctx.dm)
    assert count_for(Ring, ctx.alice) == 0
    assert count_for(Invite, ctx.alice) == 0
    assert voip_to(ctx.alice.id) == []
  end

  # ── Regression: the reviewer's sequence ────────────────────────────────────

  describe "A in the call from the app AND the web (regression)" do
    test "the replaced web connection's leave keeps A in the call: B's join reuses it, A is never rung",
         ctx do
      meeting_id = a_calls_from_the_app(ctx)

      # B was rung once, at the start (positive control on the same seam).
      assert [%{"meeting_id" => ^meeting_id}] = voip_to(ctx.bob.id)

      # A's web tab joins the same call ...
      web = open_as(ctx.alice, ctx.dm)
      assert press_call(web) == meeting_id

      # ... and LiveKit replaces it with A's native connection
      # (DUPLICATE_IDENTITY); the web client reports that leave.
      render_hook(web, "meeting_left", %{"reason" => "duplicate_identity"})

      # B answers by joining.
      b_meeting_id = ctx.bob |> open_as(ctx.dm) |> press_call()

      assert_one_call_and_nothing_for_a(ctx, meeting_id, b_meeting_id)
      assert voip_to(ctx.bob.id) == []
      # A (still on the native connection) and B are both on the roster.
      assert length(Meetings.active_participants_for_space(ctx.dm.id)) == 2
    end

    test "the replaced native connection's leave keeps A in the call: B's join reuses it, A is never rung",
         ctx do
      meeting_id = a_calls_from_the_app(ctx)
      _ = voip_to(ctx.bob.id)

      # The web tab joins after the native call, so LiveKit replaces the
      # native connection this time; the app posts its leave with the reason.
      web = open_as(ctx.alice, ctx.dm)
      assert press_call(web) == meeting_id
      native_leave!(ctx.app_token, meeting_id, %{"disconnect_reason" => "duplicate_identity"})

      b_meeting_id = ctx.bob |> open_as(ctx.dm) |> press_call()

      assert_one_call_and_nothing_for_a(ctx, meeting_id, b_meeting_id)
    end
  end

  # ── Guard: a genuinely empty call still ends (passes on the old head too) ──

  describe "guard: both of A's connections leave for real" do
    test "B's join ends the empty call, makes a fresh row and rings A", ctx do
      meeting_id = a_calls_from_the_app(ctx)
      _ = voip_to(ctx.bob.id)

      web = open_as(ctx.alice, ctx.dm)
      assert press_call(web) == meeting_id

      render_hook(web, "meeting_left", %{})
      native_leave!(ctx.app_token, meeting_id, %{})
      assert Meetings.active_participants_for_space(ctx.dm.id) == []

      b_meeting_id = ctx.bob |> open_as(ctx.dm) |> press_call()

      assert b_meeting_id != meeting_id

      assert [%Meeting{id: ^meeting_id, status: "ended"}, %Meeting{id: ^b_meeting_id}] =
               dm_calls(ctx.dm)

      assert [%Ring{user_id: alice_id}] =
               Repo.all(from(r in Ring, where: r.meeting_id == ^b_meeting_id))

      assert alice_id == ctx.alice.id
      assert [%{"meeting_id" => ^b_meeting_id}] = voip_to(ctx.alice.id)
    end
  end

  # ── The shared leave path: webhook, and a channel quick call ───────────────

  describe "the shared leave path" do
    test "a participant_left whose disconnect reason is DUPLICATE_IDENTITY leaves the row open",
         ctx do
      meeting_id = a_calls_from_the_app(ctx)
      room = Meetings.get_active_room(ctx.dm.id)

      assert {:error, :superseded} =
               Meetings.mark_live_participant_left(room, %{
                 identity: "user:#{ctx.alice.id}",
                 name: nil,
                 disconnect_reason: "DUPLICATE_IDENTITY"
               })

      assert [_a] = Meetings.active_participants_for_space(ctx.dm.id)
      assert [%Meeting{id: ^meeting_id, status: "live"}] = dm_calls(ctx.dm)
    end

    test "a channel quick call: A's replaced tab leaves A on the roster; a real leave removes A",
         ctx do
      n = System.unique_integer([:positive])

      {:ok, channel} =
        Chat.create_space(%{name: "Second Conn #{n}", slug: "second-conn-#{n}", kind: "channel"})

      {:ok, _} =
        Chat.add_participant(channel.id, %{
          participant_type: "user",
          participant_id: ctx.alice.id,
          display_name: ctx.alice.name,
          joined_at: DateTime.utc_now()
        })

      first = open_as(ctx.alice, channel)
      assert press_call(first) == nil
      second = open_as(ctx.alice, channel)
      assert press_call(second) == nil

      render_hook(first, "meeting_left", %{"reason" => "duplicate_identity"})
      assert [_a] = Meetings.active_participants_for_space(channel.id)

      # Guard: the surviving tab's ordinary leave still removes A.
      render_hook(second, "meeting_left", %{})
      assert Meetings.active_participants_for_space(channel.id) == []
    end
  end
end
