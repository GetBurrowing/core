defmodule PlatformWeb.MountTimingTest do
  # Task 01a2ab9f stage 1: one info line per chat page mount, no content.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias PlatformWeb.MountTiming

  @ms System.convert_time_unit(1, :millisecond, :native)

  setup do
    MountTiming.attach()
    # The test env logs warnings and up; the line is info. A module level is
    # the one override the logger honours ahead of the primary level.
    Logger.put_module_level(MountTiming, :info)
    on_exit(fn -> Logger.delete_module_level(MountTiming) end)
    :ok
  end

  defp socket(view, connected?) do
    %Phoenix.LiveView.Socket{view: view, transport_pid: if(connected?, do: self())}
  end

  defp mount(socket, ms) do
    :telemetry.execute([:phoenix, :live_view, :mount, :start], %{}, %{socket: socket})

    :telemetry.execute([:phoenix, :live_view, :mount, :stop], %{duration: ms * @ms}, %{
      socket: socket
    })
  end

  defp query(source, query_ms, queue_ms) do
    :telemetry.execute(
      [:platform, :repo, :query],
      %{query_time: query_ms * @ms, decode_time: 0, queue_time: queue_ms * @ms},
      %{source: source, query: "SELECT secret_text FROM #{source}", params: ["secret param"]}
    )
  end

  defp params(socket, ms) do
    :telemetry.execute(
      [:phoenix, :live_view, :handle_params, :stop],
      %{duration: ms * @ms},
      %{
        socket: socket,
        params: %{"space_slug" => "secret-space"},
        uri: "http://x/chat/secret-space"
      }
    )
  end

  defp render_stop(socket),
    do:
      :telemetry.execute([:phoenix, :live_view, :render, :stop], %{duration: 0}, %{socket: socket})

  defp request_stop,
    do: :telemetry.execute([:phoenix, :endpoint, :stop], %{duration: 0}, %{conn: nil})

  test "a connected chat mount logs one line at the first render, with db time and tables" do
    s = socket(PlatformWeb.ChatLive, true)

    log =
      capture_log([level: :info], fn ->
        mount(s, 40)
        query("chat_messages", 30, 2)
        query("chat_messages", 20, 0)
        query("chat_spaces", 5, 1)
        params(s, 300)
        render_stop(s)
        # A later render of the same view is not a mount.
        render_stop(s)
        request_stop()
      end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "[lv-mount]"))
    assert line =~ "view=chat connected=true mount_ms=40.0 params_ms=300.0"
    assert line =~ "db_ms=55.0 queue_ms=3.0 queries=3"
    assert line =~ "top=chat_messages:2:50.0,chat_spaces:1:5.0"
  end

  test "the first HTML (not connected) logs at the end of the request, not at a render" do
    s = socket(PlatformWeb.ChatLive, false)

    early =
      capture_log([level: :info], fn ->
        mount(s, 10)
        query("tasks", 4, 0)
        params(s, 20)
        render_stop(s)
      end)

    refute early =~ "[lv-mount]"
    log = capture_log([level: :info], fn -> request_stop() end)

    assert [line] = log |> String.split("\n") |> Enum.filter(&(&1 =~ "[lv-mount]"))
    assert line =~ "connected=false mount_ms=10.0 params_ms=20.0"
    assert line =~ "queries=1 top=tasks:1:4.0"
  end

  test "the line carries no params, uri or query text" do
    s = socket(PlatformWeb.ChatLive, true)

    log =
      capture_log([level: :info], fn ->
        mount(s, 1)
        query("chat_messages", 1, 0)
        params(s, 1)
        render_stop(s)
      end)

    assert log =~ "[lv-mount]"
    refute log =~ "secret"
    refute log =~ "SELECT"
  end

  test "another view is not timed and its queries are not counted" do
    other = socket(PlatformWeb.SomeOtherLive, true)

    log =
      capture_log([level: :info], fn ->
        mount(other, 5)
        query("tasks", 5, 0)
        params(other, 5)
        render_stop(other)
        request_stop()
      end)

    refute log =~ "[lv-mount]"
    assert Process.get({MountTiming, :acc}) == nil
  end

  test "line/2 names at most six tables, the slowest first" do
    sources = for i <- 1..8, into: %{}, do: {"t#{i}", {1, i * @ms}}

    acc = %{
      connected: true,
      mount: 0,
      params: 0,
      db: 36 * @ms,
      queue: 0,
      queries: 8,
      sources: sources
    }

    assert String.ends_with?(
             MountTiming.line(acc, 50 * @ms),
             " queries=8 top=t8:1:8.0,t7:1:7.0,t6:1:6.0,t5:1:5.0,t4:1:4.0,t3:1:3.0"
           )
  end

  defp attached? do
    Enum.any?(
      :telemetry.list_handlers([:phoenix, :live_view, :mount, :start]),
      &(&1.id == MountTiming.handler_id())
    )
  end

  test "an event of an unknown shape is ignored" do
    :telemetry.execute([:phoenix, :live_view, :mount, :stop], %{}, %{
      socket: socket(PlatformWeb.ChatLive, true)
    })

    :telemetry.execute([:phoenix, :live_view, :mount, :start], %{}, %{socket: :nonsense})

    assert attached?()
  end

  # `:telemetry` detaches a handler that raises, for the whole VM. A query
  # event whose time is not a number raises inside the handler while a chat
  # mount is being timed; the rescue is what keeps the handler attached.
  test "an event that raises inside the handler does not detach it, and drops the half-timed mount" do
    s = socket(PlatformWeb.ChatLive, true)
    :telemetry.execute([:phoenix, :live_view, :mount, :start], %{}, %{socket: s})
    assert Process.get({MountTiming, :acc})

    :telemetry.execute([:platform, :repo, :query], %{query_time: :not_a_number}, %{
      source: "chat_messages"
    })

    assert attached?()
    assert Process.get({MountTiming, :acc}) == nil
  end

  # ── Task 01a2abe6 stage 1: calls outside the app, and the by-caller line ──

  defp outside_call(ms) do
    :telemetry.execute([:finch, :request, :stop], %{duration: ms * @ms}, %{
      name: SomeFinch,
      request: %{host: "secret.example", path: "/secret"}
    })
  end

  defp query_from(stacktrace, query_ms) do
    :telemetry.execute(
      [:platform, :repo, :query],
      %{query_time: query_ms * @ms, decode_time: 0, queue_time: 0},
      %{
        source: "chat_messages",
        query: "SELECT secret_text FROM chat_messages",
        params: ["secret param"],
        stacktrace: stacktrace
      }
    )
  end

  defp lines(log, tag), do: log |> String.split("\n") |> Enum.filter(&(&1 =~ tag))

  defp callers_on do
    System.put_env("MOUNT_TIMING_CALLERS", "1")
    on_exit(fn -> System.delete_env("MOUNT_TIMING_CALLERS") end)
  end

  @count_unread [
    {Ecto.Adapters.SQL, :execute, 6, [file: ~c"lib/ecto/adapters/sql.ex", line: 1]},
    {Platform.Repo, :one, 2, [file: ~c"lib/platform/repo.ex", line: 1]},
    {Platform.Chat, :count_unread, 4, [file: ~c"lib/platform/chat.ex", line: 1]},
    {Enum, :map, 2, [file: ~c"lib/enum.ex", line: 1]},
    {Platform.Chat, :unread_counts_for_user, 1, [file: ~c"lib/platform/chat.ex", line: 1]},
    {PlatformWeb.ShellLive, :on_mount, 4, [file: ~c"lib/shell_live.ex", line: 1]}
  ]

  @excerpts [
    {Platform.Repo, :all, 2, []},
    {Platform.Chat, :last_message_excerpts, 2, []}
  ]

  test "calls outside the app made during a chat mount are timed and counted" do
    s = socket(PlatformWeb.ChatLive, true)

    log =
      capture_log([level: :info], fn ->
        mount(s, 40)
        outside_call(25)
        outside_call(15)
        query("chat_messages", 30, 2)
        params(s, 300)
        render_stop(s)
      end)

    assert [line] = lines(log, "[lv-mount]")
    assert line =~ " ext_ms=40.0 ext_calls=2 db_ms=30.0 queue_ms=2.0 queries=1 "
    refute log =~ "secret"
  end

  test "a chat mount with no call outside the app reads ext_ms=0.0 ext_calls=0" do
    s = socket(PlatformWeb.ChatLive, false)

    log =
      capture_log([level: :info], fn ->
        mount(s, 10)
        params(s, 20)
        request_stop()
      end)

    assert [line] = lines(log, "[lv-mount]")
    assert line =~ " ext_ms=0.0 ext_calls=0 "
  end

  test "a call outside the app with no chat mount being timed leaves nothing behind" do
    log = capture_log([level: :info], fn -> outside_call(25) end)

    refute log =~ "[lv-mount"
    assert Process.get({MountTiming, :acc}) == nil
  end

  test "the by-caller line is off by default" do
    s = socket(PlatformWeb.ChatLive, true)

    log =
      capture_log([level: :info], fn ->
        mount(s, 1)
        query_from(@count_unread, 5)
        params(s, 1)
        render_stop(s)
      end)

    assert [_line] = lines(log, "[lv-mount]")
    assert lines(log, "[lv-mount-callers]") == []
  end

  test "switched on, a second line groups the queries by calling function, slowest first" do
    callers_on()
    s = socket(PlatformWeb.ChatLive, true)

    log =
      capture_log([level: :info], fn ->
        mount(s, 1)
        query_from(@excerpts, 9)
        query_from(@count_unread, 30)
        query_from(@count_unread, 20)
        query_from(nil, 5)
        params(s, 1)
        render_stop(s)
      end)

    assert [line] = lines(log, "[lv-mount]")
    assert line =~ "db_ms=64.0 queue_ms=0.0 queries=4 top=chat_messages:4:64.0"

    assert [callers] = lines(log, "[lv-mount-callers]")

    assert String.ends_with?(
             callers,
             "[lv-mount-callers] view=chat connected=true callers=3 " <>
               "top=Platform.Chat.count_unread/4<PlatformWeb.ShellLive.on_mount/4:2:50.0," <>
               "Platform.Chat.last_message_excerpts/2:1:9.0,unknown:1:5.0"
           )
  end

  test "the by-caller line carries no params, uri or query text" do
    callers_on()
    s = socket(PlatformWeb.ChatLive, false)

    log =
      capture_log([level: :info], fn ->
        mount(s, 1)
        query_from(@count_unread, 5)
        outside_call(1)
        params(s, 1)
        request_stop()
      end)

    assert [_callers] = lines(log, "[lv-mount-callers]")
    refute log =~ "secret"
    refute log =~ "SELECT"
  end

  test "a stacktrace of an unknown shape is counted as unknown and does not detach the handler" do
    callers_on()
    s = socket(PlatformWeb.ChatLive, true)

    log =
      capture_log([level: :info], fn ->
        mount(s, 1)
        query_from([:nonsense, {Platform.Chat, :count_unread}], 5)
        query_from("not a list", 5)
        params(s, 1)
        render_stop(s)
      end)

    assert [callers] = lines(log, "[lv-mount-callers]")
    assert callers =~ "callers=1 top=unknown:2:10.0"
    assert attached?()
  end
end
