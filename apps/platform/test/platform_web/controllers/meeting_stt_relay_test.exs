defmodule PlatformWeb.MeetingSttRelayTest do
  @moduledoc """
  `POST /api/meetings/stt/v1/audio/transcriptions` (task 01a22918 stage 1):
  the transcriber's STT relay. Every outbound call goes to a `Req.Test`
  stub that reports each call (URL and bearer) to the test process, so
  "no second call" is counted, not assumed.

  `async: false`: MEETING_AGENT_TOKEN is OS env, the route cache is
  node-wide, the own-key endpoint is application env, and the link runs in
  its own process in one test.
  """

  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings.Room
  alias Platform.Meetings.ServiceState

  @path "/api/meetings/stt/v1/audio/transcriptions"
  @agent_token "relay-agent-token-#{System.unique_integer([:positive])}"
  @token "bgw_relay-test-token-8e7d6c5b"
  @gateway "https://gateway.relay.test/api/gateway/v1"
  @own "https://own-stt.relay.test/v1"
  @own_key "own-stt-key-relay-test-3c2b1a"
  @boundary "relay-boundary-01a22918"
  @audio <<0, 1, 2, 3, 255, 254, 13, 10, 45, 45>>

  setup context do
    Req.Test.set_req_test_to_shared(context)
    prior = System.get_env("MEETING_AGENT_TOKEN")
    System.put_env("MEETING_AGENT_TOKEN", @agent_token)
    saved = Application.fetch_env(:platform, :meetings_stt_customer)
    Application.delete_env(:platform, :meetings_stt_customer)
    GatewayRoute.reset_cache()

    on_exit(fn ->
      if is_nil(prior),
        do: System.delete_env("MEETING_AGENT_TOKEN"),
        else: System.put_env("MEETING_AGENT_TOKEN", prior)

      case saved do
        {:ok, value} -> Application.put_env(:platform, :meetings_stt_customer, value)
        :error -> Application.delete_env(:platform, :meetings_stt_customer)
      end

      GatewayRoute.reset_cache()
    end)

    :ok
  end

  # ── Fixtures ────────────────────────────────────────────────────────────

  defp multipart do
    "--#{@boundary}\r\n" <>
      "Content-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n" <>
      "--#{@boundary}\r\n" <>
      "Content-Disposition: form-data; name=\"file\"; filename=\"a.wav\"\r\n" <>
      "Content-Type: audio/wav\r\n\r\n" <> @audio <> "\r\n--#{@boundary}--\r\n"
  end

  defp relay(conn, bearer \\ @agent_token) do
    conn
    |> then(fn c ->
      if bearer, do: put_req_header(c, "authorization", "Bearer " <> bearer), else: c
    end)
    |> put_req_header("content-type", "multipart/form-data; boundary=#{@boundary}")
    |> post(@path, multipart())
  end

  # Every outbound call: {:upstream, url, authorization, content_type, body}.
  defp upstream!(respond) do
    test = self()

    Req.Test.stub(PlatformWeb.MeetingSttRelayController, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      url = "#{conn.scheme}://#{conn.host}#{conn.request_path}"
      [auth] = Plug.Conn.get_req_header(conn, "authorization")
      [type] = Plug.Conn.get_req_header(conn, "content-type")
      send(test, {:upstream, url, auth, type, body})
      respond.(conn)
    end)
  end

  defp gateway_on! do
    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(%{
        "agent_credits" => true,
        "gateway" => %{"base_url" => @gateway, "token" => @token}
      })
  end

  defp gateway_off!, do: {:ok, :off} = GatewayRoute.apply_link(%{"agent_credits" => false})

  defp own_key!,
    do:
      Application.put_env(:platform, :meetings_stt_customer, %{base_url: @own, api_key: @own_key})

  defp refuse(status, code) do
    fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(%{error: %{code: code}}))
    end
  end

  # An install whose meetings are transcribed through this relay.
  defp rendered_relay! do
    before = Application.fetch_env(:platform, :meetings_rendered)

    Application.put_env(:platform, :meetings_rendered, %{
      transcription: "on",
      stt_primary: "relay"
    })

    Platform.Meetings.Readiness.Cache.clear()

    on_exit(fn ->
      case before do
        {:ok, value} -> Application.put_env(:platform, :meetings_rendered, value)
        :error -> Application.delete_env(:platform, :meetings_rendered)
      end

      Platform.Meetings.Readiness.Cache.clear()
    end)
  end

  defp calls do
    receive do
      {:upstream, _, _, _, _} = call -> [call | calls()]
    after
      0 -> []
    end
  end

  # ── Auth ────────────────────────────────────────────────────────────────

  test "401 without the agent token, and no call", %{conn: conn} do
    gateway_on!()
    upstream!(fn conn -> Req.Test.json(conn, %{text: "x"}) end)

    assert relay(conn, nil).status == 401
    assert relay(build_conn(), "wrong-token").status == 401
    assert calls() == []
  end

  test "401 when MEETING_AGENT_TOKEN is unset", %{conn: conn} do
    System.put_env("MEETING_AGENT_TOKEN", "")
    assert relay(conn, "").status == 401
  end

  # ── Routes ──────────────────────────────────────────────────────────────

  test "503 no_stt_route with neither credits nor an own key", %{conn: conn} do
    upstream!(fn conn -> Req.Test.json(conn, %{text: "x"}) end)
    conn = relay(conn)
    assert conn.status == 503
    assert Jason.decode!(conn.resp_body) == %{"error" => %{"code" => "no_stt_route"}}
    assert calls() == []
  end

  test "200 passthrough on the gateway: bytes, boundary and body unchanged", %{conn: conn} do
    gateway_on!()

    upstream!(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(200, ~s({"text":"hello from the gateway"}))
    end)

    conn = relay(conn)
    assert conn.status == 200
    assert conn.resp_body == ~s({"text":"hello from the gateway"})

    assert [{:upstream, url, auth, type, body}] = calls()
    assert url == @gateway <> "/audio/transcriptions"
    assert auth == "Bearer " <> @token
    assert type == "multipart/form-data; boundary=#{@boundary}"
    assert body == multipart()
  end

  test "credits off with a customer key routes to the customer endpoint with the customer key, never a bgw_ token",
       %{conn: conn} do
    own_key!()
    gateway_on!()
    gateway_off!()
    upstream!(fn conn -> Req.Test.json(conn, %{text: "own key"}) end)

    conn = relay(conn)
    assert conn.status == 200
    assert Jason.decode!(conn.resp_body) == %{"text" => "own key"}

    assert [{:upstream, url, auth, _type, body}] = calls()
    assert url == @own <> "/audio/transcriptions"
    assert auth == "Bearer " <> @own_key
    refute auth =~ "bgw_"
    assert body == multipart()
  end

  test "credits off, own key, Burrow Cloud timing out: the audio goes to the own key",
       %{conn: conn} do
    own_key!()

    Req.Test.stub(CloudLink, fn conn -> Req.Test.transport_error(conn, :timeout) end)

    pid =
      start_supervised!(
        {CloudLink,
         config: [url: "https://cloud.relay.test", token: "link-relay"],
         poll_ms: 3_600_000,
         name: nil}
      )

    capture_log(fn -> assert {:error, :link_unreachable} = CloudLink.refresh(pid) end)

    upstream!(fn conn -> Req.Test.json(conn, %{text: "own key"}) end)
    conn = relay(conn)
    assert conn.status == 200
    assert [{:upstream, url, auth, _, _}] = calls()
    assert url == @own <> "/audio/transcriptions"
    assert auth == "Bearer " <> @own_key
  end

  # Dalton's requirement 1: credits OFF plus the install's own key must keep
  # transcribing while Burrow Cloud is down, whether the link times out or
  # answers with an error. Calls to the own endpoint are counted.
  test "a customer-key install keeps transcribing when Burrow Cloud is unreachable" do
    own_key!()
    gateway_off!()

    for {failure, code} <- [
          {fn conn -> Req.Test.transport_error(conn, :timeout) end, :link_unreachable},
          {fn conn -> Plug.Conn.send_resp(conn, 500, "") end, :link_error}
        ] do
      GatewayRoute.reset_cache()
      Req.Test.stub(CloudLink, failure)

      pid =
        start_supervised!(
          {CloudLink,
           config: [url: "https://cloud-down.relay.test", token: "link-relay-down"],
           poll_ms: 3_600_000,
           name: nil},
          id: {CloudLink, code}
        )

      capture_log(fn -> assert {:error, ^code} = CloudLink.refresh(pid) end)

      assert GatewayRoute.current() == {:customer, @own}
      assert GatewayRoute.resolve() == {:customer, @own, @own_key}

      upstream!(fn conn -> Req.Test.json(conn, %{text: "still transcribing"}) end)

      for _ <- 1..2 do
        resp = relay(build_conn())
        assert resp.status == 200
        assert Jason.decode!(resp.resp_body) == %{"text" => "still transcribing"}
      end

      customer_calls = calls()
      assert length(customer_calls) == 2

      for {:upstream, url, auth, _, _} <- customer_calls do
        assert url == @own <> "/audio/transcriptions"
        assert auth == "Bearer " <> @own_key
      end
    end
  end

  # ── Refusals ────────────────────────────────────────────────────────────

  test "a refusal makes no second call", %{conn: conn} do
    # An own key is configured, so a fallback would have somewhere to go.
    own_key!()
    gateway_on!()
    upstream!(refuse(402, "out_of_credits"))

    capture_log(fn ->
      conn = relay(conn)
      assert conn.status == 402
    end)

    assert [{:upstream, url, _, _, _}] = calls()
    assert url == @gateway <> "/audio/transcriptions"
  end

  test "a 402 from the gateway while a customer key exists makes no call to the customer endpoint",
       %{conn: conn} do
    own_key!()
    gateway_on!()
    upstream!(refuse(402, "monthly_cap_reached"))

    capture_log(fn ->
      conn = relay(conn)
      assert conn.status == 402

      assert Jason.decode!(conn.resp_body) == %{
               "error" => %{"code" => "monthly_cap_reached"}
             }
    end)

    calls = calls()
    assert length(calls) == 1
    refute Enum.any?(calls, fn {:upstream, url, _, _, _} -> String.starts_with?(url, @own) end)
    refute Enum.any?(calls, fn {:upstream, _, auth, _, _} -> auth =~ @own_key end)
  end

  test "each refusal code passes through, is recorded, stops live rooms, and makes no further call",
       %{conn: conn} do
    room = %Room{id: Ecto.UUID.generate()}
    _ = ServiceState.open(room)
    on_exit(fn -> ServiceState.reset(room.id) end)

    statuses = %{
      "monthly_cap_reached" => 402,
      "ai_usage_suspended" => 403,
      "out_of_credits" => 402,
      "insufficient_credits_for_estimate" => 402,
      "gateway_provider_unavailable" => 503,
      "price_not_configured" => 503,
      "invalid_gateway_token" => 401
    }

    assert Map.keys(statuses) |> Enum.sort() ==
             GatewayRoute.refusal_codes() |> Map.keys() |> Enum.sort()

    gateway_on!()

    for {code, status} <- statuses do
      upstream!(refuse(status, code))

      log =
        capture_log(fn ->
          resp = relay(build_conn())
          assert resp.status == status
          assert Jason.decode!(resp.resp_body) == %{"error" => %{"code" => code}}
        end)

      atom = Map.fetch!(GatewayRoute.refusal_codes(), code)
      assert [{:upstream, url, _, _, _}] = calls(), "#{code}: more than one call"
      assert url == @gateway <> "/audio/transcriptions"
      assert %{code: ^atom} = GatewayRoute.last_refusal()
      assert log =~ "[meetings] stt_relay gateway refused #{code}"
      refute log =~ @token

      # Stopped with the code, never the device tier: no fallback hides a
      # refusal (canvas 01a22e21 rev 11, task 01a22918 stage 4).
      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.reason} == {:down, atom}
    end

    # A later gateway success clears the standing refusal and brings the
    # room back ("Transcription is back.").
    upstream!(fn conn -> Req.Test.json(conn, %{text: "back"}) end)
    assert relay(conn).status == 200
    assert GatewayRoute.last_refusal() == nil
    t = ServiceState.get(room.id).transcription
    assert t.tier == :normal
    assert %DateTime{} = t.recovered_at
  end

  # Task 01a29583. Mutants: the rooms don't hear of it; every answer frees them; it
  # says "back" before a piece came through; a new room is seeded from old news -> red.
  test "a refusal that Burrow Cloud ends takes the notice from open rooms and from new ones" do
    rendered_relay!()
    [room, early, late] = rooms = for _ <- 1..3, do: Ecto.UUID.generate()
    for id <- rooms, do: on_exit(fn -> ServiceState.reset(id) end)
    settled = fn -> :sys.get_state(ServiceState) end
    # The stopped notice is a tier and a reason; nil is a room without one.
    seen = fn id ->
      _ = settled.()
      t = ServiceState.get(id).transcription
      if t.tier == :down, do: t.reason
    end

    purchase = fn state -> %{"id" => "p1", "state" => state, "age_seconds" => 0} end

    answer = fn more ->
      GatewayRoute.apply_link(
        Map.merge(
          %{
            "agent_credits" => true,
            "ai_usage_suspended" => false,
            "gateway" => %{"base_url" => @gateway, "token" => @token}
          },
          more
        )
      )
    end

    answer.(%{})
    _ = ServiceState.open(%Room{id: room})
    Phoenix.PubSub.subscribe(Platform.PubSub, Platform.Meetings.PubSub.service_topic(room))

    for {code, ends, keeps} <- [
          {"out_of_credits", %{"credit_purchase" => purchase.("credited")},
           %{"credit_purchase" => purchase.("confirming")}},
          {"ai_usage_suspended", %{}, %{"ai_usage_suspended" => true}}
        ] do
      upstream!(refuse(402, code))
      capture_log(fn -> assert relay(build_conn()).status == 402 end)
      atom = String.to_existing_atom(code)
      assert seen.(room) == atom

      answer.(keeps)
      assert {code, seen.(room)} == {code, atom}

      # The control: a room opened now is stopped from the start.
      _ = ServiceState.open(%Room{id: early})
      assert {code, seen.(early)} == {code, atom}
      ServiceState.reset(early)

      answer.(ends)
      assert {code, seen.(room)} == {code, nil}
      # Quietly: nothing has come through yet.
      assert ServiceState.get(room).transcription.recovered_at == nil
      assert_received {:meeting_service_state, ^room, %{transcription: %{tier: :normal}}}
    end

    _ = ServiceState.open(%Room{id: late})
    assert seen.(late) == nil

    # A piece that comes through says that it's back.
    upstream!(refuse(402, "out_of_credits"))
    capture_log(fn -> assert relay(build_conn()).status == 402 end)
    upstream!(fn conn -> Req.Test.json(conn, %{text: "back"}) end)
    assert relay(build_conn()).status == 200
    _ = settled.()
    assert %DateTime{} = ServiceState.get(room).transcription.recovered_at
  end

  # Mutant: the refusal outlives the answer -> red.
  test "refused over an unpaid invoice, then paid: transcription goes to the gateway again",
       %{conn: conn} do
    rendered_relay!()
    ready = fn -> Platform.Meetings.Readiness.pieces().transcription_primary.state end
    gateway_on!()
    assert ready.() == :ok

    upstream!(refuse(402, "ai_usage_suspended"))
    capture_log(fn -> assert relay(build_conn()).status == 402 end)
    assert [_refused] = calls()
    assert GatewayRoute.last_refusal().code == :ai_usage_suspended
    assert ready.() == :down

    {:ok, {:stored, _}} =
      GatewayRoute.apply_link(%{
        "agent_credits" => true,
        "ai_usage_suspended" => false,
        "gateway" => %{"base_url" => @gateway, "token" => nil}
      })

    assert GatewayRoute.last_refusal() == nil
    assert ready.() == :ok

    upstream!(fn conn -> Req.Test.json(conn, %{text: "back"}) end)
    assert relay(conn).status == 200
    assert [{:upstream, url, _, _, _}] = calls()
    assert url == @gateway <> "/audio/transcriptions"
  end

  test "a cap refusal carries limit, raised_by and the cap to the rooms", %{conn: conn} do
    room = %Room{id: Ecto.UUID.generate()}
    _ = ServiceState.open(room)
    on_exit(fn -> ServiceState.reset(room.id) end)
    gateway_on!()

    upstream!(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        402,
        Jason.encode!(%{
          error: %{
            code: "monthly_cap_reached",
            mode: "postpaid",
            limit: "dictation",
            raised_by: "owner",
            cap_millicredits: 20_000,
            spent_millicredits: 20_000,
            available_millicredits: 0,
            estimate_millicredits: 25
          }
        })
      )
    end)

    capture_log(fn -> assert relay(conn).status == 402 end)

    assert %{
             code: :monthly_cap_reached,
             mode: "postpaid",
             limit: "dictation",
             raised_by: "owner",
             cap_millicredits: 20_000
           } = GatewayRoute.last_refusal()

    t = ServiceState.get(room.id).transcription
    assert t.tier == :down
    assert %{limit: "dictation", raised_by: "owner", cap_millicredits: 20_000} = t.refusal
  end

  test "an empty agent pool's buy_agent_credits action is kept", %{conn: conn} do
    gateway_on!()

    upstream!(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        402,
        Jason.encode!(%{
          error: %{
            code: "out_of_credits",
            pool: "agent",
            action: "buy_agent_credits",
            balance_millicredits: 0,
            available_millicredits: 0
          }
        })
      )
    end)

    capture_log(fn -> assert relay(conn).status == 402 end)
    assert %{code: :out_of_credits, action: "buy_agent_credits"} = GatewayRoute.last_refusal()
  end

  test "an unknown gateway error passes through and is not recorded", %{conn: conn} do
    gateway_on!()
    upstream!(refuse(400, "something_else"))

    capture_log(fn -> assert relay(conn).status == 400 end)
    assert [_] = calls()
    assert GatewayRoute.last_refusal() == nil
  end

  test "an unreachable gateway is 502 and tries nothing else", %{conn: conn} do
    own_key!()
    gateway_on!()
    upstream!(fn conn -> Req.Test.transport_error(conn, :econnrefused) end)

    capture_log(fn -> assert relay(conn).status == 502 end)
    assert [{:upstream, url, _, _, _}] = calls()
    assert url == @gateway <> "/audio/transcriptions"
  end

  test "monthly_cap_reached is recorded with the gateway's mode", %{conn: conn} do
    gateway_on!()

    upstream!(fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        402,
        Jason.encode!(%{error: %{code: "monthly_cap_reached", mode: "postpaid"}})
      )
    end)

    capture_log(fn -> assert relay(conn).status == 402 end)
    assert [_] = calls()
    assert %{code: :monthly_cap_reached, mode: "postpaid"} = GatewayRoute.last_refusal()
  end

  test "reload_card_declined is a notice: passed through, not recorded, no room moves",
       %{conn: conn} do
    room = %Room{id: Ecto.UUID.generate()}
    _ = ServiceState.open(room)
    on_exit(fn -> ServiceState.reset(room.id) end)
    before = ServiceState.get(room.id).transcription

    gateway_on!()
    upstream!(refuse(402, "reload_card_declined"))

    log = capture_log(fn -> assert relay(conn).status == 402 end)
    assert log =~ "[meetings] stt_relay gateway notice reload_card_declined"
    assert [_] = calls()
    assert GatewayRoute.last_refusal() == nil
    assert ServiceState.get(room.id).transcription == before
  end

  # ── Credits turned off live (task 01a22918 stage 5) ─────────────────────

  describe "credits on, then off while a room is live" do
    alias PlatformWeb.Components.Meetings.ServiceNotice

    defp texts(room_id),
      do:
        room_id
        |> ServiceState.get()
        |> ServiceNotice.notices(role: :admin)
        |> Enum.map(& &1.text)

    # A refusal, then a success: the room reads "Transcription is back.".
    defp back!(conn, room) do
      _ = ServiceState.open(room)
      gateway_on!()
      upstream!(refuse(402, "out_of_credits"))
      capture_log(fn -> assert relay(conn).status == 402 end)
      upstream!(fn conn -> Req.Test.json(conn, %{text: "back"}) end)
      assert relay(build_conn()).status == 200
      assert "Transcription is back." in texts(room.id)
    end

    test "no route: the stale back line clears and the device line shows", %{conn: conn} do
      room = %Room{id: Ecto.UUID.generate()}
      on_exit(fn -> ServiceState.reset(room.id) end)
      back!(conn, room)

      gateway_off!()
      _ = calls()
      resp = relay(build_conn())
      assert resp.status == 503
      assert Jason.decode!(resp.resp_body) == %{"error" => %{"code" => "no_stt_route"}}
      assert calls() == []

      t = ServiceState.get(room.id).transcription

      assert {t.tier, t.source, t.reason, t.recovered_at} ==
               {:reduced, "device", :no_stt_route, nil}

      assert PlatformWeb.ChatLive.MeetingServiceHooks.device_mode?(ServiceState.get(room.id))

      texts = texts(room.id)
      refute "Transcription is back." in texts
      assert "Transcription is running on your device. Accuracy may be lower." in texts

      # A browser with no recognizer: the stopped line, never the back line.
      :ok = ServiceState.device_unavailable(room)
      texts = texts(room.id)
      refute "Transcription is back." in texts
      assert "Transcription stopped. Audio and video continue." in texts
    end

    test "a standing refusal with credits then turned off moves to the device tier",
         %{conn: conn} do
      room = %Room{id: Ecto.UUID.generate()}
      _ = ServiceState.open(room)
      on_exit(fn -> ServiceState.reset(room.id) end)
      gateway_on!()
      upstream!(refuse(402, "out_of_credits"))
      capture_log(fn -> assert relay(conn).status == 402 end)
      assert ServiceState.get(room.id).transcription.tier == :down

      gateway_off!()
      assert relay(build_conn()).status == 503

      t = ServiceState.get(room.id).transcription
      assert {t.tier, t.source, t.reason} == {:reduced, "device", :no_stt_route}
      refute Map.has_key?(t, :refusal)
      assert ServiceState.get(room.id).gap == nil
    end

    test "a room whose devices already failed keeps the stopped line", %{conn: conn} do
      room = %Room{id: Ecto.UUID.generate()}
      on_exit(fn -> ServiceState.reset(room.id) end)
      _ = ServiceState.open(room)
      assert relay(conn).status == 503
      :ok = ServiceState.device_unavailable(room)
      before = ServiceState.get(room.id)

      assert relay(build_conn()).status == 503
      assert ServiceState.get(room.id) == before
      assert "Transcription stopped. Audio and video continue." in texts(room.id)
    end
  end
end
