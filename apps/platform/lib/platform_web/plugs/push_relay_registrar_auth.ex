defmodule PlatformWeb.Plugs.PushRelayRegistrarAuth do
  @moduledoc """
  Lets only Burrow Cloud reach the push relay's registrations (task 01a2b0fc): 404
  while this install is no relay or has no hash of Burrow Cloud's secret, 401 for any
  other bearer. See `Platform.Push.RelayRegistration`.
  """

  import Plug.Conn

  alias Platform.Push.RelayRegistration

  def init(opts), do: opts

  def call(conn, _opts) do
    cond do
      not RelayRegistration.enabled?() -> refuse(conn, 404, "not_found")
      registrar?(get_req_header(conn, "authorization")) -> conn
      true -> refuse(conn, 401, "unauthorized")
    end
  end

  defp registrar?(["Bearer " <> secret]), do: RelayRegistration.registrar?(secret)
  defp registrar?(_headers), do: false

  defp refuse(conn, status, error) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(%{error: error}))
    |> halt()
  end
end
