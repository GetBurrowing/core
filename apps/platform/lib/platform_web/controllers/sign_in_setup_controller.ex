defmodule PlatformWeb.SignInSetupController do
  use PlatformWeb, :controller
  alias Platform.SignIn.{EmailSetup, EmailSetupRateLimit}
  alias PlatformWeb.AppSignInRestart

  def show(conn, _params) do
    if EmailSetup.enabled?(), do: page(conn), else: redirect(conn, to: "/auth/login")
  end

  def request(conn, params) do
    if EmailSetup.mail_available?() do
      challenge = EmailSetup.request(params["email"], limiter_ip(conn))

      conn
      |> put_session(:email_setup, challenge)
      |> page(sent?: true)
    else
      conn |> put_status(:service_unavailable) |> page()
    end
  end

  def complete(conn, %{"code" => code}) when is_binary(code) do
    code = String.trim(code)
    pending = get_session(conn, :email_setup)

    with true <- EmailSetup.mail_available?(),
         :ok <- EmailSetupRateLimit.verify(limiter_ip(conn)) do
      case EmailSetup.complete(pending, code) do
        {:ok, %Platform.SignInAdmin.PocketId.Token{value: token}} ->
          conn
          |> delete_session(:email_setup)
          |> PlatformWeb.AuthController.setup_code_login(token)
          |> remember_redirect(pending)

        {:repeat, _challenge_id} ->
          repeat_redirect(conn, pending)

        _ ->
          refuse(conn)
      end
    else
      _ -> refuse(conn)
    end
  end

  def complete(conn, _), do: refuse(conn)

  # The first redeem's answer is remembered before it is returned, so a
  # browser that dropped it and submits the same code again gets the same
  # redirect, with nothing minted again.
  defp remember_redirect(%Plug.Conn{status: 302} = conn, pending) do
    case get_resp_header(conn, "location") do
      [location] ->
        EmailSetup.remember_redirect(pending, location, get_session(conn))
        conn

      _ ->
        conn
    end
  end

  defp remember_redirect(conn, _pending), do: conn

  defp repeat_redirect(conn, pending) do
    case EmailSetup.recall_redirect(pending) do
      {:ok, location, session} ->
        conn =
          conn
          |> get_session()
          |> Map.keys()
          |> Enum.reject(&Map.has_key?(session, &1))
          |> Enum.reduce(conn, &delete_session(&2, &1))

        session
        |> Enum.reduce(conn, fn {key, value}, conn -> put_session(conn, key, value) end)
        |> delete_session(:email_setup)
        |> redirect(external: location)

      :error ->
        refuse(conn)
    end
  end

  defp refuse(conn), do: conn |> put_status(:bad_request) |> page(sent?: true, error?: true)

  def invitation(conn, params) do
    with true <- EmailSetup.enabled?(),
         :ok <- EmailSetupRateLimit.verify(limiter_ip(conn)),
         {:ok, %{token: %Platform.SignInAdmin.PocketId.Token{value: code}, purpose: purpose}} <-
           Platform.SignIn.SetupLink.redeem(params["setup_link"]) do
      PlatformWeb.AuthController.setup_code_login(conn, code, purpose)
    else
      _ -> conn |> put_status(:bad_request) |> page(link_error?: true)
    end
  end

  # Only trust a proxy-added final hop, never a client-supplied leftmost XFF.
  defp limiter_ip(conn) do
    if Application.get_env(:platform, :trust_proxy_headers, false) do
      value = conn |> get_req_header("x-forwarded-for") |> List.last()

      with value when is_binary(value) <- value,
           {:ok, ip} <-
             value
             |> String.split(",")
             |> List.last()
             |> String.trim()
             |> String.to_charlist()
             |> :inet.parse_address(),
           do: ip,
           else: (_ -> :unknown_proxy)
    else
      conn.remote_ip
    end
  end

  # Task 01a29473: inside a native app sign-in the page carries the app's
  # challenge in every form and in its start-over link, so a sheet whose
  # session the system dropped can still find its way back to the app sign-in
  # (see `PlatformWeb.AppSignInRestart`). A web sign-in carries none.
  defp page(conn, opts \\ []) do
    challenge = get_session(conn, :app_challenge)
    app_restart = AppSignInRestart.login_path(challenge)

    conn
    |> put_resp_header("cache-control", "no-store")
    |> put_resp_header("referrer-policy", "no-referrer")
    |> put_layout(false)
    |> put_view(html: PlatformWeb.SignInSetupHTML)
    |> render(:show,
      mail?: EmailSetup.mail_available?(),
      sent?: opts[:sent?] || false,
      error?: opts[:error?] || false,
      link_error?: opts[:link_error?] || false,
      app_challenge: app_restart && challenge,
      restart_path: app_restart || "/auth/sign-in",
      form: Phoenix.Component.to_form(%{})
    )
  end
end
