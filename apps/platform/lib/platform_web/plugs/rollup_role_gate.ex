defmodule PlatformWeb.Plugs.RollupRoleGate do
  @moduledoc """
  Makes a rollup route exist only for the install role it serves (ADR 0062,
  task 01a23287 stage 3).

      plug PlatformWeb.Plugs.RollupRoleGate, :parent

  When `Platform.Rollup.Link.role/0` is not the given role, it raises the
  same `Phoenix.Router.NoRouteError` the router raises for a path it does
  not know, with the conn exactly as it arrived. It must run FIRST in the
  scope's pipelines, before anything sets a response format, so the 404 is
  rendered exactly as an unknown route's: a never-linked install's answer
  to `POST /api/rollup/v1/feed` is byte-for-byte its answer before the
  route existed.
  """

  @behaviour Plug

  @impl Plug
  def init(role) when role in [:child, :parent], do: role

  @impl Plug
  def call(conn, role) do
    if Platform.Rollup.Link.role() == role do
      conn
    else
      raise Phoenix.Router.NoRouteError, conn: conn, router: PlatformWeb.Router
    end
  end
end
