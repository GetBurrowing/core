defmodule PlatformWeb.Plugs.RoutePatternLog do
  @moduledoc """
  One line for a request whose own line `PlatformWeb.Endpoint.request_log_level/1`
  leaves out: the route's pattern instead of the address, with status and time, so
  that a fault there still leaves a trace.

      GET /files/signed/:token 200 in 12ms

  Written when the answer is sent, the error page after a raise included.
  """

  import Plug.Conn

  require Logger

  def init(opts), do: opts

  def call(conn, _opts) do
    if PlatformWeb.Endpoint.request_log_level(conn) == false do
      started = System.monotonic_time()

      register_before_send(conn, fn conn ->
        ms = System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond)
        Logger.info("#{conn.method} #{pattern(conn)} #{conn.status} in #{ms}ms")
        conn
      end)
    else
      conn
    end
  end

  @doc """
  The request's path for a row that is kept: the route's pattern when the path
  belongs to one person (the same list as the request log's), else the path.
  """
  @spec storable_path(Plug.Conn.t()) :: String.t()
  def storable_path(conn) do
    if PlatformWeb.Endpoint.request_log_level(conn) == false,
      do: pattern(conn),
      else: conn.request_path
  end

  defp pattern(conn) do
    case Phoenix.Router.route_info(PlatformWeb.Router, conn.method, conn.request_path, conn.host) do
      %{route: route} -> route
      :error -> "(no route)"
    end
  rescue
    # A path the router can't decode.
    _ -> "(no route)"
  end
end
