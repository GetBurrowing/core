defmodule PlatformWeb.PluginAssetController do
  @moduledoc """
  `GET /plugin-assets/:plugin/*path`: the JavaScript, CSS and SVG files a
  runtime plugin ships under its `assets/` folder (task 01a241aa stage 3,
  `0065-runtime-plugins.md § 6. Pages, assets, the rail entry and admin status (stage 3)`).
  The one generic asset route; core names no plugin.

  ## What it serves

  `Platform.Plugins.Assets.resolve/2` decides, and answers 404 for anything
  it refuses: a plugin that is not on, a path that climbs or carries a
  symbolic link, an extension other than `.js`, `.mjs`, `.css` or `.svg`, a
  file that is not there. An external user gets the same 404: plugin pages
  are internal surfaces (`PlatformWeb.ExtensionPageLive`), and so are their
  files. The route pipes through `:require_auth`, so a request without a
  session never reaches this module.

  ## Caching

  `cache-control: no-cache` with an ETag from the file's modification time
  and size: the browser revalidates every time. A matching `if-none-match`
  answers 304. A request whose `?v=` is the plugin's current load stamp
  (`Platform.Plugins.Assets.url/2`) is one version of the file, since a
  reload changes the stamp and so the URL: it answers `private,
  max-age=31536000, immutable` (task 01a25388), so a revisit to the plugin's
  page applies its stylesheet without a revalidation round trip. A file
  edited on disk without a reload keeps its cached copy until the plugin is
  reloaded. `x-content-type-options: nosniff` keeps the browser on the
  allowlisted type, as `ChatAttachmentController` does.

  ## The kit stylesheet

  `GET /plugin-kit/kit.css` (`kit_css/2`, task 01a24f2c): the plugin kit's
  stylesheet (`Platform.Plugins.Kit.stylesheet/0`), which
  `PlatformWeb.ExtensionPageLive` links on a plugin's page and the root
  layout links in the head on a plugins-on install (task 01a25388). Same rules
  as a plugin file: 404 for an external user, `no-cache` with an ETag (the
  stylesheet's version), 304 on a match, `nosniff`.
  """
  use PlatformWeb, :controller

  alias Platform.Plugins.Assets
  alias Platform.Plugins.Kit
  alias Platform.Tenancy

  def show(conn, %{"plugin" => plugin, "path" => path}) when is_list(path) do
    with false <- external?(conn),
         {:ok, %{path: file, content_type: type, stat: stat}} <- Assets.resolve(plugin, path) do
      etag = Assets.etag(stat)

      conn =
        conn
        |> put_resp_header("cache-control", cache_control(conn, plugin))
        |> put_resp_header("etag", etag)
        |> put_resp_header("x-content-type-options", "nosniff")

      if etag in if_none_match(conn) do
        send_resp(conn, 304, "")
      else
        conn
        |> put_resp_content_type(type, charset_for(type))
        |> send_file(200, file)
      end
    else
      _ -> not_found(conn)
    end
  end

  def show(conn, _params), do: not_found(conn)

  # A request carrying the plugin's current load stamp (`?v=`, as
  # `Assets.url/2` and the plugin hook build it) names one version of the
  # file: a reload of the plugin changes the stamp and so the URL. The
  # browser may keep that version (task 01a25388: a revisit to a plugin page
  # then applies its stylesheet at once instead of waiting a revalidation
  # round trip behind a blank region). Anything else revalidates every time.
  defp cache_control(conn, plugin) do
    if conn.query_params["v"] == Integer.to_string(Assets.stamp(plugin)) and
         Assets.stamp(plugin) > 0,
       do: "private, max-age=31536000, immutable",
       else: "no-cache"
  end

  def kit_css(conn, _params) do
    if external?(conn) do
      not_found(conn)
    else
      etag = ~s("kit-#{Kit.stylesheet_version()}")

      conn =
        conn
        |> put_resp_header("cache-control", "no-cache")
        |> put_resp_header("etag", etag)
        |> put_resp_header("x-content-type-options", "nosniff")

      if etag in if_none_match(conn) do
        send_resp(conn, 304, "")
      else
        conn
        |> put_resp_content_type("text/css", "utf-8")
        |> send_resp(200, Kit.stylesheet())
      end
    end
  end

  defp external?(conn) do
    case conn.assigns[:current_user] do
      %{} = user -> Tenancy.external_user?(user)
      _ -> true
    end
  end

  defp if_none_match(conn) do
    conn
    |> get_req_header("if-none-match")
    |> Enum.flat_map(&String.split(&1, ","))
    |> Enum.map(&String.trim/1)
  end

  defp charset_for("image/svg+xml"), do: nil
  defp charset_for(_type), do: "utf-8"

  defp not_found(conn) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_content_type("text/plain")
    |> send_resp(404, "Not found")
  end
end
