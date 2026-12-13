defmodule Platform.Tasks.DeployStageBuilder do
  @moduledoc """
  Builds deploy stage definitions from a resolved deploy strategy.

  Converts a strategy map (e.g. `%{"type" => "pr_merge", "config" => %{...}}`)
  into a stage definition suitable for insertion by PlanEngine as the final
  stage of a plan.

  ## CI & Merge Validations

  For `pr_merge` strategy, the builder emits ONE `pr_merged` validation
  PER REPOSITORY in the strategy's resolved repo set (`strategy["repos"]`,
  written by `Platform.Tasks.resolve_deploy_strategy_with_repos/1`), each
  carrying that repository's identity in `evaluation_payload`:

      %{kind: "pr_merged",
        evaluation_payload: %{
          "repo" => "Startup-Suite/core",   # canonical slug, or nil
          "repo_url" => "https://github.com/Startup-Suite/core",
          "branch" => "task/019fba18-d074-7185-8e0e-032ee6d02fbe",
          "branch_tip_sha" => "9fcec268…" | nil,
          "ci" => "required" | "none" | "unenforced",
          "auto_merge" => boolean(),
          "merge_method" => "squash" | "merge" | "rebase"
        }}

  ## `"branch"` — recorded, not derived

  The gate records the branch this task pushes, supplied by the caller
  (`PlanEngine`, from `StackDeployer.member_branch_for/1`) as the REQUIRED
  third argument to `build_stage/4`. Every scoped gate on one stage carries
  the SAME value — one branch, N repositories.

  It is recorded rather than re-derived downstream because the derivation is
  not an identifier. `HeartbeatScheduler.member_slug/1` answers the first
  hyphen-segment of the task uuid for a non-stack task, and a UUIDv7's first
  eight hex characters are the high 32 bits of its 48-bit millisecond
  timestamp — a ~65-second bucket. Measured 2026-07-31: tasks
  `019fb90f-36e3-…` and `019fb90f-6226-…` BOTH derive `task/019fb90f`, and
  `task/019fb90f` carries merged PR #648. A consumer that derives can
  therefore close one task's deploy gate on another task's merge, and neither
  GitHub nor `gh pr list --head` can see the collision because the ambiguity
  is Burrow-side. `StackDeployer` already paid for this once
  (`stack_deployer.ex:1163-1193`: `fatal: couldn't find remote ref
  task/019f9b27`, four ADR-0046 members collapsing to `task/019f9b28`).

  The third argument is REQUIRED and positional, not an optional keyword: an
  optional one lets a future call site silently mint a gate with no recorded
  branch, and that failure is invisible until a deploy hangs. A required one
  makes the omission a compile error.

  The unscoped fallback gate (no declared repo set) deliberately keeps its
  ABSENT payload — see the comment on that clause.

  `pr_merged` therefore stops meaning "a PR merged somewhere" and starts
  meaning "the PR for THIS repository merged". Each gate is auto-evaluated
  by the GitHub `pull_request.closed` webhook; on a `ci: "required"` repo
  CI is implied because branch protection (and auto-merge wait-for-CI)
  prevent a merge before checks pass, and whether a human or the
  AutoMerger performs the merge, the gate is satisfied the same way.

  N gates need no engine change to mean all-must-merge:
  `PlanEngine.stage_verdict/1` already requires
  `Enum.all?(validations, &(&1.status == "passed"))`. They also make the
  PARTIAL state a row you can look at — one `passed`, one `pending` —
  rather than a counter inside a single gate that is neither passed nor
  failed.

  When `"repos"` is ABSENT the builder emits exactly one unscoped
  `%{kind: "pr_merged"}` with no payload, which is the pre-multi-repo
  behavior every existing caller and every existing plan relies on.

  For `docker_deploy` strategy:
  - `ci_passed` — auto-evaluated by webhook
  - `test_pass` — deploy health check (agent evaluates)

  For `fly` strategy:
  - Same as `docker_deploy`

  For `plugin` strategy (task 01a26674) — PUBLISH FIRST, THEN MERGE:
  - `test_pass` — the publish into the plugin directory
    (`Platform.Plugins.Directory`), resolved by the platform, never by the
    agent. A failed package or publish fails the stage and bounces the task
    before anything reaches the plugin repository's main branch.
  - one repo-scoped `pr_merged` per repository in the resolved repo set,
    built by the SAME `repo_gate/2` + `repo_validation/3` helpers as
    `pr_merge`, so branch / `branch_tip_sha` attribution and
    `DeployMergeReconciler` work unchanged. The published version is pinned
    to that recorded tip.
  - with NO resolved repository, `test_pass` alone: there is no PR to merge.
    Never an empty validation list.

  ## Note on `e2e_behavior`

  `e2e_behavior` validations are *task-level* (not produced by deploy strategies).
  They are authored by the planning agent and routed to a synthetic task-level
  review stage by `PlanEngine` during plan ingestion — this builder only emits
  deterministic deploy-time validations (`pr_merged`, `ci_passed`, `test_pass`,
  `manual_approval`). Do NOT add `e2e_behavior` to any deploy-stage definition.

  ## Scope boundary vs. `Platform.Orchestration.PromptTemplates`

  This module fixes the ci-aware `pr_merge` `description` persisted on the
  Stage row (task 01a0e5f6-4619). It does not touch the separate, per-turn
  `dispatch.deploying` prompt built by `PromptTemplates`/`HeartbeatScheduler`
  — that template's static "Merge mechanics on Startup-Suite/core" block was
  evaluated and left out of scope by the same task; see the comment above
  that block in `prompt_templates.ex` for the reasoning.
  """

  alias Platform.Tasks.RepoRef

  @valid_strategy_types ~w(none pr_merge docker_deploy fly skill_driven manual project_files email plugin no_op_wait_for_rollup)
  @valid_merge_methods ~w(squash merge rebase)

  # A `pr_merge` repo entry's `"ci"` is a FOUR-STATE fact once you read it
  # together with `config["require_ci_pass"]`:
  #
  #   * `ci: "required"` + `require_ci_pass: true`  — there is CI and we gate on it.
  #   * `ci: "required"` + `require_ci_pass: false` — there IS CI and we choose not to gate.
  #   * `ci: "unenforced"`                           — CI runs (workflows exist and execute,
  #     e.g. Globex-Corporation/atlas: `branches/main` reports `protected: false` and
  #     `required_status_checks.contexts: []`), but nothing about it is required or
  #     blocking, so there is nothing for auto-merge or a CI gate to wait on.
  #   * `ci: "none"`                                — there is NO CI at all to gate on.
  #
  # None of these may collapse into another, for the same reason
  # `Task.planning_step_outcomes` keeps `not_applicable` and `failed` apart:
  # a gate that never ran must not become indistinguishable from a gate
  # that ran and passed. On a repo with zero required checks, GitHub
  # reports `mergeStateStatus: CLEAN` — which means "nothing blocks the
  # merge", NOT "checks passed". `auto_merge` there is a fiction, and
  # `validate_strategy/1` refuses to store it, whether CI runs unenforced
  # or does not exist at all.
  @valid_repo_ci_states ~w(required none unenforced)

  # Every stage this module mints is named `"Deploy: <something>"`. That prefix
  # is the ONLY reliable marker that a stage is a system-injected deploy stage:
  # planners are explicitly forbidden from authoring deploy stages
  # (`dispatch.planning` — "the system auto-injects it"), so nothing else
  # produces a name in this shape. `PlanEngine.maybe_inject_deploy_or_complete/2`
  # already keys off it; `Platform.Orchestration.DispatchPhase` needs the same
  # fact and must not re-spell it.
  @deploy_stage_name_prefix "Deploy: "

  # ── Public API ─────────────────────────────────────────────────────────

  @doc """
  The name prefix every stage built by `build_stage/4` carries.
  """
  @spec deploy_stage_name_prefix() :: String.t()
  def deploy_stage_name_prefix, do: @deploy_stage_name_prefix

  @doc """
  Whether `name` is a stage name minted by `build_stage/4`.

  Deliberately an EXACT, case-sensitive prefix match — not a substring search.
  `TaskRouter.infer_stage_type/1` does the substring thing on the same field
  and misclassifies any human-authored stage whose name merely mentions
  deploying (e.g. "Rework the deploy strategy resolver"). Do not soften this.
  """
  @spec deploy_stage_name?(String.t() | nil) :: boolean()
  def deploy_stage_name?(name) when is_binary(name),
    do: String.starts_with?(name, @deploy_stage_name_prefix)

  def deploy_stage_name?(_), do: false

  @doc """
  Build a deploy stage definition from a resolved strategy map.

  `branch` is the branch this task pushes — `StackDeployer.member_branch_for/1`
  at both `PlanEngine` call sites. It is recorded onto every repo-scoped
  `pr_merged` gate's `evaluation_payload` so consumers READ it instead of
  re-deriving a name that is a UUIDv7 time bucket rather than an identifier;
  see the moduledoc. Required, so a call site cannot omit it silently.

  `branch_tip_shas` is `%{canonical_slug => sha}` — the tip each repository's
  copy of `branch` stood at when this stage was minted, resolved by the
  caller (`PlanEngine`, via `BranchProvisioner.branch_tip_shas/3`) so the
  builder still touches no `Repo` and makes no network call.

  It DEFAULTS to `%{}`, unlike `branch`, and the asymmetry is deliberate.
  Omitting `branch` makes a consumer DERIVE one, and a derived branch name
  attributes a merge to the wrong branch — strictly worse than no
  attribution. Omitting a tip attributes nothing: the gate falls back to the
  merge-ordering check alone, which is exactly what every gate minted before
  this key existed does. The safe direction is a default; the unsafe one is
  not.

  Returns a map with `:name`, `:description`, `:position`, and `:validations`,
  or `:skip` if the strategy type is `"none"` or `"no_op_wait_for_rollup"`
  (bug #5 — stack members ship via the stack-level rollup PR, not a
  per-member deploy stage).

  ## Examples

      iex> DeployStageBuilder.build_stage(%{"type" => "pr_merge", "config" => %{"require_ci_pass" => true}}, 3, "task/019fba18-d074-7185-8e0e-032ee6d02fbe")
      %{name: "Deploy: PR merge", description: "...", position: 3, validations: [...]}

      iex> DeployStageBuilder.build_stage(%{"type" => "none"}, 3, "task/019fba18-d074-7185-8e0e-032ee6d02fbe")
      :skip

      iex> DeployStageBuilder.build_stage(%{"type" => "no_op_wait_for_rollup"}, 3, "task/019fba18-d074-7185-8e0e-032ee6d02fbe")
      :skip
  """
  @spec build_stage(map(), pos_integer(), String.t(), %{String.t() => String.t()}) ::
          map() | :skip
  def build_stage(strategy, position, branch, branch_tip_shas \\ %{})

  def build_stage(%{"type" => "none"}, _position, _branch, _tips), do: :skip

  # Bug #5 (task 019f708f): stack members with a live rollup branch
  # get `no_op_wait_for_rollup` from `Tasks.resolve_deploy_strategy/1`.
  # Emit NO deploy stage at all — the stack sweep opens ONE rollup PR
  # via `StackDeployer.maybe_open_stack_pr/1`, so a per-member stage
  # would either open a shattering PR (if we materialized `pr_merge`)
  # or dispatch a deploy subagent that has nothing to do (if we
  # materialized a stage_complete-only stage). Skipping is safer.
  def build_stage(%{"type" => "no_op_wait_for_rollup"}, _position, _branch, _tips), do: :skip

  def build_stage(%{"type" => "pr_merge"} = strategy, position, branch, tips) do
    config = Map.get(strategy, "config", %{})

    case Map.get(strategy, "repos") do
      repos when is_list(repos) and repos != [] ->
        entries = Enum.map(repos, &repo_gate(&1, config))

        %{
          name: "Deploy: PR merge",
          description: pr_merge_description(config, entries),
          position: position,
          validations: Enum.map(entries, &repo_validation(&1, branch, tips))
        }

      # No declared repo set. `Tasks.resolve_deploy_strategy_with_repos/1`
      # leaves `"repos"` ABSENT (never `[]`) when the set resolves empty,
      # exactly so "nothing was declared" keeps meaning what it means
      # today: ONE unscoped gate, auto-evaluated by the GitHub
      # pull_request.closed webhook, CI implied via branch protection /
      # auto-merge wait-for-CI.
      #
      # `[]` lands here too, deliberately. Read literally it would mean
      # "one gate per repo, of which there are none" — a deploy stage with
      # ZERO validations, and `PlanEngine.stage_verdict/1` answers
      # `:all_passed` for `[]`. That stage would advance the instant it was
      # injected, reporting a deploy nobody performed. The resolver already
      # refuses to write `[]`; this refuses to build a stage from one.
      #
      # `branch` is deliberately NOT recorded here. This gate keeps its
      # ABSENT payload: `DeployMergeReconciler.gate_repo/1`'s nil-payload
      # clause skips exactly these rows, and
      # `GithubWebhookController.select_unscoped_validation/3` owns the rules
      # for when one may pass. Giving it a payload would move it out of that
      # clause — a routing change dressed up as a field addition.
      _ ->
        %{
          name: "Deploy: PR merge",
          description: pr_merge_description(config),
          position: position,
          validations: [%{kind: "pr_merged"}]
        }
    end
  end

  def build_stage(%{"type" => "docker_deploy"} = strategy, position, _branch, _tips) do
    config = Map.get(strategy, "config", %{})

    %{
      name: "Deploy: Docker deploy",
      description: docker_deploy_description(config),
      position: position,
      validations: [%{kind: "ci_passed"}, %{kind: "test_pass"}]
    }
  end

  def build_stage(%{"type" => "fly"} = strategy, position, _branch, _tips) do
    config = Map.get(strategy, "config", %{})

    %{
      name: "Deploy: Fly deploy",
      description: fly_description(config),
      position: position,
      validations: [%{kind: "ci_passed"}, %{kind: "test_pass"}]
    }
  end

  def build_stage(%{"type" => "skill_driven"} = strategy, position, _branch, _tips) do
    config = Map.get(strategy, "config", %{})
    skill_id = Map.get(strategy, "skill_id")

    %{
      name: "Deploy: Skill execution",
      description: skill_driven_description(config, skill_id),
      position: position,
      validations: [%{kind: "manual_approval"}]
    }
  end

  def build_stage(%{"type" => "manual"} = _strategy, position, _branch, _tips) do
    %{
      name: "Deploy: Manual",
      description:
        "Manual deployment required. A human or agent should perform the deploy " <>
          "and confirm completion via manual approval.",
      position: position,
      validations: [%{kind: "manual_approval"}]
    }
  end

  def build_stage(%{"type" => "project_files"} = strategy, position, _branch, _tips) do
    config = Map.get(strategy, "config", %{})

    # `test_pass` is the canonical success/failure signal for auto-invoked
    # deploy handlers (mirrors `docker_deploy`). Stage 4 wires the actual
    # `Platform.Deploy.ProjectFiles` handler; this stage only registers the
    # strategy so the plan engine can build the stage definition.
    %{
      name: "Deploy: Project files",
      description: project_files_description(config),
      position: position,
      validations: [%{kind: "test_pass"}]
    }
  end

  # The `email` strategy (task 01a0cf21 stage 6). The platform queues the send
  # inside the plan engine's transaction and `Platform.Mail.Outbox` resolves
  # the `test_pass` after SMTP answers. The config (account, sender key,
  # recipients) lives on `task.deploy_target_config`; a strategy-level
  # `"config"` map is read only for the stage description.
  def build_stage(%{"type" => "email"} = strategy, position, _branch, _tips) do
    config = Map.get(strategy, "config", %{})

    %{
      name: "Deploy: Email",
      description: email_description(config),
      position: position,
      validations: [%{kind: "test_pass"}]
    }
  end

  # The `plugin` strategy (task 01a26674 stage 3). `test_pass` first: the
  # platform packages the branch tip and publishes it into the plugin
  # directory, and resolves this gate itself. The repo-scoped `pr_merged`
  # gates come from the same helpers `pr_merge` uses. `[]` repos falls into
  # the lone-`test_pass` arm, so the validation list is never empty.
  def build_stage(%{"type" => "plugin"} = strategy, position, branch, tips) do
    config = Map.get(strategy, "config", %{})

    gates =
      case Map.get(strategy, "repos") do
        repos when is_list(repos) and repos != [] ->
          repos
          |> Enum.map(&repo_gate(&1, config))
          |> Enum.map(&repo_validation(&1, branch, tips))

        _ ->
          []
      end

    %{
      name: "Deploy: Plugin publish",
      description: plugin_description(config, length(gates)),
      position: position,
      validations: [%{kind: "test_pass"} | gates]
    }
  end

  # ── Strategy Validation ────────────────────────────────────────────────

  @doc """
  Validate a deploy strategy map shape.

  Returns `:ok` if the strategy is valid, or `{:error, reason}` if not.
  Used by `Project.changeset/2` to validate `deploy_config["default_strategy"]`.

  ## Valid shapes

      %{"type" => "pr_merge", "config" => %{"auto_merge" => bool, "merge_method" => "squash"|"merge"|"rebase", ...}}
      %{"type" => "docker_deploy", "config" => %{"host" => str, "image" => str, ...}}
      %{"type" => "fly", "config" => %{"app" => str, ...}}
      %{"type" => "skill_driven", "skill_id" => str, "config" => %{...}}
      %{"type" => "plugin", "config" => %{"path_prefix" => str}, "repos" => [...]}  # repos as for pr_merge
      %{"type" => "manual"}
      %{"type" => "none"}
      %{"type" => "no_op_wait_for_rollup"}  # stack member — deploy goes via stack-level PR

  ## Multi-repo `pr_merge`

  A `pr_merge` strategy MAY declare the repository set the task actually
  lands in, which is otherwise unknowable — a task carries a `project_id`
  and the project carries exactly one `repo_url`:

      %{"type" => "pr_merge",
        "config" => %{"auto_merge" => false},
        "repos" => [
          %{"repo_url" => "https://github.com/Startup-Suite/core", "ci" => "required"},
          %{"repo_url" => "Startup-Suite/claude-code-suite-channel", "ci" => "none"},
          %{"repo_url" => "Globex-Corporation/atlas", "ci" => "unenforced"}
        ]}

  Each entry's own `"config"` overrides the strategy-level `"config"`.
  Validation refuses the config that is a FICTION rather than refusing
  the task: `auto_merge: true` (or `require_ci_pass: true`) on an entry
  with `ci: "none"` OR `ci: "unenforced"` is rejected here, naming the
  repository, because on a repo with zero required checks there is nothing
  for auto-merge to wait for — whether that's because no CI runs at all
  (`"none"`) or because CI runs but nothing about it is required or
  blocking (`"unenforced"`, e.g. `Globex-Corporation/atlas`: workflows
  genuinely run and pass, but `branches/main` reports `protected: false`
  and `required_status_checks.contexts: []`).
  """
  @spec validate_strategy(map()) :: :ok | {:error, String.t()}
  def validate_strategy(%{"type" => "pr_merge"} = strategy) do
    validate_repos(strategy)
  end

  # Pure shape check, no Repo: the account and sender are resolved (and
  # refused) at deploy time by `Platform.Deploy.Email`, against the task's
  # org, never here.
  def validate_strategy(%{"type" => "email"} = strategy) do
    case Map.get(strategy, "config") do
      nil ->
        :ok

      config when is_map(config) ->
        cond do
          not optional_string?(config["account_id"]) ->
            {:error, "email config account_id must be a string"}

          not optional_string?(config["sender_key"]) ->
            {:error, "email config sender_key must be a string"}

          true ->
            :ok
        end

      _ ->
        {:error, "email config must be a map"}
    end
  end

  # Repos as for `pr_merge`; the only plugin-specific key is the optional
  # `config.path_prefix` (where plugin folders sit in the repository).
  def validate_strategy(%{"type" => "plugin"} = strategy) do
    with :ok <- validate_repos(strategy) do
      case Map.get(strategy, "config") do
        nil ->
          :ok

        config when is_map(config) ->
          if optional_string?(config["path_prefix"]),
            do: :ok,
            else: {:error, "plugin config path_prefix must be a string"}

        _ ->
          {:error, "plugin config must be a map"}
      end
    end
  end

  def validate_strategy(%{"type" => type}) when type in @valid_strategy_types do
    :ok
  end

  def validate_strategy(%{"type" => type}) do
    {:error,
     "unknown strategy type: #{type}. Valid types: #{Enum.join(@valid_strategy_types, ", ")}"}
  end

  def validate_strategy(_), do: {:error, "strategy must have a \"type\" key"}

  @doc """
  Validate the merge method value.
  """
  @spec valid_merge_method?(String.t()) :: boolean()
  def valid_merge_method?(method), do: method in @valid_merge_methods

  @doc "List valid strategy types."
  @spec valid_strategy_types() :: [String.t()]
  def valid_strategy_types, do: @valid_strategy_types

  @doc "List valid per-repo `\"ci\"` states."
  @spec valid_repo_ci_states() :: [String.t()]
  def valid_repo_ci_states, do: @valid_repo_ci_states

  # ── `pr_merge` repo-set validation ─────────────────────────────────────

  defp validate_repos(strategy) do
    case Map.get(strategy, "repos") do
      # No declared repo set — single-repo task, resolved from
      # `project.repo_url`. Unchanged from before multi-repo existed.
      nil ->
        :ok

      [] ->
        {:error,
         "repos, when present, must be a non-empty list of repository maps " <>
           "(omit the key entirely for a single-repo task)"}

      repos when is_list(repos) ->
        strategy_config = Map.get(strategy, "config", %{})

        repos
        |> Enum.with_index()
        |> Enum.reduce_while(:ok, fn {entry, index}, :ok ->
          case validate_repo_entry(entry, index, strategy_config) do
            :ok -> {:cont, :ok}
            {:error, _} = error -> {:halt, error}
          end
        end)

      _other ->
        {:error, "repos must be a list of repository maps"}
    end
  end

  defp validate_repo_entry(entry, index, strategy_config) when is_map(entry) do
    with {:ok, slug} <- validate_repo_url(entry, index),
         {:ok, ci} <- validate_repo_ci(entry, slug) do
      validate_repo_ci_expressibility(entry, slug, ci, strategy_config)
    end
  end

  defp validate_repo_entry(_entry, index, _strategy_config) do
    {:error, "repos[#{index}] must be a map with a \"repo_url\" key"}
  end

  defp validate_repo_url(entry, index) do
    repo_url = Map.get(entry, "repo_url")

    case RepoRef.normalize(repo_url) do
      {:ok, slug} ->
        {:ok, slug}

      :error ->
        {:error,
         "repos[#{index}].repo_url is not a recognizable GitHub repository: " <>
           inspect(repo_url)}
    end
  end

  defp validate_repo_ci(entry, slug) do
    case Map.get(entry, "ci", "required") do
      ci when ci in @valid_repo_ci_states ->
        {:ok, ci}

      other ->
        {:error,
         "repos entry for #{slug} has invalid ci #{inspect(other)} " <>
           "(allowed: #{Enum.join(@valid_repo_ci_states, ", ")})"}
    end
  end

  # The honest refusal. `ci: "none"` means the repository has no required
  # checks at all, so a CLEAN merge state reports "nothing blocks the
  # merge", not "checks passed". Storing `auto_merge: true` against that
  # would record a CI gate that cannot exist — the same
  # partial-recorded-as-complete conflation this system keeps paying for.
  defp validate_repo_ci_expressibility(_entry, _slug, "required", _strategy_config), do: :ok

  defp validate_repo_ci_expressibility(entry, slug, "none", strategy_config) do
    reject_unexpressible_ci(entry, slug, "none", strategy_config)
  end

  # `ci: "unenforced"` means CI genuinely runs on the repository (workflows
  # exist and execute) but nothing about it is required or blocking — the
  # same reason `auto_merge` and `require_ci_pass` are unexpressible as for
  # `ci: "none"`: there is nothing REQUIRED for auto-merge to wait on or for
  # a CI gate to gate against, even though checks may run and pass.
  defp validate_repo_ci_expressibility(entry, slug, "unenforced", strategy_config) do
    reject_unexpressible_ci(entry, slug, "unenforced", strategy_config)
  end

  defp reject_unexpressible_ci(entry, slug, ci_state, strategy_config) do
    config = Map.merge(strategy_config, Map.get(entry, "config", %{}))

    cond do
      Map.get(config, "auto_merge") == true ->
        {:error, unexpressible_ci_error("auto_merge", slug, ci_state)}

      Map.get(config, "require_ci_pass") == true ->
        {:error, unexpressible_ci_error("require_ci_pass", slug, ci_state)}

      true ->
        :ok
    end
  end

  defp unexpressible_ci_error(key, slug, ci_state) do
    "#{key} is not expressible for #{slug}: #{ci_unexpressible_reason(ci_state)} " <>
      "Set #{key}: false for this repo and merge it by hand."
  end

  # The reason genuinely differs between the two states — "none" means no CI
  # exists to run, "unenforced" means CI runs but nothing about it is
  # required — so it cannot be a single literal sentence. What's shared (the
  # `#{key} is not expressible for #{slug}` framing and the `Set #{key}:
  # false` remedy) lives once in `unexpressible_ci_error/3` above; only the
  # true-for-that-state clause is parameterized here.
  defp ci_unexpressible_reason("none") do
    "ci is \"none\" (no required checks), so a CLEAN mergeStateStatus means zero checks " <>
      "ran, not checks passed."
  end

  defp ci_unexpressible_reason("unenforced") do
    "ci is \"unenforced\" (CI runs but nothing about it is required or blocking), so a " <>
      "CLEAN mergeStateStatus means nothing was required to pass, not that checks passed."
  end

  # ── Private helpers ────────────────────────────────────────────────────

  # ── One `pr_merged` gate per resolved repository ────────────────────────
  #
  # `PlanEngine.stage_verdict/1` already requires EVERY validation on a
  # stage to be `passed` before `advance_stage/1` moves the stage on, so N
  # gates gives all-must-merge semantics with no engine change. The reason
  # to prefer N rows over one row carrying a counter is not economy: N rows
  # make the PARTIAL state a thing you can LOOK at — one `passed`, one
  # `pending` — where a counter renders as a single gate that is neither
  # passed nor failed, which is the very conflation this task exists to
  # remove.
  #
  # Accepts BOTH shapes an entry arrives in: the normalized map
  # `Tasks.resolve_deploy_strategy_with_repos/1` writes back (carrying
  # `"slug"`, `"role"`, and an already-merged `"config"`) and the raw
  # declared map a human writes into `task.deploy_strategy` (carrying
  # `"repo_url"` and maybe `"ci"` / `"config"`). Re-merging the
  # strategy-level config into an already-merged one is idempotent, and
  # re-deriving an absent slug goes through `RepoRef` — the one canonical
  # normalizer — rather than a second spelling of it.
  defp repo_gate(entry, strategy_config) when is_map(entry) do
    repo_url = Map.get(entry, "repo_url")
    config = Map.merge(strategy_config, Map.get(entry, "config", %{}))

    ci =
      case Map.get(entry, "ci", "required") do
        "none" -> "none"
        "unenforced" -> "unenforced"
        _ -> "required"
      end

    %{
      # A declared entry whose `repo_url` will not normalize keeps its
      # gate, with a nil slug — see `Tasks.resolve_deploy_repos/1`. The gate
      # can never be matched by a webhook, so the task HANGS, which is
      # visible and fixable. Dropping the entry instead would shrink the
      # repo set back to the defect this feature exists to fix: a task
      # reporting a success it did not earn.
      slug: Map.get(entry, "slug") || RepoRef.slug(repo_url),
      repo_url: if(is_binary(repo_url), do: repo_url, else: ""),
      ci: ci,
      # `auto_merge` is not expressible on a repo with zero required
      # checks — there is nothing for it to wait for.
      # `validate_strategy/1` refuses to STORE that combination, but a raw
      # write can still produce it, and the gate must not record a CI wait
      # that cannot happen.
      auto_merge: ci == "required" and Map.get(config, "auto_merge", false) == true,
      merge_method: Map.get(config, "merge_method", "squash")
    }
  end

  defp repo_gate(other, strategy_config),
    do: repo_gate(%{"repo_url" => other}, strategy_config)

  # `branch` is the same value for every gate on one stage — the task pushes
  # ONE branch and opens a PR from it in each repository. Recorded per-gate
  # rather than once per stage because the row the consumer reads is the
  # VALIDATION: `DeployMergeReconciler.candidates/0` selects validations and
  # `gate_repo/1` reads `evaluation_payload`. A stage-level home would need a
  # second lookup on a table the sweeper does not otherwise touch.
  # ## `"branch_tip_sha"` — WHICH TREE the gate was minted for
  #
  # `"branch"` says which branch to watch. It does not say which WORK, and
  # `gh pr list --head` looks backwards over all time, so a branch that
  # already shipped answers every later poll with the same historical merge.
  # Stage 1 of task 01a06d6d narrowed that with an ordering check — the merge
  # must postdate the stage — but ordering is a proxy: a force-push followed
  # by a PR merging seconds after the stage opens satisfies it and still ships
  # a tree nobody reviewed.
  #
  # This records the sha the branch stood at WHEN THE GATE WAS MINTED, which
  # is the commit the review stages passed on. `DeployMergeReconciler.poll/7`
  # requires it to equal the merged PR's `headRefOid`. That equality is the
  # discriminator, and it is deliberately NOT a git ancestry test: main
  # squash-merges here, so `merge-base --is-ancestor <branch tip> main` is
  # false even for a branch that shipped correctly, while the same test
  # against the cited merge commit is true for any commit that ever merged —
  # including the stale PR that caused this ticket. Both directions lie, in
  # opposite directions. Comparing two branch tips asks git nothing.
  #
  # Per-repo lookup, from a map keyed by canonical slug: one branch NAME
  # lands in N repositories as N unrelated refs with N unrelated tips (see
  # `BranchProvisioner.branch_tip_shas/3`). A stage-wide sha would match one
  # repository and hang the others.
  #
  # `nil` is written, not omitted, when the tip could not be resolved — a
  # `gh` that flaked, a branch nobody pushed yet, a repository we cannot
  # read. The reconciler treats nil and absent identically (fall through to
  # the ordering check), so this is a record of "we looked and got nothing"
  # rather than a second meaning; the key's presence keeps a minted-today
  # gate distinguishable from a genuinely legacy one at a glance.
  defp repo_validation(gate, branch, tips) do
    %{
      kind: "pr_merged",
      evaluation_payload: %{
        "repo" => gate.slug,
        "repo_url" => gate.repo_url,
        "branch" => branch,
        "branch_tip_sha" => Map.get(tips, gate.slug),
        "ci" => gate.ci,
        "auto_merge" => gate.auto_merge,
        "merge_method" => gate.merge_method
      }
    }
  end

  # ONE repository is one repository however the set was arrived at. Since
  # `PlanEngine` resolves through `Tasks.resolve_deploy_strategy_with_repos/1`,
  # every ordinary task — one that declares no repo set at all — now arrives
  # here carrying a one-entry `"repos"` list synthesized from
  # `project.repo_url`. Without this clause the enumerating renderer below
  # would be the only one anything reaches, and the single-repo wording would
  # render solely for repo-LESS projects: a behavioural change for the 99%
  # case, which the plan for this work forbids.
  #
  # It is also just worse text. "This deploy covers 1 repository" and "one
  # merged PR out of 1 is a partial deploy" describe a plural situation that
  # is not happening; the per-repo breakdown restates what the single-repo
  # paragraph already said, at greater length.
  #
  # Must precede the general clause — pattern matching is ordered.
  #
  # The bug this ticket exists to fix: this clause used to discard `entries`
  # entirely and fall back to `pr_merge_description(config)` — the
  # config-only renderer below, which has no per-repo `ci` and can therefore
  # never say anything but "CI is enforced by branch protection". That is
  # the COMMON case (most tasks resolve to exactly one repo via
  # `Tasks.resolve_deploy_strategy_with_repos/1`), so the single-repo path
  # never reached ci-aware code at all — on a repo like
  # Globex-Corporation/atlas (`ci: "unenforced"`) it asserted an
  # enforcement claim that is false. Route through the SAME claim helper
  # `repo_sentence/1` uses instead, keyed on this entry's own `ci`.
  defp pr_merge_description(config, [entry]) do
    require_review = Map.get(config, "require_review_approval", false)

    parts = [
      "Deploy via PR merge flow.",
      "Push the task branch and open a PR against the default branch.",
      "Stage completes when the PR is merged " <>
        "(pr_merged validation, auto-evaluated by the GitHub pull_request.closed webhook).",
      single_repo_ci_sentence(entry),
      if(require_review,
        do: "PR review approval is required.",
        else: "PR review approval is not required."
      ),
      single_repo_merge_sentence(entry)
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp pr_merge_description(config, entries) do
    require_review = Map.get(config, "require_review_approval", false)
    count = length(entries)

    parts =
      [
        "Deploy via PR merge flow.",
        "Push the task branch and open a PR against the default branch of every " <>
          "repository this task lands in.",
        "This deploy covers #{count} #{pluralize_repo(count)}: #{repo_list(entries)}.",
        "One pr_merged validation is tracked per repository (auto-evaluated by the " <>
          "GitHub pull_request.closed webhook). The stage completes only when EVERY " <>
          "one of them has merged — one merged PR out of #{count} is a partial deploy " <>
          "and is reported as such: one gate passed, the rest still pending.",
        if(require_review,
          do: "PR review approval is required.",
          else: "PR review approval is not required."
        )
      ] ++ Enum.map(entries, &repo_sentence/1)

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp pluralize_repo(1), do: "repository"
  defp pluralize_repo(_), do: "repositories"

  defp repo_list(entries), do: entries |> Enum.map(&repo_label/1) |> Enum.join(", ")

  defp repo_label(%{slug: slug}) when is_binary(slug), do: slug
  defp repo_label(%{repo_url: ""}), do: "<unnamed repository>"
  defp repo_label(%{repo_url: repo_url}), do: repo_url

  # The unresolvable case, said out loud in the dispatch text the deployer
  # reads. A gate whose repo identity is nil cannot be satisfied by any
  # webhook; the task will sit in `deploying` until a human fixes the
  # declaration. That is the intended failure — but it must not be a
  # silent one.
  defp repo_sentence(%{slug: nil} = gate) do
    "#{repo_label(gate)} did not resolve to a GitHub owner/name — its pr_merged gate " <>
      "cannot be matched by any webhook and this deploy will not complete until the " <>
      "repository declaration is corrected."
  end

  # `ci: "none"` is NOT `require_ci_pass: false`. It means the repository
  # has no required checks at all, so GitHub reports `mergeStateStatus:
  # CLEAN` — "nothing blocks the merge", not "checks passed". Verified on
  # both bridge repos: neither has a GitHub webhook or a protected `main`.
  defp repo_sentence(%{ci: "none"} = gate) do
    "#{repo_label(gate)} #{ci_enforcement_claim(gate_ci_state(gate))}. This repo is " <>
      "merged by hand; a human must look at it."
  end

  # `ci: "unenforced"` means CI genuinely runs (workflows exist and execute,
  # e.g. Globex-Corporation/atlas) but nothing about it is required or
  # blocking, so MERGEABLE/CLEAN means "nothing blocks the merge", not
  # "checks passed" — the same shape of lie `ci: "none"` guards against
  # above, but for the opposite reason (CI exists here; it just isn't
  # gating). Must NOT reuse the `ci: "none"` clause's text: that sentence
  # asserts "zero checks ran", which is false on a repo that genuinely runs
  # CI, and reusing it would reintroduce this ticket's bug in the other
  # direction.
  defp repo_sentence(%{ci: "unenforced"} = gate) do
    "#{repo_label(gate)}: #{ci_enforcement_claim(gate_ci_state(gate))}"
  end

  # `auto_merge: true` in the strategy config is a DECLARATION, not an armed
  # state. Nothing arms GitHub auto-merge except an explicit `gh pr merge
  # --auto`, and on a repo whose required checks cannot tell a first-run
  # green from a retry green the deployer must not arm it (ticket 01a08d81).
  # The sentence therefore sends a trusting reader to a check whose safe
  # branch is the hand-merge — a wrong trust here merges to main silently.
  #
  # `repo_gate/2` only ever sets `auto_merge: true` when `ci == "required"`
  # (there is nothing for auto-merge to wait for otherwise), so this clause
  # never competes with the `"none"` / `"unenforced"` clauses above for the
  # same gate.
  defp repo_sentence(%{auto_merge: true} = gate) do
    "#{repo_label(gate)}: #{ci_enforcement_claim(gate_ci_state(gate))}; strategy " <>
      "config declares auto_merge: true (merge method: #{gate.merge_method}). " <>
      auto_merge_declaration_caveat()
  end

  defp repo_sentence(gate) do
    "#{repo_label(gate)}: #{ci_enforcement_claim(gate_ci_state(gate))}; strategy " <>
      "config declares auto_merge: false (merge method: #{gate.merge_method}). " <>
      "A human or the deployer merges the PR by hand via GitHub once CI is green and " <>
      "verifies `mergedAt`."
  end

  # Shared by the single-repo and per-repo renderers so the two cannot drift
  # back into asserting an armed state.
  defp auto_merge_declaration_caveat do
    "That is a declaration, not an armed state: auto-merge may or may not be armed on " <>
      "this PR, and nothing arms it except an explicit `gh pr merge --auto`. Check " <>
      "`gh pr view <n> --json autoMergeRequest` before relying on it; if it is null, " <>
      "merge by hand and verify `mergedAt`. Do not assume it is armed on the strength " <>
      "of this sentence. Arming is safe ONLY while the default branch's required status " <>
      "checks include BOTH `Test` and `first-run-green` — the latter is what makes a " <>
      "failed-then-retried `Test` run block the merge (ticket 01a08d81). Verify that " <>
      "rather than assume it; it is branch configuration and can change. If it does not " <>
      "hold, wait for CI in the foreground, read the run's annotations for the retry " <>
      "sentinel, and merge by hand once green. " <>
      "`pr_merged` is passed by the pull_request.closed webhook."
  end

  # `repo_gate/2` already normalizes a declared entry's raw `"ci"` into one
  # of `@valid_repo_ci_states` before any description code sees it. This is
  # the one place PAST that point where description logic reads it back off
  # a resolved gate to decide which enforcement claim it is entitled to
  # make — not a second normalizer, the read side of the same fact, shared
  # by `single_repo_ci_sentence/1` and `repo_sentence/1` so neither can drift
  # from the other about what a given `ci` value means.
  defp gate_ci_state(%{ci: ci}) when ci in @valid_repo_ci_states, do: ci

  # The enforcement CLAIM fragment for each state — what a green/CLEAN merge
  # state does and does not mean on a repo in that state. Consumed by BOTH
  # `single_repo_ci_sentence/1` (the single-repo path of
  # `pr_merge_description/2`) and `repo_sentence/1` (the per-repo path).
  # Each renderer's surrounding prose — repo-count language, list framing,
  # merge-method wording, whether a repo label prefixes the sentence — may
  # legitimately differ; this fragment must not, since divergent claim text
  # between the two renderers is exactly the bug this ticket fixes.
  defp ci_enforcement_claim("required") do
    "CI is required and enforced by branch protection"
  end

  defp ci_enforcement_claim("none") do
    "has no required status checks — a CLEAN merge state means zero checks ran, not " <>
      "checks passed"
  end

  defp ci_enforcement_claim("unenforced") do
    "CI runs on this repo but is NOT required — MERGEABLE/CLEAN means nothing blocks " <>
      "the merge, not that checks passed or even finished. Watch the run to conclusion " <>
      "(`gh run watch <id> --exit-status`) before merging by hand."
  end

  # The single-repo counterpart to `repo_sentence/1`'s per-repo CI clauses.
  # No repo label prefix — there is only one repository in this path, so
  # naming it would repeat what the rest of the paragraph already implies
  # (unlike `repo_sentence/1`, which enumerates several and must say which
  # one it means).
  defp single_repo_ci_sentence(entry) do
    case gate_ci_state(entry) do
      "required" ->
        "#{ci_enforcement_claim("required")}."

      "none" ->
        "This repository #{ci_enforcement_claim("none")}. This repo is merged by hand; " <>
          "a human must look at it."

      "unenforced" ->
        ci_enforcement_claim("unenforced")
    end
  end

  # The single-repo counterpart to `repo_sentence/1`'s auto_merge clauses.
  # `entry.auto_merge` is already the gate's COMPUTED value from
  # `repo_gate/2` — `false` whenever `ci` is `"none"` or `"unenforced"`,
  # since there is nothing for auto-merge to wait for on either — so this
  # never needs to re-check `ci` itself.
  defp single_repo_merge_sentence(%{auto_merge: true} = entry) do
    "Strategy config declares auto_merge: true (merge method: #{entry.merge_method}). " <>
      auto_merge_declaration_caveat()
  end

  defp single_repo_merge_sentence(entry) do
    "Strategy config declares auto_merge: false (merge method: #{entry.merge_method}). " <>
      "A human or the deployer merges the PR by hand via GitHub once CI is green and " <>
      "verifies `mergedAt`."
  end

  # The genuinely zero-repo-info renderer. Reached ONLY from `build_stage/4`'s
  # catch-all clause when `Tasks.resolve_deploy_strategy_with_repos/1` could
  # not resolve ANY repo at all (no `project.repo_url` to synthesize one
  # from) — there is no repository identity here to key a `ci` claim on, so
  # this keeps its pre-existing unconditional "CI is enforced by branch
  # protection" sentence rather than reaching for `ci_enforcement_claim/1`.
  # That is deliberate, not a missed case: `single_repo_ci_sentence/1` above
  # is the ci-aware sibling for when a repo IS resolved (the common case),
  # and this function is left untouched for when one is not.
  defp pr_merge_description(config) do
    auto_merge = Map.get(config, "auto_merge", false)
    require_review = Map.get(config, "require_review_approval", false)
    merge_method = Map.get(config, "merge_method", "squash")

    parts = [
      "Deploy via PR merge flow.",
      "Push the task branch and open a PR against the default branch.",
      "Stage completes when the PR is merged " <>
        "(pr_merged validation, auto-evaluated by the GitHub pull_request.closed webhook).",
      "CI is enforced by GitHub branch protection / auto-merge wait-for-CI " <>
        "before the merge is allowed; no separate CI gate is tracked here.",
      if(require_review,
        do: "PR review approval is required.",
        else: "PR review approval is not required."
      ),
      if(auto_merge,
        do:
          "Strategy config declares auto_merge: true (merge method: #{merge_method}). " <>
            auto_merge_declaration_caveat(),
        else:
          "Strategy config declares auto_merge: false (merge method: #{merge_method}). " <>
            "A human or the deployer merges the PR by hand via GitHub once CI is green " <>
            "and verifies `mergedAt`."
      )
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp docker_deploy_description(config) do
    parts = [
      "Deploy via Docker.",
      "CI must pass (ci_passed validation, auto-evaluated by webhook).",
      "Execute the deployment (pull image, compose up, health check).",
      "test_pass validation covers deploy execution and health check."
    ]

    host = Map.get(config, "host")
    image = Map.get(config, "image")

    extra = [
      if(host, do: "Target host: #{host}.", else: nil),
      if(image, do: "Image: #{image}.", else: nil)
    ]

    (parts ++ extra) |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp fly_description(config) do
    app = Map.get(config, "app")

    parts = [
      "Deploy via Fly.io.",
      "CI must pass (ci_passed validation, auto-evaluated by webhook).",
      "Execute fly deploy and verify health check.",
      "test_pass validation covers deploy execution and health check.",
      if(app, do: "Fly app: #{app}.", else: nil)
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp project_files_description(config) do
    project_id = Map.get(config, "project_id")
    folder = Map.get(config, "folder", "Deliverables")
    deliverable_canvas_id = Map.get(config, "deliverable_canvas_id")

    parts = [
      "Deploy the task's deliverable into a project's Files module.",
      "The platform auto-executes the deploy — do NOT push evidence manually.",
      "Deliverable is exported to Markdown from the deliverable canvas and written into the target project's Files.",
      "test_pass is passed by the auto-invoked deploy handler on success (or failed with a reason).",
      if(project_id, do: "Target project ID: #{project_id}.", else: nil),
      "Target folder: #{folder}.",
      if(deliverable_canvas_id,
        do: "Deliverable canvas ID: #{deliverable_canvas_id}.",
        else:
          "No explicit deliverable canvas — the handler falls back to the newest canvas in the task's execution space."
      )
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp email_description(config) do
    account_id = Map.get(config, "account_id")
    sender_key = Map.get(config, "sender_key")
    count = Platform.Deploy.Email.recipient_count(config)

    parts = [
      "Mail the task's deliverable from an org mail account.",
      "The platform auto-executes the deploy — do NOT push evidence manually.",
      "The deliverable canvas is exported to Markdown and queued as one email; test_pass is passed when the relay accepts it (or failed with a reason).",
      if(account_id,
        do: "Account ID: #{account_id}.",
        else: "Account: as configured in the task's deploy_target_config."
      ),
      if(sender_key, do: "Sender key: #{sender_key}.", else: nil),
      if(count > 0, do: "Recipients: #{count}.", else: nil)
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp plugin_description(config, gate_count) do
    path_prefix = Map.get(config, "path_prefix")

    parts = [
      "Publish the task's plugin into the plugin directory, then merge.",
      "The platform auto-executes the publish — do NOT push test_pass manually.",
      "It packages the plugin folder at the recorded branch tip (no compile step) and publishes it as an immutable version; test_pass is passed with the version and digest, or failed with a reason, which bounces the task back to in_progress.",
      if(path_prefix, do: "Plugin folders sit under #{path_prefix}.", else: nil),
      case gate_count do
        0 ->
          "No repository resolved, so there is no PR to merge: test_pass alone completes the deploy."

        n ->
          "After test_pass passes, open the PR from the task branch in each of the #{n} plugin #{pluralize_repo(n)}; each pr_merged gate closes by webhook when its PR merges. Never hand-pass a pr_merged gate."
      end
    ]

    parts |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end

  defp optional_string?(nil), do: true
  defp optional_string?(value), do: is_binary(value)

  defp skill_driven_description(config, skill_id) do
    parts = [
      "Deploy via skill execution.",
      if(skill_id, do: "Skill ID: #{skill_id}.", else: "No skill ID specified."),
      "The attached skill defines the deploy procedure.",
      "manual_approval confirms successful execution."
    ]

    extra_context = Map.get(config, "context")

    extra = [
      if(extra_context, do: "Additional context: #{extra_context}", else: nil)
    ]

    (parts ++ extra) |> Enum.reject(&is_nil/1) |> Enum.join(" ")
  end
end
