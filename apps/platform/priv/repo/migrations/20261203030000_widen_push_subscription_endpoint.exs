defmodule Platform.Repo.Migrations.WidenPushSubscriptionEndpoint do
  @moduledoc """
  PR #333: widen push_subscriptions.endpoint from varchar(255) to text.

  Real Web Push endpoints run past 255 characters. The insert then raised
  string_data_right_truncation inside ShellLive's push_subscribed hook and
  took the whole mounted LiveView down with it. Only the column type
  changes; NOT NULL and the (participant_id, endpoint) unique index are
  left as they are, so the previous release's code runs unchanged.
  """
  use Ecto.Migration

  # old-code-compatible: widening varchar(255) to text only; the previous release writes the same strings and NOT NULL is unchanged
  def change do
    alter table(:push_subscriptions) do
      modify(:endpoint, :text, from: :string)
    end
  end
end
