defmodule PlatformWeb.GithubWebhookSiblingRepoTest do
  @moduledoc """
  Task 01a29389 stage 3 — a `pr_merged` gate scoped to a SIBLING repository
  is passed by that repository's merge from the gate's own branch, and by
  nothing else.

  The task is filed under the project repo `ExampleOrg/app-core`; its one
  deploy gate is scoped to `ExampleOrg/app-cloud` on `task/<task id>`. The
  webhook used to compare only the repository, so a PR merged in the right
  repository from ANOTHER branch, attributed to the task by a UUID in its
  body, passed the gate. Every refusal below is paired with T1, the pass,
  so a webhook that refused everything would fail here.
  """

  use PlatformWeb.ConnCase, async: true

  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.Plan
  alias Platform.Tasks.PlanEngine
  alias Platform.Tasks.Stage
  alias Platform.Tasks.Validation

  @github_webhook_path "/api/webhooks/github"
  @project_slug "ExampleOrg/app-core"
  @sibling "ExampleOrg/app-cloud"
  @other_owner "OtherOrg/app-cloud"
  @tip "4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a4a"

  # Drives the real deploy-stage injection, then scopes the minted gate to
  # the sibling repository the way a rescope leaves it.
  defp deploying_sibling_task!(opts \\ []) do
    {:ok, project} =
      Tasks.create_project(%{
        name: "Sibling Webhook #{System.unique_integer([:positive])}",
        repo_url: "https://github.com/#{@project_slug}"
      })

    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Ships in a sibling repository",
        status: "in_review",
        deploy_target: "production",
        deploy_strategy: %{"type" => "pr_merge", "config" => %{"auto_merge" => false}}
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})
    {:ok, s1} = Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Build"})
    {:ok, _} = PlanEngine.start_stage(s1.id)
    {:ok, plan} = PlanEngine.advance(plan.id)

    deploy_stage = Enum.find(plan.stages, &(&1.name == "Deploy: PR merge"))
    assert deploy_stage, "expected a deploy stage to be injected"
    assert deploy_stage.status == "running"

    [gate] =
      deploy_stage.id
      |> Tasks.list_validations()
      |> Enum.filter(&(&1.kind == "pr_merged"))

    payload =
      %{
        "repo" => @sibling,
        "repo_url" => "https://github.com/#{@sibling}",
        "branch" => "task/#{task.id}",
        "branch_tip_sha" => @tip
      }
      |> then(fn p -> if opts[:legacy], do: Map.delete(p, "branch"), else: p end)

    gate = gate |> Ecto.Changeset.change(evaluation_payload: payload) |> Repo.update!()

    assert Tasks.get_task_record(task.id).status == "deploying"

    %{task: task, plan: plan, stage: deploy_stage, gate: gate}
  end

  defp merged_payload(task, base_repo, opts \\ []) do
    number = System.unique_integer([:positive])

    %{
      "action" => "closed",
      "repository" => %{"full_name" => base_repo},
      "pull_request" => %{
        "merged" => true,
        "title" => "ship the sibling change",
        "number" => number,
        "html_url" => "https://github.com/#{base_repo}/pull/#{number}",
        "merge_commit_sha" => String.duplicate("b", 40),
        "merged_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
        "body" => Keyword.get(opts, :body, ""),
        "user" => %{"login" => "dev-user"},
        "head" => %{"ref" => Keyword.get(opts, :head, "task/#{task.id}"), "sha" => @tip},
        "base" => %{"ref" => "main", "repo" => %{"full_name" => base_repo}}
      }
    }
  end

  defp reload(%Validation{id: id}), do: Repo.get!(Validation, id)
  defp reload(%Stage{id: id}), do: Repo.get!(Stage, id)
  defp reload(%Plan{id: id}), do: Repo.get!(Plan, id)

  defp assert_still_deploying(%{task: task, stage: stage, gate: gate}) do
    fresh = reload(gate)
    assert fresh.status == "pending"
    assert fresh.evaluated_by == nil
    assert reload(stage).status == "running"
    assert Tasks.get_task_record(task.id).status == "deploying"
    fresh
  end

  test "T1: a sibling-repo merge passes the sibling-repo gate and the task reaches done",
       %{conn: conn} do
    %{task: task, plan: plan, stage: stage, gate: gate} = deploying_sibling_task!()

    conn = signed_github_post(conn, @github_webhook_path, merged_payload(task, @sibling))
    assert conn.status == 201

    passed = reload(gate)
    assert passed.status == "passed"
    assert passed.evaluated_by == "github_webhook"
    assert passed.evidence["pr_url"] =~ @sibling
    assert reload(stage).status == "passed"
    assert reload(plan).status == "completed"
    assert Tasks.get_task_record(task.id).status == "done"
  end

  test "T2: a merge in the project repo does not pass a gate scoped to the sibling repo",
       %{conn: conn} do
    fixture = deploying_sibling_task!()

    conn =
      signed_github_post(conn, @github_webhook_path, merged_payload(fixture.task, @project_slug))

    assert conn.status == 201

    [delivery] = assert_still_deploying(fixture).evidence["unmatched_repo_deliveries"]
    assert delivery["repo"] == @project_slug
    refute Map.has_key?(delivery, "cause")
  end

  test "T3: a merge in a third repo with the same branch name does not pass", %{conn: conn} do
    fixture = deploying_sibling_task!()

    conn =
      signed_github_post(conn, @github_webhook_path, merged_payload(fixture.task, @other_owner))

    assert conn.status == 201

    [delivery] = assert_still_deploying(fixture).evidence["unmatched_repo_deliveries"]
    assert delivery["repo"] == @other_owner
  end

  test "T4: a body-named merge from another branch in the right repo does not pass a branch-recording gate",
       %{conn: conn} do
    import ExUnit.CaptureLog
    fixture = deploying_sibling_task!()

    payload =
      merged_payload(fixture.task, @sibling,
        head: "feature/x",
        body: "Refs task #{fixture.task.id}"
      )

    log =
      capture_log(fn ->
        assert signed_github_post(conn, @github_webhook_path, payload).status == 201
      end)

    [delivery] = assert_still_deploying(fixture).evidence["unmatched_repo_deliveries"]
    assert delivery["repo"] == @sibling
    assert delivery["cause"] == "branch_mismatch"
    assert delivery["head_ref"] == "feature/x"
    assert log =~ ~s(head branch "feature/x")
    assert log =~ "task/#{fixture.task.id}"
  end

  test "T5: a legacy gate recording no branch still passes on a repo match", %{conn: conn} do
    %{task: task, gate: gate} = deploying_sibling_task!(legacy: true)
    refute Map.has_key?(gate.evaluation_payload, "branch")

    payload = merged_payload(task, @sibling, head: "feature/x", body: "Refs task #{task.id}")
    conn = signed_github_post(conn, @github_webhook_path, payload)
    assert conn.status == 201

    assert reload(gate).status == "passed"
  end
end
