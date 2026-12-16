defmodule Platform.Repo.Migrations.SeedPrototypeToPluginSkill do
  use Ecto.Migration

  @moduledoc """
  Task 01a246ee stage 1 (ADR 0065): seeds the default skill "Turning a
  prototype into a plugin" (`Platform.Plugins.PrototypeSkill`) on installs
  that already ran the plugin-records migration, by calling the existing
  insert-only `Platform.Skills.seed_defaults/0` (the same call
  `20261204170000_create_plugin_records.exs` makes). A row whose slug already
  exists is left alone; refreshing a seeded body later is a separate step.

  Additive and insert-only, so it has `up/0` only: there is no schema change
  to reverse, and seeded skill rows are not migration-owned.
  """

  # old-code-compatible: inserts one skills row through the existing seeding
  # path; no schema change.

  def up do
    Platform.Skills.seed_defaults()
  end
end
