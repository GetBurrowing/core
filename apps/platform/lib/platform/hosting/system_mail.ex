defmodule Platform.Hosting.SystemMail do
  @moduledoc """
  The install-wide sender a hosted install receives over its Burrow Cloud
  link (task 01a284fb stage 3), held for `Platform.Mail.System`.

  An existing hosted install is never re-rendered, so the SMTP sender the
  vendor sets up for it cannot arrive as `SYSTEM_SMTP_*` env. It arrives
  instead on the link answer `Platform.Hosting.CloudLink` already polls:

      "system_mail": null | {"smtp_host", "smtp_port", "smtp_tls", "from",
                             "username", "password": string | null,
                             "password_sha256_prefix",
                             "configuration_set": string | absent}

    * A non-null `password` stores every field in ONE encrypted vault row
      (`Platform.Vault.put_inline/2`, slug `hosting.system_mail`, as
      `Platform.Hosting.GatewayRoute` does) and returns `{:stored, prefix}`
      for CloudLink to ack as `{"status": "system_mail_applied",
      "password_sha256_prefix": prefix}`.
    * `password: null` with a `password_sha256_prefix` matching the held
      password keeps that password (the non-secret fields follow the
      answer) and returns `{:held, prefix}`. Without a match nothing changes
      (`:password_missing`).
    * `configuration_set` (the SES configuration set the vendor attributes
      this install's sends to) is held with the other fields only when it
      is a valid SES set name (`[A-Za-z0-9_-]`, 1-64 after trim). Absent,
      blank or invalid, the row has no such key, exactly as before. It
      follows the answer on every poll, `password: null` included, and a
      change to it alone is never acked (acks go by password prefix).
    * `system_mail: null`, or no key at all, changes nothing: a link outage
      or an older cloud never removes a working sender.

  Reads (`relay_settings/0`) come from the vault through a short
  `:persistent_term` cache, never from the network, so sending keeps
  working while Burrow Cloud is down. The password never leaves this module
  except as the relay's SMTP auth; logs and acks carry only its sha256
  prefix.
  """

  require Logger

  alias Platform.Vault

  @vault_key "hosting.system_mail"
  @cache_key {__MODULE__, :settings}
  @lock {__MODULE__, :write}
  @cache_ttl_ms 30_000

  @fields [
    "smtp_host",
    "smtp_port",
    "smtp_tls",
    "from",
    "username",
    "password",
    "configuration_set"
  ]

  @type outcome :: {:stored, String.t()} | {:held, String.t()} | :unchanged | :password_missing

  @doc "The vault slug the sender is held under."
  @spec vault_key() :: String.t()
  def vault_key, do: @vault_key

  @doc """
  Apply the `system_mail` part of a link answer. See the moduledoc for the
  outcomes. `{:error, :system_mail_invalid}` (no host or no From) and
  `{:error, :persist_failed}` change nothing.
  """
  @spec apply_link(map()) :: {:ok, outcome()} | {:error, atom()}
  def apply_link(link) when is_map(link) do
    case value(link, "system_mail") do
      %{} = mail -> apply_mail(mail)
      _ -> {:ok, :unchanged}
    end
  end

  defp apply_mail(mail) do
    password = value(mail, "password")

    cond do
      not valid?(mail) ->
        {:error, :system_mail_invalid}

      is_binary(password) and password != "" ->
        fp = fingerprint(password)
        persist(fields(mail, password), {:stored, fp})

      true ->
        held = load_fresh()
        held_password = held && held["password"]
        held_fp = fingerprint(held_password)
        offered = value(mail, "password_sha256_prefix")

        if held_fp != nil and is_binary(offered) and String.downcase(offered) == held_fp do
          persist(fields(mail, held_password), {:held, held_fp})
        else
          {:ok, :password_missing}
        end
    end
  end

  @doc """
  The held sender as `Platform.Mail.System` settings (`from`, `host`,
  `port`, `username`, `password`, `tls`, `configuration_set` — nil when the
  answer named none), or nil when none is held. Reads
  the vault (cached), never Burrow Cloud.
  """
  @spec relay_settings() :: keyword() | nil
  def relay_settings do
    case cached() do
      %{} = held ->
        [
          from: held["from"],
          host: held["smtp_host"],
          port: held["smtp_port"],
          username: held["username"],
          password: held["password"],
          tls: held["smtp_tls"],
          configuration_set: held["configuration_set"]
        ]

      nil ->
        nil
    end
  end

  @doc "A sha256 prefix of a password (12 hex), safe in logs and acks; nil for none."
  @spec fingerprint(String.t() | nil) :: String.t() | nil
  def fingerprint(password) when is_binary(password) and password != "" do
    :sha256 |> :crypto.hash(password) |> Base.encode16(case: :lower) |> binary_part(0, 12)
  end

  def fingerprint(_), do: nil

  @doc "Test seam: forget the in-memory copy (the vault row stays), as a restart does."
  @spec reset_cache() :: :ok
  def reset_cache do
    _ = :persistent_term.erase(@cache_key)
    :ok
  end

  # ── Storage ─────────────────────────────────────────────────────────────

  defp persist(next, result) do
    :global.trans(@lock, fn ->
      if next == load_fresh() do
        {:ok, result}
      else
        case Vault.put_inline(@vault_key, Jason.encode!(next)) do
          {:ok, _} ->
            _ = cache(next)
            {:ok, result}

          {:error, _changeset} ->
            Logger.warning("[hosting] system_mail persist_failed")
            {:error, :persist_failed}
        end
      end
    end)
  end

  defp cached do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@cache_key, :unset) do
      {loaded_at, held} when now - loaded_at < @cache_ttl_ms -> held
      _ -> load()
    end
  end

  defp load_fresh do
    _ = reset_cache()
    cached()
  end

  defp load do
    held =
      case Vault.get(@vault_key) do
        {:ok, json} ->
          case Jason.decode(json) do
            {:ok, %{"smtp_host" => host} = decoded} when is_binary(host) ->
              Map.take(decoded, @fields)

            _ ->
              nil
          end

        {:error, _} ->
          nil
      end

    cache(held)
  rescue
    error ->
      # The database is unreachable: answer from nothing held, cache
      # nothing, so the next read retries.
      Logger.warning("[hosting] system_mail load_failed #{inspect(error.__struct__)}")
      nil
  end

  defp cache(held) do
    :persistent_term.put(@cache_key, {System.monotonic_time(:millisecond), held})
    held
  end

  # ── Parsing ─────────────────────────────────────────────────────────────

  defp valid?(mail), do: present?(value(mail, "smtp_host")) and present?(value(mail, "from"))

  defp fields(mail, password) do
    base = %{
      "smtp_host" => String.trim(value(mail, "smtp_host")),
      "smtp_port" => port(value(mail, "smtp_port")),
      "smtp_tls" => tls(value(mail, "smtp_tls")),
      "from" => String.trim(value(mail, "from")),
      "username" => blank_to_nil(value(mail, "username")),
      "password" => password
    }

    case configuration_set(value(mail, "configuration_set")) do
      nil -> base
      name -> Map.put(base, "configuration_set", name)
    end
  end

  @configuration_set ~r/\A[A-Za-z0-9_-]{1,64}\z/

  # A valid SES configuration set name, trimmed, or nil. Anything else
  # (CR/LF included) is dropped so it can never reach a mail header.
  defp configuration_set(name) when is_binary(name) do
    trimmed = String.trim(name)
    if Regex.match?(@configuration_set, trimmed), do: trimmed
  end

  defp configuration_set(_), do: nil

  defp port(port) when is_integer(port) and port > 0 and port < 65_536, do: port

  defp port(port) when is_binary(port) do
    case Integer.parse(String.trim(port)) do
      {int, ""} -> port(int)
      _ -> nil
    end
  end

  defp port(_), do: nil

  defp tls(mode) when mode in ["tls", "starttls", "none"], do: mode
  defp tls(_), do: "starttls"

  # The link answer is decoded JSON (string keys); atom keys are accepted
  # for callers that build the map in Elixir, without creating atoms.
  defp value(map, key) when is_map(map) do
    case Map.fetch(map, key) do
      {:ok, found} ->
        found

      :error ->
        Enum.find_value(map, fn
          {k, found} when is_atom(k) -> if Atom.to_string(k) == key, do: found
          _ -> nil
        end)
    end
  end

  defp value(_, _), do: nil

  defp present?(value), do: is_binary(value) and String.trim(value) != ""

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(_), do: nil
end
