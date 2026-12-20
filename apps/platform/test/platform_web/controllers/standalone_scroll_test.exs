defmodule PlatformWeb.StandaloneScrollTest do
  @moduledoc """
  Task 01a29476 stage 1: pages that load app.css without the app shell inherit
  the global `html, body { height: 100dvh; overflow: hidden }` lock, so on a
  short phone screen nothing below the fold was reachable. Each such page now
  wraps its content in ONE `.standalone-scroll` scroller. These tests assert,
  per page and state, that exactly one wrapper exists and that the page's last
  control (and every other control) sits inside it.
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.ExternalUserFixtures

  alias Platform.Mail.System, as: SystemMail
  alias Platform.Tenancy

  @wrapper "[data-role=standalone-scroll].standalone-scroll"
  @controls "a, button, select, textarea, input:not([type=hidden])"
  @css_path Path.expand("../../../assets/css/app.css", __DIR__)

  setup do
    keys = [:sign_in_admin_enabled, :sign_in_admin_url, :sign_in_admin_api_key, SystemMail]
    saved = for key <- keys, do: {key, Application.fetch_env(:platform, key)}

    on_exit(fn ->
      for {key, old} <- saved do
        case old do
          {:ok, value} -> Application.put_env(:platform, key, value)
          :error -> Application.delete_env(:platform, key)
        end
      end
    end)

    Application.put_env(:platform, :sign_in_admin_enabled, true)
    Application.put_env(:platform, :sign_in_admin_url, "http://pocket-id.test")
    Application.put_env(:platform, :sign_in_admin_api_key, "test-key-not-a-secret")

    Application.put_env(:platform, SystemMail,
      from: "Burrow <noreply@example.test>",
      host: "smtp.example.test"
    )

    :ets.delete_all_objects(:sign_in_email_setup_rate)
    :ok
  end

  # Exactly one wrapper; the named last control is inside it; and no control
  # anywhere on the page sits outside it.
  defp assert_scrolls(html, last_control) do
    doc = LazyHTML.from_document(html)
    assert doc |> LazyHTML.query(@wrapper) |> Enum.count() == 1

    assert doc |> LazyHTML.query(@wrapper <> " " <> last_control) |> Enum.count() >= 1,
           "#{last_control} is not inside the standalone-scroll wrapper"

    inside = doc |> LazyHTML.query(@wrapper) |> LazyHTML.query(@controls) |> Enum.count()
    assert doc |> LazyHTML.query(@controls) |> Enum.count() == inside
    assert inside > 0
  end

  defp member_conn(conn) do
    user = create_user!()
    org = Enum.find(Tenancy.list_orgs(), &(&1.slug == "acme")) || hd(Tenancy.list_orgs())
    plain_member!(user, org)
    init_test_session(conn, current_user_id: user.id)
  end

  test "GET /auth/sign-in options state scrolls to the passkey button", %{conn: conn} do
    conn
    |> get("/auth/sign-in")
    |> html_response(200)
    |> assert_scrolls("#passkey-sign-in button")
  end

  test "POST /auth/email/setup code-entry state scrolls to Continue and the other-option link",
       %{conn: conn} do
    html =
      conn |> post("/auth/email/setup", %{email: "nobody@example.test"}) |> html_response(200)

    assert_scrolls(html, "#email-setup-complete button[type=submit]")
    assert_scrolls(html, ~s(a[href="/auth/sign-in"]))
  end

  test "POST /auth/invitation bad-link state scrolls to the passkey button", %{conn: conn} do
    conn
    |> post("/auth/invitation", %{setup_link: "https://evil.example/lc/x"})
    |> html_response(400)
    |> assert_scrolls("#passkey-sign-in button")
  end

  test "GET /access-denied scrolls to Return home", %{conn: conn} do
    conn
    |> member_conn()
    |> get("/access-denied?module=admin")
    |> html_response(403)
    |> assert_scrolls(~s(a[href="/"]))
  end

  test "GET /switcher/connect consent scrolls to Allow", %{conn: conn} do
    conn
    |> member_conn()
    |> get("/switcher/connect?origin=https://a.example")
    |> html_response(200)
    |> assert_scrolls("[data-role=switcher-consent-allow]")
  end

  test "GET /switcher/connect invalid scrolls to its home link", %{conn: conn} do
    conn
    |> member_conn()
    |> get("/switcher/connect?origin=http://evil.example")
    |> html_response(400)
    |> assert_scrolls(~s(#switcher-consent-invalid a[href="/"]))
  end

  test "app.css keeps the html/body lock and gives .standalone-scroll its own scroller" do
    css = File.read!(@css_path)

    assert Regex.match?(
             ~r/^html,\s*body\s*\{[^}]*height:\s*100dvh;[^}]*overflow:\s*hidden;/m,
             css
           ),
           "the global html/body lock must stay"

    blocks = ~r/^\s*\.standalone-scroll\s*\{[^}]*\}/m |> Regex.scan(css) |> List.flatten()
    assert [block | _] = blocks
    assert block =~ "overflow-y: auto;"
    assert block =~ "height: 100dvh;"
  end

  # Stage 2 (review finding): a fixed rem bottom pad on the shared class
  # shrinks the content box that `min-h-full ... items-center` fills, so the
  # access-denied / consent / invalid cards sat 16px above main's on desktop.
  # The shared rule pads by the home-indicator inset only; the sign-in page
  # adds its own 2rem with a utility, which must be able to win (components
  # layer, not unlayered).
  test "the shared .standalone-scroll rule carries no fixed rem bottom pad" do
    css = File.read!(@css_path)
    blocks = ~r/^\s*\.standalone-scroll\s*\{[^}]*\}/m |> Regex.scan(css) |> List.flatten()
    assert blocks != []

    for block <- blocks, [decl] <- Regex.scan(~r/padding(?:-bottom)?:[^;]*;/, block) do
      refute decl =~ ~r/\d(?:\.\d+)?rem/, "shared rule has a fixed rem pad: #{decl}"
    end

    assert Regex.match?(
             ~r/@layer components\s*\{\s*(?:\/\*.*?\*\/\s*)?\.standalone-scroll\s*\{/s,
             css
           ),
           ".standalone-scroll must sit in the components layer so a pb-* utility overrides it"
  end

  test "only the sign-in wrapper adds the 2rem keyboard/home pad", %{conn: conn} do
    sign_in = conn |> get("/auth/sign-in") |> html_response(200)

    [class] =
      sign_in
      |> LazyHTML.from_document()
      |> LazyHTML.query(@wrapper)
      |> LazyHTML.attribute("class")

    assert class =~ "pb-[calc(2rem+env(safe-area-inset-bottom))]"

    denied =
      build_conn() |> member_conn() |> get("/access-denied?module=admin") |> html_response(403)

    [class] =
      denied
      |> LazyHTML.from_document()
      |> LazyHTML.query(@wrapper)
      |> LazyHTML.attribute("class")

    refute class =~ "pb-"
  end
end
