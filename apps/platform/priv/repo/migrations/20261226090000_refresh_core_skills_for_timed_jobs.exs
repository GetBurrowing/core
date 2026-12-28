defmodule Platform.Repo.Migrations.RefreshCoreSkillsForTimedJobs do
  use Ecto.Migration

  @moduledoc """
  Task 01a2a5fc stage 2: brings the seeded skill "Working on a schedule"
  (`Platform.AgentJobs.Skill`) to existing installs, through
  `Platform.Skills.refresh_core_defaults/0`.

  Data only, no schema change: `up/0` only.
  """

  # old-code-compatible: no schema change; it adds one seeded skill row, which the previous release reads as an ordinary skill row.

  def up do
    Platform.Skills.refresh_core_defaults()
  end

  def down, do: :ok
end
