defmodule PlatformWeb.RollupFeedController do
  @moduledoc """
  `POST /api/rollup/v1/feed`: headquarters' intake of a location's pushed
  feed (ADR 0062, task 01a23287 stage 3; `docs/federation/rollup-feed-v1.md`).

  The route exists only on a headquarters install
  (`PlatformWeb.Plugs.RollupRoleGate`, `:parent`); everywhere else it is the
  router's ordinary 404. Here:

    * `Authorization: Bearer brf_...` is resolved by
      `Platform.Rollup.Intake.authenticate/1`: 401 `unauthorized` for a
      token that matches no child of this install, 410 `unlinked` for a
      child that was unlinked;
    * the body is feed v1 JSON Lines (`application/x-ndjson`), at most
      `config :platform, :rollup_intake_max_bytes` (default 50 MB; 413
      `too_large`), stored by `Platform.Rollup.Intake.ingest/3` (400
      `malformed` when it does not parse);
    * 200 `{"status": "accepted", "items": n, "deleted": n}`.

  Nothing about the request is logged but outcome codes; the route is
  declared with `log: false` so Phoenix does not log the request line's
  parameters either.
  """

  use PlatformWeb, :controller

  require Logger

  alias Platform.Rollup.Intake

  @default_max_bytes 50 * 1024 * 1024

  def create(conn, _params) do
    with {:ok, child} <- authenticate(conn),
         {:ok, body, conn} <- read_all(conn) do
      case Intake.ingest(child["install_id"], body) do
        {:ok, %{items: items, deleted: deleted}} ->
          json(conn, %{status: "accepted", items: items, deleted: deleted})

        {:error, :malformed} ->
          error(conn, 400, "malformed")
      end
    else
      {:error, :unauthorized} ->
        error(conn, 401, "unauthorized")

      {:error, {:unlinked, child_install_id}} ->
        :ok = Intake.record_outcome(child_install_id, "unlinked")
        error(conn, 410, "unlinked")

      {:error, :too_large, conn} ->
        error(conn, 413, "too_large")

      {:error, :unreadable} ->
        error(conn, 400, "malformed")
    end
  end

  defp authenticate(conn) do
    case Plug.Conn.get_req_header(conn, "authorization") do
      ["Bearer " <> token | _] -> Intake.authenticate(String.trim(token))
      _ -> {:error, :unauthorized}
    end
  end

  defp read_all(conn) do
    max = Application.get_env(:platform, :rollup_intake_max_bytes, @default_max_bytes)
    read_all(conn, max, [])
  end

  defp read_all(conn, remaining, acc) do
    case Plug.Conn.read_body(conn, length: min(remaining + 1, 8_000_000)) do
      {:ok, chunk, conn} ->
        if byte_size(chunk) > remaining,
          do: {:error, :too_large, conn},
          else: {:ok, IO.iodata_to_binary(Enum.reverse([chunk | acc])), conn}

      {:more, chunk, conn} ->
        if byte_size(chunk) > remaining,
          do: {:error, :too_large, conn},
          else: read_all(conn, remaining - byte_size(chunk), [chunk | acc])

      {:error, _} ->
        {:error, :unreadable}
    end
  end

  defp error(conn, status, code) do
    if status != 401, do: Logger.info("[rollup] intake #{code}")

    conn
    |> put_status(status)
    |> json(%{error: %{code: code}})
  end
end
