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
    * `credentials/1` - the key, read ONCE from the Vault through the
      feature's own principal, at provider-call time only. `%{api_key: v}`,
      `%{}` for a keyless OpenAI-compatible row, else
      `{:error, :not_configured}`.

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
          credential_id: r.credential_id
        }
    end
  end

  @doc "See the moduledoc."
  @spec usable?(String.t()) :: boolean()
  def usable?(feature) do
    case override(feature) do
      %{provider_atom: :ollama, credential_id: nil} -> true
      %{credential_id: nil} -> false
      %{credential_id: id} -> grant?(feature, id)
      _ -> false
    end
  end

  @doc "See the moduledoc."
  @spec credentials(String.t()) :: %{api_key: String.t()} | %{} | {:error, :not_configured}
  def credentials(feature) do
    case {override(feature), row(feature)} do
      {%{provider_atom: :ollama, credential_id: nil}, _row} ->
        %{}

      {%{credential_id: id}, %{credential_slug: slug}} when is_binary(id) and is_binary(slug) ->
        read_key(feature, slug)

      _ ->
        {:error, :not_configured}
    end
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
