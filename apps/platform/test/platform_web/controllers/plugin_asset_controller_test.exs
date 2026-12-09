defmodule PlatformWeb.PluginAssetControllerTest do
  @moduledoc """
  `GET /plugin-assets/:plugin/*path` (task 01a241aa stage 3,
  `0065-runtime-plugins.md § 6. Pages, assets, the rail entry and admin status (stage 3)`):
  the files a runtime plugin (on) ships under `assets/`, and nothing else.

  POSITIVE CONTROL: the `counter` fixture's `plugin.js`, `plugin.css` and
  icon are served with their types, so every 404 below is a refusal, not a
  route that serves nothing.

  Mutation probes this file is built to kill:

    1. dropping the symbolic-link refusal (the shared guard,
       `Platform.Plugins.Files.regular_file/3`, following links):
       "a symlink inside assets/ that points outside is refused" and "an
       assets/ folder that is itself a link is refused" fail (the outside
       file is served);
    2. dropping the active-plugin check in `Assets.resolve/2`: "a plugin
       that is not on is a 404, even with its files on disk" fails;
    3. dropping the `.`/`..` segment refusal: "an encoded .. that would
       reach an existing .js beside assets/" fails. (This mutant survived
       the first version of the file, whose climbing paths all ended at a
       missing file or a refused type; the case was added for it.)

  NOT async: the plugins directory and the active plugin list are node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  alias Platform.Accounts.User
  alias Platform.PluginFixtures
  alias Platform.Plugins.Loader
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  defp user!(external? \\ false) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "plugin-assets-#{n}@example.com",
        name: "Plugin assets #{n}",
        oidc_sub: "plugin-assets-#{n}"
      })

    org_id = Platform.TenancyFixtures.tenant_org_id("plugin-assets-#{n}")

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: org_id,
      role: "member",
      external: external?
    })
    |> Repo.insert!()

    user
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  setup %{conn: conn} do
    root = PluginFixtures.load_counter!()
    %{root: root, conn: login(conn, user!())}
  end

  describe "serves a plugin's assets" do
    test "plugin.js as JavaScript, no-cache, with an ETag and nosniff", %{conn: conn, root: root} do
      conn = get(conn, "/plugin-assets/counter/plugin.js")

      assert conn.status == 200
      assert conn.resp_body == File.read!(Path.join(root, "counter/assets/plugin.js"))
      assert [type] = get_resp_header(conn, "content-type")
      assert type =~ "text/javascript"
      assert get_resp_header(conn, "cache-control") == ["no-cache"]
      assert [~s(") <> _] = get_resp_header(conn, "etag")
      assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    end

    test "plugin.css as CSS and a nested .svg as SVG", %{conn: conn} do
      css = get(conn, "/plugin-assets/counter/plugin.css")
      assert css.status == 200
      assert hd(get_resp_header(css, "content-type")) =~ "text/css"

      svg = get(conn, "/plugin-assets/counter/icons/counter.svg")
      assert svg.status == 200
      assert hd(get_resp_header(svg, "content-type")) =~ "image/svg+xml"
    end

    test "an .mjs file is JavaScript too", %{conn: conn, root: root} do
      File.write!(Path.join(root, "counter/assets/extra.mjs"), "export const x = 1\n")
      conn = get(conn, "/plugin-assets/counter/extra.mjs")
      assert conn.status == 200
      assert hd(get_resp_header(conn, "content-type")) =~ "text/javascript"
    end

    test "a matching If-None-Match answers 304", %{conn: conn} do
      [etag] = conn |> get("/plugin-assets/counter/plugin.js") |> get_resp_header("etag")

      again =
        conn
        |> put_req_header("if-none-match", etag)
        |> get("/plugin-assets/counter/plugin.js")

      assert again.status == 304
      assert again.resp_body == ""
    end

    # Task 01a25388 stage 4: a request carrying the plugin's current load
    # stamp names one version of the file, so a revisit to the plugin's page
    # can apply its stylesheet without a revalidation round trip.
    test "a request with the current load stamp is cacheable; any other revalidates",
         %{conn: conn} do
      stamp = Platform.Plugins.Assets.stamp("counter")
      assert stamp > 0
      url = Platform.Plugins.Assets.url("counter", "plugin.css")
      assert url == "/plugin-assets/counter/plugin.css?v=#{stamp}"

      current = get(conn, url)
      assert current.status == 200
      assert get_resp_header(current, "cache-control") == ["private, max-age=31536000, immutable"]

      for other <- [
            "/plugin-assets/counter/plugin.css",
            "/plugin-assets/counter/plugin.css?v=#{stamp - 1}",
            "/plugin-assets/counter/plugin.css?v=x"
          ] do
        assert conn |> get(other) |> get_resp_header("cache-control") == ["no-cache"], other
      end
    end

    test "the ETag changes when the plugin is reloaded with a changed file",
         %{conn: conn, root: root} do
      [before] = conn |> get("/plugin-assets/counter/plugin.js") |> get_resp_header("etag")

      path = Path.join(root, "counter/assets/plugin.js")
      File.write!(path, File.read!(path) <> "// v2: a longer file\n")
      {:ok, _} = Loader.reload(root, "counter")

      after_reload = get(conn, "/plugin-assets/counter/plugin.js")
      assert after_reload.status == 200
      assert after_reload.resp_body =~ "// v2: a longer file"
      [now] = get_resp_header(after_reload, "etag")
      refute now == before
    end
  end

  describe "refuses" do
    test "a file type the route does not serve", %{conn: conn} do
      assert get(conn, "/plugin-assets/counter/notes.txt").status == 404
    end

    test "a missing file", %{conn: conn} do
      assert get(conn, "/plugin-assets/counter/missing.js").status == 404
    end

    test "a path that climbs out of assets/", %{conn: conn} do
      for path <- [
            "/plugin-assets/counter/../counter/lib/counter/page.ex",
            "/plugin-assets/counter/%2e%2e/lib/counter/page.ex",
            "/plugin-assets/counter/icons/%2e%2e/%2e%2e/lib/x.js",
            "/plugin-assets/counter/..%2fplugin.js",
            "/plugin-assets/counter/%5c..%5cplugin.js",
            "/plugin-assets/..%2fcounter/plugin.js"
          ] do
        assert get(conn, path).status == 404,
               "expected 404 for #{path}"
      end
    end

    # The case the dot-segment refusal alone stops: an allowed type that
    # exists one level up. (Without the refusal, `assets/..` is the plugin
    # folder, a directory, and the walk would serve `lib/stray.js`.)
    test "an encoded .. that would reach an existing .js beside assets/", %{
      conn: conn,
      root: root
    } do
      File.write!(Path.join(root, "counter/lib/stray.js"), "outside assets\n")

      for path <- [
            "/plugin-assets/counter/%2e%2e/lib/stray.js",
            "/plugin-assets/counter/./%2e%2e/lib/stray.js"
          ] do
        conn = get(conn, path)
        assert conn.status == 404, "expected 404 for #{path}"
        refute conn.resp_body =~ "outside assets"
      end
    end

    test "a file outside assets/, even a .js one, in the plugin folder", %{
      conn: conn,
      root: root
    } do
      File.write!(Path.join(root, "counter/lib/stray.js"), "1\n")
      assert get(conn, "/plugin-assets/counter/lib/stray.js").status == 404
    end

    test "a symlink inside assets/ that points outside is refused", %{conn: conn, root: root} do
      outside = Path.join(root, "outside.js")
      File.write!(outside, "secret\n")
      File.ln_s!(outside, Path.join(root, "counter/assets/linked.js"))

      assert get(conn, "/plugin-assets/counter/linked.js").status == 404
    end

    test "an assets/ folder that is itself a link is refused", %{conn: conn, root: root} do
      elsewhere = Path.join(root, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, "plugin.js"), "secret\n")
      File.rm_rf!(Path.join(root, "counter/assets"))
      File.ln_s!(elsewhere, Path.join(root, "counter/assets"))

      assert get(conn, "/plugin-assets/counter/plugin.js").status == 404
    end

    test "a plugin that is not on is a 404, even with its files on disk", %{
      conn: conn,
      root: root
    } do
      PluginFixtures.copy_fixture!(root, "counter", "dormant")
      assert File.exists?(Path.join(root, "dormant/assets/plugin.js"))

      assert get(conn, "/plugin-assets/dormant/plugin.js").status == 404

      Loader.unload("counter")
      assert get(conn, "/plugin-assets/counter/plugin.js").status == 404
    end

    test "every plugin when runtime plugins are off", %{conn: conn} do
      Application.delete_env(:platform, :plugins_dir)
      assert get(conn, "/plugin-assets/counter/plugin.js").status == 404
    end

    test "an external user" do
      conn = build_conn() |> login(user!(true)) |> get("/plugin-assets/counter/plugin.js")
      assert conn.status in [403, 404]
      refute conn.resp_body =~ "counterHook"
    end

    test "a request without a session never reaches the file", %{} do
      conn = get(build_conn(), "/plugin-assets/counter/plugin.js")
      assert conn.status in [302, 401]
      refute conn.resp_body =~ "counterHook"
    end
  end
end
