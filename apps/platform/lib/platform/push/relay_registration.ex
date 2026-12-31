defmodule Platform.Push.RelayRegistration do
  @moduledoc """
  The push relay's registrations, for Burrow Cloud (task 01a2b0fc). It makes the
  credential of each hosted server itself, tells the relay only the SHA-256, and
  hands the credential to the server over the link that server polls.

      PUT    /api/push-relay/v1/installs/<server id>
             {"name", "host", "credential_sha256"}   -> 200 {"status": "active"}
      GET    same address -> 200 {"status": "active" | "revoked", "last_used_at"} | 404
      DELETE same address -> 204, also when it is withdrawn already or unknown

  The same PUT again changes nothing. A new hash replaces the old one at once, a new
  address is what Burrow Cloud sends when a server has moved, and a PUT for a
  withdrawn server makes it active again. Anything else in the body is refused.

  The caller shows one secret as its bearer. This install's settings hold only that
  secret's SHA-256 (`PUSH_RELAY_REGISTRAR_SHA256`, 64 hex characters). Without it, or
  with relay mode off, every route here is a 404. No answer and no log line holds a
  hash or a secret.
  """

  import Ecto.Query

  require Logger

  alias Platform.Push.RelayInstall
  alias Platform.Push.RelayServer
  alias Platform.Repo

  @server_id ~r/\A[A-Za-z0-9._-]{1,64}\z/
  @sha256 ~r/\A[0-9a-f]{64}\z/
  @fields ~w(name host credential_sha256)

  @doc "Whether Burrow Cloud can register here: relay mode, and its secret's hash is set."
  @spec enabled?() :: boolean()
  def enabled?, do: RelayServer.enabled?() and registrar_digest() != nil

  @doc "Whether `secret` is Burrow Cloud's."
  @spec registrar?(term()) :: boolean()
  def registrar?(secret) when is_binary(secret) and secret != "" do
    case registrar_digest() do
      nil -> false
      digest -> Plug.Crypto.secure_compare(:crypto.hash(:sha256, secret), digest)
    end
  end

  def registrar?(_secret), do: false

  @doc """
  Register `server_id`, or change what is registered. An error names the field, never
  its value.
  """
  @spec put(String.t(), map()) ::
          :ok | {:error, {:invalid_field | :unknown_field, String.t()}}
  def put(server_id, params) when is_map(params) do
    name = params["name"]
    host = params["host"]
    sha256 = params["credential_sha256"]

    unknown = Enum.find(Map.keys(params), &(&1 not in @fields))

    cond do
      unknown != nil -> {:error, {:unknown_field, String.slice(unknown, 0, 64)}}
      not valid_id?(server_id) -> invalid("server_id")
      not (is_binary(name) and String.trim(name) != "") -> invalid("name")
      String.length(name) > 200 -> invalid("name")
      not RelayServer.valid_host?(host) -> invalid("host")
      not (is_binary(sha256) and sha256 =~ @sha256) -> invalid("credential_sha256")
      true -> store(server_id, name, host, decode(sha256))
    end
  end

  @doc "Withdraw the credential of `server_id`. It is refused from the next request on."
  @spec delete(String.t()) :: :ok
  def delete(server_id) do
    if valid_id?(server_id) do
      now = DateTime.utc_now()

      {count, _} =
        from(i in RelayInstall, where: i.server_id == ^server_id and is_nil(i.revoked_at))
        |> Repo.update_all(set: [revoked_at: now, updated_at: now])

      if count > 0, do: Logger.info("[PushRelay] server #{server_id} withdrawn")
    end

    :ok
  end

  @doc "What is registered for `server_id`, without its hash."
  @spec get(String.t()) ::
          {:ok, %{status: String.t(), last_used_at: DateTime.t() | nil}} | {:error, :not_found}
  def get(server_id) do
    case valid_id?(server_id) && Repo.one(by_server(server_id), log: false) do
      %RelayInstall{} = install ->
        status = if install.revoked_at, do: "revoked", else: "active"
        {:ok, %{status: status, last_used_at: install.last_used_at}}

      _ ->
        {:error, :not_found}
    end
  end

  @doc """
  Give a registration a limit of its own, in notifications a minute, or nil for the
  relay's default. By the registration's row id.
  """
  @spec set_rate(RelayInstall.t(), pos_integer() | nil) :: {:ok, RelayInstall.t()}
  def set_rate(%RelayInstall{} = install, rate) when is_nil(rate) or rate > 0,
    do: install |> Ecto.Changeset.change(rate_per_minute: rate) |> Repo.update()

  # ── internals ──────────────────────────────────────────────────────────

  # Two calls for one server at once: the row's lock decides, and the second sees what
  # the first wrote. An unchanged call writes nothing.
  defp store(server_id, name, host, hash) do
    result =
      Repo.transaction(fn ->
        blank = %{name: name, host: host, credential_hash: hash}

        %RelayInstall{server_id: server_id}
        |> RelayInstall.changeset(blank)
        |> Repo.insert(log: false, on_conflict: :nothing, conflict_target: [:server_id])
        |> or_rollback()

        install = Repo.one!(from(i in by_server(server_id), lock: "FOR UPDATE"), log: false)

        install
        |> RelayInstall.changeset(blank)
        |> Ecto.Changeset.change(revoked_at: nil)
        |> Repo.update(log: false)
        |> or_rollback()
      end)

    case result do
      {:ok, _install} ->
        Logger.info("[PushRelay] server #{server_id} registered")
        :ok

      # The hash belongs to another registration.
      {:error, %Ecto.Changeset{}} ->
        invalid("credential_sha256")
    end
  end

  defp or_rollback({:ok, install}), do: install
  defp or_rollback({:error, changeset}), do: Repo.rollback(changeset)

  defp by_server(server_id), do: from(i in RelayInstall, where: i.server_id == ^server_id)

  defp valid_id?(server_id), do: is_binary(server_id) and server_id =~ @server_id

  defp invalid(field), do: {:error, {:invalid_field, field}}

  defp decode(sha256), do: Base.decode16!(sha256, case: :lower)

  defp registrar_digest do
    case Application.get_env(:platform, :push_relay_server, [])[:registrar_sha256] do
      sha256 when is_binary(sha256) ->
        sha256 = sha256 |> String.trim() |> String.downcase()
        if sha256 =~ @sha256, do: decode(sha256)

      _ ->
        nil
    end
  end
end
