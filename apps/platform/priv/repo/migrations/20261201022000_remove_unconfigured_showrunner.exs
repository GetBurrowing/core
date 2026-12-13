defmodule Platform.Repo.Migrations.RemoveUnconfiguredShowrunner do
  @moduledoc """
  Remove the showrunner's rows from installs that never configured it (task
  01a22de1 stage 5).

  The showrunner left the open-source repo in this task. Every install that
  ran `20261117214509_add_showrunner_role.exs` holds its role, its bundle,
  six `showrunner.*` responsibilities and six prompt templates, whether or
  not anyone used it. Rows nobody configured are deleted here. Rows an
  install configured are kept: they resolve to the `@retired` "showrunner"
  feature in `Platform.Responsibilities.Providers` and never dispatch, until
  an extension contributes the role and feature again.

  ## "Configured" means ANY of

    * a `role_assignments` row for role `showrunner`;
    * a `responsibilities` row `showrunner.%` whose `trigger_config` has
      `operator_set = true` or a non-null `space_id`;
    * a `responsibility_overrides` row for a `showrunner.%` key.

  ## Not configured: delete

  `responsibilities` `showrunner.%`, `role_responsibilities` for role
  `showrunner`, `prompt_templates` `showrunner.%`, experiments and surface
  defaults on surface `showrunner.run_sheet` (with the signals that
  reference those experiments), then the `roles` row `showrunner`.

  ## Configured: touch nothing, log one line

  DATA ONLY: no schema change and no CHECK change (`roles_key_check` is
  already gone, `20261201021000_drop_roles_key_check.exs`). Plain SQL and no
  application module, so it runs the same on any later code. `down/0` is a
  no-op: deleted rows are not restored.
  """

  use Ecto.Migration

  require Logger

  # old-code-compatible: data only, deletes rows of a feature whose code is already gone; the previous release reads these tables by key and treats a missing showrunner row as "no showrunner"

  @surface "showrunner.run_sheet"

  @configured_sql """
  SELECT
    EXISTS (SELECT 1 FROM role_assignments WHERE role_key = 'showrunner')
    OR EXISTS (
      SELECT 1 FROM responsibilities
      WHERE key LIKE 'showrunner.%'
        AND (trigger_config->>'operator_set' = 'true'
             OR trigger_config->>'space_id' IS NOT NULL)
    )
    OR EXISTS (
      SELECT 1 FROM responsibility_overrides WHERE responsibility_key LIKE 'showrunner.%'
    )
  """

  def up do
    run!(repo())
  end

  def down do
    # Deliberately a no-op; see the moduledoc.
    :ok
  end

  @doc """
  The whole migration against `repo`, callable from a test. Returns
  `:configured` (nothing touched) or `:removed`.
  """
  def run!(repo) do
    %{rows: [[configured?]]} = repo.query!(@configured_sql, [])

    if configured? do
      Logger.info(
        "[RemoveUnconfiguredShowrunner] showrunner is configured on this install; " <>
          "its rows are kept and do not fire until an extension contributes the role"
      )

      :configured
    else
      remove!(repo)
      :removed
    end
  end

  defp remove!(repo) do
    repo.query!("DELETE FROM responsibilities WHERE key LIKE 'showrunner.%'", [])
    repo.query!("DELETE FROM role_responsibilities WHERE role_key = 'showrunner'", [])
    repo.query!("DELETE FROM prompt_templates WHERE slug LIKE 'showrunner.%'", [])
    repo.query!("DELETE FROM experiment_surface_defaults WHERE surface_key = $1", [@surface])

    repo.query!(
      """
      DELETE FROM experiment_signals
      WHERE experiment_id IN (SELECT id FROM experiments WHERE surface_key = $1)
      """,
      [@surface]
    )

    repo.query!("DELETE FROM experiments WHERE surface_key = $1", [@surface])
    repo.query!("DELETE FROM roles WHERE key = 'showrunner'", [])
    :ok
  end
end
