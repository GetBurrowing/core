defmodule PlatformWeb.ErrorHTMLTest do
  use PlatformWeb.ConnCase, async: true

  # Bring render_to_string/4 for testing custom views
  import Phoenix.Template, only: [render_to_string: 4]

  test "renders 403.html with the access message" do
    html = render_to_string(PlatformWeb.ErrorHTML, "403", "html", [])
    assert html =~ "You don't have access, ask an admin"
    assert html =~ ~s(href="/")
    refute html =~ "Module:"
  end

  # Task 01a29473: a sign-in form that failed CSRF and carries a well-formed
  # app challenge leads back to the app sign-in; nothing else does.
  describe "403.html for a stale app sign-in form" do
    @challenge String.duplicate("a", 43)

    defp stale_post(path, params) do
      %Plug.Conn{method: "POST", path_info: String.split(path, "/", trim: true), params: params}
    end

    defp render_403(reason, conn),
      do: render_to_string(PlatformWeb.ErrorHTML, "403", "html", reason: reason, conn: conn)

    test "points back to /auth/login with the challenge" do
      html =
        render_403(
          %Plug.CSRFProtection.InvalidCSRFTokenError{},
          stale_post("/auth/email/complete", %{"app_challenge" => @challenge})
        )

      assert html =~ "This sign-in page expired"
      assert html =~ ~s(href="/auth/login?app_challenge=#{@challenge}")
      refute html =~ "Return home"
    end

    # In the sign-in sheet the expired card rendered as unstyled black serif
    # on white: render_errors renders without the root layout, so the card
    # must be a whole document that loads app.css in the sign-in page's
    # dark theme.
    test "is a whole document styled like the sign-in page" do
      doc =
        render_403(
          %Plug.CSRFProtection.InvalidCSRFTokenError{},
          stale_post("/auth/email/setup", %{"app_challenge" => @challenge})
        )
        |> LazyHTML.from_document()

      assert doc |> LazyHTML.query(~s(html[data-theme="dark"])) |> Enum.count() == 1

      assert doc
             |> LazyHTML.query(~s(head link[rel=stylesheet][href^="/assets/css/app.css"]))
             |> Enum.count() == 1

      assert doc
             |> LazyHTML.query("[data-role=standalone-scroll] #app-sign-in-expired a")
             |> Enum.count() == 1
    end

    test "is the access page for any other reason, path or challenge" do
      csrf = %Plug.CSRFProtection.InvalidCSRFTokenError{}
      carried = %{"app_challenge" => @challenge}

      for {reason, conn} <- [
            {%RuntimeError{}, stale_post("/auth/email/complete", carried)},
            {csrf, stale_post("/settings/profile", carried)},
            {csrf, stale_post("/auth/email/complete", %{"app_challenge" => "not-s256"})},
            {csrf, stale_post("/auth/email/complete", %{})},
            {csrf, %{stale_post("/auth/email/complete", carried) | method: "GET"}}
          ] do
        html = render_403(reason, conn)
        assert html =~ "Return home"
        assert html =~ ~s(href="/")
        refute html =~ "app_challenge"
      end
    end
  end

  test "renders 404.html" do
    assert render_to_string(PlatformWeb.ErrorHTML, "404", "html", []) == "Not Found"
  end

  test "renders 500.html" do
    assert render_to_string(PlatformWeb.ErrorHTML, "500", "html", []) == "Internal Server Error"
  end
end
