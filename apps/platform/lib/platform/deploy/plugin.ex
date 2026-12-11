defmodule Platform.Deploy.Plugin do
  @moduledoc """
  Deploy handler for the `plugin` strategy (task 01a26674 stage 4): publish
  the task's plugin into the plugin directory (`Platform.Plugins.Directory`),
  or, for a rollback, move the directory's current pointer back to an
  already-published version.

  ## Runs inside the plan engine's transaction

  `Platform.Deploy.dispatch/3` is called from `PlanEngine.inject_deploy_stage/4`
  inside `PlanEngine.advance/2`'s transaction, and a source download must not
  run there. So `enqueue/3` only checks the config and records a `queued`
  `Platform.Plugins.Directory.Publish` row in the SAME transaction, the way
  `Platform.Deploy.Email` queues a delivery. `Platform.Plugins.Directory.Publisher`
  claims it after commit, does the work, and resolves the stage's
  `test_pass`. If the plan engine's transaction rolls back, there is no row
  and nothing is published.

  ## Config

  `task.deploy_target_config`:

      %{"strategy" => "plugin", "name" => "<plugin>",
        "path" => "plugins/<plugin>" | nil,       # folder in the repository
        "source_repo" => "owner/name" | nil,      # when no repository resolves
        "republish_version" => "<version>" | nil} # set: rollback

  The source repository is the primary repository of the resolved strategy
  (`Tasks.resolve_deploy_strategy_with_repos/1`), else `source_repo`. The
  folder is `path`, else `<strategy config path_prefix>/<name>`, else
  `plugins/<name>`. The commit is the `branch_tip_sha` recorded on that
  repository's `pr_merged` gate when there is one; otherwise the publisher
  reads the branch head when it runs.

  ## Fail closed

  The publisher being off on this install (`publisher_disabled`), a missing or
  malformed config, or a publish with no source repository fails `test_pass`
  at once with a named `"reason"` and queues nothing.
  """

  import Ecto.Query

  require Logger

  alias Platform.Plugins.Directory.{Publish, Publisher}
  alias Platform.Plugins.Files
  alias Platform.Repo
  alias Platform.Tasks.{PlanEngine, Stage, StackDeployer, Task, Validation}

  @evaluated_by "platform.deploy.plugin"

  @doc "The `evaluated_by` this strategy records on its `test_pass`."
  def evaluated_by, do: @evaluated_by

  @doc """
  Queue the publish (or republish) for `task` on `deploy_stage`.
  `{:ok, %Publish{}}`, or `{:error, reason}` after failing `test_pass`.
  """
  @spec enqueue(Task.t(), map(), Stage.t()) :: {:ok, Publish.t()} | {:error, atom()}
  def enqueue(%Task{} = task, strategy, %Stage{} = deploy_stage) when is_map(strategy) do
    with {:ok, test_pass} <- test_pass_validation(deploy_stage),
         :ok <- publisher_enabled(),
         {:ok, config} <- read_config(task),
         {:ok, attrs} <- request_attrs(task, strategy, deploy_stage, test_pass, config),
         {:ok, publish} <- Repo.insert(Publish.changeset(attrs)) do
      Publisher.nudge()
      {:ok, publish}
    else
      {:error, :no_test_pass} = err ->
        Logger.error(
          "[Deploy.Plugin] deploy stage #{deploy_stage.id} has no test_pass validation to resolve"
        )

        err

      {:error, %Ecto.Changeset{}} ->
        fail(deploy_stage, task, :invalid_publish_request)

      {:error, reason} when is_atom(reason) ->
        fail(deploy_stage, task, reason)
    end
  end

  # ── Steps ───────────────────────────────────────────────────────────────

  defp test_pass_validation(%Stage{id: stage_id}) do
    case Repo.one(
           from(v in Validation,
             where: v.stage_id == ^stage_id and v.kind == "test_pass",
             limit: 1
           )
         ) do
      %Validation{} = v -> {:ok, v}
      nil -> {:error, :no_test_pass}
    end
  end

  # Checked before anything is written: with the publisher off nothing would
  # ever claim a queued row, and the task would sit in `deploying` forever.
  # Failing `test_pass` here bounces it through the normal deploy-failure path.
  defp publisher_enabled do
    if Application.get_env(:platform, :plugin_publisher_enabled, false) == true,
      do: :ok,
      else: {:error, :publisher_disabled}
  end

  defp read_config(%Task{deploy_target_config: %{"strategy" => "plugin"} = cfg}) do
    optional = ~w(path source_repo republish_version)

    cond do
      Files.check_name(cfg["name"]) != :ok ->
        {:error, :invalid_deploy_target_config}

      Enum.any?(optional, &(Map.has_key?(cfg, &1) and not is_binary(cfg[&1]))) ->
        {:error, :invalid_deploy_target_config}

      true ->
        {:ok, cfg}
    end
  end

  defp read_config(%Task{}), do: {:error, :invalid_deploy_target_config}

  defp request_attrs(task, strategy, stage, test_pass, config) do
    name = config["name"]
    {repo, tip} = source_repo_and_tip(strategy, stage, config)
    republish = present(config["republish_version"])

    base = %{
      task_id: task.id,
      stage_id: stage.id,
      validation_id: test_pass.id,
      name: name,
      source_repo: repo,
      source_sha: tip,
      source_path: source_path(strategy, config, name),
      branch: StackDeployer.member_branch_for(task),
      status: "queued"
    }

    cond do
      republish -> {:ok, Map.merge(base, %{kind: "republish", republish_version: republish})}
      is_nil(repo) -> {:error, :no_source_repo}
      true -> {:ok, Map.put(base, :kind, "publish")}
    end
  end

  # The primary repository of the resolved set (its `role`, else the first
  # entry), else the config's `source_repo`. The tip is the one recorded on
  # that repository's `pr_merged` gate, so the published commit is the commit
  # the PR will merge.
  defp source_repo_and_tip(strategy, stage, config) do
    repos = strategy |> Map.get("repos") |> List.wrap()

    slug =
      case Enum.find(repos, &(&1["role"] == "primary")) || List.first(repos) do
        %{"slug" => slug} when is_binary(slug) -> slug
        _ -> present(config["source_repo"])
      end

    {slug, slug && recorded_tip(stage, slug)}
  end

  defp recorded_tip(%Stage{id: stage_id}, slug) do
    from(v in Validation,
      where: v.stage_id == ^stage_id and v.kind == "pr_merged",
      select: v.evaluation_payload
    )
    |> Repo.all()
    |> Enum.find_value(fn
      %{"repo" => ^slug, "branch_tip_sha" => sha} when is_binary(sha) -> sha
      _ -> nil
    end)
  end

  defp source_path(strategy, config, name) do
    prefix = strategy |> Map.get("config", %{}) |> Kernel.||(%{}) |> Map.get("path_prefix")

    cond do
      present(config["path"]) -> String.trim_trailing(config["path"], "/")
      present(prefix) -> Path.join(String.trim_trailing(prefix, "/"), name)
      true -> "plugins/" <> name
    end
  end

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_), do: nil

  defp fail(%Stage{} = stage, %Task{} = task, reason) do
    case test_pass_validation(stage) do
      {:ok, %Validation{id: vid, status: "pending"}} ->
        _ =
          PlanEngine.evaluate_validation(vid, %{
            status: "failed",
            evidence: %{
              "reason" => Atom.to_string(reason),
              "message" => message(reason),
              "source_task_id" => task.id
            },
            evaluated_by: @evaluated_by
          })

        :ok

      _ ->
        :ok
    end

    {:error, reason}
  end

  defp message(:invalid_deploy_target_config),
    do:
      "deploy_target_config must be %{\"strategy\" => \"plugin\", \"name\" => <plugin name>} with optional string path, source_repo and republish_version"

  defp message(:publisher_disabled),
    do:
      "The plugin publisher is off on this install; set PLUGIN_PUBLISHER_ENABLED=true to publish plugins."

  defp message(:no_source_repo),
    do:
      "no source repository: the task resolves no repository and the config names no source_repo"

  defp message(other), do: "plugin deploy refused: #{other}"
end
