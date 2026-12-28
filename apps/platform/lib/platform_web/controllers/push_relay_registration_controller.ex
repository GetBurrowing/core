defmodule PlatformWeb.PushRelayRegistrationController do
  @moduledoc """
  Burrow Cloud registers and withdraws hosted servers here (task 01a2b0fc). The calls
  and their answers are in `Platform.Push.RelayRegistration`; the routes are mounted
  with `log: false`, as a body holds a credential's hash.
  """
  use PlatformWeb, :controller

  alias Platform.Push.RelayRegistration

  def put(conn, %{"server_id" => server_id}) do
    case RelayRegistration.put(server_id, conn.body_params) do
      :ok ->
        json(conn, %{status: "active"})

      {:error, {error, field}} ->
        conn |> put_status(422) |> json(%{error: error, field: field})
    end
  end

  def show(conn, %{"server_id" => server_id}) do
    case RelayRegistration.get(server_id) do
      {:ok, registration} -> json(conn, registration)
      {:error, :not_found} -> conn |> put_status(404) |> json(%{error: "not_found"})
    end
  end

  def delete(conn, %{"server_id" => server_id}) do
    :ok = RelayRegistration.delete(server_id)
    send_resp(conn, 204, "")
  end
end
