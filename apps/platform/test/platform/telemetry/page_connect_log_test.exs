defmodule Platform.Telemetry.PageConnectLogTest do
  @moduledoc """
  Task 01a2ad34 stage 1: one info line per successful connect of the LiveView
  socket, on both transports.

  ## Why real connections

  LiveView's test helpers do not pass through the socket transport, so the
  transport cases start Bandit on an ephemeral loopback port with the endpoint
  as its plug and speak raw HTTP over `:gen_tcp` (the pattern of
  `test/platform_web/live_socket_compress_test.exs`). What they read is the
  line the handler wrote for a connect a browser could have made.

  ## Why whole messages

  Every assertion is on a `page_connect` message's WHOLE text, with `==` or
  the whole-line regex. A fragment match would pass on a line that also
  carries something it must never carry.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Platform.ExternalUserFixtures
  alias Platform.Telemetry.HandlerGuardian
  alias Platform.Telemetry.PageConnectLog

  @event [:phoenix, :socket_connected]
  @detached "has failed and has been detached"

  @mark "0123456789ab"

  @webview_iphone "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148"
  @webview_android "Mozilla/5.0 (Linux; Android 15; Pixel 9 Build/AP4A.250205.002; wv) AppleWebKit/537.36 (KHTML, like Gecko) Version/4.0 Chrome/131.0.6778.135 Mobile Safari/537.36"
  @phone_safari "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Mobile/15E148 Safari/604.1"
  @phone_crios "Mozilla/5.0 (iPhone; CPU iPhone OS 18_5 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) CriOS/131.0.6778.103 Mobile/15E148 Safari/604.1"
  @phone_android "Mozilla/5.0 (Linux; Android 15; Pixel 9) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
  @computer_mac "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.5 Safari/605.1.15"
  @computer_windows "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
  @computer_linux "Mozilla/5.0 (X11; Linux x86_64; rv:133.0) Gecko/20100101 Firefox/133.0"
  @curl "curl/8.5.0"

  @script "<script>alert(1)</script>"

  setup do
    # The test log level is :warning; the line is :info.
    Logger.put_module_level(PageConnectLog, :info)
    on_exit(fn -> Logger.delete_module_level(PageConnectLog) end)

    Platform.TelemetryHelpers.ensure_boot_handler!(PageConnectLog)

    pid =
      start_supervised!(
        {Bandit,
         plug: PlatformWeb.Endpoint,
         scheme: :http,
         ip: {127, 0, 0, 1},
         port: 0,
         startup_log: false}
      )

    {:ok, {_ip, port}} = ThousandIsland.listener_info(pid)
    %{port: port}
  end

  describe "real connections" do
    test "T1 websocket connect writes the whole line", %{port: port} do
      {response, messages} =
        connect(:websocket, port, [{"pc_mark", @mark}, {"pc_n", "3"}], @computer_mac)

      assert_connected(:websocket, response)

      assert messages == [
               "page_connect transport=websocket client=computer n=3 mark=0123456789ab"
             ]
    end

    test "T2 long poll connect writes the whole line", %{port: port} do
      {response, messages} =
        connect(:longpoll, port, [{"pc_mark", @mark}, {"pc_n", "3"}], @computer_mac)

      assert_connected(:longpoll, response)

      assert messages == [
               "page_connect transport=longpoll client=computer n=3 mark=0123456789ab"
             ]
    end

    test "T3 a bad mark is left out", %{port: port} do
      long = String.duplicate("f0e1d2c3", 500)
      assert byte_size(long) == 4_000

      cases = [
        {"missing", [], []},
        {"empty", [{"pc_mark", ""}], []},
        {"11 hex", [{"pc_mark", "0123456789a"}], ["0123456789"]},
        {"13 hex", [{"pc_mark", "0123456789abc"}], ["0123456789"]},
        {"uppercase hex", [{"pc_mark", "0123456789AB"}], ["0123456789", "AB"]},
        {"a non-hex letter", [{"pc_mark", "0123456789ag"}], ["0123456789", "9ag"]},
        {"4,000 characters", [{"pc_mark", long}], ["f0e1d2c3", "f0e1"]},
        {"script", [{"pc_mark", @script}], ["script", "alert", "<", ">"]},
        {"decoded newline", [{"pc_mark", "0123456789ab\n"}], ["0123456789ab", "\n"]},
        {"a list", [{"pc_mark[]", "x"}], ["x"]}
      ]

      for {label, params, fragments} <- cases do
        {response, messages} = connect(:websocket, port, params, @computer_mac)

        assert_connected(:websocket, response)
        assert [message] = messages, "#{label}: expected one message, got #{inspect(messages)}"
        refute String.contains?(message, "mark="), "#{label}: #{inspect(message)}"
        assert whole_line?(message), "#{label}: #{inspect(message)}"

        for fragment <- fragments do
          refute String.contains?(message, fragment),
                 "#{label}: the message carries #{inspect(fragment)} of the sent value: " <>
                   inspect(message)
        end

        assert message == "page_connect transport=websocket client=computer", label
      end
    end

    test "T4 a bad count is left out and a large one is capped", %{port: port} do
      left_out = [
        [{"pc_n", "0"}],
        [{"pc_n", "-1"}],
        [{"pc_n", "1.5"}],
        [{"pc_n", "abc"}],
        [{"pc_n", "1e3"}],
        [{"pc_n", "12345678901234567890"}],
        [{"pc_n[]", "1"}]
      ]

      for params <- left_out do
        {response, messages} = connect(:websocket, port, params, @computer_mac)

        assert_connected(:websocket, response)
        assert [message] = messages, "#{inspect(params)}: got #{inspect(messages)}"
        refute String.contains?(message, "n="), "#{inspect(params)}: #{inspect(message)}"
        assert whole_line?(message), "#{inspect(params)}: #{inspect(message)}"
        assert message == "page_connect transport=websocket client=computer", inspect(params)
      end

      written = [{"1000", "999"}, {"999999", "999"}, {"1", "1"}, {"999", "999"}]

      for {sent, expected} <- written do
        {response, messages} = connect(:websocket, port, [{"pc_n", sent}], @computer_mac)

        assert_connected(:websocket, response)
        assert messages == ["page_connect transport=websocket client=computer n=#{expected}"]
      end
    end

    test "T5 bad params: the connection succeeds, the line is written without them, " <>
           "the handler stays attached",
         %{port: port} do
      long = String.duplicate("zq", 2_000)

      rows = [
        [{"pc_mark", long}, {"pc_n", "12345678901234567890"}, {"pc_shell", @script}],
        [{"pc_mark", @script}, {"pc_n", "abc"}, {"pc_shell", long}],
        [{"pc_mark[]", "x"}, {"pc_n[]", "1"}, {"pc_shell[]", "app"}],
        [{"pc_mark", "0123456789ab\n"}, {"pc_n", "-1"}, {"pc_shell", "APP"}],
        [{"pc_mark[x]", "1"}, {"pc_n", "1.5"}, {"pc_shell[app]", "1"}]
      ]

      {results, log} =
        with_log(fn ->
          for transport <- [:websocket, :longpoll], {params, row} <- Enum.with_index(rows, 1) do
            {response, messages} = connect(transport, port, params, @phone_android)

            # A failing handler cannot fail the connect: `:telemetry` catches it.
            assert_connected(transport, response)

            {transport, row, messages}
          end
        end)

      # Asserted in this order, and the lines last and all at once, so that a
      # handler that fails shows as what it is (detached, or its lines missing
      # row by row) instead of as the first row that differs.
      refute String.contains?(log, @detached)
      assert PageConnectLog.handler_id() in handler_ids()

      expected =
        for transport <- [:websocket, :longpoll], row <- 1..length(rows) do
          {transport, row, ["page_connect transport=#{transport} client=phone"]}
        end

      assert results == expected
    end

    test "T6 the three client kinds", %{port: port} do
      shell = [{"pc_shell", "app"}]

      real = [
        {:websocket, shell, @webview_iphone, "app"},
        {:longpoll, shell, @webview_android, "app"},
        {:websocket, shell, @computer_windows, "app"},
        {:longpoll, shell, nil, "app"},
        {:websocket, [], @webview_iphone, "phone"},
        {:longpoll, [], @phone_safari, "phone"},
        {:websocket, [], @computer_linux, "computer"},
        {:longpoll, [], "", "computer"},
        {:websocket, [], nil, "computer"}
      ]

      for {transport, params, user_agent, client} <- real do
        {response, messages} = connect(transport, port, params, user_agent)

        assert_connected(transport, response)

        assert messages == ["page_connect transport=#{transport} client=#{client}"],
               "#{transport} #{inspect(params)} #{inspect(user_agent)}"
      end

      table = [
        {@webview_iphone, "phone"},
        {@webview_android, "phone"},
        {@phone_safari, "phone"},
        {@phone_crios, "phone"},
        {@phone_android, "phone"},
        {@computer_mac, "computer"},
        {@computer_windows, "computer"},
        {@computer_linux, "computer"},
        {@curl, "computer"},
        {"", "computer"},
        {nil, "computer"}
      ]

      for {user_agent, client} <- table do
        assert PageConnectLog.client(nil, user_agent) == client, inspect(user_agent)
        assert PageConnectLog.client("app", user_agent) == "app", inspect(user_agent)
      end
    end

    test "T6b only the literal app counts", %{port: port} do
      long = String.duplicate("zq", 2_000)

      cases = [
        {[{"pc_shell", "APP"}], ["APP"]},
        {[{"pc_shell", "App"}], ["App"]},
        {[{"pc_shell", "app "}], ["app"]},
        {[{"pc_shell", "apps"}], ["app"]},
        {[{"pc_shell", "1"}], ["1"]},
        {[{"pc_shell", "true"}], ["true"]},
        {[{"pc_shell", "<script>"}], ["script", "<", ">"]},
        {[{"pc_shell", long}], ["zq"]},
        {[{"pc_shell[]", "app"}], ["app"]},
        {[{"pc_shell[app]", "1"}], ["app", "1"]}
      ]

      for {params, fragments} <- cases do
        {response, messages} = connect(:websocket, port, params, @webview_android)

        assert_connected(:websocket, response)
        label = inspect(params, printable_limit: 60)
        assert [message] = messages, "#{label}: got #{inspect(messages)}"
        assert whole_line?(message), "#{label}: #{inspect(message)}"

        for fragment <- fragments do
          refute String.contains?(message, fragment),
                 "#{label}: the message carries #{inspect(fragment)} of the sent value: " <>
                   inspect(message)
        end

        assert message == "page_connect transport=websocket client=phone", label
      end

      {response, messages} = connect(:longpoll, port, [{"pc_shell", "APP"}], @computer_mac)
      assert_connected(:longpoll, response)
      assert messages == ["page_connect transport=longpoll client=computer"]

      # The values a query string can decode to that are not binaries.
      for shell <- ["APP", "App", "app ", "apps", "1", "true", "", ["app"], %{"app" => "1"}, 1] do
        assert PageConnectLog.client(shell, @phone_safari) == "phone", inspect(shell)
        assert PageConnectLog.client(shell, @computer_mac) == "computer", inspect(shell)
      end
    end

    test "T7 nothing identifying is in the line", %{conn: conn, port: port} do
      n = System.unique_integer([:positive])

      user =
        ExternalUserFixtures.create_user!(%{
          email: "zebulon.quartermain-#{n}@example.com",
          name: "Zebulon Quartermain"
        })

      live_socket_id = "users_socket:zzlive-#{n}-kappa"
      forwarded = "203.0.113.77"
      distinctive = "ZzqxProbe/7.31 (distinctive-agent-kappa-9431; build 55d0e7)"
      user_agent = "Mozilla/5.0 " <> distinctive

      csrf_token = Plug.CSRFProtection.get_csrf_token()

      signed_in =
        conn
        |> init_test_session(%{
          "current_user_id" => user.id,
          "live_socket_id" => live_socket_id,
          "_csrf_token" => Plug.CSRFProtection.dump_state()
        })
        |> get("/")

      assert %{value: cookie} = signed_in.resp_cookies["_platform_session"]
      assert is_binary(cookie) and cookie != ""

      # A test-owned probe on the same event. It shows that the session, the
      # user agent and the peer address really were in front of the handler on
      # this connect, so the absences asserted below are not vacuous.
      probe_id = "platform-test-page-connect-probe-#{n}"
      :ok = :telemetry.attach(probe_id, @event, &__MODULE__.probe/4, %{pid: self()})
      on_exit(fn -> :telemetry.detach(probe_id) end)

      params = [{"pc_mark", "abcdef012345"}, {"pc_n", "2"}, {"_csrf_token", csrf_token}]
      headers = ["Cookie: _platform_session=#{cookie}", "X-Forwarded-For: #{forwarded}"]

      for transport <- [:websocket, :longpoll] do
        {response, messages} = connect(transport, port, params, user_agent, headers)

        assert_connected(transport, response)

        assert_receive {:page_connect_probe, ^transport, connect_info}
        assert connect_info.user_agent == user_agent
        assert connect_info.peer_data.address == {127, 0, 0, 1}
        assert connect_info.session["current_user_id"] == user.id
        assert connect_info.session["live_socket_id"] == live_socket_id

        assert messages == [
                 "page_connect transport=#{transport} client=computer n=2 mark=abcdef012345"
               ]

        [message] = messages

        slices =
          for start <- 0..(String.length(distinctive) - 8),
              do: String.slice(distinctive, start, 8)

        forbidden =
          [
            user.id,
            user.email,
            "zebulon",
            "quartermain",
            user.name,
            "Zebulon",
            "Quartermain",
            live_socket_id,
            "zzlive",
            cookie,
            csrf_token,
            forwarded,
            "127.0.0.1",
            "/live",
            "Mozilla"
          ] ++ slices

        for fragment <- forbidden do
          refute String.contains?(message, fragment),
                 "#{transport}: the message carries #{inspect(fragment)}: #{inspect(message)}"
        end
      end
    end
  end

  describe "handle_event/4" do
    test "T8 other sockets and refused connects write nothing" do
      live = %{
        endpoint: PlatformWeb.Endpoint,
        transport: :websocket,
        params: %{"vsn" => "2.0.0", "pc_mark" => @mark, "pc_n" => "3"},
        connect_info: %{user_agent: @computer_mac},
        vsn: "2.0.0",
        user_socket: Phoenix.LiveView.Socket,
        log: :info,
        result: :ok,
        serializer: Phoenix.Socket.V2.JSONSerializer
      }

      # Positive control: this metadata, unchanged, writes the line.
      assert emitted(live) == [
               "page_connect transport=websocket client=computer n=3 mark=0123456789ab"
             ]

      assert emitted(%{live | user_socket: PlatformWeb.RuntimeSocket}) == []
      assert emitted(%{live | result: :error}) == []
      assert emitted(%{live | transport: :other}) == []
      assert emitted(%{live | transport: "websocket"}) == []
    end

    test "an integer count is accepted, and metadata of any shape returns :ok" do
      base = %{
        transport: :longpoll,
        params: %{"pc_n" => 7},
        connect_info: %{},
        user_socket: Phoenix.LiveView.Socket,
        result: :ok
      }

      assert emitted(base) == ["page_connect transport=longpoll client=computer n=7"]

      assert emitted(%{base | params: %{"pc_n" => 0}}) == [
               "page_connect transport=longpoll client=computer"
             ]

      assert emitted(%{base | params: %{"pc_n" => 5_000}}) == [
               "page_connect transport=longpoll client=computer n=999"
             ]

      assert emitted(%{base | params: nil, connect_info: nil}) == [
               "page_connect transport=longpoll client=computer"
             ]

      assert emitted(%{}) == []
      assert emitted(:not_a_map) == []
    end
  end

  describe "the boot handler" do
    test "is attached to the socket connect event under its id, and attach/0 is idempotent" do
      assert PageConnectLog.handler_id() == "platform-page-connect-log"
      assert :ok = PageConnectLog.attach()
      assert :ok = PageConnectLog.attach()

      assert [handler] =
               Enum.filter(
                 :telemetry.list_handlers(@event),
                 &(&1.id == PageConnectLog.handler_id())
               )

      assert handler.function == (&PageConnectLog.handle_event/4)

      assert Map.fetch(HandlerGuardian.boot_handlers(), PageConnectLog.handler_id()) ==
               {:ok, PageConnectLog}

      assert :ok = PageConnectLog.detach()
      refute PageConnectLog.handler_id() in handler_ids()
      assert :ok = PageConnectLog.attach()
      assert PageConnectLog.handler_id() in handler_ids()
    end
  end

  @doc false
  def probe(_event, _measurements, metadata, %{pid: pid}) do
    send(pid, {:page_connect_probe, metadata.transport, metadata.connect_info})
    :ok
  end

  # ── helpers ────────────────────────────────────────────────────────────────

  defp handler_ids, do: Enum.map(:telemetry.list_handlers(@event), & &1.id)

  # The stage's whole-line regex, anchored so that a trailing newline does not
  # pass either.
  defp whole_line?(message) do
    Regex.match?(
      ~r/^page_connect transport=(websocket|longpoll) client=(app|phone|computer)( n=[1-9][0-9]{0,2})?( mark=[0-9a-f]{12})?$/,
      message
    ) and not String.contains?(message, "\n")
  end

  defp emitted(metadata) do
    log =
      capture_log(fn ->
        assert PageConnectLog.handle_event(@event, %{duration: 1}, metadata, %{}) == :ok
      end)

    refute String.contains?(log, @detached)
    page_connect_messages(log)
  end

  # One real connect; returns the response and the `page_connect` messages it
  # produced. `user_agent: nil` sends no header at all.
  defp connect(transport, port, params, user_agent, extra_headers \\ []) do
    parent = self()
    ref = make_ref()

    log =
      capture_log(fn ->
        send(parent, {ref, request(transport, port, params, user_agent, extra_headers)})
      end)

    assert_receive {^ref, response}
    {response, page_connect_messages(log)}
  end

  # The captured text is a run of entries shaped `HH:MM:SS.mmm [level] message`
  # (`config :logger, :default_formatter`). Split it into entries at each
  # timestamp, keep the info entries whose message starts `page_connect `, and
  # return each message WHOLE, embedded newlines included, minus the one
  # newline the format appends.
  defp page_connect_messages(log) do
    ~r/(?=^\d\d:\d\d:\d\d\.\d{3} )/m
    |> Regex.split(log, trim: true)
    |> Enum.flat_map(fn entry ->
      case String.split(entry, "[info] ", parts: 2) do
        [_prefix, "page_connect " <> _ = text] -> [String.replace_suffix(text, "\n", "")]
        _ -> []
      end
    end)
  end

  defp assert_connected(:websocket, {status, _body}), do: assert(status == 101)

  defp assert_connected(:longpoll, {status, body}) do
    assert status == 200
    assert %{"status" => 410, "token" => token} = Jason.decode!(body)
    assert is_binary(token) and token != ""
  end

  defp request(transport, port, params, user_agent, extra_headers) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    query = URI.encode_query([{"vsn", "2.0.0"} | params])

    agent = if is_binary(user_agent), do: ["User-Agent: #{user_agent}"], else: []

    lines =
      case transport do
        :websocket ->
          [
            "GET /live/websocket?#{query} HTTP/1.1",
            "Host: 127.0.0.1:#{port}",
            "Upgrade: websocket",
            "Connection: Upgrade",
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==",
            "Sec-WebSocket-Version: 13"
          ]

        :longpoll ->
          [
            "GET /live/longpoll?#{query} HTTP/1.1",
            "Host: 127.0.0.1:#{port}",
            "Accept: application/json",
            "Connection: close"
          ]
      end

    :ok = :gen_tcp.send(sock, Enum.join(lines ++ agent ++ extra_headers, "\r\n") <> "\r\n\r\n")

    response =
      case transport do
        :websocket -> recv_head(sock, "")
        :longpoll -> recv_all(sock, "")
      end

    :gen_tcp.close(sock)

    [head, body] = String.split(response, "\r\n\r\n", parts: 2)
    [status_line | _headers] = String.split(head, "\r\n", trim: true)
    ["HTTP/1.1", code | _] = String.split(status_line, " ")

    {String.to_integer(code), body}
  end

  defp recv_head(sock, acc) do
    if String.contains?(acc, "\r\n\r\n") do
      acc
    else
      {:ok, data} = :gen_tcp.recv(sock, 0, 5_000)
      recv_head(sock, acc <> data)
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, data} -> recv_all(sock, acc <> data)
      {:error, :closed} -> acc
    end
  end
end
