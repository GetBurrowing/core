defmodule Platform.Push.Relay do
  @moduledoc """
  The push relay, install side (task 01a1261e stage 2): an install with no
  APNs/FCM credentials of its own reaches the Burrow app through a relay
  install (`Platform.Push.RelayServer`) instead.

  `Platform.Push` picks the transport per platform: direct credentials
  configured -> direct, exactly as before; else this relay if configured;
  else the not-configured log.

  ## Configuration (all-or-nothing, mirroring `Platform.Push.APNs.apns_config/0`)

  | key           | env                     | app env (`:push_relay`) | Vault slug              |
  |---------------|-------------------------|-------------------------|-------------------------|
  | `:url`        | `PUSH_RELAY_URL`        | `:url`                  | `push-relay-url`        |
  | `:credential` | `PUSH_RELAY_CREDENTIAL` | `:credential`           | `push-relay-credential` |

  Address and credential always come from the same column (task 01a2b0fc): both from the
  environment, else both from app env, else both from the vault, else both from the
  Burrow Cloud link (`Platform.Hosting.PushRelay`), which is how a hosted server gets
  them. So a credential never goes to an address it wasn't made for. A source with only
  one of the two is skipped, and logs WHICH is missing, never a value. The link's row is
  read only on a server that has a link: a copied database gives nobody a credential.

  ## What leaves the install

  Per device, one item: `platform`, `token`, `environment` (iOS),
  `install_host`, `unread_count`, `unread_as_of`, `sealed`, `collapse_id`.
  `sealed` is `Notification.to_fcm_payload/1`'s `"data"` map sealed to that
  device row's `push_public_key` (`Platform.Push.Seal`, aad = install_host).
  A device with no key, or a map too large to seal, gets `sealed: null`:
  NEVER plaintext. `collapse_id` is `sha256(install_host <> "|" <> id)` in
  hex, so the relay cannot read an inbox or ring id out of it either.

  Batches of at most 100 go to `<url>/api/push-relay/v1/notifications` through Req
  (`config :platform, :push_relay_req_options` is merged in; tests route it to
  `Req.Test`), a few at a time (`@at_once`), and in a task of their own: neither the
  message nor web push waits for the relay. Device rows the relay reports `unregistered`
  are deleted here. Nothing logs a token, a blob, the credential or the url.

  ## When the relay doesn't take them (task 01a2b0fc)

    * Away or busy (a broken connection, 429, 502, 503, 504): `Platform.Push.RelayRetry`
      tries again for about two minutes. A later try goes only to devices that are still
      registered with the same token, and uses the credential held then.
    * 401: this server's credential isn't valid. 409 `host_mismatch`: the relay knows this
      server under another address. Neither is tried again. `refusal/0` remembers it, on
      this node and until the next success, and `Platform.Hosting.CloudLink` reports it.
      Until a new credential has come, up to five minutes of notifications are lost.
    * Anything else: one log line.
  """

  import Ecto.Query

  require Logger

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.PushRelay
  alias Platform.Mobile.ApnsDevice
  alias Platform.Mobile.FcmDevice
  alias Platform.Push.APNs
  alias Platform.Push.FCM
  alias Platform.Push.Notification
  alias Platform.Push.RelayRateLimit
  alias Platform.Push.RelayRetry
  alias Platform.Push.Seal
  alias Platform.Repo

  @path "/api/push-relay/v1/notifications"
  @batch 100

  # The relay allows one install four requests at once. One less, so that a few more
  # notifications than usual wait here for their turn and not for a retry.
  @at_once 3
  @turn_ms 15_000
  @retried [429, 502, 503, 504]
  @refusal_key {__MODULE__, :refusal}

  @keys [
    url: {"PUSH_RELAY_URL", "push-relay-url"},
    credential: {"PUSH_RELAY_CREDENTIAL", "push-relay-credential"}
  ]

  @doc "The relay url and credential, from the first source that holds both, or nil."
  @spec relay_config() :: keyword() | nil
  def relay_config do
    app_env = Application.get_env(:platform, :push_relay, [])

    whole(:environment, fn _key, {env_var, _slug} -> System.get_env(env_var) end) ||
      whole(:settings, fn key, _names -> app_env[key] end) ||
      whole(:vault, fn _key, {_env_var, slug} -> vault_get(slug) end) ||
      from_link()
  end

  defp whole(source, read) do
    found = Enum.map(@keys, fn {key, names} -> {key, presence(read.(key, names))} end)

    case for {key, nil} <- found, do: key do
      [] ->
        found

      [missing] ->
        Logger.error("[PushRelay] half-configured: missing #{missing} (#{source}), skipped")
        nil

      _both ->
        nil
    end
  end

  defp from_link do
    with true <- CloudLink.configured?(),
         %{url: url, credential: credential} <- PushRelay.config() do
      [url: url, credential: credential]
    else
      _ -> nil
    end
  end

  @doc "Whether the relay transport is usable: exactly `relay_config() != nil`."
  @spec configured?() :: boolean()
  def configured?, do: relay_config() != nil

  @doc """
  Deliver `notification` to every `platform` (`:ios` | `:android`) device of
  `user_id` through the relay. Returns `:ok` or `{:error, :not_configured}`.
  """
  @spec deliver_to_user(binary(), Notification.t(), :ios | :android) ::
          :ok | {:error, :not_configured}
  def deliver_to_user(user_id, %Notification{} = notification, platform)
      when platform in [:ios, :android] do
    case devices(user_id, platform) do
      [] ->
        :ok

      devices ->
        case relay_config() do
          nil ->
            {:error, :not_configured}

          _config ->
            # The sealed inner map carries the category id for the scheme
            # each device registered (task 01a14ba1); built once per scheme.
            data = %{
              legacy: Notification.to_fcm_payload(notification, :legacy)["data"],
              burrow: Notification.to_fcm_payload(notification, :burrow)["data"]
            }

            devices
            |> Enum.map(&{&1, item(&1, notification, data)})
            |> Enum.chunk_every(@batch)
            |> Enum.each(&start(%{user_id: user_id, platform: platform, pairs: &1, tries: 0}))

            :ok
        end
    end
  end

  @doc """
  Send a waiting request again (`Platform.Push.RelayRetry`), in the background, to those
  of its devices that are still there. Who has signed out in the meantime gets nothing.
  """
  @spec try_again(RelayRetry.job()) :: :ok
  def try_again(job), do: in_background(fn -> send_again(job) end)

  defp send_again(%{user_id: user_id, platform: platform} = job) do
    there = MapSet.new(devices(user_id, platform), &{&1.id, &1.token})

    case Enum.filter(job.pairs, fn {device, _item} -> {device.id, device.token} in there end) do
      [] -> :ok
      pairs -> attempt(%{job | pairs: pairs})
    end
  rescue
    # A test ended while this waited.
    DBConnection.OwnershipError ->
      :ok

    error ->
      # The database is away: not known who is still there, so nobody yet.
      not_now(%{job | tries: job.tries + 1}, "not sent (#{inspect(error.__struct__)})")
  end

  @doc """
  Why the relay refused this server last, or nil: `:credential` (401) or `:address`
  (409 `host_mismatch`). Only while the credential it was about is still the one in use.
  On this node, and forgotten by a restart until the next notification.
  """
  @spec refusal() :: :credential | :address | nil
  def refusal do
    with %{reason: reason, credential: prefix} <- :persistent_term.get(@refusal_key, nil),
         [_ | _] = config <- relay_config(),
         ^prefix <- PushRelay.fingerprint(config[:credential]) do
      reason
    else
      _ -> nil
    end
  end

  @doc "Whether the last refusal is about the credential with this prefix, and its reason."
  @spec refusal_of(String.t()) :: %{reason: :credential | :address, reported?: boolean()} | nil
  def refusal_of(prefix) do
    case :persistent_term.get(@refusal_key, nil) do
      %{credential: ^prefix} = refusal -> Map.take(refusal, [:reason, :reported?])
      _ -> nil
    end
  end

  @doc "Burrow Cloud knows of the refusal. The next one is reported anew."
  @spec refusal_reported() :: :ok
  def refusal_reported do
    case :persistent_term.get(@refusal_key, nil) do
      %{} = refusal -> :persistent_term.put(@refusal_key, %{refusal | reported?: true})
      nil -> :ok
    end
  end

  @doc false
  def forget_refusal do
    _ = :persistent_term.erase(@refusal_key)
    :ok
  end

  @doc """
  The relay's collapse id for a notification collapse id: hex SHA-256 of
  `install_host <> "|" <> id` (64 characters), or nil.
  """
  @spec collapse_id(String.t() | nil, String.t() | nil) :: String.t() | nil
  def collapse_id(_host, id) when id in [nil, ""], do: nil

  def collapse_id(host, id),
    do: :crypto.hash(:sha256, "#{host}|#{id}") |> Base.encode16(case: :lower)

  # ── internals ──────────────────────────────────────────────────────────

  defp devices(user_id, :ios), do: APNs.devices_for_user(user_id)
  defp devices(user_id, :android), do: FCM.devices_for_user(user_id)

  defp item(device, %Notification{} = n, data_by_scheme) do
    data = data_by_scheme[Notification.scheme_for_device(device)]

    base = %{
      "token" => device.token,
      "install_host" => n.install_host,
      "unread_count" => n.unread_count,
      "unread_as_of" => n.unread_as_of && DateTime.to_iso8601(n.unread_as_of),
      "sealed" => sealed(device.push_public_key, data, n.install_host),
      "collapse_id" => collapse_id(n.install_host, n.collapse_id)
    }

    case device do
      %ApnsDevice{environment: env} ->
        Map.merge(base, %{"platform" => "ios", "environment" => env})

      %FcmDevice{} ->
        Map.put(base, "platform", "android")
    end
  end

  # No key, no host to bind to, or too large: no preview. Never plaintext.
  defp sealed(key, data, host) when is_binary(key) and is_binary(host) and host != "" do
    case Seal.seal(key, data, host) do
      {:ok, blob} -> blob
      {:error, _} -> nil
    end
  end

  defp sealed(_key, _data, _host), do: nil

  # `config :platform, :push_relay_in_caller, true` in tests, where the caller owns the
  # database connection and the stubs.
  defp start(job) do
    if Application.get_env(:platform, :push_relay_in_caller, false),
      do: attempt(job),
      else: in_background(fn -> attempt(job) end)
  end

  defp in_background(fun) do
    Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
      try do
        fun.()
      rescue
        # A test's sandbox owner can be gone by now.
        DBConnection.OwnershipError -> :ok
      end
    end)

    :ok
  end

  defp attempt(%{pairs: pairs} = job) do
    job = %{job | tries: job.tries + 1}
    {devices, items} = Enum.unzip(pairs)

    # Read for every try: a new credential may have come since the last one.
    with [_ | _] = config <- relay_config() do
      case in_turn(fn -> request(%{"notifications" => items}, config) end) do
        {:ok, %{status: 200, body: %{"results" => results}}}
        when length(results) == length(devices) ->
          forget_refusal()

          devices
          |> Enum.zip(results)
          |> Enum.each(fn
            {device, %{"status" => "unregistered"}} -> prune(device)
            _ -> :ok
          end)

        {:ok, %{status: status}} when status in @retried ->
          not_now(job, "relay answered #{status}")

        {:ok, %{status: 401}} ->
          refused(:credential, config)

        {:ok, %{status: 409, body: %{"error" => "host_mismatch"}}} ->
          # One made before this server got its present address says nothing about it.
          if hd(items)["install_host"] == Notification.install_host(),
            do: refused(:address, config)

        {:ok, %{status: status}} ->
          Logger.warning("[PushRelay] relay answered #{status} for a batch of #{length(items)}")

        {:error, error} ->
          not_now(job, "relay request failed: transport_error (#{error_kind(error)})")
      end
    end

    :ok
  end

  defp not_now(job, what) do
    if RelayRetry.later(job) == :last do
      Logger.warning(
        "[PushRelay] #{what} for a batch of #{length(job.pairs)}, " <>
          "given up after #{job.tries} tries"
      )
    end

    :ok
  end

  # One line when it starts, not one for every notification.
  defp refused(reason, config) do
    prefix = PushRelay.fingerprint(config[:credential])
    refusal = %{reason: reason, credential: prefix, reported?: false}
    before = :persistent_term.get(@refusal_key, nil)

    if before != refusal, do: :persistent_term.put(@refusal_key, refusal)

    if is_nil(before) or before.reason != reason or before.credential != prefix do
      why = if reason == :credential, do: "credential not valid", else: "address not registered"
      Logger.warning("[PushRelay] relay refused this server: #{why}")
    end

    :ok
  end

  # Waits for one of the few places, and counts as a busy relay when none gets free.
  defp in_turn(fun, waited \\ 0) do
    case RelayRateLimit.at_once(:to_relay, @at_once, fun) do
      {:ok, answer} ->
        answer

      :full when waited < @turn_ms ->
        Process.sleep(50)
        in_turn(fun, waited + 50)

      :full ->
        {:error, :no_turn}
    end
  end

  # `redirect: false`: the credential goes to the configured address and no other.
  # The relay sends a batch one by one, so a large one takes a while.
  defp request(body, config) do
    [
      method: :post,
      url: String.trim_trailing(config[:url], "/") <> @path,
      headers: [{"authorization", "Bearer " <> config[:credential]}],
      json: body,
      retry: false,
      redirect: false,
      connect_options: [timeout: 5_000],
      receive_timeout: 30_000
    ]
    |> Keyword.merge(Application.get_env(:platform, :push_relay_req_options, []))
    |> Req.request()
  rescue
    _ -> {:error, :request_failed}
  end

  defp error_kind(%{__struct__: struct, reason: reason})
       when struct in [Req.TransportError, Req.HTTPError] and is_atom(reason),
       do: Atom.to_string(reason)

  defp error_kind(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_kind(_), do: "unknown"

  # Not the row that has a new token by now.
  defp prune(%schema{id: id, token: token}) when schema in [ApnsDevice, FcmDevice] do
    from(d in schema, where: d.id == ^id and d.token == ^token) |> Repo.delete_all()
    Logger.info("[PushRelay] device #{id} removed: unregistered")
  end

  defp vault_get(slug) do
    case Platform.Vault.get(slug, accessor: {:system, nil}) do
      {:ok, value} -> presence(value)
      _ -> nil
    end
  rescue
    _ -> nil
  end

  defp presence(nil), do: nil
  defp presence(""), do: nil
  defp presence(value) when is_binary(value), do: value
  defp presence(_), do: nil
end
