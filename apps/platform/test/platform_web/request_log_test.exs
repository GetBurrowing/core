defmodule PlatformWeb.RequestLogTest do
  @moduledoc """
  The request log leaves out an address that belongs to one person and names the
  route's pattern instead. The router is the source of truth: a new route with
  such a segment turns the first test red until `request_log_level/1` in
  `PlatformWeb.Endpoint` leaves it out, or it is listed below with a reason.
  """
  use PlatformWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias Platform.Meetings.GuestInvite
  alias PlatformWeb.Endpoint

  @personal ~r/token|code|grant|secret|key|sig|ticket|invite|otp|nonce/

  # Routes whose segment only sounds like one.
  @not_personal %{
    "/access/roles/:key" => "the name of a role",
    "/access/view-as/role/:id/:key" => "the name of a role",
    "/org_memory/*file_key" => "the name of a memory page",
    "/org-context/*file_key" => "the name of a memory page"
  }

  # Told by its length, not by a fixed word: the test below uses a real one.
  @by_length ["/:slug/:token"]

  setup do
    level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: level) end)
  end

  defp routes, do: PlatformWeb.Router |> Phoenix.Router.routes() |> Enum.uniq_by(& &1.path)

  defp personal?(path) do
    path
    |> String.split("/")
    |> Enum.any?(&(String.starts_with?(&1, [":", "*"]) and &1 =~ @personal))
  end

  # The path with every variable segment filled in, briefly.
  defp level(path) do
    segments =
      for segment <- String.split(path, "/", trim: true) do
        if String.starts_with?(segment, [":", "*"]), do: "x7f3a", else: segment
      end

    Endpoint.request_log_level(%Plug.Conn{path_info: segments})
  end

  test "every route with a personal segment is left out of the request log" do
    paths = for %{path: path} <- routes(), personal?(path), do: path

    # The walk sees the routes it is about.
    assert "/files/signed/:token" in paths
    assert "/g/:code" in paths
    assert Enum.any?(paths, &(&1 =~ ":grant"))

    logged = for path <- paths, level(path) != false, do: path

    assert Enum.sort(logged) == Enum.sort(Map.keys(@not_personal) ++ @by_length),
           "a new route with a personal segment needs a clause in " <>
             "PlatformWeb.Endpoint.request_log_level/1 or a reason in @not_personal"
  end

  test "no such route goes through a pipeline that stores the path of a refused request" do
    for %{path: path, verb: verb} <- Phoenix.Router.routes(PlatformWeb.Router),
        personal?(path),
        not Map.has_key?(@not_personal, path) do
      host = if path == "/:slug/:token" or path == "/g/:code", do: "meet.example.com", else: "x"
      method = verb |> to_string() |> String.upcase()
      method = if method == "*", do: "GET", else: method
      example = String.replace(path, ~r/[:*][a-z_]+/, "x7f3a")
      info = Phoenix.Router.route_info(PlatformWeb.Router, method, example, host)

      assert info.route == path
      refute :require_auth in info.pipe_through, path
    end
  end

  test "a guest's meeting address is left out on every host" do
    for opts <- [[], [guest_space_id: Ecto.UUID.generate(), invite_id: Ecto.UUID.generate()]],
        name <- [nil, "Al"] do
      token = GuestInvite.sign("a", 1, name, opts)
      assert Endpoint.request_log_level(%Plug.Conn{path_info: ["a", token]}) == false
    end
  end

  test "ordinary addresses keep their line" do
    for %{path: path} <- routes(), not personal?(path) do
      assert level(path) == :info, path
    end

    for path <- [~w(settings profile), ~w(chat general), ["tasks", Ecto.UUID.generate()], []] do
      assert Endpoint.request_log_level(%Plug.Conn{path_info: path}) == :info
    end
  end

  test "the log names the route, the status and the time instead of the address", %{conn: conn} do
    address = "one-person-7f3a"

    for {path, pattern} <- [
          {"/files/signed/" <> address, "/files/signed/:token"},
          {"/chat/attachments/upload/" <> address, "/chat/attachments/upload/:token"},
          {"/proto/1/1/g/#{address}/index.html", "/proto/:id/:version/g/:grant/*path"},
          {"/book/" <> address, "/book/:token"}
        ] do
      log = capture_log([level: :info], fn -> get(conn, path) end)

      refute log =~ address
      assert log =~ ~r/GET #{Regex.escape(pattern)} \d{3} in \d+ms/
    end

    guest = GuestInvite.sign("a", 1)
    meet = %{conn | host: "meet.example.com"}

    assert capture_log([level: :info], fn -> get(meet, "/a/" <> guest) end) =~
             ~r"GET /:slug/:token \d{3} in \d+ms"

    # No route at all, and an ordinary address for comparison.
    log = capture_log([level: :info], fn -> get(conn, "/install-status/" <> address) end)
    refute log =~ address
    assert log =~ "GET (no route) 404 in "
    assert capture_log([level: :info], fn -> get(conn, "/favicon.ico") end) =~ "GET /favicon.ico"
  end

  # The sockets answer before the request log is reached, and their parameters
  # pass `:filter_parameters`.
  test "a socket's address is not written out", %{conn: conn} do
    address = "one-person-7f3a"

    log =
      capture_log([level: :info], fn ->
        for path <- ["/runtime/ws/websocket", "/terminal/ws/websocket", "/live/websocket"] do
          try do
            get(conn, path <> "?token=#{address}&vsn=2.0.0")
          rescue
            _ -> :ok
          end
        end
      end)

    refute log =~ address
  end
end
