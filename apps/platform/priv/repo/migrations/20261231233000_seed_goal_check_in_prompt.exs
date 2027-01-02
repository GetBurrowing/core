defmodule Platform.Repo.Migrations.SeedGoalCheckInPrompt do
  @moduledoc """
  Task 01a2cdeb-95e6 stage 2: the prompt of a goal's check-in,
  `agents.goal_check_in.v1`, and the description of the `agents_leader` role.

  `agents.goal_heartbeat.v1` is left as it is: an operator may have edited it,
  and the previous release reads it. A template that already has the new slug is
  kept.

  The role's description says that a goal's leader is now chosen in its space.
  Role seeds only insert, so an existing row is changed here, and only when it
  still holds the seeded sentence.

  Plain SQL: no application module is called. The body is the one in
  `PromptTemplates.default_templates/0`, and a test holds the two together.
  """
  use Ecto.Migration

  # old-code-compatible: one new row under a slug no earlier release reads, and one sentence an earlier release only displays.

  @template %{
    slug: "agents.goal_check_in.v1",
    name: "Agents: Goal Check-in",
    variables: [
      "space",
      "space_id",
      "priority",
      "goal",
      "setter",
      "prior_claim",
      "measurement",
      "drive"
    ],
    content: """
    Goal check-in for {{space}} (space id {{space_id}}). Priority: {{priority}}.

    Goal: {{goal}}

    {{setter}}You lead this goal.

    {{prior_claim}}

    {{measurement}}{{drive}}

    Do the next piece of work now, post what changed in the space, and end with one line starting "Next:".

    If the goal is finished, say so and clear it with space_goal_clear.
    """
  }

  @before "Accountable for the agents space's declared goal and its daily measurement"
  @now "Stands in as the agents space's leader until one is chosen there. " <>
         "A goal's leader is chosen in its space"

  def up do
    repo().query!(
      """
      INSERT INTO prompt_templates (id, slug, name, variables, content, inserted_at, updated_at)
      VALUES (gen_random_uuid(), $1, $2, $3, $4, now(), now())
      ON CONFLICT (slug) DO NOTHING
      """,
      [@template.slug, @template.name, @template.variables, @template.content]
    )

    describe_role(@before, @now)
  end

  def down do
    repo().query!("DELETE FROM prompt_templates WHERE slug = $1", [@template.slug])
    describe_role(@now, @before)
  end

  defp describe_role(from, to) do
    repo().query!(
      "UPDATE roles SET description = $2 WHERE key = 'agents_leader' AND description = $1",
      [from, to]
    )
  end
end
