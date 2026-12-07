defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPluginTools do
  use Ecto.Migration

  @moduledoc """
  Task 01a249a1 stage 1 (`0065-runtime-plugins.md § 9. Contract stability`):
  `Platform.Extension` gains the optional runtime-plugin callback
  `plugin_tools/0`, and the seeded skill "Writing a runtime plugin"
  (`Platform.Plugins.Skill`) lists it in its `## Callbacks` section. Stage 5
  of the same task (this migration is still unreleased) teaches declared
  tools in that skill (`## Declared tools`, rule 6, the Summaries worked
  example) and in "Turning a prototype into a plugin"
  (`Platform.Plugins.PrototypeSkill`, `## Agent work` and the Practice worked
  example). A seeded
  skill's new text reaches an existing install only through a migration, so
  this calls `Platform.Skills.refresh_core_defaults/0`, which rewrites every
  `core` row nobody edited. An edited row is the org's and keeps its text.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it rewrites the text of seeded skill rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
