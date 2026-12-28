defmodule Platform.AI.ModelResolver do
  @moduledoc """
  The one place an install-level AI feature asks "did an admin choose my
  provider on /admin/models?" (task 01a2b8da stage 1).

    * `row/1` - the saved row (with its credential's slug and name), or nil.
      Always nil on a hosted install (`Platform.AI.InstallModels.hosted?/0`):
      rows are ignored there and features run on their env defaults.
    * `override/1` - nil (no row: take the env path), `:off`, or
      `%{provider_atom, model, base_url, credential_id}`. `provider_atom` is
      `:anthropic`, `:openai`, or `:ollama` for `"openai_compatible"`
      (that string is a DB/UI value only). No Vault read.
    * `usable?/1` - true only for a row a feature can run on: not off, and
      the feature's own vault principal holds a `use` grant on the row's
      credential (a keyless OpenAI-compatible row needs none). No decrypt
      and no access-log row, so an `enabled?` gate can call it freely.
    * `credentials/2` - the key, read ONCE from the Vault through the
      feature's own principal, at provider-call time only, for the
      override the caller ALREADY read (task 01a2b8da stage 2, Moore). The
      row is re-read uncached and must still be that same saved choice;
      otherwise `{:error, :choice_changed}` and no key, so a save landing
      between "read the address" and "read the key" can never send the new
      key to the old address. `%{api_key: v}`, `%{}` for a keyless
      OpenAI-compatible row, else `{:error, :not_configured}`.
    * `apply_override/2` - lays the saved choice over a feature's env
      config map (stage 2). Used inside each feature's own config reader.
    * `call_credentials/3`, `env_credentials/1`, `adapter/2` - the shared
      provider-call helpers the features used to copy privately.

  ## An intact choice

  Every non-off row is saved with `verified_fingerprint` =
  sha256(provider|base_url|model|credential_id) (`InstallModels.fingerprint/1`).
  When the row's fields no longer hash to it (the vault secret was deleted
  and `credential_id` was nilified, for one) the choice is NOT intact:
  `usable?/1` is false, `list/1` reads `:needs_key` and `credentials/2`
  refuses. A deleted key means off, never "keyless".

  ## No silent fallback

  With a row saved, the key comes from that row's credential through
  `{:system, "install_models.<feature>"}` or not at all. Never an env var,
  never the platform Vault slug, never another feature's key: the vault
  refuses one feature's principal on another feature's credential.

  ## Cache

  `row/1` and the grant check go through `Platform.AI.ModelResolver.Cache`
  (a few seconds per node, busted on every write). The key is never cached.

  Nothing here logs or emits telemetry.
  """

  import Ecto.Query

  alias Platform.AI.InstallModels
  alias Platform.AI.InstallModels.Features
  alias Platform.AI.InstallModels.Setting
  alias Platform.AI.ModelResolver.Cache
  alias Platform.Repo
  alias Platform.Vault
  alias Platform.Vault.AccessGrant
  alias Platform.Vault.Credential

  @type override ::
          nil
          | :off
          | %{
              provider_atom: :anthropic | :openai | :ollama,
              model: String.t() | nil,
              base_url: String.t() | nil,
              credential_id: String.t() | nil
            }

  @doc "The saved row for `feature` as a map, or nil (none, unknown feature, or hosted)."
  @spec row(String.t()) :: map() | nil
  def row(feature) do
    cond do
      not Features.known?(feature) -> nil
      InstallModels.hosted?() -> nil
      true -> Cache.fetch({:row, feature}, fn -> load_row(feature) end)
    end
  end

  @doc "See the moduledoc."
  @spec override(String.t()) :: override()
  def override(feature) do
    case row(feature) do
      nil ->
        nil

      %{provider: "off"} ->
        :off

      %{provider: provider} = r ->
        %{
          provider_atom: provider_atom(provider),
          model: present(r.model) || Features.default_model(feature, provider),
          base_url: if(provider == "openai_compatible", do: r.base_url),
          credential_id: r.credential_id,
          row_id: r.id,
          row_updated_at: r.updated_at,
          intact?: intact?(r)
        }
    end
  end

  @doc "See the moduledoc."
  @spec usable?(String.t()) :: boolean()
  def usable?(feature) do
    case override(feature) do
      %{intact?: false} -> false
      %{provider_atom: :ollama, credential_id: nil} -> true
      %{credential_id: nil} -> false
      %{credential_id: id} -> grant?(feature, id)
      _ -> false
    end
  end

  @doc "See the moduledoc."
  @spec credentials(String.t(), override()) ::
          %{api_key: String.t()} | %{} | {:error, :not_configured | :choice_changed}
  def credentials(feature, %{row_id: row_id} = seen) when is_binary(row_id) do
    case fresh_row(feature) do
      nil ->
        {:error, :choice_changed}

      row ->
        cond do
          not same_choice?(row, seen) ->
            {:error, :choice_changed}

          not intact?(row) ->
            {:error, :not_configured}

          row.provider == "openai_compatible" and is_nil(row.credential_id) ->
            %{}

          is_binary(row.credential_id) and is_binary(row.credential_slug) ->
            read_key(feature, row.credential_slug)

          true ->
            {:error, :not_configured}
        end
    end
  end

  def credentials(_feature, _override), do: {:error, :not_configured}

  @doc """
  Lay `feature`'s saved choice over `cfg`, an env-read config map with at
  least `provider`, `model`, `base_url` and `api_key_env`.

    * no row: `cfg` unchanged, byte for byte (no new keys);
    * off: `provider: :none`, plus `override: true`;
    * a choice: the row's provider atom, model and base_url (always the
      row's, nil for a vendor), `api_key_env: nil` (the env key is never
      the row's key), plus `override: true` and `install_override:` the
      override map `credentials/2` needs.
  """
  @spec apply_override(String.t(), map()) :: map()
  def apply_override(feature, cfg) when is_map(cfg) do
    case override(feature) do
      nil ->
        cfg

      :off ->
        Map.merge(cfg, %{provider: :none, override: true, install_override: :off})

      %{} = ov ->
        Map.merge(cfg, %{
          provider: ov.provider_atom,
          model: ov.model,
          base_url: ov.base_url,
          api_key_env: nil,
          override: true,
          install_override: ov
        })
    end
  end

  @doc """
  The credentials for one provider call of `feature` with config `cfg`:
  with `override: true` ONLY `credentials/2` (no env var, no Vault slug,
  no other feature's key); without, `{:ok, env_fun.(cfg)}`, today's env
  path. `{:ok, map}` or `{:error, :not_configured | :choice_changed}`.
  """
  @spec call_credentials(String.t(), map(), (map() -> map())) :: {:ok, map()} | {:error, atom()}
  def call_credentials(feature, %{override: true} = cfg, _env_fun) do
    case credentials(feature, Map.get(cfg, :install_override)) do
      {:error, _} = error -> error
      creds when is_map(creds) -> {:ok, creds}
    end
  end

  def call_credentials(_feature, cfg, env_fun), do: {:ok, env_fun.(cfg)}

  @doc """
  The env-path credentials shared by context summaries, meeting summaries
  (summarizer, synthesis, tenants summary) and file cards, unchanged from
  the copies they each held: the env var NAMED by `api_key_env` wins; else
  the platform Vault slug for `:anthropic` / `:openai`; `:ollama` needs
  none. Never used for a saved row.
  """
  @spec env_credentials(map()) :: map()
  def env_credentials(%{provider: provider, api_key_env: env})
      when provider in [:anthropic, :openai, :ollama] do
    case env && System.get_env(env) do
      nil when provider == :ollama -> %{}
      nil -> %{credential_slug: Atom.to_string(provider)}
      key -> %{api_key: key}
    end
  end

  def env_credentials(_cfg), do: %{}

  @doc """
  The adapter module for `provider`: the test seam under `config :platform,
  seam` when one is set, else the built-in adapter. Raises on an unknown
  provider, as every copy did.
  """
  @spec adapter(atom(), atom() | nil) :: module()
  def adapter(provider, seam \\ nil) do
    case seam && Application.get_env(:platform, seam) do
      module when is_atom(module) and not is_nil(module) and module != false -> module
      _ -> builtin_adapter(provider)
    end
  end

  defp builtin_adapter(:anthropic), do: Platform.Agents.Providers.Anthropic
  defp builtin_adapter(:openai), do: Platform.Agents.Providers.OpenAI
  defp builtin_adapter(:ollama), do: Platform.Agents.Providers.Ollama

  defp builtin_adapter(other),
    do: raise(ArgumentError, "Unknown provider: #{inspect(other)}")

  # The same saved choice the caller read: same row, same save, same fields.
  defp same_choice?(row, seen) do
    row.id == seen.row_id and row.updated_at == seen.row_updated_at and
      provider_atom(row.provider) == seen.provider_atom and
      row.credential_id == seen.credential_id and
      (row.provider != "openai_compatible" or row.base_url == seen.base_url)
  end

  # Off needs no fingerprint; every other row must still hash to the
  # fingerprint it was verified and saved with.
  defp intact?(%{provider: "off"}), do: true

  defp intact?(%{verified_fingerprint: fp} = row) when is_binary(fp) do
    InstallModels.fingerprint(%{
      provider: row.provider,
      base_url: row.base_url,
      model: row.model,
      credential_id: row.credential_id
    }) == fp
  end

  defp intact?(_row), do: false

  # Uncached, for the call-time check; hosted ignores rows.
  defp fresh_row(feature) do
    if Features.known?(feature) and not InstallModels.hosted?(), do: load_row(feature)
  end

  @doc """
  Read the key of the shared secret `slug` through `feature`'s principal.
  `%{api_key: value}` or `{:error, :not_configured}`; the read failure's
  own reason is dropped on purpose.
  """
  @spec read_key(String.t(), String.t()) :: %{api_key: String.t()} | {:error, :not_configured}
  def read_key(feature, slug) do
    case Vault.get(slug,
           accessor: {:system, Features.principal(feature)},
           scope: {:shared, nil}
         ) do
      {:ok, value} when is_binary(value) and value != "" -> %{api_key: value}
      _ -> {:error, :not_configured}
    end
  end

  @doc """
  A provider error reason with the provider's response body dropped, for
  anything that STORES or SHOWS a reason (a DB column, an audit row, a
  socket assign). An error body can echo what was sent, the key included
  (task 01a2b8da stage 4). The adapters still return the full shape to
  their callers; this is what a caller keeps.

    * an atom stays as it is;
    * `{tag, status, body}` from an adapter becomes `{tag, status}`;
    * `{tag, inner}` keeps its tag and reduces `inner` the same way;
    * anything else becomes `:other`.
  """
  @spec safe_reason(term()) :: atom() | tuple()
  def safe_reason(reason) when is_atom(reason), do: reason

  def safe_reason({tag, status, _body}) when is_atom(tag) and is_integer(status),
    do: {tag, status}

  def safe_reason({:rate_limited, retry_after, _body}),
    do: {:rate_limited, safe_reason(retry_after)}

  def safe_reason({tag, inner}) when is_atom(tag), do: {tag, safe_reason(inner)}
  def safe_reason(status) when is_integer(status), do: status
  def safe_reason(_reason), do: :other

  @doc "The adapter atom for a provider string."
  @spec provider_atom(String.t()) :: :anthropic | :openai | :ollama | nil
  def provider_atom("anthropic"), do: :anthropic
  def provider_atom("openai"), do: :openai
  def provider_atom("openai_compatible"), do: :ollama
  def provider_atom(_other), do: nil

  @doc """
  Whether `feature`'s principal holds a `use` grant on the shared secret
  `credential_id`. A grant-table read only: no decrypt, no log row.
  """
  @spec grant?(String.t(), String.t()) :: boolean()
  def grant?(feature, credential_id) do
    Cache.fetch({:grant, feature, credential_id}, fn -> load_grant?(feature, credential_id) end)
  end

  defp load_row(feature) do
    from(s in Setting,
      left_join: c in Credential,
      on: c.id == s.credential_id,
      where: s.feature == ^feature,
      select: %{
        id: s.id,
        feature: s.feature,
        provider: s.provider,
        model: s.model,
        base_url: s.base_url,
        credential_id: s.credential_id,
        credential_slug: c.slug,
        credential_name: c.name,
        verified_at: s.verified_at,
        verified_fingerprint: s.verified_fingerprint,
        updated_by_id: s.updated_by_id,
        updated_at: s.updated_at
      }
    )
    |> Repo.one()
  end

  defp load_grant?(feature, credential_id) do
    with {:ok, grantee_id} <- Map.fetch(Vault.system_principals(), Features.principal(feature)),
         {:ok, cid} <- Platform.UUID.cast(credential_id) do
      from(g in AccessGrant,
        join: c in Credential,
        on: c.id == g.credential_id,
        where:
          g.credential_id == ^cid and c.scope_type == "shared" and
            g.grantee_type == "system" and g.grantee_id == ^grantee_id and
            fragment("'use' = ANY(?)", g.permissions)
      )
      |> Repo.exists?()
    else
      _ -> false
    end
  end

  defp present(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp present(_value), do: nil
end
