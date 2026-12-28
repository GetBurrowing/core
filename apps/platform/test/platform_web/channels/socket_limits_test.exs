defmodule PlatformWeb.SocketLimitsTest do
  @moduledoc """
  What the endpoint declares for each of its four sockets, and how many
  channels one connection of the three daemon sockets holds against the limit
  in force (task 01a2abf4 stage 3, after the move to Phoenix 1.8.19).

  Phoenix lets one connection hold `max_channels_per_transport` channels (100
  unless the `socket/3` call in `PlatformWeb.Endpoint` says otherwise) and
  refuses a join past that. It also has rules for long-poll requests, which
  apply only to a socket that has long-poll on.

  Counted on 25 Dec 2026, on a dev server with seeded data and in the
  transport process itself:

    * `/live`: a plugin page holds one channel per canvas block plus two (120
      blocks = 122 channels) and core does not cap the blocks; every other
      page counted holds 11 or fewer (the files page with ten uploads in
      flight). So `/live` sets 250.
      `PlatformWeb.LiveSocketChannelLimitTest` joins 250 and is refused one
      more.
    * `/runtime/ws`: 3, for an agent that is in 92 spaces. It cannot hold a
      fourth (`PlatformWeb.SocketTopicSetsTest`), so the default stays.
    * `/terminal/ws`: 1 (the browser opens one terminal per connection). The
      default stays.
    * `/agent-host`: 1, its only topic. The default stays.

  The joins below do not use `Phoenix.ChannelTest.subscribe_and_join/3`:
  that helper starts the channel directly and never passes the transport's
  count. They go through the socket's own transport callbacks
  (`c:Phoenix.Socket.Transport.connect/1`, `init/1`, `handle_in/2`) with the
  options the endpoint declares, which is the path a websocket frame takes.

  If one of these fails because a socket gained long-poll or a different
  limit: count first (the busiest page, a runtime in many spaces, the largest
  long-poll batch), then change the numbers here with the count and its date.
  """

  use PlatformWeb.ChannelCase, async: false

  import Platform.TenancyFixtures

  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias PlatformWeb.Endpoint

  @phoenix_default 100
  @live_limit 250

  @agent_host_token "agent-host-token-01a2abf4-0123456789abcdef"

  # ── what the endpoint declares ──

  # The `socket/3` call for `path`, as written in the endpoint.
  defp declared(path) do
    case Enum.filter(Endpoint.__sockets__(), fn {p, _handler, _opts} -> p == path end) do
      [{^path, handler, opts}] -> {handler, opts}
      other -> flunk("expected one socket at #{path}, found #{inspect(other)}")
    end
  end

  # The options a websocket connection of this socket starts with. Phoenix
  # copies the socket-level limit into each transport's options when the
  # endpoint compiles; this does the same for the one option tested here.
  defp websocket_options(opts) do
    transport_opts =
      case Keyword.get(opts, :websocket, true) do
        true -> []
        list when is_list(list) -> list
      end

    transport_opts =
      case Keyword.fetch(opts, :max_channels_per_transport) do
        {:ok, max} -> Keyword.put(transport_opts, :max_channels_per_transport, max)
        :error -> transport_opts
      end

    Phoenix.Socket.Transport.load_config(transport_opts, Phoenix.Transports.WebSocket)
  end

  # ── one connection, driven through the transport callbacks ──

  defp open!(path, params, connect_info \\ %{}) do
    {handler, opts} = declared(path)

    map = %{
      endpoint: Endpoint,
      transport: :websocket,
      options: websocket_options(opts),
      params: Map.put(params, "vsn", "2.0.0"),
      connect_info: connect_info
    }

    assert {:ok, state} = handler.connect(map)
    assert {:ok, state} = handler.init(state)
    {handler, state}
  end

  # One `phx_join` frame in, the reply frame out.
  defp request_join({handler, state}, topic) do
    ref = Integer.to_string(System.unique_integer([:positive]))
    frame = Jason.encode!([ref, ref, topic, "phx_join", %{}])

    assert {:reply, _status, {:text, reply}, state} =
             handler.handle_in({frame, opcode: :text}, state)

    assert [^ref, ^ref, ^topic, "phx_reply", %{"status" => status, "response" => response}] =
             reply |> IO.iodata_to_binary() |> Jason.decode!()

    {status, response, {handler, state}}
  end

  defp joined!(conn, topic) do
    assert {"ok", _response, conn} = request_join(conn, topic)
    conn
  end

  # The channels the transport holds, and the limit it applies at a join.
  defp held({_handler, {%{channels: channels}, %Phoenix.Socket{}}}), do: map_size(channels)

  defp limit({_handler, {%{max_channels_per_transport: max}, %Phoenix.Socket{}}}), do: max

  # Leave every channel and wait for it to end, so none outlives the test's
  # database connection.
  defp close!({handler, {%{channels: channels}, %Phoenix.Socket{}} = state}) do
    Enum.reduce(channels, state, fn {topic, entry}, state ->
      pid = elem(entry, 0)
      mon = Process.monitor(pid)
      ref = Integer.to_string(System.unique_integer([:positive]))
      frame = Jason.encode!([nil, ref, topic, "phx_leave", %{}])
      result = handler.handle_in({frame, opcode: :text}, state)
      assert_receive {:DOWN, ^mon, :process, ^pid, _}, 2_000
      elem(result, tuple_size(result) - 1)
    end)

    :ok
  end

  defp runtime!(owner, label) do
    n = System.unique_integer([:positive])
    runtime_id = "limits-#{label}-#{n}"

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{slug: runtime_id, name: "Limits #{label}", status: "active"})
      |> Repo.insert()

    {:ok, runtime} = Federation.register_runtime(owner.id, %{runtime_id: runtime_id})
    {:ok, active, token} = Federation.activate_runtime(runtime)
    {:ok, _} = Federation.link_agent(active, agent)
    on_exit(fn -> RuntimePresence.untrack(runtime_id) end)
    %{runtime_id: runtime_id, token: token}
  end

  defp open_runtime!(runtime) do
    open!("/runtime/ws", %{"runtime_id" => runtime.runtime_id, "token" => runtime.token})
  end

  describe "what the endpoint declares" do
    test "four sockets, each with its own module" do
      assert Enum.map(Endpoint.__sockets__(), fn {path, handler, _opts} -> {path, handler} end)
             |> Enum.sort() ==
               [
                 {"/agent-host", PlatformWeb.AgentHostSocket},
                 {"/live", Phoenix.LiveView.Socket},
                 {"/runtime/ws", PlatformWeb.RuntimeSocket},
                 {"/terminal/ws", PlatformWeb.TerminalSocket}
               ]
    end

    test "only /live sets a channel limit, and it is 250" do
      {_handler, live} = declared("/live")
      assert Keyword.fetch(live, :max_channels_per_transport) == {:ok, @live_limit}

      for path <- ["/runtime/ws", "/terminal/ws", "/agent-host"] do
        {_handler, opts} = declared(path)

        assert Keyword.fetch(opts, :max_channels_per_transport) == :error,
               "#{path} sets a channel limit: say here what was counted and when"
      end
    end

    test "only /live has long-poll on" do
      {_handler, live} = declared("/live")
      assert is_list(Keyword.fetch!(live, :longpoll))

      # Phoenix's rules for long-poll requests (how many events one request
      # may carry, what happens when a batch times out) were measured for
      # `/live` only. Before turning long-poll on for one of these, count the
      # largest batch its client can send.
      for path <- ["/runtime/ws", "/terminal/ws", "/agent-host"] do
        {_handler, opts} = declared(path)

        assert Keyword.fetch(opts, :longpoll) == {:ok, false},
               "#{path} no longer says `longpoll: false`: count its largest batch first"

        assert Keyword.get(opts, :websocket, true) != false
      end
    end

    test "a long-poll request is answered on /live and on no other socket" do
      # Positive control: `/live` starts a long-poll session and hands back
      # its token, so a refusal below is not a route that answers nothing.
      live =
        Phoenix.ConnTest.build_conn()
        |> Phoenix.ConnTest.dispatch(Endpoint, :get, "/live/longpoll", %{"vsn" => "2.0.0"})

      assert %{"status" => 410, "token" => token} = Jason.decode!(live.resp_body)
      assert is_binary(token)

      for path <- ["/runtime/ws", "/terminal/ws", "/agent-host"] do
        answer =
          try do
            conn =
              Phoenix.ConnTest.build_conn()
              |> Phoenix.ConnTest.dispatch(Endpoint, :get, path <> "/longpoll", %{
                "vsn" => "2.0.0"
              })

            conn.resp_body
          rescue
            # No such route: the request fell through to the router.
            error -> inspect(error.__struct__)
          end

        refute match?({:ok, %{"token" => _}}, Jason.decode(answer || "")),
               "#{path}/longpoll started a long-poll session"
      end
    end
  end

  describe "/runtime/ws" do
    test "one connection holds its three channels, under Phoenix's default limit" do
      runtime = runtime!(root_admin!(), "runtime")

      conn =
        runtime
        |> open_runtime!()
        |> joined!("runtime:" <> runtime.runtime_id)
        |> joined!("runtime_host:" <> runtime.runtime_id)
        |> joined!("terminal:" <> runtime.runtime_id)

      # Counted 25 Dec 2026 with an agent in 92 spaces: 3. Attention for
      # every space arrives on the one `runtime:<id>` topic, so the number of
      # spaces does not change it, and `SocketTopicSetsTest` pins that there
      # is no fourth topic to join.
      assert held(conn) == 3
      assert limit(conn) == @phoenix_default

      close!(conn)
    end
  end

  describe "/terminal/ws" do
    test "one connection holds the one terminal the browser opens, under the default limit" do
      owner = root_admin!()
      runtime = runtime!(owner, "terminal")

      # The terminal host of the runtime, so there is a terminal to view.
      host = runtime |> open_runtime!() |> joined!("terminal:" <> runtime.runtime_id)

      view =
        "/terminal/ws"
        |> open!(%{"token" => PlatformWeb.TerminalSocket.mint_token(owner.id)})
        |> joined!("terminal_view:" <> runtime.runtime_id)

      # Counted 25 Dec 2026: the terminal page opens one connection with one
      # channel. The server would accept one per runtime the person may view.
      assert held(view) == 1
      assert limit(view) == @phoenix_default

      close!(view)
      close!(host)
    end
  end

  describe "/agent-host" do
    setup do
      previous = Application.get_env(:platform, :agent_host_token)
      Application.put_env(:platform, :agent_host_token, @agent_host_token)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:platform, :agent_host_token, previous),
          else: Application.delete_env(:platform, :agent_host_token)
      end)

      :ok
    end

    test "one connection holds its one channel, under the default limit" do
      conn =
        "/agent-host"
        |> open!(%{}, %{x_headers: [{"x-agent-host-token", @agent_host_token}]})
        |> joined!("agent_host:control")

      # `agent_host:control` is the socket's only topic (`SocketTopicSetsTest`).
      assert held(conn) == 1
      assert limit(conn) == @phoenix_default

      close!(conn)
    end
  end
end
