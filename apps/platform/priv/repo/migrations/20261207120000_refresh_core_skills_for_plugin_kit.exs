defmodule Platform.Repo.Migrations.RefreshCoreSkillsForPluginKit do
  use Ecto.Migration

  @moduledoc """
  Task 01a24f2c stage 4 (`0065-runtime-plugins.md § 13. Plugin kit (task 01a24f2c, 2026-12-07)`):
  the seeded skill "Writing a runtime plugin" (`Platform.Plugins.Skill`)
  gains `## Kit components` (the markdown and canvas blocks, their attributes,
  an example each and six usage lines) and a rule zero line. "Turning a
  prototype into a plugin" (`Platform.Plugins.PrototypeSkill`) gains, under
  `## Agent work`, the step that draws a prototype's mocked AI text with the
  kit markdown block. A seeded skill's new text reaches an existing install
  only through a migration, so this calls
  `Platform.Skills.refresh_core_defaults/0`, which rewrites every `core` row
  nobody edited. An edited row is the org's and keeps its text.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it rewrites the text of seeded skill rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
