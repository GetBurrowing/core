defmodule Platform.Repo.Migrations.WidenPushSubscriptionEndpoint do
  use Ecto.Migration

  # Web Push endpoints routinely run past 255 characters. As varchar(255) the
  # insert raised string_data_right_truncation inside ShellLive's
  # push_subscribed hook and took the whole LiveView down with it.
  def change do
    alter table(:push_subscriptions) do
      modify(:endpoint, :text, null: false, from: {:string, null: false})
    end
  end
end
