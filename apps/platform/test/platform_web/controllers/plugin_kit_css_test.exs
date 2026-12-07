defmodule PlatformWeb.PluginKitCssTest do
  @moduledoc """
  `GET /plugin-kit/kit.css` (`PlatformWeb.PluginAssetController.kit_css/2`,
  task 01a24f2c stage 1): the plugin kit's stylesheet, served with the same
  rules as a plugin's own files. It needs no plugin loaded: the stylesheet is
  core's, compiled into `Platform.Plugins.Kit`.
  """
  use PlatformWeb.ConnCase, async: true

  alias Platform.Accounts.User
  alias Platform.Plugins.Kit
  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership

  defp user!(external? \\ false) do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        email: "plugin-kit-css-#{n}@example.com",
        name: "Plugin kit css #{n}",
        oidc_sub: "plugin-kit-css-#{n}"
      })

    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user.id,
      org_id: Platform.TenancyFixtures.tenant_org_id("plugin-kit-css-#{n}"),
      role: "member",
      external: external?
    })
    |> Repo.insert!()

    user
  end

  defp login(conn, user), do: init_test_session(conn, current_user_id: user.id)

  test "a member gets the stylesheet as CSS, no-cache, with an ETag and nosniff", %{conn: conn} do
    conn = conn |> login(user!()) |> get("/plugin-kit/kit.css")

    assert conn.status == 200
    assert conn.resp_body == Kit.stylesheet()
    assert conn.resp_body =~ ".pk-markdown"
    assert hd(get_resp_header(conn, "content-type")) =~ "text/css"
    assert get_resp_header(conn, "cache-control") == ["no-cache"]
    assert [etag] = get_resp_header(conn, "etag")
    assert etag =~ Kit.stylesheet_version()
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
  end

  test "the version is the first 12 hex characters of the stylesheet's sha256" do
    expected =
      :sha256
      |> :crypto.hash(Kit.stylesheet())
      |> Base.encode16(case: :lower)
      |> binary_part(0, 12)

    assert Kit.stylesheet_version() == expected
    assert Kit.stylesheet_url() == "/plugin-kit/kit.css?v=" <> expected
  end

  test "a matching If-None-Match answers 304 with no body", %{conn: conn} do
    conn = login(conn, user!())
    [etag] = conn |> get("/plugin-kit/kit.css") |> get_resp_header("etag")

    again = conn |> put_req_header("if-none-match", etag) |> get("/plugin-kit/kit.css")
    assert again.status == 304
    assert again.resp_body == ""

    other =
      conn
      |> put_req_header("if-none-match", ~s("kit-000000000000"))
      |> get("/plugin-kit/kit.css")

    assert other.status == 200
  end

  test "an external user gets no stylesheet" do
    conn = build_conn() |> login(user!(true)) |> get("/plugin-kit/kit.css")
    assert conn.status in [403, 404]
    refute conn.resp_body =~ ".pk-markdown"
  end

  test "a request without a session never reaches the stylesheet" do
    conn = get(build_conn(), "/plugin-kit/kit.css")
    assert conn.status in [302, 401]
    refute conn.resp_body =~ ".pk-markdown"
  end
end
