defmodule PlatformWeb.RollupKBExportController do
  @moduledoc """
  `GET /rollup/export/knowledge-base` (task 01a23287 stage 5): headquarters'
  rolled-up knowledge base as a `burrow-rollup-kb` v1 archive
  (`Platform.Rollup.KBExport`, `docs/federation/rollup-feed-v1.md` section
  2). Entirely local, so it works lapsed.

  The route exists only on a headquarters install (`RollupRoleGate` runs
  first in its scope). Export is admin-only: anyone else gets 403 with the
  sentence the screen would show, never an archive.
  """

  use PlatformWeb, :controller

  alias Platform.Rollup.KBExport

  def show(conn, _params) do
    if Platform.Tenancy.root_admin?(conn.assigns[:current_user]) do
      path = Path.join(System.tmp_dir!(), "rollup-kb-#{Ecto.UUID.generate()}.tar.gz")

      try do
        {:ok, ^path} = KBExport.write(path)

        conn
        |> send_download({:binary, File.read!(path)},
          filename: "burrow-rollup-kb-#{Date.to_iso8601(Date.utc_today())}.tar.gz",
          content_type: "application/gzip"
        )
      after
        File.rm(path)
      end
    else
      conn
      |> put_resp_content_type("text/plain")
      |> send_resp(403, "Only this install's admin can export the knowledge base.")
    end
  end
end
