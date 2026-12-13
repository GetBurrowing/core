defmodule Platform.Plugins.Directory.Publisher do
  @moduledoc """
  Drains the plugin directory's publish requests
  (`Platform.Plugins.Directory.Publish`) after the transaction that queued
  them has committed (task 01a26674 stage 4). `Platform.Deploy.Plugin.enqueue/3`
  records a request `queued` inside `PlanEngine.advance/2`'s transaction, so
  no source download may happen there. This process does it, on a tick
  (`:tick_ms`, default 5 s) and on a PubSub nudge (`nudge/0`) with a 1 s
  re-check. It copies `Platform.Mail.Outbox`'s claim discipline.

  ## The claim is the only claim

  `claim/1` is ONE committed transaction: `SELECT ... FOR UPDATE SKIP LOCKED`
  over `queued` rows, then `queued -> running` on exactly those ids, still
  conditioned on `status = 'queued'`. Only the claimer holds the ids it
  flipped, so two ticks, on one node or two, never process a row twice.

  ## One request

    * `publish`: pin the commit (the recorded branch tip, else the branch
      head now), refuse `branch_moved` if the branch no longer points at a
      recorded tip, then `Platform.Deploy.Plugin.Source.fetch/3`,
      `Platform.Deploy.Plugin.Package.build/2` and
      `Platform.Plugins.Directory.publish/4`.
    * `republish` (rollback): `Platform.Plugins.Directory.republish/3`.

  The request row records the outcome, and the stage's `test_pass` is
  resolved through `PlanEngine.evaluate_validation/2`, ONLY while it is still
  `pending`: a late or repeated result never overwrites a verdict someone
  else recorded. Passed evidence carries `plugin`, `version`, `digest`,
  `byte_size`, `source_repo`, `source_sha`, `kind`, `already_published?` and
  `previous_current_version`; failed evidence a `reason` and a one-line
  `message`. Neither ever carries file contents.

  A failed `test_pass` fails the deploy stage, and `TaskRouter` bounces the
  task from `deploying` back to `in_progress`; nothing here does that.

  ## A claimer that dies

  Every tick first runs `reclaim_stale/1`: a request left `running` longer
  than the stale bound goes back to `queued` and is processed again.

  ## Startup

  OFF by default. Started by `Platform.Application.maybe_add_plugin_publisher/2`
  only when `config :platform, :plugin_publisher_enabled` is true, which the
  install that runs plugin deploys sets explicitly
  (`PLUGIN_PUBLISHER_ENABLED=true`). Tests drive `run_once/1` themselves.
  """

  use GenServer

  import Ecto.Query

  require Logger

  alias Platform.Deploy.Plugin, as: PluginDeploy
  alias Platform.Deploy.Plugin.{Package, Source}
  alias Platform.Plugins.Directory
  alias Platform.Plugins.Directory.{Publish, Version}
  alias Platform.Repo
  alias Platform.Tasks.{PlanEngine, Validation}

  @topic "plugins:directory:publisher"
  @default_tick_ms 5_000
  @default_batch 10
  # A claimed request still `running` after this long is presumed orphaned
  # (its claimer died) and goes back to `queued`. Above a worst-case `gh`
  # tarball download plus packaging.
  @default_stale_after_ms 10 * 60 * 1000
  # A nudge sent from inside a transaction arrives before the commit; one
  # short re-check picks the row up without waiting for the next tick.
  @nudge_recheck_ms 1_000

  @type result :: %{publish_id: binary(), status: String.t(), reason: String.t() | nil}

  # ── Public API ──────────────────────────────────────────────────────────

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc "Ask the running publisher (if any) to claim queued requests now."
  @spec nudge() :: :ok
  def nudge, do: Phoenix.PubSub.broadcast(Platform.PubSub, @topic, :plugin_publisher_nudge)

  @doc """
  One tick in the CALLING process: claim up to `:batch` queued requests,
  process each and resolve its `test_pass`. One result per claimed row.
  """
  @spec run_once(keyword()) :: [result()]
  def run_once(opts \\ []) do
    _ = reclaim_stale(Keyword.get(opts, :stale_after_ms, stale_after_ms()))

    opts
    |> Keyword.get(:batch, @default_batch)
    |> claim()
    |> Enum.map(&process/1)
  end

  @doc """
  Puts `running` requests whose `updated_at` is older than `stale_after_ms`
  back to `queued`, so a request whose claimer died mid-publish (a node
  restart) is picked up again instead of leaving `test_pass` pending and the
  task in `deploying` forever. Safe to re-run: a publish of the same commit
  is idempotent on the same digest, and a republish only moves the pointer.
  Returns the reclaimed ids.

  The bound (`config :platform, :plugin_publisher_stale_after_ms`, default
  10 minutes) must exceed a worst-case source download plus packaging, or a
  live publish could be reclaimed under its claimer.
  """
  @spec reclaim_stale(pos_integer()) :: [binary()]
  def reclaim_stale(stale_after_ms \\ stale_after_ms()) do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -stale_after_ms, :millisecond)

    {_count, ids} =
      from(p in Publish,
        where: p.status == "running" and p.updated_at < ^cutoff,
        select: p.id
      )
      |> Repo.update_all(set: [status: "queued", updated_at: now])

    if ids != [],
      do:
        Logger.warning(
          "[Plugins.Directory.Publisher] reclaimed #{length(ids)} request(s) left running " <>
            "past #{stale_after_ms} ms: #{Enum.join(ids, ", ")}"
        )

    ids
  end

  defp stale_after_ms,
    do: Application.get_env(:platform, :plugin_publisher_stale_after_ms, @default_stale_after_ms)

  @doc """
  Claim up to `batch` `queued` requests in one committed transaction:
  lock them `FOR UPDATE SKIP LOCKED`, flip them to `running`. Returns the ids.
  """
  @spec claim(pos_integer()) :: [binary()]
  def claim(batch \\ @default_batch) do
    {:ok, ids} =
      Repo.transaction(fn ->
        ids =
          from(p in Publish,
            where: p.status == "queued",
            order_by: [asc: p.inserted_at],
            limit: ^batch,
            lock: "FOR UPDATE SKIP LOCKED",
            select: p.id
          )
          |> Repo.all()

        {_count, claimed} =
          from(p in Publish, where: p.id in ^ids and p.status == "queued", select: p.id)
          |> Repo.update_all(set: [status: "running", updated_at: DateTime.utc_now()])

        claimed
      end)

    ids
  end

  # ── GenServer ───────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    tick_ms = Keyword.get(opts, :tick_ms, @default_tick_ms)
    Phoenix.PubSub.subscribe(Platform.PubSub, @topic)
    Process.send_after(self(), :tick, tick_ms)
    {:ok, %{tick_ms: tick_ms}}
  end

  @impl true
  def handle_info(:tick, state) do
    safe_run()
    Process.send_after(self(), :tick, state.tick_ms)
    {:noreply, state}
  end

  def handle_info(:plugin_publisher_nudge, state) do
    safe_run()
    Process.send_after(self(), :recheck, @nudge_recheck_ms)
    {:noreply, state}
  end

  def handle_info(:recheck, state) do
    safe_run()
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp safe_run do
    run_once()
  rescue
    e -> Logger.error("[Plugins.Directory.Publisher] tick crashed: " <> Exception.message(e))
  catch
    :exit, reason ->
      Logger.error("[Plugins.Directory.Publisher] tick exited: #{inspect(reason)}")
  end

  # ── One request ─────────────────────────────────────────────────────────

  defp process(id) do
    publish = Repo.get!(Publish, id)

    outcome =
      try do
        execute(publish)
      rescue
        e ->
          Logger.error(
            "[Plugins.Directory.Publisher] request #{id} crashed: " <> Exception.message(e)
          )

          {:error, :publisher_crashed, "the publisher crashed while processing the request"}
      end

    record(publish, outcome)
  end

  defp execute(%Publish{kind: "republish"} = p) do
    case Directory.republish(p.name, p.republish_version, p.task_id) do
      {:ok, %Version{} = version} ->
        {:ok, version, %{already_published?: false}}

      {:error, :unknown_version} ->
        {:error, :unknown_version,
         "#{p.name} #{p.republish_version} was never published, so there is nothing to roll back to"}
    end
  end

  defp execute(%Publish{kind: "publish"} = p) do
    with {:ok, sha} <- pin_commit(p),
         {:ok, files} <- fetch(p, sha),
         {:ok, package} <- Package.build(p.name, files),
         {:ok, version, how} <- publish_package(p, sha, package) do
      {:ok, version, %{already_published?: how == :already_published, source_sha: sha}}
    end
  end

  # The recorded tip, if the branch still points at it; the branch head now,
  # if no tip was recorded.
  defp pin_commit(%Publish{source_repo: repo, branch: branch, source_sha: recorded}) do
    case Source.branch_head(repo, branch) do
      {:ok, ^recorded} when is_binary(recorded) ->
        {:ok, recorded}

      {:ok, head} when is_binary(recorded) ->
        {:error, :branch_moved,
         "#{branch} moved from the recorded tip #{short(recorded)} to #{short(head)}; push nothing after review, or re-run the review"}

      {:ok, head} when is_binary(head) ->
        {:ok, head}

      {:error, reason} ->
        {:error, :branch_unresolved,
         "could not read the head of #{branch} in #{repo}: #{inspect(reason)}"}
    end
  end

  defp fetch(%Publish{} = p, sha) do
    case Source.fetch(p.source_repo, sha, p.source_path) do
      {:ok, files} ->
        {:ok, files}

      {:error, reason} when is_atom(reason) ->
        {:error, reason, "could not read #{p.source_path} at #{short(sha)}: #{reason}"}

      {:error, other} ->
        {:error, :fetch_failed,
         "could not read #{p.source_path} at #{short(sha)}: #{inspect(other)}"}
    end
  end

  defp publish_package(%Publish{} = p, sha, package) do
    source = %{
      source_repo: p.source_repo,
      source_sha: sha,
      source_path: p.source_path,
      task_id: p.task_id
    }

    case Directory.publish(package.name, package.version, package.files, source) do
      {:ok, version, how} ->
        {:ok, version, how}

      {:error, :version_exists} ->
        {:error, :version_exists,
         "#{package.name} #{package.version} is already published with different files; bump version/0"}

      {:error, reason} ->
        {:error, reason, "the directory refused #{package.name} #{package.version}: #{reason}"}
    end
  end

  # ── Outcome ─────────────────────────────────────────────────────────────

  defp record(%Publish{} = p, {:ok, %Version{} = version, extra}) do
    # An idempotent retry moved nothing: the pointer still names what it
    # named before the retry.
    previous =
      if extra.already_published?,
        do: current_version(version.name),
        else: version.previous_current_version

    p
    |> Publish.changeset(%{
      status: "published",
      result_version: version.version,
      result_digest: version.digest,
      source_sha: Map.get(extra, :source_sha, p.source_sha)
    })
    |> Repo.update!()

    evidence = %{
      "plugin" => version.name,
      "version" => version.version,
      "digest" => version.digest,
      "byte_size" => version.byte_size,
      "source_repo" => version.source_repo,
      "source_sha" => version.source_sha,
      "kind" => p.kind,
      "already_published?" => extra.already_published?,
      "previous_current_version" => previous,
      # Publish-before-merge: how many of this stage's pr_merged gates were
      # still open when the version was published (ADR 0066).
      "unmerged_pr_gates_at_publish" => open_pr_gates(p.stage_id),
      "publish_id" => p.id,
      "source_task_id" => p.task_id
    }

    report(p, "passed", evidence)
    %{publish_id: p.id, status: "published", reason: nil}
  end

  defp record(%Publish{} = p, {:error, reason, message}) do
    reason = Atom.to_string(reason)
    message = one_line(message)

    p
    |> Publish.changeset(%{status: "failed", reason: reason})
    |> Repo.update!()

    report(p, "failed", %{
      "reason" => reason,
      "message" => message,
      "plugin" => p.name,
      "kind" => p.kind,
      "publish_id" => p.id,
      "source_task_id" => p.task_id
    })

    %{publish_id: p.id, status: "failed", reason: reason}
  end

  # Only while still pending: never overwrite a verdict recorded elsewhere.
  defp report(%Publish{validation_id: vid}, status, evidence) when is_binary(vid) do
    case Repo.one(from(v in Validation, where: v.id == ^vid and v.status == "pending")) do
      %Validation{id: id} ->
        _ =
          PlanEngine.evaluate_validation(id, %{
            status: status,
            evidence: evidence,
            evaluated_by: PluginDeploy.evaluated_by()
          })

        :ok

      nil ->
        :ok
    end
  end

  defp report(%Publish{}, _status, _evidence), do: :ok

  defp open_pr_gates(stage_id) when is_binary(stage_id) do
    Repo.aggregate(
      from(v in Validation,
        where: v.stage_id == ^stage_id and v.kind == "pr_merged" and v.status != "passed"
      ),
      :count
    )
  end

  defp open_pr_gates(_), do: 0

  defp current_version(name) do
    case Directory.current(name) do
      %Version{version: v} -> v
      nil -> nil
    end
  end

  defp short(sha) when is_binary(sha), do: String.slice(sha, 0, 12)
  defp short(_), do: "?"

  defp one_line(message) do
    message
    |> to_string()
    |> String.split("\n", parts: 2)
    |> hd()
    |> String.slice(0, 300)
  end
end
