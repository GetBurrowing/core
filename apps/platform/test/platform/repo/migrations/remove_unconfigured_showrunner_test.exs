defmodule Platform.Repo.Migrations.RemoveUnconfiguredShowrunnerTest do
  @moduledoc """
  Coverage for `20261201022000_remove_unconfigured_showrunner.exs` (task
  01a22de1 stage 5), mirroring `seed_hr_profile_template_and_bundle_test.exs`.

  The test DB is already migrated, so each case stages the rows an install
  holds after `20261117214509_add_showrunner_role.exs` (the role, its
  bundle, six `showrunner.*` responsibilities, their templates, and an
  experiment and surface default on `showrunner.run_sheet`) and runs the
  migration's data step, `run!/1`. The sandbox rolls everything back.

  Each case also holds unrelated core rows, which must survive whatever
  the migration decides.
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Agents.Agent
  alias Platform.Orchestration.PromptTemplates
  alias Platform.Repo
  alias Platform.Responsibilities
  alias Platform.Responsibilities.{BuiltIns, Registry, Router}
  alias Platform.Roles
  alias Platform.Roles.{Role, RoleResponsibility, Seeds}

  @migration_module Platform.Repo.Migrations.RemoveUnconfiguredShowrunner

  @migration_path Path.join([
                    __ENV__.file
                    |> Path.dirname()
                    |> Path.dirname()
                    |> Path.dirname()
                    |> Path.dirname()
                    |> Path.dirname(),
                    "priv/repo/migrations/20261201022000_remove_unconfigured_showrunner.exs"
                  ])

  @keys ~w(showrunner.weekly_pitch showrunner.research_brief showrunner.run_sheet
           showrunner.recording_prep showrunner.post_show showrunner.retro)
  @slugs Enum.map(@keys, &"#{&1}.v1")
  @surface "showrunner.run_sheet"

  setup do
    unless Code.ensure_loaded?(@migration_module) do
      Code.require_file(@migration_path)
    end

    :ok = Seeds.seed_defaults()
    :ok
  end

  # ── staging ──────────────────────────────────────────────────────────────

  defp stage_rows! do
    Repo.query!(
      """
      INSERT INTO roles (key, name, description, icon, inserted_at, updated_at)
      VALUES ('showrunner', 'Showrunner', 'd', 'hero-video-camera', now(), now())
      """,
      []
    )

    for key <- @keys do
      {:ok, _} =
        Responsibilities.upsert_by_key(%{
          key: key,
          feature: "showrunner",
          trigger_kind: "cron",
          trigger_config: %{"expression" => "0 14 * * 1"},
          scope: "global",
          context_provided: [],
          output_contract: %{"summary" => "string"},
          default_prompt_template: "#{key}.v1",
          cost_profile: "low_freq_capable"
        })

      Repo.query!(
        """
        INSERT INTO role_responsibilities (id, role_key, responsibility_key, inserted_at, updated_at)
        VALUES (gen_random_uuid(), 'showrunner', $1, now(), now())
        """,
        [key]
      )

      {:ok, _} =
        PromptTemplates.create_template(%{
          slug: "#{key}.v1",
          name: key,
          description: "staged",
          variables: [],
          content: "staged"
        })
    end

    Repo.query!(
      """
      INSERT INTO experiments (id, slug, name, surface_key, surface_target, inserted_at, updated_at)
      VALUES (gen_random_uuid(), 'run-sheet-arm', 'Run sheet arm', $1, 'showrunner.run_sheet.v1', now(), now())
      """,
      [@surface]
    )

    Repo.query!(
      """
      INSERT INTO experiment_surface_defaults (id, surface_key, surface_target, seq, kind, inserted_at)
      VALUES (gen_random_uuid(), $1, 'showrunner.run_sheet.v1', 1, 'promote', now())
      """,
      [@surface]
    )

    :ok
  end

  defp agent! do
    %Agent{}
    |> Agent.changeset(%{
      slug: "showrunner-held-#{System.unique_integer([:positive])}",
      name: "Show Agent",
      status: "active",
      kind: "native",
      workspace_id: nil
    })
    |> Repo.insert!()
  end

  defp assign_raw!(agent) do
    Repo.query!(
      """
      INSERT INTO role_assignments (id, role_key, agent_id, inserted_at, updated_at)
      VALUES (gen_random_uuid(), 'showrunner', $1, now(), now())
      """,
      [Ecto.UUID.dump!(agent.id)]
    )
  end

  defp counts do
    %{
      role: count("SELECT count(*) FROM roles WHERE key = 'showrunner'"),
      bundle: count("SELECT count(*) FROM role_responsibilities WHERE role_key = 'showrunner'"),
      responsibilities:
        count("SELECT count(*) FROM responsibilities WHERE key LIKE 'showrunner.%'"),
      templates: count("SELECT count(*) FROM prompt_templates WHERE slug LIKE 'showrunner.%'"),
      experiments:
        count("SELECT count(*) FROM experiments WHERE surface_key = 'showrunner.run_sheet'"),
      surface_defaults:
        count(
          "SELECT count(*) FROM experiment_surface_defaults WHERE surface_key = 'showrunner.run_sheet'"
        )
    }
  end

  @all_present %{
    role: 1,
    bundle: 6,
    responsibilities: 6,
    templates: 6,
    experiments: 1,
    surface_defaults: 1
  }
  @all_gone %{
    role: 0,
    bundle: 0,
    responsibilities: 0,
    templates: 0,
    experiments: 0,
    surface_defaults: 0
  }

  defp count(sql) do
    %{rows: [[n]]} = Repo.query!(sql, [])
    n
  end

  # Core rows that must survive every case.
  defp core_snapshot do
    %{
      roles: Repo.aggregate(from(r in Role, where: r.key != "showrunner"), :count),
      bundle:
        Repo.aggregate(from(r in RoleResponsibility, where: r.role_key != "showrunner"), :count),
      historian_template: PromptTemplates.get_template_by_slug("memory.dreaming.v1") != nil
    }
  end

  # ── (A) unconfigured ─────────────────────────────────────────────────────

  test "(A) rows present and nothing configured: every showrunner row is removed" do
    stage_rows!()
    assert counts() == @all_present
    core = core_snapshot()

    assert @migration_module.run!(Repo) == :removed

    assert counts() == @all_gone
    assert core_snapshot() == core

    # No extension contributes `showrunner`, so the key is refused too.
    refute Role.changeset(%Role{}, %{
             key: "showrunner",
             name: "Showrunner",
             description: "d",
             icon: "hero-video-camera"
           }).valid?
  end

  # ── (B) assigned ─────────────────────────────────────────────────────────

  test "(B) an assignment counts as configured: every row survives" do
    stage_rows!()
    assign_raw!(agent!())

    assert @migration_module.run!(Repo) == :configured
    assert counts() == @all_present
  end

  # ── (C) operator-set trigger_config ──────────────────────────────────────

  test "(C) only an operator_set trigger_config counts as configured: every row survives" do
    stage_rows!()

    Repo.query!(
      """
      UPDATE responsibilities
      SET trigger_config = trigger_config || '{"operator_set": true}'::jsonb
      WHERE key = 'showrunner.post_show'
      """,
      []
    )

    assert @migration_module.run!(Repo) == :configured
    assert counts() == @all_present
  end

  test "a non-null space_id alone counts as configured" do
    stage_rows!()

    Repo.query!(
      """
      UPDATE responsibilities
      SET trigger_config = trigger_config || jsonb_build_object('space_id', gen_random_uuid()::text)
      WHERE key = 'showrunner.weekly_pitch'
      """,
      []
    )

    assert @migration_module.run!(Repo) == :configured
    assert counts() == @all_present
  end

  test "a responsibility override alone counts as configured" do
    stage_rows!()
    agent = agent!()

    Repo.query!(
      """
      INSERT INTO responsibility_overrides (id, responsibility_key, agent_id, inserted_at, updated_at)
      VALUES (gen_random_uuid(), 'showrunner.retro', $1, now(), now())
      """,
      [Ecto.UUID.dump!(agent.id)]
    )

    assert @migration_module.run!(Repo) == :configured
    assert counts() == @all_present
  end

  # ── (D) fresh schema ─────────────────────────────────────────────────────

  test "(D) a fresh schema with no showrunner rows migrates without error" do
    assert counts() == @all_gone
    core = core_snapshot()

    assert @migration_module.run!(Repo) == :removed
    assert counts() == @all_gone
    assert core_snapshot() == core
  end

  # ── boot with a configured install's rows ────────────────────────────────

  test "booting with (B)'s rows does not crash and does not dispatch them" do
    stage_rows!()
    agent = agent!()
    assign_raw!(agent)
    assert @migration_module.run!(Repo) == :configured

    name = Module.concat([Registry, "Showrunner#{System.unique_integer([:positive])}"])
    start_supervised!({Registry, name: name, providers: BuiltIns.providers()}, id: name)

    router = Module.concat([Router, "Showrunner#{System.unique_integer([:positive])}"])

    start_supervised!({Router, name: router, check_interval_ms: :timer.hours(24)}, id: router)

    # The rows still have an assignee: only the retired feature keeps them
    # from dispatching.
    assert %Agent{id: id} = Roles.assignee_for("showrunner.weekly_pitch")
    assert id == agent.id

    for key <- @keys do
      assert Router.fire(key, %{kind: :cron}) == {:ok, :retired}, key
    end

    assert {:retired, _} = Platform.Responsibilities.Providers.feature_provider("showrunner")
  end

  test "Roles.Seeds.seed_defaults/0 inserts no showrunner" do
    assert counts().role == 0
    assert counts().bundle == 0
    refute Enum.any?(Seeds.default_roles(), &(&1.key == "showrunner"))
  end

  test "core declares no showrunner template, so the historic migrations seed none" do
    refute Enum.any?(PromptTemplates.default_templates(), &(&1.slug in @slugs))
  end
end
