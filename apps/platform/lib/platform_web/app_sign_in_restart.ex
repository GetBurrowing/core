defmodule PlatformWeb.AppSignInRestart do
  @moduledoc """
  The way back into a native app sign-in whose browser session was lost
  (task 01a29473).

  The app opens `/auth/login?app_challenge=<S256 challenge>` in a sign-in
  sheet, and `AuthController.login/2` keeps the challenge in the signed
  session. The session cookie is a browser-session cookie, so when the
  system reclaims the sheet's browser process (the person is in Mail fetching
  the code) the cookie, the challenge and the CSRF token all go with it. The
  next form post then fails CSRF with a 403, and every way forward from there
  used to reach a challenge-less `/auth/login`, which turned the rest of the
  flow into a web sign-in inside the sheet: the sheet never reached
  `burrow://`, so the app stayed signed out.

  The sign-in page therefore carries the challenge in its own forms (a hidden
  `app_challenge` field) and links, and a 403 for a stale form that carries
  one points back to `/auth/login?app_challenge=`, which starts a fresh,
  CSRF-protected sign-in page for the same app challenge. Only a request that
  explicitly carries the challenge gets it back: a plain `/auth/login` still
  clears it, so an ordinary web sign-in never becomes an app redirect. The
  challenge is the public half of the app's PKCE pair; the verifier never
  leaves the app.
  """

  alias Platform.Mobile

  @doc """
  `/auth/login?app_challenge=<challenge>` for a well-formed challenge, else
  `nil`. The format check is `Mobile.begin_app_login/1`, the one
  `AuthController.login/2` applies.
  """
  @spec login_path(term()) :: String.t() | nil
  def login_path(challenge) do
    case Mobile.begin_app_login(challenge) do
      {:ok, challenge} -> "/auth/login?" <> URI.encode_query(app_challenge: challenge)
      {:error, :invalid_challenge} -> nil
    end
  end

  @doc """
  For a 403 render: the app restart path when the request was a sign-in form
  post (`POST /auth/...`) rejected for its CSRF token and carrying a
  well-formed `app_challenge` param, else `nil`. The rejected request still
  did nothing; the path only leads to a fresh form.
  """
  @spec from_error(map() | keyword()) :: String.t() | nil
  def from_error(assigns) do
    with %Plug.CSRFProtection.InvalidCSRFTokenError{} <- assigns[:reason],
         %Plug.Conn{method: "POST", path_info: ["auth" | _], params: params} <- assigns[:conn],
         true <- is_map(params) and not is_struct(params) do
      login_path(params["app_challenge"])
    else
      _ -> nil
    end
  end
end
