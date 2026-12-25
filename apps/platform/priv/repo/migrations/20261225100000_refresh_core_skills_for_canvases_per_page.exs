defmodule Platform.Repo.Migrations.RefreshCoreSkillsForCanvasesPerPage do
  use Ecto.Migration

  @moduledoc """
  Task 01a2abf4 stage 3: the seeded skill "Writing a runtime plugin"
  (`Platform.Plugins.Skill`) gains one sentence under `canvas/1`: a page
  shows at most 50 canvases at once, and more only when the viewer opens
  them; a page shows 200 live and each one after that as a card
  (`Platform.Plugins.Kit.CanvasPlaces`). Each canvas block is a nested view,
  which is one channel on the page's connection, and `/live` allows 250 of
  them per connection (`PlatformWeb.Endpoint`). A seeded skill's new text
  reaches an existing install only through a migration, so this calls
  `Platform.Skills.refresh_core_defaults/0`, which rewrites every `core` row
  nobody edited. An edited row is the org's and keeps its text.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it rewrites the text of seeded skill rows nobody edited, which the previous release reads as ordinary skill rows.

  def up do
    Platform.Skills.refresh_core_defaults()
  end
end
