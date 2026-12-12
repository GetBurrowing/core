defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPluginApi do
  use Ecto.Migration

  @moduledoc """
  Task 01a25b38 stage 1: `Platform.Extension` gains the optional
  runtime-plugin callback `plugin_api/0` (the plugin API version a plugin was
  written for, `Platform.Plugins.Api`), and the seeded skill "Writing a
  runtime plugin" (`Platform.Plugins.Skill`) lists it in its `## Callbacks`
  section. A seeded skill's new text reaches an existing install only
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
