defmodule Platform.Federation.ToolSurfaceCloseAsDeliveredCrossRepoTest do
  @moduledoc """
  Task 01a29389 stage 2 — `task_close_as_delivered` accepts a merged PR in
  a SIBLING repository when its head branch is `task/<this task's id>`, and
  a task closed that way leaves no live gate behind.

  The fixture mirrors the field row: a task filed under the project repo
  `ExampleOrg/app-core`, `blocked` by the safety net while its deploy stage
  is running with ONE pending `pr_merged` gate that names the project repo,
  while the work actually merged in `ExampleOrg/app-cloud`.

  Two binding constraints are asserted directly rather than assumed:

    * nothing here PASSES a gate — closing records `done` and leaves the
      gate `pending` with `evidence.left`, which every passer then refuses;
    * authorization is unchanged — a non-admin runtime is refused before
      the task is read.

  `async: false`: the `DeliveryReference` runner is pinned through
  application env (global), and two tests install a Postgres trigger to
  force a write to fail, which takes a table lock for the test's duration.
  """
  use PlatformWeb.ConnCase, async: false

  import Platform.TenancyFixtures, only: [acme_org_id: 0]

  alias Platform.Accounts.User
  alias Platform.Agents.AgentRuntime
  alias Platform.Federation.ToolSurface
  alias Platform.Repo
  alias Platform.Tasks
  alias Platform.Tasks.DeployMergeReconciler
  alias Platform.Tasks.Stage
  alias Platform.Tasks.Task
  alias Platform.Tasks.Validation
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  @project_repo "https://github.com/ExampleOrg/app-core"
  @sibling "ExampleOrg/app-cloud"
  @other_owner "OtherOrg/app-cloud"
  @tip "d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0"
  @github_webhook_path "/api/webhooks/github"

  defmodule SiblingRunner do
    @moduledoc false
    @behaviour Platform.Tasks.DeliveryReference.Runner

    @impl true
    def commit(slug, sha), do: reply({:commit, slug, sha})

    @impl true
    def pull_request(slug, number), do: reply({:pr, slug, number})

    @impl true
    def default_branch(slug), do: reply({:default_branch, slug})

    defp reply(key) do
      :platform
      |> Application.get_env(:delivery_reference_stub, %{})
      |> Map.get(key, {:error, :not_found})
    end
  end

  # Counts every lookup into the test process and reports a merge for ANY
  # query, so a zero-lookup assertion cannot be blamed on the runner having
  # nothing to say.
  defmodule CountingMergeRunner do
    @moduledoc false
    @tip_sha "d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0d0"
    @behaviour Platform.Tasks.DeployMergeReconciler.MergeRunner

    @impl true
    def available?, do: :ok

    @impl true
    def merged_pr(query) do
      send(self(), {:merged_pr_called, query})
      if Process.get(:no_merge), do: {:ok, nil}, else: merged()
    end

    defp merged do
      {:ok,
       %{
         number: 68,
         url: "https://github.com/ExampleOrg/app-core/pull/68",
         merged_at: DateTime.utc_now() |> DateTime.add(1, :second) |> DateTime.to_iso8601(),
         merge_commit_sha: String.duplicate("e", 40),
         head_sha: @tip_sha,
         author_login: nil
       }}
    end

    @impl true
    def commits_between(query, _base_sha, _head_sha) do
      send(self(), {:commits_between_called, query})
      {:ok, []}
    end
  end

  setup do
    {:ok, project} =
      Tasks.create_project(%{
        name: "Cross-repo Delivered #{System.unique_integer([:positive])}",
        repo_url: @project_repo
      })

    previous_runner = Application.get_env(:platform, :delivery_reference)
    previous_stub = Application.get_env(:platform, :delivery_reference_stub)
    Application.put_env(:platform, :delivery_reference, runner: SiblingRunner)

    on_exit(fn ->
      restore(:delivery_reference, previous_runner)
      restore(:delivery_reference_stub, previous_stub)
    end)

    fixture = blocked_deploying_task!(project)
    pin_github(fixture.task.id)
    fixture
  end

  defp restore(key, nil), do: Application.delete_env(:platform, key)
  defp restore(key, value), do: Application.put_env(:platform, key, value)

  # ── fixtures ──────────────────────────────────────────────────────────

  # PR 68: the task's PR. PR 69: the same head, still OPEN. PR 70: merged,
  # but on ANOTHER task's branch. OtherOrg/app-cloud PR 68 answers exactly
  # like the real one, so its refusal can only come from the owner rule.
  defp pin_github(task_id) do
    good = %{
      "state" => "MERGED",
      "mergedAt" => "2026-12-20T10:00:00Z",
      "mergeCommit" => %{"oid" => String.duplicate("c", 40)},
      "headRefName" => "task/" <> task_id,
      "baseRefName" => "main",
      "isCrossRepository" => false
    }

    Application.put_env(:platform, :delivery_reference_stub, %{
      {:pr, @sibling, 68} =>
        {:ok, Map.put(good, "url", "https://github.com/#{@sibling}/pull/68")},
      {:pr, @sibling, 69} =>
        {:ok, Map.merge(good, %{"state" => "OPEN", "mergedAt" => nil, "mergeCommit" => nil})},
      {:pr, @sibling, 70} => {:ok, Map.put(good, "headRefName", "task/" <> Ecto.UUID.generate())},
      {:default_branch, @sibling} => {:ok, "main"},
      {:pr, @other_owner, 68} => {:ok, good},
      {:default_branch, @other_owner} => {:ok, "main"}
    })
  end

  # The field shape: blocked (safety net while deploying), a running
  # "Deploy: PR merge" stage, ONE pending pr_merged gate naming the
  # PROJECT repo with the task branch and a recorded tip.
  defp blocked_deploying_task!(project) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Shipped in a sibling repository #{System.unique_integer([:positive])}",
        deploy_target: "production"
      })

    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})

    {:ok, build} = Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Build"})
    build |> Ecto.Changeset.change(status: "passed") |> Repo.update!()

    {:ok, deploy} =
      Tasks.create_stage(%{
        plan_id: plan.id,
        position: 2,
        name: "Deploy: PR merge",
        description: "Deploy via PR merge"
      })

    {:ok, _} = Tasks.transition_stage(deploy, "running")
    deploy = Repo.get!(Stage, deploy.id)

    {:ok, gate} =
      Tasks.create_validation(%{
        stage_id: deploy.id,
        kind: "pr_merged",
        evaluation_payload: %{
          "repo" => "ExampleOrg/app-core",
          "repo_url" => @project_repo,
          "branch" => "task/" <> task.id,
          "branch_tip_sha" => @tip
        }
      })

    {:ok, task} =
      task
      |> Task.changeset(%{
        status: "blocked",
        metadata: %{
          "blocked_cause" => "execution.safety_net_fired",
          "prior_status" => "deploying"
        }
      })
      |> Repo.update()

    assert task.status == "blocked"
    assert gate.status == "pending"
    assert Tasks.current_plan(task.id).id == plan.id

    %{project: project, task: task, plan: plan, stage: deploy, gate: gate}
  end

  defp user!(role) do
    n = System.unique_integer([:positive])

    user =
      %User{}
      |> User.changeset(%{
        email: "cross-repo-#{n}@example.com",
        name: "Cross Repo #{n}",
        oidc_sub: "oidc-cross-repo-#{n}"
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: acme_org_id(), role: role})
    |> Repo.insert!()

    user
  end

  defp runtime!(owner) do
    n = System.unique_integer([:positive])

    runtime =
      %AgentRuntime{}
      |> AgentRuntime.changeset(%{
        runtime_id: "cross-repo-runtime-#{n}",
        owner_user_id: owner.id,
        display_name: "Runtime #{n}",
        status: "active"
      })
      |> Repo.insert!()

    {:ok, _profile} =
      Platform.Access.RuntimeProfiles.create_for_runtime(
        runtime,
        ["task"],
        Platform.Access.RuntimeProfiles.translated_permissions(["task"])
      )

    runtime
  end

  defp admin_context do
    admin = user!("admin")
    assert Tenancy.root_admin?(admin)
    runtime = runtime!(admin)
    {admin, %{runtime_id: runtime.runtime_id, agent_id: Ecto.UUID.generate()}}
  end

  defp member_context do
    member = user!("member")
    refute Tenancy.root_admin?(member)
    runtime = runtime!(member)
    %{runtime_id: runtime.runtime_id}
  end

  defp close(task, reference, context) do
    ToolSurface.execute(
      "task_close_as_delivered",
      %{"task_id" => task.id, "delivery_reference" => reference},
      context
    )
  end

  defp reload(%Task{id: id}), do: Tasks.get_task_record(id)
  defp reload(%Validation{id: id}), do: Repo.get!(Validation, id)

  defp assert_untouched(task, gate) do
    fresh = reload(task)
    assert fresh.status == "blocked"
    refute Map.has_key?(fresh.metadata || %{}, "closed_as_delivered")

    fresh_gate = reload(gate)
    assert fresh_gate.status == "pending"
    refute Map.has_key?(fresh_gate.evidence || %{}, "left")
  end

  # ── T1 / T2 / T3: the accepted close ──────────────────────────────────

  describe "a merged PR on task/<id> in a same-owner sibling repository" do
    test "T1: closes the blocked task as done, attributed to the sibling repo by its task branch",
         %{task: task} do
      {admin, context} = admin_context()

      assert {:ok, result} = close(task, "https://github.com/#{@sibling}/pull/68", context)
      assert result.status == "done"

      stamp = reload(task).metadata["closed_as_delivered"]
      assert reload(task).status == "done"
      assert stamp["from_status"] == "blocked"
      assert stamp["by_user_id"] == admin.id
      assert stamp["resolution"]["repo"] == @sibling
      assert stamp["resolution"]["attribution"] == "task_branch"
      assert stamp["resolution"]["head_ref"] == "task/" <> task.id
      assert stamp["resolution"]["base_ref"] == "main"
    end

    test "T2: the gate stays PENDING with evidence.left, and no agent can pass it afterwards",
         %{task: task, gate: gate} do
      {admin, context} = admin_context()
      assert {:ok, _} = close(task, "https://github.com/#{@sibling}/pull/68", context)

      left_gate = reload(gate)
      assert left_gate.status == "pending"
      assert left_gate.evaluated_by == nil
      assert left_gate.evidence["left"]["via"] == "close_as_delivered"
      assert left_gate.evidence["left"]["actor_kind"] == "user"
      assert left_gate.evidence["left"]["actor_id"] == admin.id
      assert left_gate.evidence["left"]["as"] == "pending"

      agent_ctx = %{agent_id: Ecto.UUID.generate()}

      assert {:error, %{code: "left_when_marked_done"}} =
               ToolSurface.execute("validation_pass", %{"validation_id" => gate.id}, agent_ctx)

      assert {:error, %{code: "left_when_marked_done"}} =
               ToolSurface.execute(
                 "validation_evaluate",
                 %{
                   "validation_id" => gate.id,
                   "status" => "passed",
                   "evaluated_by" => "deploy_merge_reconciler"
                 },
                 agent_ctx
               )

      assert reload(gate) == left_gate
    end

    test "T3: the merge reconciler makes ZERO lookups for the left gate", %{
      task: task,
      gate: gate
    } do
      # POSITIVE CONTROL: before the close, the same sweep DOES ask about
      # this gate — so the zero below is the left filter, not a gate the
      # query never selected. "No merge yet" keeps the control from
      # passing the gate.
      Process.put(:no_merge, true)
      assert DeployMergeReconciler.sweep(runner: CountingMergeRunner) == 0
      assert_received {:merged_pr_called, %{branch: branch}}
      assert branch == "task/" <> task.id
      assert reload(gate).status == "pending"

      {_admin, context} = admin_context()
      assert {:ok, _} = close(task, "https://github.com/#{@sibling}/pull/68", context)

      # Now a runner that WOULD pass the gate (merged after the stage
      # started, head = the recorded tip) is never asked.
      Process.delete(:no_merge)
      assert DeployMergeReconciler.sweep(runner: CountingMergeRunner) == 0
      refute_received {:merged_pr_called, _}
      assert reload(gate).status == "pending"
    end
  end

  # ── T4-T7: refusals write nothing ─────────────────────────────────────

  describe "a PR that is not attributable writes nothing" do
    test "T4: an OPEN sibling PR is refused not_merged", %{task: task, gate: gate} do
      {_admin, context} = admin_context()

      assert {:error, envelope} = close(task, "https://github.com/#{@sibling}/pull/69", context)
      assert envelope.error =~ "not merged"
      assert_untouched(task, gate)
    end

    test "T5: a sibling PR on ANOTHER task's branch is refused foreign_repo_unattributed",
         %{task: task, gate: gate} do
      {_admin, context} = admin_context()

      assert {:error, envelope} = close(task, "https://github.com/#{@sibling}/pull/70", context)
      refute envelope.recoverable
      assert envelope.error =~ "head branch"
      assert envelope.error =~ "task/#{task.id}"
      assert envelope.suggestion =~ "task/#{task.id}"
      assert_untouched(task, gate)
    end

    test "T6: a different owner's repository is refused foreign_repo", %{task: task, gate: gate} do
      {_admin, context} = admin_context()

      assert {:error, envelope} =
               close(task, "https://github.com/#{@other_owner}/pull/68", context)

      assert envelope.error =~ @other_owner
      assert envelope.error =~ "ExampleOrg/app-core"
      assert_untouched(task, gate)
    end

    test "T7: a non-admin runtime gets the unchanged not_authorized envelope, before the task is read",
         %{task: task, gate: gate} do
      member_ctx = member_context()

      assert {:error, envelope} =
               close(task, "https://github.com/#{@sibling}/pull/68", member_ctx)

      refute envelope.recoverable
      assert envelope.error =~ "not authorized"

      # Byte-identical for an id that names nothing: the task was not read.
      assert {:error, ^envelope} =
               ToolSurface.execute(
                 "task_close_as_delivered",
                 %{
                   "task_id" => "01a29389-0000-7000-8000-000000000000",
                   "delivery_reference" => "https://github.com/#{@sibling}/pull/68"
                 },
                 member_ctx
               )

      assert_untouched(task, gate)
    end
  end

  # ── The left stamp shares the status write's transaction ──────────────

  # Installs a trigger that raises on UPDATE of one row. DDL is
  # transactional in Postgres, so the sandbox rolls the trigger back with
  # the test. `table` is a module-controlled literal, never input.
  defp fail_updates_of!(table, id) do
    suffix = System.unique_integer([:positive])
    fun = "test_fail_update_#{suffix}"

    Repo.query!("""
    CREATE FUNCTION #{fun}() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN RAISE EXCEPTION 'forced update failure'; END $$
    """)

    Repo.query!("""
    CREATE TRIGGER #{fun} BEFORE UPDATE ON #{table}
    FOR EACH ROW WHEN (OLD.id = '#{Ecto.UUID.cast!(id)}'::uuid) EXECUTE FUNCTION #{fun}()
    """)
  end

  describe "close_as_delivered stamps left inside the status write's transaction" do
    test "a status write that fails leaves no left stamp", %{task: task, gate: gate} do
      {admin, _context} = admin_context()
      fail_updates_of!("tasks", task.id)

      assert_raise Postgrex.Error, ~r/forced update failure/, fn ->
        Tasks.close_as_delivered(task.id, "https://github.com/#{@sibling}/pull/68", admin)
      end

      assert_untouched(task, gate)
    end

    test "a left stamp that cannot be written rolls the status write back",
         %{task: task, gate: gate} do
      {admin, _context} = admin_context()
      fail_updates_of!("validations", gate.id)

      assert_raise Postgrex.Error, ~r/forced update failure/, fn ->
        Tasks.close_as_delivered(task.id, "https://github.com/#{@sibling}/pull/68", admin)
      end

      # A post-commit stamp would have left the task `done` with a live gate.
      assert_untouched(task, gate)
    end
  end

  # ── T9: a late merge webhook for the closed task ──────────────────────

  describe "a pull_request.closed webhook after the close" do
    test "T9: answers 2xx, does not crash, and the left gate stays pending",
         %{conn: conn, task: task, gate: gate} do
      {_admin, context} = admin_context()
      assert {:ok, _} = close(task, "https://github.com/#{@sibling}/pull/68", context)

      payload = %{
        "action" => "closed",
        "repository" => %{"full_name" => "ExampleOrg/app-core"},
        "pull_request" => %{
          "merged" => true,
          "title" => "late merge delivery",
          "number" => 71,
          "html_url" => "https://github.com/ExampleOrg/app-core/pull/71",
          "merge_commit_sha" => String.duplicate("a", 40),
          "merged_at" => DateTime.utc_now() |> DateTime.to_iso8601(),
          "body" => "Late delivery.",
          "user" => %{"login" => "dev-user"},
          "head" => %{"ref" => "task/#{task.id}", "sha" => @tip},
          "base" => %{"ref" => "main", "repo" => %{"full_name" => "ExampleOrg/app-core"}}
        }
      }

      conn = signed_github_post(conn, @github_webhook_path, payload)
      assert conn.status in 200..299

      fresh_gate = reload(gate)
      assert fresh_gate.status == "pending"
      assert fresh_gate.evaluated_by == nil
      assert fresh_gate.evidence["left"]["via"] == "close_as_delivered"
      assert reload(task).status == "done"
    end
  end
end
