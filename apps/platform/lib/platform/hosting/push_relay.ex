defmodule Platform.Hosting.PushRelay do
  @moduledoc """
  The push relay's address and this server's credential for it, as a hosted server
  receives them over its Burrow Cloud link (task 01a2b0fc), held for
  `Platform.Push.Relay`. The same pattern as `Platform.Hosting.SystemMail`.

      "push_relay": null | {"url", "credential": string | null,
                            "credential_sha256_prefix": 12 hex}

    * A credential is stored with its address in ONE encrypted vault row and answered
      with `{:stored, prefix}`, for the link to acknowledge. After that Burrow Cloud
      sends null in its place.
    * Null with the prefix of the held credential keeps it, takes over the address and
      answers `{:held, prefix}`. Without a match: `:missing`, and Burrow Cloud makes a
      new one.
    * `push_relay: null`, or no such key, changes nothing. An outage or an older Burrow
      Cloud never takes a working credential away.

  Only an https address is taken. Reads come from the vault through a short cache, never
  from the network. The credential leaves this module only as the relay's bearer.
  """

  require Logger

  alias Platform.Vault

  @vault_key "hosting.push_relay"
  @cache_key {__MODULE__, :config}
  @lock {__MODULE__, :write}
  @cache_ttl_ms 30_000

  # What a header can carry.
  @credential ~r/\A[A-Za-z0-9._~+\/=-]{16,512}\z/

  @type outcome :: {:stored | :held, String.t()} | :unchanged | :missing

  @doc "The vault slug the address and the credential are held under."
  @spec vault_key() :: String.t()
  def vault_key, do: @vault_key

  @doc """
  Apply the `push_relay` part of a link answer. `{:error, code}` changes nothing. A row
  that can't be read just now is an error, not `:missing`: a working credential would be
  replaced for it.
  """
  @spec apply_link(map()) :: {:ok, outcome()} | {:error, atom()}
  def apply_link(link) when is_map(link) do
    case link["push_relay"] do
      nil -> {:ok, :unchanged}
      %{"url" => url} = offer -> apply_offer(offer, https(url))
      _ -> {:error, :invalid}
    end
  end

  defp apply_offer(_offer, nil), do: {:error, :invalid}

  defp apply_offer(%{"credential" => credential} = offer, url) when is_binary(credential) do
    prefix = fingerprint(credential)

    if credential =~ @credential and offer["credential_sha256_prefix"] in [nil, prefix],
      do: persist(url, credential, {:stored, prefix}),
      else: {:error, :invalid}
  end

  defp apply_offer(offer, url) do
    with {:ok, held} <- load_fresh() do
      prefix = held && fingerprint(held.credential)

      if prefix != nil and offer["credential_sha256_prefix"] == prefix,
        do: persist(url, held.credential, {:held, prefix}),
        else: {:ok, :missing}
    end
  end

  @doc "The held address and credential, or nil. From the vault, never the network."
  @spec config() :: %{url: String.t(), credential: String.t()} | nil
  def config do
    now = System.monotonic_time(:millisecond)

    case :persistent_term.get(@cache_key, :unset) do
      {loaded_at, held} when now - loaded_at < @cache_ttl_ms ->
        held

      _ ->
        case load_fresh() do
          {:ok, held} -> held
          {:error, _} -> nil
        end
    end
  end

  @doc "The first 12 hex characters of a credential's SHA-256, safe in a log."
  @spec fingerprint(String.t()) :: String.t()
  def fingerprint(credential) when is_binary(credential),
    do: :sha256 |> :crypto.hash(credential) |> Base.encode16(case: :lower) |> binary_part(0, 12)

  @doc "Test seam: forget the copy in memory, as a restart does. The vault row stays."
  @spec reset_cache() :: :ok
  def reset_cache do
    _ = :persistent_term.erase(@cache_key)
    :ok
  end

  # ── Storage ─────────────────────────────────────────────────────────────

  defp persist(url, credential, result) do
    next = %{url: url, credential: credential}

    :global.trans(@lock, fn ->
      if load_fresh() == {:ok, next} do
        {:ok, result}
      else
        case Vault.put_inline(@vault_key, Jason.encode!(next)) do
          {:ok, _} ->
            cache(next)
            {:ok, result}

          {:error, _changeset} ->
            {:error, :persist_failed}
        end
      end
    end)
  end

  defp load_fresh do
    case Vault.get(@vault_key) do
      {:ok, json} -> {:ok, json |> decoded() |> cache()}
      {:error, :not_found} -> {:ok, cache(nil)}
      {:error, _} -> {:error, :load_failed}
    end
  rescue
    error ->
      # Nothing is cached, so the next read tries again.
      Logger.warning("[hosting] push_relay load_failed #{inspect(error.__struct__)}")
      {:error, :load_failed}
  end

  # A row that holds something else counts as none.
  defp decoded(json) do
    case Jason.decode(json) do
      {:ok, %{"url" => url, "credential" => credential}}
      when is_binary(url) and is_binary(credential) ->
        %{url: url, credential: credential}

      _ ->
        nil
    end
  end

  defp cache(held) do
    :persistent_term.put(@cache_key, {System.monotonic_time(:millisecond), held})
    held
  end

  defp https(url) when is_binary(url) do
    case URI.new(String.trim(url)) do
      {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil} = uri}
      when is_binary(host) and host != "" ->
        uri |> URI.to_string() |> String.trim_trailing("/")

      _ ->
        nil
    end
  end

  defp https(_url), do: nil
end
