defmodule Platform.AI.InstallModels.Setting do
  @moduledoc """
  One install-level AI feature's chosen provider (task 01a2b8da stage 1).

  `provider` is `"off"`, `"anthropic"`, `"openai"` or `"openai_compatible"`.
  `"openai_compatible"` is a DB/UI value only: the resolver hands features
  the `:ollama` adapter atom for it. `credential_id` names a `/admin/vault`
  shared secret, read through this feature's own vault principal; the row
  holds no key material. Written only by `Platform.AI.InstallModels`.
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @providers ~w(off anthropic openai openai_compatible)

  schema "install_model_settings" do
    field(:feature, :string)
    field(:provider, :string)
    field(:model, :string)
    field(:base_url, :string)
    field(:credential_id, :binary_id)
    field(:verified_at, :utc_datetime_usec)
    field(:verified_fingerprint, :string)
    field(:updated_by_id, Ecto.UUID)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The provider strings a row may hold."
  @spec providers() :: [String.t()]
  def providers, do: @providers

  @doc false
  def changeset(setting, attrs) do
    setting
    |> cast(attrs, [
      :feature,
      :provider,
      :model,
      :base_url,
      :credential_id,
      :verified_at,
      :verified_fingerprint,
      :updated_by_id
    ])
    |> validate_required([:feature, :provider])
    |> validate_inclusion(:provider, @providers)
    |> unique_constraint(:feature)
    |> check_constraint(:provider, name: :install_model_settings_provider_check)
    |> foreign_key_constraint(:credential_id)
  end
end
