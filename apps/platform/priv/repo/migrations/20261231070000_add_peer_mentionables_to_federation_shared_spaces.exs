defmodule Platform.Repo.Migrations.AddPeerMentionablesToFederationSharedSpaces do
  @moduledoc """
  What the peer install last said about mentioning ITS members in a shared
  channel (task 01a2b37e-e0c3-7000-aa02-cd8c8cd2656b stage 4, ADR 0054
  "Mentions between installs"): the names it allows, its own setting for the
  channel, and when it last said so. `peer_mentionables_at` stays null until it
  has sent a list (an older install never does).

  Additive only: three columns.
  """

  use Ecto.Migration

  # old-code-compatible: the previous release never reads or writes these columns; its inserts take the default empty list

  def change do
    alter table(:federation_shared_spaces) do
      add(:peer_mentionables, :map, null: false, default: fragment("'[]'::jsonb"))
      add(:peer_mentionables_at, :utc_datetime_usec)
      add(:peer_inbound_mentions, :string)
    end
  end
end
