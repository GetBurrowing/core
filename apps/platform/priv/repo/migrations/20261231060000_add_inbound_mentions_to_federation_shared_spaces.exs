defmodule Platform.Repo.Migrations.AddInboundMentionsToFederationSharedSpaces do
  @moduledoc """
  This install's own setting, per shared channel, for mentions that arrive
  from the peer install (task 01a2b37e-e0c3-7000-aa02-cd8c8cd2656b, ADR 0054
  "Mentions between installs"). `off` (the default) notifies nobody.
  `inbound_mentions_set_at` stays null until somebody has chosen.

  Additive only: three columns and one CHECK.
  """

  use Ecto.Migration

  # old-code-compatible: the previous release never writes these columns; its inserts take the default "off", which the CHECK allows

  def change do
    alter table(:federation_shared_spaces) do
      add(:inbound_mentions, :string, null: false, default: "off")
      add(:inbound_mentions_set_at, :utc_datetime_usec)

      add(
        :inbound_mentions_set_by_user_id,
        references(:users, type: :binary_id, on_delete: :nilify_all)
      )
    end

    create(
      constraint(:federation_shared_spaces, :federation_shared_spaces_inbound_mentions_check,
        check: "inbound_mentions IN ('off', 'people', 'people_and_agents')"
      )
    )
  end
end
