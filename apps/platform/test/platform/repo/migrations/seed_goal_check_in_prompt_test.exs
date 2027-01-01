defmodule Platform.Repo.Migrations.SeedGoalCheckInPromptTest do
  @moduledoc """
  Runs the real `20261231233000_seed_goal_check_in_prompt` migration (task
  01a2cdeb-95e6 stage 2) up and down. That the seeded body is the code default is
  in `space_goals/check_ins_test.exs`.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Orchestration.PromptTemplates
  alias Platform.Repo
  alias Platform.Roles
  alias Platform.Roles.Role
  alias Platform.Roles.Seeds

  @version 20_261_231_233_000
  @migration Platform.Repo.Migrations.SeedGoalCheckInPrompt
  @opts [log: false, log_migrations_sql: false, migration_lock: false]
  @slug "agents.goal_check_in.v1"
  @old_slug "agents.goal_heartbeat.v1"
  @old_description "Accountable for the agents space's declared goal and its daily measurement"

  setup_all do
    [path] =
      Path.wildcard(Path.join(:code.priv_dir(:platform), "repo/migrations/#{@version}_*.exs"))

    unless Code.ensure_loaded?(@migration), do: Code.require_file(path)
    :ok
  end

  setup do
    :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
  end

  defp up!, do: :ok = Ecto.Migrator.up(Repo, @version, @migration, @opts)

  defp describe!(text) do
    {1, _} =
      Repo.update_all(from(r in Role, where: r.key == "agents_leader"), set: [description: text])
  end

  defp description, do: Roles.get_role("agents_leader").description

  test "adds the new prompt and leaves the previous release's alone" do
    assert PromptTemplates.get_template_by_slug(@slug) == nil
    before = PromptTemplates.get_template_by_slug(@old_slug)

    up!()
    assert PromptTemplates.get_template_by_slug(@slug).content =~ "{{goal}}"
    assert PromptTemplates.get_template_by_slug(@old_slug) == before
  end

  test "keeps a template that already has the slug" do
    {:ok, _} = PromptTemplates.create_template(%{slug: @slug, name: "Mine", content: "Mine"})
    up!()
    assert PromptTemplates.get_template_by_slug(@slug).content == "Mine"
  end

  test "changes the seeded description of the role, and no other" do
    describe!(@old_description)
    up!()

    seeded = Enum.find(Seeds.default_roles(), &(&1.key == "agents_leader"))
    assert description() == seeded.description
    assert description() =~ "A goal's leader is chosen in its space"

    :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
    assert description() == @old_description

    describe!("Ours")
    up!()
    assert description() == "Ours"
  end
end
