defmodule PlatformWeb.LiveSocketChannelLimitTest do
  @moduledoc """
  One `/live` connection joins 250 channels and is refused the next one
  (task 01a2abf4 stage 3).

  Phoenix lets one connection hold 100 channels unless the socket says
  otherwise. On `/live` every LiveView on the page is a channel, nested views
  included. Counted on 25 Dec 2026: a plugin page holds one per canvas block
  plus two (120 blocks = 122 channels); every other page counted holds 11 or
  fewer. `PlatformWeb.Endpoint` therefore sets
  `max_channels_per_transport: 250` on `/live`, and this test fails when that
  number is lowered, removed or raised without the counts being redone.

  The connection here is a real long-poll session opened through
  `PlatformWeb.Endpoint`, so the limit is read from the socket as the
  endpoint compiled it and not from this file. The views are 251 renders of a
  one-line LiveView that touches no data. `Phoenix.LiveViewTest` cannot be
  used for this: its client starts each view directly and never passes the
  transport's count.

  The same requests pin the long-poll rule that goes with it: the server
  handles the first 100 lines of one request body and no more, which is why
  the joins go out 100 at a time (the 1.8.19 client splits a larger batch the
  same way).
  """

  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias PlatformWeb.Endpoint

  @limit 250
  @lines_per_request 100

  defmodule OneLine do
    @moduledoc false
    use Phoenix.LiveView

    @impl true
    def mount(_params, _session, socket), do: {:ok, socket}

    @impl true
    def render(assigns) do
      ~H"""
      <p>One line.</p>
      """
    end
  end

  # ── a long-poll session through the endpoint ──

  # A session cookie and the CSRF token that goes with it, as a browser has
  # them after loading a page: the socket only hands a LiveView its session
  # when the two match.
  defp browser! do
    token = Plug.CSRFProtection.get_csrf_token()
    state = Plug.CSRFProtection.dump_state()

    page =
      build_conn()
      |> init_test_session(%{"_csrf_token" => state})
      |> get("/health")

    assert page.resp_cookies["_platform_session"],
           "GET /health set no session cookie (status #{page.status})"

    %{page: page, csrf: token}
  end

  defp request(method, query, body \\ nil, headers \\ [], from \\ nil) do
    conn = if from, do: recycle(from), else: build_conn()

    conn = Enum.reduce(headers, conn, fn {k, v}, conn -> put_req_header(conn, k, v) end)

    path = "/live/longpoll?" <> URI.encode_query(query)

    conn
    |> Phoenix.ConnTest.dispatch(Endpoint, method, path, body)
    |> Map.fetch!(:resp_body)
    |> Jason.decode!()
  end

  defp open_session!(browser) do
    before = session_pids()

    query = %{"vsn" => "2.0.0", "_csrf_token" => browser.csrf}

    assert %{"status" => 410, "token" => token} = request(:get, query, nil, [], browser.page)

    assert [pid] = session_pids() -- before
    on_exit(fn -> stop_session(pid) end)
    %{token: token, pid: pid}
  end

  defp session_pids do
    Phoenix.Transports.LongPoll.Supervisor
    |> DynamicSupervisor.which_children()
    |> Enum.flat_map(fn {_, pid, _, _} -> if is_pid(pid), do: [pid], else: [] end)
  end

  # Ends the session and waits for its views, so nothing outlives the test.
  defp stop_session(pid) do
    views = if Process.alive?(pid), do: channel_pids(pid), else: []
    refs = Enum.map([pid | views], &Process.monitor/1)
    Process.exit(pid, :shutdown)

    for ref <- refs do
      receive do
        {:DOWN, ^ref, :process, _, _} -> :ok
      after
        5_000 -> :ok
      end
    end
  end

  # The transport state inside the long-poll session process: the channels it
  # holds and the limit it applies at a join.
  defp transport(pid) do
    %{handler: {Phoenix.LiveView.Socket, {%{channels: _} = state, %Phoenix.Socket{}}}} =
      :sys.get_state(pid)

    state
  end

  defp channel_pids(pid), do: for({_topic, entry} <- transport(pid).channels, do: elem(entry, 0))

  # POSTs `frames` in ONE request body, one frame per line.
  defp post_lines!(session, frames) do
    body = Enum.map_join(frames, "\n", &Jason.encode!/1)

    assert %{"status" => 200} =
             request(:post, %{"vsn" => "2.0.0"}, body, [
               {"content-type", "application/x-ndjson"},
               {"x-phoenix-longpoll-token", session.token}
             ])
  end

  # Everything the session has for the client right now, as decoded frames.
  defp poll!(session) do
    headers = [{"x-phoenix-longpoll-token", session.token}]

    assert %{"status" => 200, "messages" => messages} =
             request(:get, %{"vsn" => "2.0.0"}, nil, headers)

    Enum.map(messages, &Jason.decode!/1)
  end

  # The replies to joins, by topic: `{"ok" | "error", response}`.
  defp join_replies(frames) do
    for [_join_ref, _ref, topic, "phx_reply", %{"status" => status, "response" => response}] <-
          frames,
        into: %{},
        do: {topic, {status, response}}
  end

  # ── views to join ──

  # One render of the one-line view, as its page would carry it: the view's
  # id and the two signed tokens the client sends back when it joins.
  defp rendered_view! do
    html =
      build_conn()
      |> Plug.Conn.put_private(:phoenix_endpoint, Endpoint)
      |> init_test_session(%{})
      |> Phoenix.LiveView.Router.fetch_live_flash([])
      |> Phoenix.LiveView.Controller.live_render(OneLine, session: %{})
      |> html_response(200)

    [_, id] = Regex.run(~r/\bid="(phx-[^"]+)"/, html)
    [_, session] = Regex.run(~r/\bdata-phx-session="([^"]+)"/, html)
    [_, static] = Regex.run(~r/\bdata-phx-static="([^"]+)"/, html)
    %{topic: "lv:" <> id, session: session, static: static}
  end

  defp join_frame(view, n) do
    ref = Integer.to_string(n)

    [
      ref,
      ref,
      view.topic,
      "phx_join",
      %{"session" => view.session, "static" => view.static, "params" => %{"_mounts" => 0}}
    ]
  end

  defp wait_until(fun, attempts \\ 100) do
    cond do
      fun.() ->
        true

      attempts == 0 ->
        false

      true ->
        Process.sleep(20)
        wait_until(fun, attempts - 1)
    end
  end

  test "the connection starts with the limit the endpoint declares" do
    session = open_session!(browser!())
    assert transport(session.pid).max_channels_per_transport == @limit
  end

  test "250 views join on one connection, the 251st is refused, and leaving one makes room" do
    session = open_session!(browser!())

    views = for _ <- 1..(@limit + 1), do: rendered_view!()
    {fit, [one_more]} = Enum.split(views, @limit)

    # Positive control for the refusal below: more than Phoenix's default of
    # 100 really are on this one connection.
    fit
    |> Enum.with_index(1)
    |> Enum.map(fn {view, n} -> join_frame(view, n) end)
    |> Enum.chunk_every(@lines_per_request)
    |> Enum.each(&post_lines!(session, &1))

    replies = session |> poll!() |> join_replies()

    # Which join was the first one not accepted, counted from 1. With the
    # setting removed from the endpoint this names the 101st.
    first_not_joined =
      fit
      |> Enum.with_index(1)
      |> Enum.find_value(fn {view, n} ->
        if not match?({"ok", _}, replies[view.topic]), do: {n, replies[view.topic]}
      end)

    assert first_not_joined == nil
    assert map_size(replies) == @limit
    assert map_size(transport(session.pid).channels) == @limit

    # The 251st join is really attempted, and its reply read: refused, and
    # nothing already joined is lost. With a limit of 251 this is where the
    # test fails, on an accepted join.
    log = capture_log(fn -> post_lines!(session, [join_frame(one_more, @limit + 1)]) end)
    replies = session |> poll!() |> join_replies()
    assert {"error", %{"reason" => "too many channels joined"}} = replies[one_more.topic]
    # Phoenix logs each refusal as an error naming the limit: the line to look
    # for on an install when a page is missing views.
    assert log =~ "limit of #{@limit}"
    assert map_size(transport(session.pid).channels) == @limit

    # A view that leaves frees its place: the refusal is a count, not a state
    # the connection stays in.
    [first | _] = fit
    {left, _, _} = Map.fetch!(transport(session.pid).channels, first.topic)
    mon = Process.monitor(left)
    post_lines!(session, [[nil, "leave", first.topic, "phx_leave", %{}]])
    assert_receive {:DOWN, ^mon, :process, ^left, _}, 2_000

    # The session takes the view out of its count when it sees it end, which
    # is a message behind the view's own exit.
    assert wait_until(fn -> map_size(transport(session.pid).channels) == @limit - 1 end)

    _ = poll!(session)
    post_lines!(session, [join_frame(one_more, @limit + 2)])
    replies = session |> poll!() |> join_replies()
    assert {"ok", _rendered} = replies[one_more.topic]
    assert map_size(transport(session.pid).channels) == @limit
  end

  test "one request body is handled up to its 100th line" do
    session = open_session!(browser!())

    views = for _ <- 1..(@lines_per_request + 20), do: rendered_view!()

    views
    |> Enum.with_index(1)
    |> Enum.map(fn {view, n} -> join_frame(view, n) end)
    |> then(&post_lines!(session, &1))

    replies = session |> poll!() |> join_replies()
    {handled, dropped} = Enum.split(views, @lines_per_request)

    assert Enum.all?(handled, &match?({"ok", _}, replies[&1.topic]))
    assert Enum.all?(dropped, &(replies[&1.topic] == nil))
    assert map_size(transport(session.pid).channels) == @lines_per_request
  end
end
