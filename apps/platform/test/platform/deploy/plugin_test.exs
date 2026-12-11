defmodule Platform.Deploy.PluginTest do
  @moduledoc """
  The `plugin` deploy strategy end to end (task 01a26674 stage 4):
  `Platform.Deploy.Plugin.enqueue/3` queues a request, and
  `Platform.Plugins.Directory.Publisher.run_once/1` packages the plugin
  from a throwaway local git repository (`LocalGitSource`, mapped by slug in
  app env), publishes it into the directory and resolves `test_pass`.

  Mutation probe: removing the `publisher_enabled/0` check from `enqueue/3`
  (the old enqueue) fails "with the publisher off, enqueue fails
  publisher_disabled and writes no row".

  Mutation probe: dropping the `status == "pending"` condition from
  `Publisher.report/3` fails "a result never overwrites a validation that is
  no longer pending".
  """

  use Platform.DataCase, async: false

  alias Platform.Deploy
  alias Platform.Deploy.Plugin, as: PluginDeploy
  alias Platform.Deploy.Plugin.LocalGitSource
  alias Platform.Plugins.{Directory, Peer}
  alias Platform.Plugins.Directory.{Publish, Publisher, Version}
  alias Platform.Tasks
  alias Platform.Tasks.{StackDeployer, Validation}

  @slug "example/plugins"

  setup do
    repo = Platform.TestTemp.mkdir!("plugin-deploy")
    git!(repo, ["init", "-q"])
    write!(repo, "README.md", "plugins repository\n")
    commit!(repo, "init")

    previous = Application.get_env(:platform, LocalGitSource)
    Application.put_env(:platform, LocalGitSource, repos: %{@slug => repo})

    # The install under test runs plugin deploys; the flag-off case below
    # turns it off for itself.
    previous_enabled = Application.get_env(:platform, :plugin_publisher_enabled)
    Application.put_env(:platform, :plugin_publisher_enabled, true)

    on_exit(fn ->
      Application.put_env(:platform, :plugin_publisher_enabled, previous_enabled)

      if previous,
        do: Application.put_env(:platform, LocalGitSource, previous),
        else: Application.delete_env(:platform, LocalGitSource)

      File.rm_rf!(repo)
    end)

    {:ok, project} =
      Tasks.create_project(%{
        name: "Plugin deploy #{System.unique_integer([:positive])}",
        repo_url: "https://github.com/#{@slug}"
      })

    %{repo: repo, project: project}
  end

  # ── Fixtures ──────────────────────────────────────────────────────────────

  defp git!(repo, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", repo, "-c", "user.email=test@example.com", "-c", "user.name=test" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp write!(repo, rel, content) do
    path = Path.join(repo, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp commit!(repo, message) do
    git!(repo, ["add", "-A"])
    git!(repo, ["commit", "-q", "--allow-empty", "-m", message])
    git!(repo, ["rev-parse", "HEAD"])
  end

  defp extension(module, version, extra \\ "") do
    """
    defmodule #{module} do
      @behaviour Platform.Extension
      def version, do: "#{version}"
    #{extra}
    end
    """
  end

  # Commits plugin `name` at `version` and points `branch` at the commit.
  defp commit_plugin!(repo, branch, name, version, opts \\ []) do
    module = "Plugins.#{Macro.camelize(name)}.Extension"
    folder = "plugins/#{name}"

    write!(
      repo,
      "#{folder}/lib/#{name}/extension.ex",
      extension(module, version, opts[:extra] || "")
    )

    write!(repo, "#{folder}/README.md", "# #{name}\n")

    for {rel, content} <- opts[:files] || [], do: write!(repo, "#{folder}/#{rel}", content)

    sha = commit!(repo, "#{name} #{version}")
    git!(repo, ["branch", "-f", branch, sha])
    sha
  end

  defp plugin_files(repo, sha, name) do
    {:ok, files} = LocalGitSource.fetch(@slug, sha, "plugins/#{name}", repos: %{@slug => repo})
    files
  end

  defp plugin_task!(project, config) do
    {:ok, task} =
      Tasks.create_task(%{
        project_id: project.id,
        title: "Plugin task #{System.unique_integer([:positive])}",
        deploy_target_config: Map.merge(%{"strategy" => "plugin"}, config)
      })

    task
  end

  # A running "Deploy: Plugin publish" stage with test_pass and, when `tip`
  # is given, one pr_merged gate recording it.
  defp deploy_stage!(task, opts \\ []) do
    {:ok, plan} = Tasks.create_plan(%{task_id: task.id, status: "approved"})

    {:ok, stage} =
      Tasks.create_stage(%{plan_id: plan.id, position: 1, name: "Deploy: Plugin publish"})

    {:ok, test_pass} = Tasks.create_validation(%{stage_id: stage.id, kind: "test_pass"})

    if Keyword.has_key?(opts, :tip) do
      {:ok, _} =
        Tasks.create_validation(%{
          stage_id: stage.id,
          kind: "pr_merged",
          evaluation_payload: %{
            "repo" => @slug,
            "repo_url" => "https://github.com/#{@slug}",
            "branch" => StackDeployer.member_branch_for(task),
            "branch_tip_sha" => opts[:tip],
            "ci" => "required",
            "auto_merge" => false,
            "merge_method" => "squash"
          }
        })
    end

    stage =
      stage
      |> Ecto.Changeset.change(%{status: "running", started_at: DateTime.utc_now()})
      |> Repo.update!()

    {stage, test_pass}
  end

  defp strategy do
    %{
      "type" => "plugin",
      "config" => %{},
      "repos" => [
        %{
          "repo_url" => "https://github.com/#{@slug}",
          "slug" => @slug,
          "ci" => "required",
          "role" => "primary",
          "config" => %{}
        }
      ]
    }
  end

  defp deploy!(task, opts \\ []) do
    {stage, test_pass} = deploy_stage!(task, opts)
    result = PluginDeploy.enqueue(task, strategy(), stage)
    results = Publisher.run_once()
    {result, results, Repo.get!(Validation, test_pass.id), stage}
  end

  defp version_rows(name),
    do: Repo.all(from(v in Version, where: v.name == ^name, order_by: [asc: v.inserted_at]))

  # ── Publish ───────────────────────────────────────────────────────────────

  test "a publish packages the branch commit, publishes it and passes test_pass", %{
    repo: repo,
    project: project
  } do
    task = plugin_task!(project, %{"name" => "notes"})
    sha = commit_plugin!(repo, StackDeployer.member_branch_for(task), "notes", "0.1.0")

    {{:ok, %Publish{kind: "publish"}}, [result], test_pass, _stage} = deploy!(task, tip: sha)

    assert result.status == "published"
    assert test_pass.status == "passed"
    assert test_pass.evaluated_by == "platform.deploy.plugin"

    files = plugin_files(repo, sha, "notes")
    evidence = test_pass.evidence

    assert evidence["plugin"] == "notes"
    assert evidence["version"] == "0.1.0"
    assert evidence["digest"] == Peer.fingerprint_files(files)
    assert evidence["digest"] =~ ~r/\A[0-9a-f]{64}\z/
    assert evidence["byte_size"] == files |> Enum.map(&byte_size(elem(&1, 1))) |> Enum.sum()
    assert evidence["source_repo"] == @slug
    assert evidence["source_sha"] == sha
    assert evidence["kind"] == "publish"
    assert evidence["already_published?"] == false
    assert evidence["previous_current_version"] == nil
    # Published before the PR merged: the gate is still open.
    assert evidence["unmerged_pr_gates_at_publish"] == 1

    for {_rel, content} <- files, value <- Map.values(evidence), do: refute(value == content)

    assert [%Version{version: "0.1.0", source_sha: ^sha}] = version_rows("notes")
    assert Directory.current("notes").version == "0.1.0"
  end

  test "with no recorded tip the publisher pins the branch head", %{repo: repo, project: project} do
    task = plugin_task!(project, %{"name" => "notes"})
    sha = commit_plugin!(repo, StackDeployer.member_branch_for(task), "notes", "0.1.0")

    {{:ok, %Publish{source_sha: nil}}, [_], test_pass, _} = deploy!(task)

    assert test_pass.status == "passed"
    assert test_pass.evidence["source_sha"] == sha
  end

  test "a package failure fails test_pass with a named reason and publishes nothing", %{
    repo: repo,
    project: project
  } do
    task = plugin_task!(project, %{"name" => "broken"})

    sha =
      commit_plugin!(repo, StackDeployer.member_branch_for(task), "broken", "0.1.0",
        files: [
          {"lib/broken/helper.ex", "defmodule Broken.Helper do\n  def secret, do: :x\nend\n"}
        ]
      )

    {{:ok, _}, [result], test_pass, _} = deploy!(task, tip: sha)

    assert result.status == "failed"
    assert test_pass.status == "failed"
    assert test_pass.evidence["reason"] == "outside_namespace"
    assert test_pass.evidence["message"] =~ "Broken.Helper"
    refute test_pass.evidence["message"] =~ "def secret"
    refute Map.has_key?(test_pass.evidence, "files")
    assert version_rows("broken") == []
    assert Directory.current("broken") == nil
  end

  test "the same version with the same digest is an idempotent pass", %{
    repo: repo,
    project: project
  } do
    first = plugin_task!(project, %{"name" => "notes"})
    sha = commit_plugin!(repo, StackDeployer.member_branch_for(first), "notes", "0.1.0")
    {_, [_], passed, _} = deploy!(first, tip: sha)
    assert passed.status == "passed"

    second = plugin_task!(project, %{"name" => "notes"})
    git!(repo, ["branch", "-f", StackDeployer.member_branch_for(second), sha])
    {_, [_], again, _} = deploy!(second, tip: sha)

    assert again.status == "passed"
    assert again.evidence["already_published?"] == true
    assert again.evidence["digest"] == passed.evidence["digest"]
    assert again.evidence["previous_current_version"] == "0.1.0"
    assert length(version_rows("notes")) == 1
  end

  test "changed code under the same version fails version_exists and leaves the old row unchanged",
       %{repo: repo, project: project} do
    first = plugin_task!(project, %{"name" => "notes"})
    sha1 = commit_plugin!(repo, StackDeployer.member_branch_for(first), "notes", "0.1.0")
    {_, [_], passed, _} = deploy!(first, tip: sha1)
    [original] = version_rows("notes")

    second = plugin_task!(project, %{"name" => "notes"})

    sha2 =
      commit_plugin!(repo, StackDeployer.member_branch_for(second), "notes", "0.1.0",
        extra: "  def changed, do: true"
      )

    {_, [result], refused, _} = deploy!(second, tip: sha2)

    assert result.status == "failed"
    assert refused.status == "failed"
    assert refused.evidence["reason"] == "version_exists"

    assert [stored] = version_rows("notes")
    assert stored.id == original.id
    assert stored.digest == original.digest
    assert stored.digest == passed.evidence["digest"]
    assert stored.files == original.files
    assert stored.source_sha == sha1
    assert Directory.current("notes").version == "0.1.0"
  end

  test "a branch that moved after its tip was recorded fails branch_moved", %{
    repo: repo,
    project: project
  } do
    task = plugin_task!(project, %{"name" => "notes"})
    branch = StackDeployer.member_branch_for(task)
    recorded = commit_plugin!(repo, branch, "notes", "0.1.0")
    _moved = commit_plugin!(repo, branch, "notes", "0.1.1")

    {_, [_], test_pass, _} = deploy!(task, tip: recorded)

    assert test_pass.status == "failed"
    assert test_pass.evidence["reason"] == "branch_moved"
    assert version_rows("notes") == []
  end

  # ── Rollback ──────────────────────────────────────────────────────────────

  test "a republish moves the pointer back without minting a row", %{repo: repo, project: project} do
    t1 = plugin_task!(project, %{"name" => "notes"})
    sha1 = commit_plugin!(repo, StackDeployer.member_branch_for(t1), "notes", "0.1.0")
    {_, [_], v1, _} = deploy!(t1, tip: sha1)

    t2 = plugin_task!(project, %{"name" => "notes"})

    sha2 =
      commit_plugin!(repo, StackDeployer.member_branch_for(t2), "notes", "0.2.0",
        extra: "  def more, do: true"
      )

    {_, [_], v2, _} = deploy!(t2, tip: sha2)
    assert v2.evidence["previous_current_version"] == "0.1.0"
    assert Directory.current("notes").version == "0.2.0"

    rollback = plugin_task!(project, %{"name" => "notes", "republish_version" => "0.1.0"})
    {{:ok, %Publish{kind: "republish"}}, [_], back, _} = deploy!(rollback)

    assert back.status == "passed"
    assert back.evidence["kind"] == "republish"
    assert back.evidence["version"] == "0.1.0"
    assert back.evidence["digest"] == v1.evidence["digest"]
    assert back.evidence["previous_current_version"] == "0.2.0"
    assert Directory.current("notes").version == "0.1.0"
    assert length(version_rows("notes")) == 2
  end

  test "a republish of an unknown version fails unknown_version and moves nothing", %{
    repo: repo,
    project: project
  } do
    t1 = plugin_task!(project, %{"name" => "notes"})
    sha1 = commit_plugin!(repo, StackDeployer.member_branch_for(t1), "notes", "0.1.0")
    {_, [_], _, _} = deploy!(t1, tip: sha1)

    rollback = plugin_task!(project, %{"name" => "notes", "republish_version" => "9.9.9"})
    {_, [_], refused, _} = deploy!(rollback)

    assert refused.status == "failed"
    assert refused.evidence["reason"] == "unknown_version"
    assert Directory.current("notes").version == "0.1.0"
  end

  # ── Enqueue ───────────────────────────────────────────────────────────────

  test "with the publisher off, enqueue fails publisher_disabled and writes no row", %{
    project: project
  } do
    Application.put_env(:platform, :plugin_publisher_enabled, false)
    task = plugin_task!(project, %{"name" => "notes"})
    {stage, test_pass} = deploy_stage!(task)

    assert {:error, :publisher_disabled} = PluginDeploy.enqueue(task, strategy(), stage)

    assert %Validation{status: "failed", evidence: evidence} = Repo.get!(Validation, test_pass.id)
    assert evidence["reason"] == "publisher_disabled"
    assert evidence["message"] =~ "PLUGIN_PUBLISHER_ENABLED=true"
    refute evidence["message"] =~ "\n"
    assert Repo.all(from(p in Publish, where: p.task_id == ^task.id)) == []
  end

  test "with the publisher on, enqueue queues the request", %{project: project} do
    task = plugin_task!(project, %{"name" => "notes"})
    {stage, test_pass} = deploy_stage!(task)

    assert {:ok, %Publish{status: "queued"}} = PluginDeploy.enqueue(task, strategy(), stage)
    assert Repo.get!(Validation, test_pass.id).status == "pending"

    assert [%Publish{status: "queued"}] =
             Repo.all(from(p in Publish, where: p.task_id == ^task.id))
  end

  test "a bad config fails test_pass at enqueue and queues nothing", %{project: project} do
    {:ok, task} =
      Tasks.create_task(%{project_id: project.id, title: "No plugin config"})

    {stage, test_pass} = deploy_stage!(task)

    assert {:error, :invalid_deploy_target_config} =
             PluginDeploy.enqueue(task, strategy(), stage)

    assert %Validation{status: "failed", evidence: %{"reason" => "invalid_deploy_target_config"}} =
             Repo.get!(Validation, test_pass.id)

    assert Repo.all(from(p in Publish, where: p.task_id == ^task.id)) == []
  end

  test "a publish with no source repository fails no_source_repo", %{project: project} do
    task = plugin_task!(project, %{"name" => "notes"})
    {stage, test_pass} = deploy_stage!(task)

    assert {:error, :no_source_repo} =
             PluginDeploy.enqueue(task, %{"type" => "plugin"}, stage)

    assert Repo.get!(Validation, test_pass.id).evidence["reason"] == "no_source_repo"
  end

  test "Deploy.dispatch/3 routes the plugin strategy to a queued request", %{project: project} do
    task = plugin_task!(project, %{"name" => "notes", "path" => "custom/notes"})
    {stage, test_pass} = deploy_stage!(task)

    assert :ok = Deploy.dispatch(task, strategy(), stage)

    assert [%Publish{} = p] = Repo.all(from(p in Publish, where: p.task_id == ^task.id))
    assert p.status == "queued"
    assert p.kind == "publish"
    assert p.source_repo == @slug
    assert p.source_path == "custom/notes"
    assert p.validation_id == test_pass.id
    assert p.branch == StackDeployer.member_branch_for(task)
  end

  test "a result never overwrites a validation that is no longer pending", %{
    repo: repo,
    project: project
  } do
    task = plugin_task!(project, %{"name" => "notes"})
    sha = commit_plugin!(repo, StackDeployer.member_branch_for(task), "notes", "0.1.0")
    {stage, test_pass} = deploy_stage!(task, tip: sha)
    {:ok, _} = PluginDeploy.enqueue(task, strategy(), stage)

    # Someone else ruled on the gate before the publisher ran.
    {1, _} =
      from(v in Validation, where: v.id == ^test_pass.id)
      |> Repo.update_all(set: [status: "failed", evidence: %{"reason" => "ruled_elsewhere"}])

    assert [%{status: "published"}] = Publisher.run_once()

    assert %Validation{status: "failed", evidence: %{"reason" => "ruled_elsewhere"}} =
             Repo.get!(Validation, test_pass.id)
  end

  # ── A claimer that died ───────────────────────────────────────────────────

  defp age_request!(task, status, seconds_ago) do
    at = DateTime.add(DateTime.utc_now(), -seconds_ago, :second)

    {1, _} =
      from(p in Publish, where: p.task_id == ^task.id)
      |> Repo.update_all(set: [status: status, updated_at: at])
  end

  test "a request left running past the stale bound is reclaimed and then published", %{
    repo: repo,
    project: project
  } do
    task = plugin_task!(project, %{"name" => "notes"})
    sha = commit_plugin!(repo, StackDeployer.member_branch_for(task), "notes", "0.1.0")
    {stage, test_pass} = deploy_stage!(task, tip: sha)
    {:ok, publish} = PluginDeploy.enqueue(task, strategy(), stage)

    # Its claimer died mid-publish eleven minutes ago (bound: ten).
    age_request!(task, "running", 11 * 60)

    assert [%{publish_id: id, status: "published"}] = Publisher.run_once()
    assert id == publish.id
    assert Repo.get!(Publish, publish.id).status == "published"
    assert Repo.get!(Validation, test_pass.id).status == "passed"
    assert Directory.current("notes").version == "0.1.0"
  end

  test "a request running inside the stale bound is left alone", %{
    repo: repo,
    project: project
  } do
    task = plugin_task!(project, %{"name" => "notes"})
    sha = commit_plugin!(repo, StackDeployer.member_branch_for(task), "notes", "0.1.0")
    {stage, test_pass} = deploy_stage!(task, tip: sha)
    {:ok, publish} = PluginDeploy.enqueue(task, strategy(), stage)

    # A live claimer took it two minutes ago.
    age_request!(task, "running", 2 * 60)
    before = Repo.get!(Publish, publish.id)

    assert Publisher.run_once() == []
    assert Publisher.reclaim_stale() == []

    after_tick = Repo.get!(Publish, publish.id)
    assert after_tick.status == "running"
    assert after_tick.updated_at == before.updated_at
    assert Repo.get!(Validation, test_pass.id).status == "pending"
    assert Directory.current("notes") == nil
  end
end
