defmodule Platform.Repo.Migrations.CreateInstallModelSettings do
  @moduledoc """
  Task 01a2b8da stage 1: `install_model_settings`, one row per install-level
  AI feature whose provider an admin chose on /admin/models
  (`Platform.AI.InstallModels`). A missing row means "use the server
  default" (the env/YAML value), so there are no seed rows.

  `credential_id` points at a `/admin/vault` shared secret; the row never
  holds key material. `verified_fingerprint` is a sha256 of
  `provider|base_url|model|credential_id` only.
  """
  use Ecto.Migration

  # old-code-compatible: a new table that no earlier release reads or writes.

  def up do
    create table(:install_model_settings, primary_key: false) do
      add(:id, :binary_id, primary_key: true)
      add(:feature, :string, null: false)
      add(:provider, :string, null: false)
      add(:model, :string)
      add(:base_url, :text)

      add(
        :credential_id,
        references(:vault_credentials, type: :binary_id, on_delete: :nilify_all)
      )

      add(:verified_at, :utc_datetime_usec)
      add(:verified_fingerprint, :string)
      add(:updated_by_id, references(:users, type: :uuid, on_delete: :nilify_all))

      timestamps(type: :utc_datetime_usec)
    end

    create(unique_index(:install_model_settings, [:feature]))
    create(index(:install_model_settings, [:credential_id]))

    create(
      constraint(:install_model_settings, :install_model_settings_provider_check,
        check: "provider IN ('off','anthropic','openai','openai_compatible')"
      )
    )
  end

  def down do
    drop(table(:install_model_settings))
  end
end
