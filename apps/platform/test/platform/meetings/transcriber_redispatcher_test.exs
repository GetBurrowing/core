defmodule Platform.Meetings.TranscriberRedispatcherTest do
  @moduledoc """
  Task 01a2865d stage 2: core sends the transcriber back into a still-live
  room after its job ends, through signed LiveKit webhooks end to end.

  Each `CreateDispatch` the loop makes reaches a `Req.Test` stub (the
  `:livekit_req_client` seam `livekit_agent_dispatch_test.exs` uses), which
  sends the body to the test pid. The redispatcher under test is a fresh
  `start_supervised!` copy with millisecond backoff, the application's own
  child stopped for the duration. A "gated" stub holds each dispatch until
  the test says go, so a join, a leave or a `room_finished` can be placed
  exactly while a dispatch is in flight.

  `async: false`: LiveKit config, the Req client and the backoff are
  application env, and the redispatcher is a named process.
  """
  use PlatformWeb.ConnCase, async: false

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.LivekitTestHelpers
  alias Platform.Meetings
  alias Platform.Meetings.ServiceState
  alias Platform.Meetings.TranscriberRedispatcher
  alias Platform.Repo

  @webhook "/api/webhooks/livekit"
  @stub :transcriber_redispatcher_test
  @dispatch_path "/twirp/livekit.AgentDispatchService/CreateDispatch"

  setup do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    saved =
      Map.new(
        [
          :livekit,
          :livekit_req_client,
          :livekit_webhook_signature_required,
          :transcriber_redispatch_backoff_ms,
          :transcriber_presence_threshold_seconds
        ],
        &{&1, Application.fetch_env(:platform, &1)}
      )

    on_exit(fn ->
      Enum.each(saved, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    # The room exists before LiveKit is configured, so `ensure_room/1` never
    # reaches the stub.
    room = live_room!()

    Application.put_env(:platform, :livekit,
      api_key: "test-livekit-key",
      api_secret: LivekitTestHelpers.default_secret(),
      url: "wss://livekit.test"
    )

    Application.put_env(:platform, :livekit_webhook_signature_required, true)
    Application.put_env(:platform, :transcriber_redispatch_backoff_ms, [1, 1, 2])

    {:ok, _} = Application.ensure_all_started(:req)
    Application.put_env(:platform, :livekit_req_client, Req.new(plug: {Req.Test, @stub}))

    Process.flag(:trap_exit, true)
    :ok = Supervisor.terminate_child(Platform.Supervisor, TranscriberRedispatcher)

    on_exit(fn ->
      case Supervisor.restart_child(Platform.Supervisor, TranscriberRedispatcher) do
        {:ok, _} -> :ok
        {:error, :running} -> :ok
        {:error, {:already_started, _}} -> :ok
      end
    end)

    pid = start_supervised!(TranscriberRedispatcher)
    Req.Test.allow(@stub, self(), pid)
    on_exit(fn -> ServiceState.reset(room.id) end)

    %{room: room, pid: pid}
  end

  # ── Fixtures ─────────────────────────────────────────────────────────────

  defp live_room! do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "TR #{n}", slug: "tr-#{n}", kind: "channel"})
    {:ok, room} = Meetings.ensure_room(space.id)
    {:ok, room} = Meetings.activate_room(room)
    room
  end

  defp user! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "tr-#{n}@example.com",
      name: "Human #{n}",
      oidc_sub: "oidc-tr-#{n}"
    })
  end

  # Free-running stub: every CreateDispatch body goes to the test pid and
  # gets `status`.
  defp stub!(status \\ 200) do
    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      if conn.request_path == @dispatch_path do
        {:ok, body, _conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:create_dispatch, Jason.decode!(body)})
      end

      conn |> Plug.Conn.put_status(status) |> Req.Test.json(%{"id" => "AD_test"})
    end)
  end

  # Gated stub: each CreateDispatch reports `{:in_flight, body, pid}` and
  # waits for `:go` before answering 200.
  defp gated_stub! do
    test_pid = self()

    Req.Test.stub(@stub, fn conn ->
      if conn.request_path == @dispatch_path do
        {:ok, body, _conn} = Plug.Conn.read_body(conn)
        send(test_pid, {:in_flight, Jason.decode!(body), self()})

        receive do
          :go -> :ok
        after
          2_000 -> :ok
        end
      end

      Req.Test.json(conn, %{"id" => "AD_test"})
    end)
  end

  defp transcriber(room, sid \\ nil) do
    %{
      "identity" => "transcriber:#{room.livekit_room_name}",
      "name" => "Transcription",
      "sid" => sid || "PA_tr_#{System.unique_integer([:positive])}"
    }
  end

  defp human(user), do: %{"identity" => "user:#{user.id}", "name" => user.name, "sid" => "PA_h"}

  defp signed_post(conn, payload) do
    {body, jwt} = LivekitTestHelpers.sign_livekit_payload(payload)

    conn
    |> put_req_header("content-type", "application/json")
    |> put_req_header("authorization", jwt)
    |> post(@webhook, body)
  end

  defp event(conn, room, name, participant) do
    conn
    |> signed_post(%{
      "event" => name,
      "room" => %{"name" => room.livekit_room_name},
      "participant" => participant
    })
    |> json_response(200)
  end

  defp room_finished(conn, room) do
    signed_post(conn, %{
      "event" => "room_finished",
      "room" => %{"name" => room.livekit_room_name, "sid" => "RM_tr"}
    })
  end

  # A meeting with a human and a seated transcriber.
  defp seated!(conn, room) do
    user = user!()
    event(conn, room, "participant_joined", human(user))
    tr = transcriber(room)
    event(conn, room, "participant_joined", tr)
    %{user: user, tr: tr}
  end

  # Flush the redispatcher's mailbox: a call returns only after every cast
  # and tick queued before it has run.
  defp sync(pid), do: :sys.get_state(pid)

  defp waiting?(room), do: Enum.any?(TranscriberRedispatcher.status(), &(&1.room_id == room.id))

  # ── (a) a transcriber leave with a human in the room dispatches ─────────

  test "(a) a signed participant_left for the transcriber, a human active, dispatches it",
       %{conn: conn, room: room} do
    stub!()
    %{tr: tr} = seated!(conn, room)

    assert %{"status" => "ok"} = event(conn, room, "participant_left", tr)

    assert_receive {:create_dispatch, body}, 1_000
    assert body["room"] == room.livekit_room_name
    assert body["agent_name"] == Meetings.transcriber_agent_name()
  end

  # ── (b) a 200 is not success ────────────────────────────────────────────

  test "(b) a 200 with no join keeps dispatching", %{conn: conn, room: room, pid: pid} do
    stub!()
    %{tr: tr} = seated!(conn, room)
    event(conn, room, "participant_left", tr)

    for _ <- 1..4, do: assert_receive({:create_dispatch, _}, 1_000)

    sync(pid)
    [row] = Enum.filter(TranscriberRedispatcher.status(), &(&1.room_id == room.id))
    assert row.attempts >= 4
    assert row.last_result == "dispatched"
    assert %DateTime{} = row.waiting_since
  end

  # ── (c) the join stops the loop ─────────────────────────────────────────

  test "(c) the transcriber's participant_joined stops the attempts",
       %{conn: conn, room: room, pid: pid} do
    stub!()
    %{tr: tr} = seated!(conn, room)
    event(conn, room, "participant_left", tr)
    assert_receive {:create_dispatch, _}, 1_000

    event(conn, room, "participant_joined", transcriber(room))
    sync(pid)
    flush_dispatches()

    refute_receive {:create_dispatch, _}, 50
    refute waiting?(room)
  end

  # ── (d) room_finished, or no human left ─────────────────────────────────

  test "(d) room_finished mid-loop stops the attempts", %{conn: conn, room: room, pid: pid} do
    gated_stub!()
    %{tr: tr} = seated!(conn, room)
    event(conn, room, "participant_left", tr)
    assert_receive {:in_flight, _, stub_pid}, 1_000

    room_finished(conn, room)
    send(stub_pid, :go)
    sync(pid)

    refute_receive {:in_flight, _, _}, 50
    refute waiting?(room)
  end

  test "(d) the last human leaving mid-loop stops the attempts",
       %{conn: conn, room: room, pid: pid} do
    gated_stub!()
    %{user: user, tr: tr} = seated!(conn, room)
    event(conn, room, "participant_left", tr)
    assert_receive {:in_flight, _, stub_pid}, 1_000

    event(conn, room, "participant_left", human(user))
    send(stub_pid, :go)
    sync(pid)

    refute_receive {:in_flight, _, _}, 50
    refute waiting?(room)
  end

  test "(d) a transcriber leave with no human in the room dispatches nothing",
       %{conn: conn, room: room, pid: pid} do
    stub!()
    tr = transcriber(room)
    event(conn, room, "participant_joined", tr)
    event(conn, room, "participant_left", tr)
    sync(pid)

    refute_receive {:create_dispatch, _}, 50
    refute waiting?(room)
  end

  # ── (e) LiveKit answering 500 ───────────────────────────────────────────

  test "(e) a 500 from LiveKit: the webhook still answers 200 and the loop continues",
       %{conn: conn, room: room, pid: pid} do
    stub!(500)
    %{tr: tr} = seated!(conn, room)

    assert %{"status" => "ok"} = event(conn, room, "participant_left", tr)

    for _ <- 1..3, do: assert_receive({:create_dispatch, _}, 1_000)
    sync(pid)
    [row] = Enum.filter(TranscriberRedispatcher.status(), &(&1.room_id == room.id))
    assert row.last_result == "http_error"
  end

  test "LiveKit not configured is recorded as not_configured", %{conn: conn, room: room, pid: pid} do
    Application.put_env(:platform, :transcriber_redispatch_backoff_ms, [0, 60_000])
    stub!()
    %{tr: tr} = seated!(conn, room)
    Application.put_env(:platform, :livekit, api_key: nil, api_secret: nil, url: nil)
    Application.put_env(:platform, :livekit_webhook_signature_required, false)

    conn
    |> post(@webhook, %{
      "event" => "participant_left",
      "room" => %{"name" => room.livekit_room_name},
      "participant" => tr
    })
    |> json_response(200)

    # The first sync runs the cast (which arms a 0 ms tick), the second the tick.
    sync(pid)
    sync(pid)
    refute_receive {:create_dispatch, _}, 20
    [row] = Enum.filter(TranscriberRedispatcher.status(), &(&1.room_id == room.id))
    assert row.attempts == 1
    assert row.last_result == "not_configured"
  end

  # ── Moore A: duplicate dispatch / eviction ping-pong ────────────────────

  test "(A) a DUPLICATE_IDENTITY eviction of a transcriber starts no loop",
       %{conn: conn, room: room, pid: pid} do
    stub!()
    %{tr: old} = seated!(conn, room)

    # A second job joins as the same identity; LiveKit evicts the first.
    event(conn, room, "participant_joined", transcriber(room))

    assert %{"status" => "ignored"} =
             event(
               conn,
               room,
               "participant_left",
               Map.put(old, "disconnectReason", "DUPLICATE_IDENTITY")
             )

    sync(pid)
    refute_receive {:create_dispatch, _}, 50
    refute waiting?(room)
  end

  test "(A) an evicted session's leave arriving with a stale sid and no reason starts no loop",
       %{conn: conn, room: room, pid: pid} do
    stub!()
    %{tr: old} = seated!(conn, room)
    event(conn, room, "participant_joined", transcriber(room))

    assert %{"status" => "ignored"} = event(conn, room, "participant_left", old)

    sync(pid)
    refute_receive {:create_dispatch, _}, 50
    refute waiting?(room)
  end

  test "(A) transcriber_left while a transcriber row is still active does not dispatch",
       %{conn: conn, room: room, pid: pid} do
    stub!()
    seated!(conn, room)

    TranscriberRedispatcher.transcriber_left(room)
    sync(pid)

    refute_receive {:create_dispatch, _}, 50
    refute waiting?(room)
  end

  test "(A) a second leave for the same room keeps one loop", %{conn: conn, room: room, pid: pid} do
    # One tick at 1 ms, the next a minute out: a second loop would show up
    # as a second dispatch right away.
    Application.put_env(:platform, :transcriber_redispatch_backoff_ms, [1, 60_000])
    stub!()
    %{tr: tr} = seated!(conn, room)
    event(conn, room, "participant_left", tr)
    TranscriberRedispatcher.transcriber_left(room)
    TranscriberRedispatcher.transcriber_left(room)

    assert_receive {:create_dispatch, _}, 1_000
    refute_receive {:create_dispatch, _}, 100

    assert map_size(sync(pid)) == 1
    [row] = Enum.filter(TranscriberRedispatcher.status(), &(&1.room_id == room.id))
    assert row.attempts == 1
  end

  # ── Moore B: a join mid-attempt stops ALL further dispatches ────────────

  test "(B) a join while a dispatch is in flight stops every further dispatch",
       %{conn: conn, room: room, pid: pid} do
    gated_stub!()
    %{tr: tr} = seated!(conn, room)
    event(conn, room, "participant_left", tr)
    assert_receive {:in_flight, _, stub_pid}, 1_000

    # Queued behind the in-flight call; the next tick is armed after it.
    event(conn, room, "participant_joined", transcriber(room))
    send(stub_pid, :go)
    sync(pid)

    refute_receive {:in_flight, _, _}, 50
    refute waiting?(room)
  end

  test "(B) a join between backoff ticks stops every further dispatch",
       %{conn: conn, room: room, pid: pid} do
    Application.put_env(:platform, :transcriber_redispatch_backoff_ms, [1, 60_000])
    stub!()
    %{tr: tr} = seated!(conn, room)
    event(conn, room, "participant_left", tr)
    assert_receive {:create_dispatch, _}, 1_000

    %{room_id: _} = Enum.find(TranscriberRedispatcher.status(), &(&1.room_id == room.id))
    armed_ref = Map.fetch!(sync(pid), room.id)

    # The second tick is a minute out; the join lands between the two.
    event(conn, room, "participant_joined", transcriber(room))
    sync(pid)
    refute waiting?(room)

    # Fire the armed tick now: the loop is gone, so it must not dispatch.
    send(pid, {:attempt, room.id, armed_ref})
    sync(pid)
    refute_receive {:create_dispatch, _}, 50
  end

  # ── Task 01a2865d stage 3: the room is told once ──────────────────────

  test "several re-dispatch attempts move the notice to down exactly once, and the rejoin writes one gap",
       %{conn: conn, room: room, pid: pid} do
    Application.put_env(:platform, :transcriber_presence_threshold_seconds, 0)
    stub!()
    %{tr: tr} = seated!(conn, room)
    :ok = Phoenix.PubSub.subscribe(Platform.PubSub, Platform.Meetings.PubSub.room_topic(room.id))
    # The first seat can itself log a switch to primary; count from the leave.
    before = length(gap_entries(room))

    event(conn, room, "participant_left", tr)
    for _ <- 1..4, do: assert_receive({:create_dispatch, _}, 1_000)
    sync(pid)
    _ = :sys.get_state(ServiceState)

    downs =
      for {:meeting_service_state, room_id, state} <- drain_service_states(),
          room_id == room.id,
          state.transcription.tier == :down,
          state.transcription.reason == :transcriber_absent,
          do: state

    assert length(downs) == 1
    assert ServiceState.get(room.id).transcription.reason == :transcriber_absent

    event(conn, room, "participant_joined", transcriber(room))
    sync(pid)
    assert [gap] = Enum.drop(gap_entries(room), before)
    refute gap["started_at"] == gap["ended_at"]
  end

  defp drain_service_states(acc \\ []) do
    receive do
      {:meeting_service_state, _, _} = msg -> drain_service_states([msg | acc])
    after
      50 -> Enum.reverse(acc)
    end
  end

  defp gap_entries(room) do
    case Meetings.get_transcript_for_room(room.livekit_room_name) do
      %{segments: segments} -> Enum.filter(segments, &(&1["kind"] == "gap"))
      _ -> []
    end
  end

  defp flush_dispatches do
    receive do
      {:create_dispatch, _} -> flush_dispatches()
    after
      0 -> :ok
    end
  end
end
