defmodule PlatformWeb.Tasks.GatePanelSubmitterNameTest do
  @moduledoc """
  The Pending Review card names WHO submitted the review — an agent's or a
  user's display name — and never prints the raw `submitted_by` id.

  Every assertion reads node TEXT, not raw HTML: `phx-value-item-id`
  attributes legitimately carry UUIDs. Each refute is preceded by a positive
  control (the selector matched at least one node and the expected name is
  there), so a renamed `data-role` cannot make a refute pass by finding
  nothing.
  """
  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.{Repo, Tasks}
  alias Platform.Tasks.ReviewRequests

  @uuid_prefix ~r/[0-9a-f]{8}-[0-9a-f]{4}-/i

  defp authenticated_conn(conn) do
    user =
      Repo.insert!(%User{
        email: "gate_submitter_#{System.unique_integer([:positive])}@example.com",
        name: "Gate Submitter Viewer",
        oidc_sub: "oidc-gate-submitter-#{System.unique_integer([:positive])}"
      })
      |> Platform.TenancyFixtures.member_of_all_orgs!()

    init_test_session(conn, current_user_id: user.id)
  end

  defp create_agent(name) do
    Repo.insert!(%Agent{
      slug: "agent-#{System.unique_integer([:positive])}",
      name: name,
      status: "active"
    })
  end

  defp seed_gate do
    {:ok, project} =
      Tasks.create_project(%{
        name: "Gate Project #{System.unique_integer([:positive])}",
        repo_url: "git@github.com:test/repo.git"
      })

    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Gate Task",
        status: "in_progress",
        priority: "medium"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, version: 1, status: "approved"})

    {:ok, stage} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        name: "Manual review",
        position: 1,
        status: "running"
      })

    {:ok, validation} =
      Tasks.create_validation(%{stage_id: stage.id, kind: "manual_approval", status: "pending"})

    %{task: task, validation: validation}
  end

  defp submit_review(%{task: task, validation: validation}, submitted_by, label) do
    {:ok, review} =
      ReviewRequests.create_review_request(%{
        validation_id: validation.id,
        task_id: task.id,
        submitted_by: submitted_by,
        items: [%{label: label}]
      })

    review
  end

  defp text_of(html, selector) do
    nodes =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query(selector)

    {Enum.count(nodes), LazyHTML.text(nodes)}
  end

  defp render_pending_card(conn, submitted_by) do
    gate = seed_gate()
    submit_review(gate, submitted_by, "Screenshots")

    {:ok, _view, html} = live(authenticated_conn(conn), ~p"/tasks/#{gate.task.id}")
    text_of(html, ~s([data-role="pending-review"]))
  end

  test "an agent-submitted review names the agent", %{conn: conn} do
    agent = create_agent("Higgins Reviewer")

    {count, text} = render_pending_card(conn, agent.id)

    assert count >= 1
    assert text =~ "Submitted by Higgins Reviewer"
    refute text =~ @uuid_prefix
  end

  test "a user-submitted review names the user", %{conn: conn} do
    user =
      Repo.insert!(%User{
        email: "sky_#{System.unique_integer([:positive])}@example.com",
        name: "Sky Okafor",
        oidc_sub: "oidc-sky-#{System.unique_integer([:positive])}"
      })

    {count, text} = render_pending_card(conn, user.id)

    assert count >= 1
    assert text =~ "Submitted by Sky Okafor"
    refute text =~ @uuid_prefix
  end

  test "an unresolved UUID renders as \"an agent\", not the id", %{conn: conn} do
    {count, text} = render_pending_card(conn, Ecto.UUID.generate())

    assert count >= 1
    assert text =~ "Submitted by an agent"
    refute text =~ @uuid_prefix
  end

  test "the literal \"agent\" renders as \"an agent\"", %{conn: conn} do
    {count, text} = render_pending_card(conn, "agent")

    assert count >= 1
    assert text =~ "Submitted by an agent"
    refute text =~ ~r/Submitted by agent\b/
  end

  test "earlier submissions print no submitter id", %{conn: conn} do
    agent = create_agent("Higgins Reviewer")
    gate = seed_gate()
    submit_review(gate, agent.id, "Stale screenshots")
    submit_review(gate, agent.id, "Fresh screenshots plus design verdict")

    {:ok, view, _html} = live(authenticated_conn(conn), ~p"/tasks/#{gate.task.id}")
    html = render_click(element(view, ~s([phx-click="gate_toggle_superseded"])))

    {count, text} = text_of(html, ~s([data-role="superseded-reviews"]))

    # Positive control: the container rendered and holds the stale item.
    assert count >= 1
    assert text =~ "Stale screenshots"
    refute text =~ @uuid_prefix

    # And the live card still names the agent.
    {live_count, live_text} = text_of(html, ~s([data-role="pending-review"]))
    assert live_count >= 1
    assert live_text =~ "Submitted by Higgins Reviewer"
  end
end
