defmodule PlatformWeb.RollupFeedExportController do
  @moduledoc """
  A location's exports of what headquarters received (task 01a23287 stage
  5), both `burrow-rollup-feed` v1 JSON Lines, byte-equal to what was
  POSTed (`Platform.Rollup.Ledger.export/1`):

    * `GET /admin/headquarters/export`: every accepted batch, oldest first;
    * `GET /admin/headquarters/batches/:id`: one ledger row ("View").

  The routes exist only on a location install (`RollupRoleGate` runs first
  in their scope) and are admin-only, like the screen that links them.
  """

  use PlatformWeb, :controller

  alias Platform.Rollup.Ledger

  def index(conn, _params) do
    with :ok <- authorize(conn), {:ok, body} <- Ledger.export(:all) do
      send_feed(conn, body, "burrow-rollup-feed-#{Date.to_iso8601(Date.utc_today())}.jsonl")
    else
      {:error, :forbidden} -> forbidden(conn)
    end
  end

  def show(conn, %{"id" => id}) do
    case authorize(conn) do
      :ok ->
        case Ledger.export(id) do
          {:ok, body} ->
            send_feed(conn, body, "burrow-rollup-feed-batch-#{id}.jsonl")

          {:error, :not_found} ->
            conn |> put_resp_content_type("text/plain") |> send_resp(404, "Not Found")
        end

      {:error, :forbidden} ->
        forbidden(conn)
    end
  end

  defp send_feed(conn, body, filename) do
    send_download(conn, {:binary, body}, filename: filename, content_type: "application/x-ndjson")
  end

  defp authorize(conn) do
    if Platform.Tenancy.root_admin?(conn.assigns[:current_user]),
      do: :ok,
      else: {:error, :forbidden}
  end

  defp forbidden(conn) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(403, "Only this install's admin can export what headquarters received.")
  end
end
