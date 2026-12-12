defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPluginApi do
  use Ecto.Migration

  @moduledoc """
  Task 01a25b38 stage 1: `Platform.Extension` gains the optional
  runtime-plugin callback `plugin_api/0` (the plugin API version a plugin was
  written for, `Platform.Plugins.Api`), and the seeded skill "Writing a
  runtime plugin" (`Platform.Plugins.Skill`) lists it in its `## Callbacks`
  section. Stage 2 of the same task (this migration is still unreleased)
  adds `jobs/0` (scheduled jobs, `Platform.Plugins.Jobs`) to that section,
  and "Turning a prototype into a plugin" (`Platform.Plugins.PrototypeSkill`)
  now teaches `jobs/0` under "Work on a schedule" instead of saying core
  has no scheduler. Stage 3 (still unreleased) teaches `push: true` and
  `Platform.Plugins.Inbox` on the `inbox_kinds/0` line. A seeded skill's new
  text reaches an existing install only
  through a migration, so this calls
  `Platform.Skills.refresh_core_defaults/0`, which rewrites every `core` row
  nobody edited. An edited row is the org's and keeps its text.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it rewrites the text of seeded skill rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
