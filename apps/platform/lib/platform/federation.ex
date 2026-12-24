defmodule Platform.Federation do
  @moduledoc """
  Context module for agent federation — runtime registration,
  token management, and runtime ↔ agent linking.
  """

  require Logger
  import Ecto.Query
  alias Ecto.Multi

  alias Platform.Access.{Agents, RuntimeProfile, RuntimeProfiles, Scope}
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Chat
  alias Platform.Chat.{Participant, Space}
  alias Platform.Federation.AttentionDispatch
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo

  # ── Runtime registration ────────────────────────────────────────────

  @doc "Register a runtime for the authenticated user, ignoring a supplied owner."
  def register_runtime(%Scope{} = scope, attrs) do
    if Agents.may_federate?(scope) and match?(%{id: id} when is_binary(id), scope.actor) do
      register_runtime(scope.actor.id, attrs)
    else
      {:error, :unauthorized}
    end
  end

  # A runtime_id belongs to one row forever (task 01a1b34b stage 3). When the
  # row holding the requested id is `revoked`, it is reused in place: the
  # runtime_id is a string key across the system (socket ids, `runtime:<id>`
  # topics, presence, dead letters, execution leases) and
  # `get_runtime_by_runtime_id/1` is `Repo.get_by`, so a second row per id
  # would make all of those ambiguous. A `pending`, `active` or `suspended`
  # holder is never reused: the insert hits the unique constraint and returns
  # the "has already been taken" changeset, as before.
  def register_runtime(owner_user_id, attrs) do
    modules = Map.get(attrs, :tool_profile, Map.get(attrs, "tool_profile"))
    tool_profile = modules || AgentRuntime.default_tool_profile()

    restriction =
      if is_nil(modules), do: nil, else: RuntimeProfiles.translated_permissions(modules)

    runtime_attrs =
      attrs |> Map.delete("owner_user_id") |> Map.put(:owner_user_id, owner_user_id)

    runtime_id = Map.get(attrs, :runtime_id, Map.get(attrs, "runtime_id"))

    Multi.new()
    |> Multi.run(:existing, fn repo, _changes ->
      {:ok, lock_runtime_by_runtime_id(repo, runtime_id)}
    end)
    |> Multi.run(:runtime, fn repo, %{existing: existing} ->
      case existing do
        %AgentRuntime{status: "revoked"} = revoked ->
          reuse_revoked_runtime(repo, revoked, runtime_attrs)

        _none_or_held ->
          repo.insert(AgentRuntime.changeset(%AgentRuntime{}, runtime_attrs))
      end
    end)
    |> Multi.run(:profile, fn repo, %{runtime: runtime, existing: existing} ->
      if match?(%AgentRuntime{status: "revoked"}, existing) do
        # access_runtime_profiles is keyed by the runtime pk, so the old
        # incarnation's profile must go before the new one is written.
        repo.delete_all(from(p in RuntimeProfile, where: p.runtime_id == ^runtime.id))
      end

      RuntimeProfiles.create_for_runtime(runtime, tool_profile, restriction)
    end)
    |> Multi.run(:audit, fn _repo, %{runtime: runtime, existing: existing} ->
      case existing do
        %AgentRuntime{status: "revoked"} = previous -> record_runtime_reused(previous, runtime)
        _ -> {:ok, nil}
      end
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{runtime: runtime}} -> {:ok, runtime}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  end

  defp lock_runtime_by_runtime_id(_repo, runtime_id) when not is_binary(runtime_id), do: nil

  defp lock_runtime_by_runtime_id(repo, runtime_id) do
    repo.one(from(r in AgentRuntime, where: r.runtime_id == ^runtime_id, lock: "FOR UPDATE"))
  end

  # Turn a revoked row into a fresh `pending` incarnation for the new owner.
  # Everything the old incarnation owned is cleared: token hash, agent binding,
  # connection time, and metadata (replaced by the new request's, plus the
  # appended `prior_incarnations` history).
  defp reuse_revoked_runtime(repo, %AgentRuntime{status: "revoked"} = old, attrs) do
    defaults = %AgentRuntime{}
    now = DateTime.utc_now() |> DateTime.to_iso8601()

    prior = %{
      "previous_owner_user_id" => old.owner_user_id,
      "previous_agent_id" => meta(old, "revoked_agent_id") || old.agent_id,
      "previous_display_name" => old.display_name,
      # The row's inserted_at is the FIRST incarnation's; later incarnations
      # record their own start in "incarnated_at".
      "previous_inserted_at" => meta(old, "incarnated_at") || iso8601(old.inserted_at),
      # A runtime revoked by agent delete carries revoked_at; one revoked by
      # revoke_runtime/1 does not, and a revoked row is never written again,
      # so its updated_at is the revoke time.
      "revoked_at" => meta(old, "revoked_at") || iso8601(old.updated_at)
    }

    history = List.wrap(meta(old, "prior_incarnations")) ++ [prior]

    metadata =
      (attr(attrs, :metadata) || %{})
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("prior_incarnations", history)
      |> Map.put("incarnated_at", now)

    # An agent may still point at the revoked row (revoke_runtime/1 leaves the
    # agent in place). It must not inherit the new incarnation.
    repo.update_all(from(a in Agent, where: a.runtime_id == ^old.id), set: [runtime_id: nil])

    # A revoked runtime's live dead letters belong to the old agent; never
    # replay them to the new one. Agent delete already abandoned them (stage
    # 1); this covers a runtime revoked any other way.
    Platform.Federation.DeadLetters.abandon_live_for_runtime(old.runtime_id,
      reason: "runtime_reused"
    )

    old
    |> AgentRuntime.changeset(%{
      owner_user_id: attr(attrs, :owner_user_id),
      display_name: attr(attrs, :display_name),
      transport: attr(attrs, :transport) || defaults.transport,
      trust_level: attr(attrs, :trust_level) || defaults.trust_level,
      managed_by: attr(attrs, :managed_by),
      harness: attr(attrs, :harness),
      desired_state: attr(attrs, :desired_state) || defaults.desired_state,
      status: "pending",
      # nil on the provision path (link_agent binds the new agent next).
      agent_id: attr(attrs, :agent_id),
      auth_token_hash: nil,
      last_connected_at: nil,
      metadata: metadata
    })
    |> repo.update()
  end

  defp record_runtime_reused(%AgentRuntime{} = previous, %AgentRuntime{} = runtime) do
    [prior | _] = Enum.reverse(runtime.metadata["prior_incarnations"])

    Platform.Audit.record(%{
      event_type: "platform.federation.runtime_reused",
      actor_id: runtime.owner_user_id,
      actor_type: "user",
      resource_type: "agent_runtime",
      resource_id: runtime.id,
      action: "runtime_reused",
      metadata: %{
        "runtime_pk" => runtime.id,
        "runtime_id" => runtime.runtime_id,
        "previous_owner_user_id" => previous.owner_user_id,
        "new_owner_user_id" => runtime.owner_user_id,
        "previous_agent_id" => prior["previous_agent_id"],
        "incarnation" => length(runtime.metadata["prior_incarnations"]) + 1
      }
    })
  end

  defp meta(%AgentRuntime{metadata: metadata}, key) when is_map(metadata),
    do: Map.get(metadata, key)

  defp meta(_runtime, _key), do: nil

  defp attr(attrs, key), do: Map.get(attrs, key, Map.get(attrs, Atom.to_string(key)))

  defp iso8601(nil), do: nil
  defp iso8601(%DateTime{} = dt), do: DateTime.to_iso8601(dt)

  @doc "Fetch a runtime by its primary key."
  def get_runtime(id), do: Repo.get(AgentRuntime, id)

  @doc "Fetch a runtime by its human-readable runtime_id."
  def get_runtime_by_runtime_id(runtime_id) do
    Repo.get_by(AgentRuntime, runtime_id: runtime_id)
  end

  @doc """
  Fetch a runtime by verifying a raw auth token.

  Only an `active` runtime bound to an agent matches. A runtime whose
  `agent_id` is NULL lost its agent (task 01a1b34b), and its token must not
  authenticate.
  """
  def get_runtime_by_token(raw_token) when is_binary(raw_token) do
    hash = AgentRuntime.hash_token(raw_token)

    from(r in AgentRuntime,
      where: r.auth_token_hash == ^hash and r.status == "active" and not is_nil(r.agent_id)
    )
    |> Repo.one()
    |> then(fn runtime ->
      # A vendor support agent's runtime only while its session is active
      # (task 01a232d8 stage 3, ADR 0064).
      if runtime && Platform.SupportAccess.runtime_allowed?(runtime), do: runtime
    end)
  end

  @doc "List all runtimes owned by a user."
  def list_runtimes(owner_user_id) do
    Repo.all(from(r in AgentRuntime, where: r.owner_user_id == ^owner_user_id))
  end

  @doc "Activate a runtime and generate an auth token."
  def activate_runtime(%AgentRuntime{} = runtime) do
    {raw_token, hash} = generate_token_pair()

    case runtime
         |> AgentRuntime.changeset(%{status: "active", auth_token_hash: hash})
         |> Repo.update() do
      {:ok, updated} -> {:ok, updated, raw_token}
      error -> error
    end
  end

  @doc "Suspend a runtime."
  def suspend_runtime(%AgentRuntime{} = runtime) do
    runtime
    |> AgentRuntime.changeset(%{status: "suspended"})
    |> Repo.update()
  end

  def suspend_runtime(%Scope{} = scope, %AgentRuntime{} = runtime),
    do:
      if(Agents.manage?(scope, runtime),
        do: suspend_runtime(runtime),
        else: {:error, :unauthorized}
      )

  @doc "Restore a suspended runtime without changing its existing token."
  def unsuspend_runtime(%AgentRuntime{id: id}) do
    # Check the persisted status in the write itself: a stale suspended struct
    # must never restore a runtime that has since been revoked.
    query =
      from(r in AgentRuntime,
        where: r.id == ^id and r.status == "suspended",
        select: r
      )

    case Repo.update_all(query, set: [status: "active", updated_at: DateTime.utc_now()]) do
      {1, [runtime]} -> {:ok, runtime}
      {0, []} -> {:error, :not_suspended}
    end
  end

  def unsuspend_runtime(%Scope{} = scope, %AgentRuntime{} = runtime),
    do:
      if(Agents.manage?(scope, runtime),
        do: unsuspend_runtime(runtime),
        else: {:error, :unauthorized}
      )

  @doc "Revoke a runtime (permanent)."
  def revoke_runtime(%AgentRuntime{} = runtime) do
    runtime
    |> revoke_changeset(%{})
    |> Repo.update()
  end

  def revoke_runtime(%Scope{} = scope, %AgentRuntime{} = runtime),
    do:
      if(Agents.manage?(scope, runtime),
        do: revoke_runtime(runtime),
        else: {:error, :unauthorized}
      )

  # The one definition of "revoked": status `revoked`, token hash cleared.
  # `revoke_runtime/1` and `revoke_runtimes_for_agent_multi/2` both build on it.
  defp revoke_changeset(%AgentRuntime{} = runtime, extra) do
    AgentRuntime.changeset(runtime, Map.merge(extra, %{status: "revoked", auth_token_hash: nil}))
  end

  @doc """
  Add a `:revoke_runtimes` step to `multi` that revokes every runtime bound to
  `agent` (task 01a1b34b stage 1).

  A runtime is bound when its `agent_id` is the agent's id, or when it is the
  row `agents.runtime_id` points at (read from the database, not the struct).
  Each row is revoked as `revoke_runtime/1` does, and also stamped with
  `metadata["revoked_agent_id"]` and `metadata["revoked_at"]`: the
  `agent_runtimes.agent_id` FK is `on_delete: :nilify_all`, so once the agent
  row is gone this stamp is the only record of which agent the runtime served.

  Put this step BEFORE the agent is deleted, inside the same transaction, so a
  failed delete leaves every runtime as it was. The step's value is the list of
  revoked runtimes; pass it to `finalize_revoked_runtimes/1` after commit.
  """
  @spec revoke_runtimes_for_agent_multi(Multi.t(), Agent.t()) :: Multi.t()
  def revoke_runtimes_for_agent_multi(%Multi{} = multi, %Agent{id: agent_id}) do
    Multi.run(multi, :revoke_runtimes, fn repo, _changes ->
      revoked_at = DateTime.utc_now() |> DateTime.to_iso8601()

      agent_id
      |> bound_runtimes_query()
      |> lock("FOR UPDATE")
      |> repo.all()
      |> Enum.reduce_while({:ok, []}, fn runtime, {:ok, acc} ->
        metadata =
          (runtime.metadata || %{})
          |> Map.put("revoked_agent_id", agent_id)
          |> Map.put("revoked_at", revoked_at)

        case runtime |> revoke_changeset(%{metadata: metadata}) |> repo.update() do
          {:ok, revoked} -> {:cont, {:ok, [revoked | acc]}}
          {:error, changeset} -> {:halt, {:error, changeset}}
        end
      end)
      |> case do
        {:ok, revoked} -> {:ok, Enum.reverse(revoked)}
        error -> error
      end
    end)
  end

  @doc """
  The runtimes deleting `agent` will revoke and that are still live: every
  runtime `revoke_runtimes_for_agent_multi/2` selects, less those already
  `revoked` (task 01a1b34b stage 2). The Control Center delete confirmation
  lists these. Both read `bound_runtimes_query/1`, so the list and the revoke
  cannot drift apart. Ordered by `runtime_id`.
  """
  @spec list_runtimes_to_revoke(Agent.t()) :: [AgentRuntime.t()]
  def list_runtimes_to_revoke(%Agent{id: agent_id}) do
    agent_id
    |> bound_runtimes_query()
    |> where([r], r.status != "revoked")
    |> order_by([r], asc: r.runtime_id)
    |> Repo.all()
  end

  @doc """
  Runtimes no agent can reach (task 01a1b84c stage 1): `agent_id` is NULL,
  the row is not `revoked`, and no agent points at it through
  `agents.runtime_id`. `pending` and `suspended` rows are included, because
  they still hold their runtime_id (`register_runtime/2` reuses only a
  `revoked` holder). Only rows `Agents.manage?/2` allows for `scope` are
  returned. Ordered by `runtime_id`.

  Shares `unattached_runtimes_query/0` with `unattached_runtime?/1`, so the
  list and the per-row check cannot drift apart.
  """
  @spec list_unattached_runtimes(Scope.t()) :: [AgentRuntime.t()]
  def list_unattached_runtimes(%Scope{} = scope) do
    unattached_runtimes_query()
    |> order_by([r], asc: r.runtime_id)
    |> Repo.all()
    |> Enum.filter(&Agents.manage?(scope, &1))
  end

  @doc "True when `runtime` is one `list_unattached_runtimes/1` would list (before the scope filter)."
  @spec unattached_runtime?(AgentRuntime.t() | nil) :: boolean()
  def unattached_runtime?(%AgentRuntime{id: id}) when is_binary(id) do
    unattached_runtimes_query()
    |> where([r], r.id == ^id)
    |> Repo.exists?()
  end

  def unattached_runtime?(_), do: false

  # The one definition of "unattached": no agent_id, not revoked, and no
  # agent pointing at the row via agents.runtime_id.
  defp unattached_runtimes_query do
    pointed_at = from(a in Agent, where: a.runtime_id == parent_as(:runtime).id, select: 1)

    from(r in AgentRuntime,
      as: :runtime,
      where: is_nil(r.agent_id) and r.status != "revoked" and not exists(pointed_at)
    )
  end

  # Every runtime bound to the agent: rows with `agent_id` == the agent's id,
  # plus the row `agents.runtime_id` points at (read from the database).
  defp bound_runtimes_query(agent_id) do
    pointer = from(a in Agent, where: a.id == ^agent_id, select: a.runtime_id)

    from(r in AgentRuntime, where: r.agent_id == ^agent_id or r.id in subquery(pointer))
  end

  @doc """
  Post-commit cleanup for runtimes revoked by
  `revoke_runtimes_for_agent_multi/2`. Best-effort: each step is rescued and
  logged so one failure cannot stop the rest.

  For each runtime it broadcasts `"disconnect"` on the socket id
  `"runtime:<runtime_id>"`, which drops a live socket, and marks the runtime's
  live (`pending`/`replaying`) dead letters `abandoned`, so a runtime_id
  federated again later does not replay the deleted agent's queue.

  `:reason` names the abandon reason on the dead letters (default
  `"agent_deleted"`); the orphan sweep (`Platform.Federation.OrphanRuntimes`)
  passes its own.
  """
  @spec finalize_revoked_runtimes([AgentRuntime.t()], keyword()) :: :ok
  def finalize_revoked_runtimes(runtimes, opts \\ []) when is_list(runtimes) do
    reason = Keyword.get(opts, :reason, "agent_deleted")

    Enum.each(runtimes, fn %AgentRuntime{runtime_id: runtime_id} ->
      best_effort("disconnect #{runtime_id}", fn ->
        PlatformWeb.Endpoint.broadcast("runtime:" <> runtime_id, "disconnect", %{})
      end)

      best_effort("abandon dead letters #{runtime_id}", fn ->
        Platform.Federation.DeadLetters.abandon_live_for_runtime(runtime_id, reason: reason)
      end)
    end)
  end

  defp best_effort(label, fun) do
    fun.()
  rescue
    error ->
      Logger.warning("[Federation] revoke cleanup failed: #{label}: #{Exception.message(error)}")

      :error
  end

  @doc """
  Shallow-merge new top-level keys into a runtime's `metadata` map and
  persist the result via the regular changeset path.

  Existing top-level keys not present in `new_keys` are preserved. The
  merge is intentionally shallow at the top level: setting
  `"client_info"` REPLACES the nested map under that key — the caller is
  responsible for assembling the full nested structure they want stored.

  Writes through `AgentRuntime.changeset/2` so validations and
  `updated_at` stay consistent with the rest of the runtime mutations.
  """
  @spec update_metadata(AgentRuntime.t(), map()) ::
          {:ok, AgentRuntime.t()} | {:error, Ecto.Changeset.t()}
  def update_metadata(%AgentRuntime{} = runtime, new_keys) when is_map(new_keys) do
    merged = Map.merge(runtime.metadata || %{}, new_keys)

    runtime
    |> AgentRuntime.changeset(%{metadata: merged})
    |> Repo.update()
  end

  # How stale `last_connected_at` may get before a join writes it again
  # (task 01a2522c). A runtime in a tight rejoin loop used to UPDATE its row on
  # every join; while the database stalled on writes, each of those UPDATEs
  # sat waiting on the row lock holding a pool connection, and one runtime
  # emptied the pool. 300 s is safe for every reader: orphan-runtime revocation
  # works in days, the wake report and dispatch metrics only order or age the
  # value, and socket freshness comes from presence `connected_at`
  # (federation_status), never from this column.
  @last_connected_touch_interval_seconds 300

  @doc """
  Record that `runtime` connected, at most once per
  #{@last_connected_touch_interval_seconds} seconds.

  `last_connected_at` therefore means "connected at some point in the
  interval ending here", not "the latest socket connect". Readers that need
  socket freshness use presence `connected_at`.

  Returns `:skipped` without touching the database when the already-loaded
  struct shows a connect inside the interval. Otherwise issues one UPDATE
  guarded in its WHERE clause, so concurrent joins holding the same stale
  struct write at most once between them, and returns `{:ok, rows}`.
  """
  @spec touch_last_connected(AgentRuntime.t(), DateTime.t()) :: :skipped | {:ok, 0 | 1}
  def touch_last_connected(%AgentRuntime{} = runtime, now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@last_connected_touch_interval_seconds, :second)

    case runtime.last_connected_at do
      %DateTime{} = at ->
        if DateTime.compare(at, cutoff) == :gt,
          do: :skipped,
          else: guarded_touch(runtime.id, now, cutoff)

      nil ->
        guarded_touch(runtime.id, now, cutoff)
    end
  end

  @tools_listed_timeout_ms 2_000

  @doc """
  Record that the engine of a native agent has just listed its tools (task
  01a29e5b). An engine lists them once, when it starts, so the agent host can
  tell from this value whether the engine it started has its Burrow tools.

  Only for a runtime this install runs; nothing is written for a federated
  one. Best effort: a slow or failing database is logged by error name and
  never fails the listing. The cost of a lost write is one needless restart
  of an idle agent. `updated_at` stays as it is.
  """
  @spec record_tools_listed(AgentRuntime.t()) :: :ok
  def record_tools_listed(%AgentRuntime{managed_by: "install", id: id}) do
    from(r in AgentRuntime, where: r.id == ^id)
    |> Repo.update_all([set: [tools_listed_at: DateTime.utc_now()]],
      timeout: @tools_listed_timeout_ms
    )

    :ok
  rescue
    error -> tools_listed_failed(inspect(error.__struct__))
  catch
    :exit, _reason -> tools_listed_failed("exit")
  end

  def record_tools_listed(%AgentRuntime{}), do: :ok

  defp tools_listed_failed(name) do
    Logger.warning("[federation] could not record a tool listing: #{name}")
    :ok
  end

  # `update_all` bypasses the changeset timestamps the previous
  # `Repo.update` bumped, so `updated_at` is set explicitly.
  defp guarded_touch(id, now, cutoff) do
    {rows, _} =
      from(r in AgentRuntime,
        where: r.id == ^id and (is_nil(r.last_connected_at) or r.last_connected_at < ^cutoff)
      )
      |> Repo.update_all(set: [last_connected_at: now, updated_at: now])

    {:ok, rows}
  end

  @doc """
  Register and activate a second runtime row for an agent that will carry
  its voice — the "mouth" — without touching the row that carries its brain.

  ## Why a separate row (task 01a06686)

  An agent's brain (the OpenClaw / claude_channel bridge that answers
  dispatches) and its voice worker (the LiveKit participant that joins a
  meeting) are different processes with different lifecycles, and they
  declare different `client_info.features`. Both used to share ONE
  `agent_runtimes` row, so whichever connected last overwrote the other's
  declaration, and `Meetings.join_capability/1` flipped to `:incapable` the
  moment the brain reconnected after the voice worker. Giving the voice
  worker its own row means each process declares only what it is, and the
  capability question is answered over the set (`runtimes_for_agent/1`).

  ## What this does and does not write

  - Inserts an `AgentRuntime` via `register_runtime/2` with
    `agent_id: agent.id`, `display_name: "<agent name> voice"` and
    `metadata["role"] == "voice"`, then activates it so the returned raw
    token authenticates `PlatformWeb.RuntimeSocket` immediately.
  - Does NOT call `link_agent/2` and does NOT write `agent.runtime_id`.
    `agent.runtime_id` is the brain pointer that every dispatch path reads
    through `get_runtime_for_agent/1`; rebinding it to the voice row would
    route the agent's work to a process that cannot do it.

  `attrs` may override `runtime_id`, `display_name`, and add metadata keys;
  `"role" => "voice"` always wins so the row is recognisable as a mouth.
  Returns `{:ok, runtime, raw_token}` (the shape of `activate_runtime/1`)
  or `{:error, changeset}`.
  """
  @spec register_voice_runtime(binary(), Agent.t(), map()) ::
          {:ok, AgentRuntime.t(), String.t()} | {:error, Ecto.Changeset.t()}
  def register_voice_runtime(owner_user_id, %Agent{} = agent, attrs \\ %{}) do
    attrs = Map.new(attrs, fn {k, v} -> {to_string(k), v} end)

    metadata =
      attrs
      |> Map.get("metadata", %{})
      |> Map.new(fn {k, v} -> {to_string(k), v} end)
      |> Map.put("role", "voice")

    runtime_attrs = %{
      runtime_id: Map.get(attrs, "runtime_id") || "#{agent.slug}-voice-#{short_suffix()}",
      display_name: Map.get(attrs, "display_name") || "#{agent.name} voice",
      agent_id: agent.id,
      transport: "websocket",
      status: "pending",
      metadata: metadata
    }

    with {:ok, runtime} <- register_runtime(owner_user_id, runtime_attrs) do
      activate_runtime(runtime)
    end
  end

  # Constant key for `pg_advisory_xact_lock/1` around the first-agent grant
  # (task 01a10322 stage 1). Arbitrary but fixed: every provisioning call on
  # every node of this install serialises on it, so two concurrent creates on
  # an empty install cannot both count zero agents.
  @first_agent_grant_lock_key 0x01A1_0322_F1A6

  @doc """
  Provision an agent and the runtime that carries it, in ONE transaction:
  `register_runtime/2`, then `link_agent/2`, then `activate_runtime/1`.

  This is the single core composition of those three steps (task 01a10322
  stage 1, shared with task 01a0d6b9's desktop pairing follow-up). Federated
  onboarding (`PlatformWeb.ControlCenter.OnboardingEvents` "submit_federate")
  and native agents (`Platform.Agents.NativeAgents.create/3`) both call it;
  a second composition of the same steps elsewhere is ruled out.

    * `owner_user_id` owns the runtime row.
    * `agent_attrs` are the new agent's attrs, with ATOM keys (as
      `link_agent/2` takes them). `runtime_type` and `runtime_id` are always
      set by `link_agent/2`. It may instead be an existing `%Agent{}`
      (task 01a285ef): a saved agent connected later. `link_agent/3`'s
      existing-agent clause links it, and every runtime it had before is
      revoked and detached (`agent_id` cleared) first, so the agent ends
      with exactly one runtime and `Access.Agents.manage?/2` sees exactly
      one owner. Through a `%Scope{}`, the actor must already `manage?` the
      agent, otherwise `{:error, :unauthorized}`.
    * `runtime_attrs` are the runtime's attrs, atom or string keys.
      `status` starts "pending" and becomes "active" on activation. With no
      `runtime_id`, one is generated here, `<agent slug>-<8 hex>`, as
      native agents' are.

  ## First-agent grant

  Under `pg_advisory_xact_lock(#{@first_agent_grant_lock_key})`, the call
  counts agents with `runtime_type: "external"` and `status != "archived"`.
  Federated and native agents both count; `built_in` agents do not. When the
  count is zero, this agent is the first on the install and its profile loads
  `first_agent_bundles/0` (every available module by default, see
  `FIRST_AGENT_BUNDLES`) and `metadata["first_agent_grant"] = true`. Otherwise
  it gets `AgentRuntime.default_tool_profile/0`. A caller that passes
  `tool_profile` explicitly decides for itself and the first-agent selection is skipped.
  The selection only loads tools: Access still caps permissions at the owner.

  Returns `{:ok, agent, runtime, raw_token}`. The raw token is returned once
  and never stored; a caller that does not need it discards it. Any failure
  rolls the whole transaction back, so a failed link or activation leaves no
  runtime row behind, and returns `{:error, changeset_or_reason}`.
  """
  @spec provision_agent_runtime(binary() | Scope.t(), map(), map()) ::
          {:ok, Agent.t(), AgentRuntime.t(), String.t()} | {:error, term()}
  def provision_agent_runtime(scope_or_owner, agent_attrs, runtime_attrs),
    do: provision_agent_runtime(scope_or_owner, agent_attrs, runtime_attrs, [])

  @doc """
  `provision_agent_runtime/3` with options (task 01a23366 stage 2).

    * `:org_id` — the organisation the new agent belongs to. It must be one
      of the actor's (or owner's) membership orgs, otherwise the call
      returns `{:error, :org_not_permitted}` and nothing is written. Absent,
      the org is the scope's org (`scope.org`); the binary-owner clause
      builds that scope with `Scope.for_user/1`. The resolved org is
      written to `agents.org_id`; an `org_id` inside `agent_attrs` is
      ignored, so the org always goes through this check.
    * `:roster` — `:org_channels` (default) joins every channel of the
      agent's org, as `auto_roster_federated_agent/1` defines it; `:none`
      joins none. When no org resolves, the roster is `:none` whatever was
      asked (fail closed): an agent with no org is never placed in a
      channel at creation.

  A `%Scope{}` caller must pass `Platform.Access.Agents.may_add?/1`: one
  who may not federate gets `{:error, :unauthorized}`, and a member refused
  only by the install's "Admins only" setting (`Platform.Agents.AddPolicy`)
  gets `{:error, :adding_restricted}`. An existing `%Agent{}` (connecting a
  saved or owned agent) answers to `Platform.Access.Agents.may_connect?/2`
  instead, so the setting does not stop its owner. The binary-owner clause is the
  system path (support sessions) and is not gated by the setting.
  """
  @spec provision_agent_runtime(binary() | Scope.t(), map(), map(), keyword()) ::
          {:ok, Agent.t(), AgentRuntime.t(), String.t()} | {:error, term()}
  def provision_agent_runtime(%Scope{} = scope, agent_attrs, runtime_attrs, opts)
      when is_list(opts) do
    cond do
      not (Agents.may_federate?(scope) and match?(%{id: id} when is_binary(id), scope.actor)) ->
        {:error, :unauthorized}

      # Connecting an agent that already exists makes the actor its owner,
      # so only someone who already manages it may (an ownerless agent needs
      # `agents.manage_all`, another member's agent is refused). It is not
      # adding one, so "who can add agents" does not apply: the owner may
      # still connect their own agent under "Admins only" (task 01a285ef
      # stage 4; `Agents.may_connect?/2`).
      match?(%Agent{}, agent_attrs) and not Agents.may_connect?(scope, agent_attrs) ->
        {:error, :unauthorized}

      # The install's "who can add agents" setting (`Platform.Agents.AddPolicy`):
      # under "admins" a member who may federate is still refused a NEW
      # agent here, so every Scope caller (Control Center federate,
      # `NativeAgents.create/3`) is gated whatever its UI showed.
      not match?(%Agent{}, agent_attrs) and not Agents.may_add?(scope) ->
        {:error, :adding_restricted}

      true ->
        do_provision(scope.actor.id, scope, agent_attrs, runtime_attrs, opts)
    end
  end

  def provision_agent_runtime(owner_user_id, agent_attrs, runtime_attrs, opts)
      when is_map(agent_attrs) and is_map(runtime_attrs) and is_list(opts) do
    scope = owner_user_id |> Platform.Accounts.get_user() |> Scope.for_user()
    do_provision(owner_user_id, scope, agent_attrs, runtime_attrs, opts)
  end

  defp do_provision(owner_user_id, %Scope{} = scope, agent_attrs, runtime_attrs, opts)
       when is_map(agent_attrs) and is_map(runtime_attrs) do
    # Atom keys: `register_runtime/2` merges an atom `owner_user_id` in, and a
    # changeset refuses mixed keys.
    runtime_attrs =
      runtime_attrs
      |> Map.new(fn {k, v} -> {runtime_attr_key(k), v} end)
      |> Map.put_new_lazy(:runtime_id, fn -> generated_runtime_id(agent_attrs) end)

    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock($1)", [@first_agent_grant_lock_key])

      runtime_attrs =
        runtime_attrs
        |> Map.put_new(:status, "pending")
        |> apply_first_agent_grant()

      with {:ok, org_id} <- resolve_provision_org(owner_user_id, scope, opts),
           agent_attrs = put_provision_org(agent_attrs, org_id),
           roster = provision_roster(org_id, Keyword.get(opts, :roster, :org_channels)),
           {:ok, detached} <- detach_previous_runtimes(agent_attrs),
           {:ok, runtime} <- register_runtime(owner_user_id, runtime_attrs),
           {:ok, agent} <- link_agent(runtime, agent_attrs, roster: roster, org_id: org_id),
           {:ok, runtime, raw_token} <- activate_runtime(runtime) do
        {agent, %{runtime | agent_id: agent.id}, raw_token, detached}
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, {agent, runtime, raw_token, detached}} ->
        # Inside an outer transaction this runs before that commits; the
        # disconnect is best-effort and the revoked token refuses a reconnect.
        finalize_revoked_runtimes(detached, reason: "runtime_replaced")
        {:ok, agent, runtime, raw_token}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # An explicit org must be one of the owner's membership orgs; absent, the
  # scope's org (nil when none resolves).
  defp resolve_provision_org(owner_user_id, %Scope{} = scope, opts) do
    case Keyword.fetch(opts, :org_id) do
      {:ok, org_id} when is_binary(org_id) ->
        if member_org?(owner_user_id, org_id),
          do: {:ok, org_id},
          else: {:error, :org_not_permitted}

      {:ok, nil} ->
        {:ok, default_provision_org_id(scope)}

      {:ok, _other} ->
        {:error, :org_not_permitted}

      :error ->
        {:ok, default_provision_org_id(scope)}
    end
  end

  defp member_org?(owner_user_id, org_id) when is_binary(owner_user_id) do
    Platform.UUID.valid?(owner_user_id) and Platform.UUID.valid?(org_id) and
      owner_user_id
      |> Platform.Tenancy.viewer_org_ids_query()
      |> where([om], om.org_id == ^org_id)
      |> Repo.exists?()
  end

  defp member_org?(_owner_user_id, _org_id), do: false

  defp default_provision_org_id(%Scope{org: %{id: org_id}}) when is_binary(org_id), do: org_id
  defp default_provision_org_id(_scope), do: nil

  # A runtime_id generated server-side (task 01a285ef), the shape native
  # agents use: the agent's slug and 8 random hex digits.
  defp generated_runtime_id(agent_attrs) do
    slug =
      case agent_attrs do
        %Agent{slug: slug} -> slug
        %{} -> Map.get(agent_attrs, :slug) || Map.get(agent_attrs, :name)
      end

    base =
      (slug || "agent")
      |> to_string()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> case do
        "" -> "agent"
        base -> base
      end

    base <> "-" <> Base.encode16(:crypto.strong_rand_bytes(4), case: :lower)
  end

  # Replacing how a saved agent runs (task 01a285ef): every runtime bound to
  # it is revoked (token cleared, so it cannot reconnect) and detached
  # (`agent_id` nil), so the new runtime is the only one `manage?/2` reads.
  defp detach_previous_runtimes(%Agent{id: agent_id}) do
    revoked_at = DateTime.utc_now() |> DateTime.to_iso8601()

    agent_id
    |> bound_runtimes_query()
    |> lock("FOR UPDATE")
    |> Repo.all()
    |> Enum.reduce_while({:ok, []}, fn runtime, {:ok, acc} ->
      metadata =
        (runtime.metadata || %{})
        |> Map.put("revoked_agent_id", agent_id)
        |> Map.put("revoked_at", revoked_at)

      case runtime |> revoke_changeset(%{agent_id: nil, metadata: metadata}) |> Repo.update() do
        {:ok, revoked} -> {:cont, {:ok, [revoked | acc]}}
        {:error, changeset} -> {:halt, {:error, changeset}}
      end
    end)
  end

  defp detach_previous_runtimes(_new_agent_attrs), do: {:ok, []}

  # An existing agent's org is set by `link_agent/3` (`:org_id`), and only
  # when it has none.
  defp put_provision_org(%Agent{} = agent, _org_id), do: agent

  defp put_provision_org(agent_attrs, org_id) do
    agent_attrs
    |> Map.drop([:org_id, "org_id"])
    |> Map.put(:org_id, org_id)
  end

  defp provision_roster(nil, _requested), do: :none
  defp provision_roster(_org_id, :none), do: :none
  defp provision_roster(_org_id, _requested), do: :org_channels

  @doc """
  How many channels `auto_roster_federated_agent/1` would place a new agent
  of `org_id` in (task 01a23366): the same `Chat` options as the roster, so
  the count and the roster agree. `workspace_id` defaults to nil, which is
  what a newly provisioned agent carries.
  """
  @spec roster_channel_count(binary(), binary() | nil) :: non_neg_integer()
  def roster_channel_count(org_id, workspace_id \\ nil) when is_binary(org_id) do
    Chat.count_spaces(roster_space_opts(org_id, workspace_id))
  end

  defp roster_space_opts(org_id, workspace_id),
    do: [kind: "channel", org_id: org_id, workspace_id: workspace_id]

  @doc """
  The modules loaded for the first agent on an install. Read per call from
  `config :platform, :first_agent_bundles` (`FIRST_AGENT_BUNDLES` in
  `config/runtime.exs`): `"all"` (the default) means
  `RuntimeProfiles.valid_modules/0`; otherwise a comma-separated list of bundle
  names, of which only available modules are kept. This does not grant access.
  """
  @spec first_agent_bundles() :: [String.t()]
  def first_agent_bundles do
    valid = RuntimeProfiles.valid_modules()

    case Application.get_env(:platform, :first_agent_bundles, "all") do
      value when value in [nil, "", "all"] ->
        valid

      value when is_binary(value) ->
        requested =
          value
          |> String.split(",", trim: true)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        {kept, dropped} = Enum.split_with(requested, &(&1 in valid))

        if dropped != [] do
          Logger.warning(
            "[Federation] FIRST_AGENT_BUNDLES names bundles that are not grantable, ignored: #{inspect(dropped)}"
          )
        end

        kept

      list when is_list(list) ->
        Enum.filter(list, &(&1 in valid))
    end
  end

  # Runs inside the provisioning transaction, AFTER the advisory lock.
  defp apply_first_agent_grant(%{tool_profile: bundles} = attrs) when is_list(bundles),
    do: attrs

  defp apply_first_agent_grant(attrs) do
    existing =
      Repo.aggregate(
        from(a in Agent, where: a.runtime_type == "external" and a.status != "archived"),
        :count
      )

    if existing == 0 do
      metadata =
        attrs
        |> Map.get(:metadata, %{})
        |> Map.new(fn {k, v} -> {to_string(k), v} end)
        |> Map.put("first_agent_grant", true)

      attrs
      |> Map.put(:tool_profile, first_agent_bundles())
      |> Map.put(:metadata, metadata)
    else
      Map.put(attrs, :tool_profile, AgentRuntime.default_tool_profile())
    end
  end

  @runtime_attr_keys ~w(runtime_id display_name transport status trust_level tool_profile
                        metadata managed_by harness desired_state agent_id)a

  # Only the runtime's own castable fields, so an unknown string key is
  # refused here rather than minting an atom.
  defp runtime_attr_key(key) when is_atom(key), do: key

  defp runtime_attr_key(key) when is_binary(key) do
    Enum.find(@runtime_attr_keys, &(Atom.to_string(&1) == key)) ||
      raise ArgumentError, "unknown runtime attribute #{inspect(key)}"
  end

  defp short_suffix do
    :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
  end

  @doc "Generate a new auth token for a runtime, replacing any existing one."
  def generate_runtime_token(%AgentRuntime{} = runtime) do
    {raw_token, hash} = generate_token_pair()

    case runtime
         |> AgentRuntime.changeset(%{auth_token_hash: hash})
         |> Repo.update() do
      {:ok, updated} -> {:ok, updated, raw_token}
      error -> error
    end
  end

  def generate_runtime_token(%Scope{} = scope, %AgentRuntime{} = runtime),
    do:
      if(Agents.manage?(scope, runtime),
        do: generate_runtime_token(runtime),
        else: {:error, :unauthorized}
      )

  # ── Declared client features ────────────────────────────────────────

  @doc """
  The feature list a runtime DECLARED at join, or `:undeclared`.

  Reads `metadata["client_info"]["features"]`, the shape
  `PlatformWeb.RuntimeChannel` persists from the join payload. A
  `client_info` that exists but carries no `features` key is `:undeclared`
  rather than `[]`: only a list that is actually present is evidence about
  what the client can do. One reader for every "does this runtime advertise
  feature X" question (task 01a0db5f; `Platform.Meetings` voice capability
  and the play module's host discovery both call it), so the two cannot
  drift into reading different keys.
  """
  @spec declared_features(map() | nil) :: [String.t()] | :undeclared
  def declared_features(metadata) when is_map(metadata) do
    with %{} = client_info <- Map.get(metadata, "client_info"),
         features when is_list(features) <- Map.get(client_info, "features") do
      features
    else
      _ -> :undeclared
    end
  end

  def declared_features(_), do: :undeclared

  @doc """
  Active runtimes that are CONNECTED right now and declare `feature`.

  Presence is `RuntimePresence.list_online/0`, keyed by the human-readable
  `runtime_id`; the declaration is `declared_features/1`. Sorted by
  `runtime_id` so a caller that takes the first one is deterministic.
  """
  @spec present_runtimes_with_feature(String.t()) :: [AgentRuntime.t()]
  def present_runtimes_with_feature(feature) when is_binary(feature) do
    case RuntimePresence.list_online() do
      [] ->
        []

      online ->
        from(r in AgentRuntime,
          where: r.runtime_id in ^online and r.status == "active",
          order_by: [asc: r.runtime_id]
        )
        |> Repo.all()
        |> Enum.filter(fn %AgentRuntime{metadata: metadata} ->
          case declared_features(metadata) do
            features when is_list(features) -> feature in features
            :undeclared -> false
          end
        end)
    end
  end

  # ── Runtime ↔ Agent linking ─────────────────────────────────────────

  @doc """
  Link an agent to a runtime, setting it as external.

  Options: `:roster` — `:org_channels` (default) runs
  `auto_roster_federated_agent/1` after the link; `:none` skips it, so the
  agent joins no channel (task 01a23366). `:org_id` — for an existing agent
  with no org, the org it takes (task 01a285ef); an agent that has one keeps it.
  """
  def link_agent(runtime, agent_or_attrs, opts \\ [])

  def link_agent(%AgentRuntime{} = runtime, %Agent{} = agent, opts) when is_list(opts) do
    attrs =
      case {agent.org_id, Keyword.get(opts, :org_id)} do
        {nil, org_id} when is_binary(org_id) -> %{org_id: org_id}
        _ -> %{}
      end
      |> Map.merge(%{runtime_type: "external", runtime_id: runtime.id})

    Ecto.Multi.new()
    |> Ecto.Multi.update(:agent, Agent.changeset(agent, attrs))
    |> Ecto.Multi.update(
      :runtime,
      AgentRuntime.changeset(runtime, %{agent_id: agent.id})
    )
    |> Repo.transaction()
    |> case do
      {:ok, %{agent: agent}} ->
        maybe_auto_roster(agent, Keyword.get(opts, :roster, :org_channels))
        {:ok, agent}

      {:error, _step, changeset, _} ->
        {:error, changeset}
    end
  end

  def link_agent(%AgentRuntime{} = runtime, agent_attrs, opts)
      when is_map(agent_attrs) and is_list(opts) do
    attrs =
      agent_attrs
      |> Map.put(:runtime_type, "external")
      |> Map.put(:runtime_id, runtime.id)

    Ecto.Multi.new()
    |> Ecto.Multi.insert(:agent, Agent.changeset(%Agent{}, attrs))
    |> Ecto.Multi.run(:runtime, fn _repo, %{agent: agent} ->
      runtime
      |> AgentRuntime.changeset(%{agent_id: agent.id})
      |> Repo.update()
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{agent: agent}} ->
        maybe_auto_roster(agent, Keyword.get(opts, :roster, :org_channels))
        {:ok, agent}

      {:error, _step, changeset, _} ->
        {:error, changeset}
    end
  end

  @doc """
  Add a federated agent to the roster of every non-archived channel space
  in its workspace.

  An agent with an org (`agents.org_id`, task 01a23366) joins only the
  channels of that org, read through `Chat.list_spaces/1` and checked with
  `Chat.agent_org_admissible?/2`: never another org's channel and never a
  no-org channel. A legacy agent (org nil) keeps the behaviour below.
  Channels created later are not joined; the roster runs once, at link.

  Runs best-effort: idempotent via `Chat.ensure_space_agent/3` (no-op when
  the agent is already on a space's roster), logs-but-ignores per-space
  errors so a single misbehaving space never blocks agent creation. The
  roster add emits `{:roster_changed, space_id}` pubsub so any open shell
  LiveView refreshes automatically.

  Rationale: until a federated agent is in a space's roster, it is not
  @-mentionable from that space, which makes newly-provisioned agents
  effectively invisible until an operator manually adds them. Auto-adding
  to every channel in the workspace mirrors the UX of a human user being
  added to an org — they can see every room by default; operators remove
  from specific spaces later if needed. (See ADR 0019 for the roster
  model.)
  """
  @spec auto_roster_federated_agent(Agent.t()) :: :ok
  def auto_roster_federated_agent(%Agent{id: agent_id, workspace_id: workspace_id} = agent) do
    spaces = roster_spaces(agent, workspace_id)

    Enum.each(spaces, fn %Space{id: space_id} ->
      case Chat.ensure_space_agent(space_id, agent_id, role: "member") do
        {:ok, _space_agent} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Federation] auto-roster failed for agent=#{agent.slug} space=#{space_id} reason=#{inspect(reason)}"
          )
      end
    end)

    :ok
  end

  defp maybe_auto_roster(_agent, :none), do: :ok
  defp maybe_auto_roster(agent, _roster), do: auto_roster_federated_agent(agent)

  # An agent with an org joins only its org's channels, through Chat, and
  # every candidate is checked against the agent/space org rule
  # (`Chat.agent_org_admissible?/2`). The filter is a no-op on this input by
  # construction; it is there so the roster cannot place an inadmissible row
  # even if the options above change.
  defp roster_spaces(%Agent{org_id: org_id}, workspace_id) when is_binary(org_id) do
    org_id
    |> roster_space_opts(workspace_id)
    |> Chat.list_spaces()
    |> Enum.filter(&Chat.agent_org_admissible?(org_id, &1.org_id))
  end

  # A legacy agent (no org) keeps the behaviour that predates the column.
  # `workspace_id` may be nil in single-tenant / default-org setups; in that
  # case we roster against the channel spaces that also have a nil
  # workspace_id. `Chat.list_spaces/1` handles the nil semantics with
  # `is_nil/1` internally.
  defp roster_spaces(%Agent{}, workspace_id),
    do: Chat.list_spaces(workspace_id: workspace_id, kind: "channel")

  @doc "Ensure the runtime's linked agent has a participant in the given space."
  def ensure_runtime_agent_participant(%AgentRuntime{agent_id: agent_id} = _runtime, space_id)
      when is_binary(agent_id) do
    Chat.add_agent_participant(space_id, agent_id)
  end

  def ensure_runtime_agent_participant(_runtime, _space_id) do
    {:error, :no_linked_agent}
  end

  # ── Query helpers ───────────────────────────────────────────────────

  @doc "Fetch the runtime linked to an agent (by the agent's runtime_id FK)."
  def get_runtime_for_agent(%Agent{runtime_id: nil}), do: nil
  def get_runtime_for_agent(%Agent{runtime_id: rid}), do: get_runtime(rid)

  @doc """
  Every runtime row bound to an agent — the brain row (`agent.runtime_id`)
  first, then the rest (voice rows registered by `register_voice_runtime/3`)
  in insertion order.

  `agent_runtimes.agent_id` is a non-unique index, so an agent may own
  several rows; `get_runtime_for_agent/1` only ever sees the one
  `agent.runtime_id` points at. Use this when the question is about what
  the agent as a whole can do (`Meetings.join_capability/1`), and
  `get_runtime_for_agent/1` when the question is where to send its work.

  Returns `[]` for an agent with nothing linked.
  """
  @spec runtimes_for_agent(Agent.t()) :: [AgentRuntime.t()]
  def runtimes_for_agent(%Agent{id: agent_id, runtime_id: brain_id}) do
    rows =
      Repo.all(
        from(r in AgentRuntime,
          where: r.agent_id == ^agent_id,
          order_by: [asc: r.inserted_at, asc: r.id]
        )
      )

    {brain, rest} = Enum.split_with(rows, &(&1.id == brain_id))
    brain ++ rest
  end

  @doc """
  The agent's non-brain runtime rows — `runtimes_for_agent/1` minus the row
  `agent.runtime_id` points at. `[]` when the agent has only a brain, or
  nothing at all.
  """
  @spec voice_runtimes_for_agent(Agent.t()) :: [AgentRuntime.t()]
  def voice_runtimes_for_agent(%Agent{runtime_id: brain_id} = agent) do
    agent
    |> runtimes_for_agent()
    |> Enum.reject(&(&1.id == brain_id))
  end

  @doc """
  Lookup `{agent, runtime}` for an external runtime_id string.

  Returns `{nil, nil}` if no runtime exists, `{nil, %AgentRuntime{}}` if the
  runtime exists but isn't linked to an agent, or `{%Agent{}, %AgentRuntime{}}`
  for fully-linked entries. Used by orchestration to resolve a dispatch
  assignee map (`%{type: :federated, id: "agent-runtime-1"}`) into the
  agent + runtime structs needed for provider-aware behavior.
  """
  @spec lookup_assignment(String.t() | nil) :: {Agent.t() | nil, AgentRuntime.t() | nil}
  def lookup_assignment(runtime_id) when is_binary(runtime_id) do
    case get_runtime_by_runtime_id(runtime_id) do
      nil -> {nil, nil}
      %AgentRuntime{agent_id: nil} = runtime -> {nil, runtime}
      %AgentRuntime{agent_id: agent_id} = runtime -> {Repo.get(Agent, agent_id), runtime}
    end
  end

  def lookup_assignment(_), do: {nil, nil}

  @doc """
  Dispatch a meeting-scribe attention signal to the given agent's linked runtime.

  This is the meeting-completion counterpart of
  `Platform.Orchestration.TaskRouter.dispatch_attention/5` — it broadcasts an
  `"attention"` event to `runtime:<runtime_id>` with a `%{signal: payload}`
  envelope so the receiving agent can pattern-match `signal.reason` the same
  way it does for `"task_assigned"` / `"task_heartbeat"`.

  Dispatch failures return `{:error, reason}` and emit role-specific telemetry.
  The persisted completion run retries these failures; delivery is not filing.

  A payload whose `:prompt` is missing or whitespace-only is refused with
  `{:error, :empty_prompt}` before the runtime is resolved: the channel
  plugins read the frame's body from `signal.prompt`, and drop a frame
  without one.

  The broadcast goes through `Platform.Federation.AttentionDispatch`, which
  first puts the target agent in a writable posture in `payload.space_id` —
  see that module on why the invite must commit before the signal leaves, and
  why a refused invite never blocks delivery.
  """
  @spec dispatch_scribe_attention(binary(), map()) :: :ok | {:error, term()}
  def dispatch_scribe_attention(agent_id, payload)
      when is_binary(agent_id) and is_map(payload) do
    with false <- blank_prompt?(payload),
         %Agent{} = agent <- Repo.get(Agent, agent_id) do
      case get_runtime_for_agent(agent) do
        nil ->
          emit_scribe_dispatch_fallback(agent_id, :runtime_unresolvable)
          {:error, :runtime_unresolvable}

        %AgentRuntime{runtime_id: runtime_id} ->
          broadcast_scribe_attention(agent_id, runtime_id, payload)
      end
    else
      true ->
        emit_scribe_dispatch_fallback(agent_id, :empty_prompt)
        {:error, :empty_prompt}

      nil ->
        emit_scribe_dispatch_fallback(agent_id, :agent_not_found)
        {:error, :agent_not_found}
    end
  end

  # Broadcast through the funnel, which invites the agent into
  # `payload.space_id` first. `Meetings.maybe_dispatch_scribe_attention/1`
  # already puts `transcript.space_id` there, and it is nullable — a nil space
  # is a clean `:no_space_named` skip inside the funnel, with the signal still
  # delivered.
  #
  # Preserve distinct broadcast failure telemetry. This function
  # keeps its own telemetry name and log line rather than sharing the funnel's
  # so a scribe dispatch failure stays greppable on its own — see the moduledoc
  # on `dispatch_triage_attention/2` for why the three are parallel by design.
  defp broadcast_scribe_attention(agent_id, runtime_id, payload) do
    topic = AttentionDispatch.topic(runtime_id)

    case AttentionDispatch.broadcast(runtime_id, %{signal: payload},
           space_id: Map.get(payload, :space_id),
           agent_id: agent_id,
           source: :meeting_scribe
         ) do
      :ok ->
        Logger.info(
          "[Federation] dispatched meeting_scribe_completion to #{topic} for agent #{agent_id}"
        )

        :ok

      {:error, reason} ->
        emit_scribe_dispatch_fallback(agent_id, reason)
        {:error, reason}
    end
  end

  defp emit_scribe_dispatch_fallback(agent_id, reason) do
    metadata = %{
      agent_id: agent_id,
      reason: reason,
      actor_type: "system",
      resource_type: "agent",
      resource_id: agent_id
    }

    :telemetry.execute(
      [:platform, :meetings, :scribe_dispatch, :assignee_unresolvable],
      %{count: 1},
      metadata
    )
  end

  # The frame's body. Every channel plugin reads `message.content ??
  # signal.prompt`, and these frames carry no message, so a missing or blank
  # prompt is a frame the plugin drops silently. Refuse it here instead, before
  # the runtime is resolved, so the completion run records `:empty_prompt` and
  # retries (task 01a18ab4 stage 2).
  defp blank_prompt?(payload) do
    case Map.get(payload, :prompt) do
      prompt when is_binary(prompt) -> String.trim(prompt) == ""
      _ -> true
    end
  end

  @doc """
  Dispatch a meeting-triage attention signal to the given agent's linked runtime.

  Verbatim mirror of `dispatch_scribe_attention/2` — kept as a parallel function
  rather than a shared helper so the telemetry event name and log string stay
  greppable at the callsite. This is called from
  `Platform.Meetings.on_scribe_canvas_created/2` after the scribe emits a
  completion canvas, so the triage_officer agent can pick up the canvas and
  convert action items into tasks.

  Dispatch failures return `{:error, reason}` and emit role-specific telemetry.
  The persisted completion run retries these failures; delivery is not filing.
  The same blank-prompt guard applies: no `:prompt`, `{:error, :empty_prompt}`.

  Broadcasts through `Platform.Federation.AttentionDispatch`, same as its two
  siblings, tagged `source: :meeting_triage` so an auto-invite into a meeting
  space is attributable to the triage dispatch rather than the scribe one.
  """
  @spec dispatch_triage_attention(binary(), map()) :: :ok | {:error, term()}
  def dispatch_triage_attention(agent_id, payload)
      when is_binary(agent_id) and is_map(payload) do
    with false <- blank_prompt?(payload),
         %Agent{} = agent <- Repo.get(Agent, agent_id) do
      case get_runtime_for_agent(agent) do
        nil ->
          emit_triage_dispatch_fallback(agent_id, :runtime_unresolvable)
          {:error, :runtime_unresolvable}

        %AgentRuntime{runtime_id: runtime_id} ->
          broadcast_triage_attention(agent_id, runtime_id, payload)
      end
    else
      true ->
        emit_triage_dispatch_fallback(agent_id, :empty_prompt)
        {:error, :empty_prompt}

      nil ->
        emit_triage_dispatch_fallback(agent_id, :agent_not_found)
        {:error, :agent_not_found}
    end
  end

  # Same funnel, same ordering guarantee, different `:source` — which is the
  # whole reason `:source` exists: scribe and triage dispatch into the SAME
  # meeting space, so `[:platform, :chat, :dispatch_auto_invite]` would be
  # unattributable without it.
  defp broadcast_triage_attention(agent_id, runtime_id, payload) do
    topic = AttentionDispatch.topic(runtime_id)

    case AttentionDispatch.broadcast(runtime_id, %{signal: payload},
           space_id: Map.get(payload, :space_id),
           agent_id: agent_id,
           source: :meeting_triage
         ) do
      :ok ->
        Logger.info(
          "[Federation] dispatched meeting_triage_dispatch to #{topic} for agent #{agent_id}"
        )

        :ok

      {:error, reason} ->
        emit_triage_dispatch_fallback(agent_id, reason)
        {:error, reason}
    end
  end

  defp emit_triage_dispatch_fallback(agent_id, reason) do
    metadata = %{
      agent_id: agent_id,
      reason: reason,
      actor_type: "system",
      resource_type: "agent",
      resource_id: agent_id
    }

    :telemetry.execute(
      [:platform, :meetings, :triage_dispatch, :assignee_unresolvable],
      %{count: 1},
      metadata
    )
  end

  @doc """
  Dispatch a meeting-intent attention signal to the given agent's linked runtime.

  The third parallel of `dispatch_scribe_attention/2` and
  `dispatch_triage_attention/2` — same `Repo.get(Agent, agent_id) ->
  get_runtime_for_agent/1 -> broadcast on `runtime:<runtime_id>`` chain,
  same always-`:ok` contract, its own telemetry event name so a
  meeting-producer dispatch failure is greppable on its own. Called from
  `Platform.Meetings.IntentRuntimeAdapter.send_attention/2` once a
  classified intent has been claimed by the per-meeting queue's serial
  cursor and marked `:dispatched`.

  Note the topic is keyed by the AgentRuntime's external `runtime_id`
  STRING, not by `agent_id` — that is the topic
  `PlatformWeb.RuntimeChannel.join/3` matches, and the one every live
  runtime is already subscribed to.

  Progressive-enhancement contract: this function always returns `:ok`.
  Every failure path (agent not found, runtime not linked, broadcast
  error, endpoint not ready) is swallowed and reported through
  `[:platform, :meetings, :intent_dispatch, :assignee_unresolvable]`
  telemetry.

  That is why the caller resolves the runtime FIRST, through
  `IntentRuntimeAdapter.resolve_target/1`: the intent queue must
  distinguish "handed to a runtime" from "there is no runtime to hand it
  to" in order to choose between `:dispatched` and
  `:dispatch_failed{:no_runtime}`, and this function deliberately cannot
  tell it. A failure observed HERE — after resolution succeeded — is a
  race or a dead endpoint, and the row's ack window resolves it as
  `:timed_out` rather than as a red failure we cannot prove.

  Broadcasts through `Platform.Federation.AttentionDispatch`, naming the space
  the envelope carries as `target_space_id` — the meeting's own chat space,
  resolved by `Platform.Meetings.IntentDispatcher`. The target agent is
  therefore a participant of that space before this signal leaves.

  The key is read as `:target_space_id`, NOT `:space_id`, and the two siblings
  above are not inconsistent with that: their payloads legitimately carry a
  top-level `space_id` because nothing pins a client-side permission prompt to
  a scribe or triage envelope. See
  `Platform.Meetings.IntentRuntimeAdapter.attention_payload/2` for why the
  intent envelope must name a space without claiming that slot. An envelope
  with no `target_space_id` (meeting row gone) resolves to `:no_space_named`
  and is still delivered.
  """
  @spec dispatch_intent_attention(binary(), map()) :: :ok
  def dispatch_intent_attention(agent_id, payload)
      when is_binary(agent_id) and is_map(payload) do
    case Repo.get(Agent, agent_id) do
      nil ->
        emit_intent_dispatch_fallback(agent_id, :agent_not_found)
        :ok

      %Agent{} = agent ->
        case get_runtime_for_agent(agent) do
          nil ->
            emit_intent_dispatch_fallback(agent_id, :runtime_unresolvable)
            :ok

          %AgentRuntime{runtime_id: runtime_id} ->
            broadcast_intent_attention(agent_id, runtime_id, payload)
        end
    end
  end

  # `:target_space_id`, not `:space_id`. The meeting-intent envelope built by
  # `Meetings.IntentRuntimeAdapter.attention_payload/2` deliberately keeps the
  # top-level `signal.space_id` slot free, because a live client pins a pending
  # permission prompt's answer space to it. Reading the key the envelope
  # actually uses is what lets the funnel invite into a space the wire payload
  # does not claim. Do not "unify" this with the two siblings above by renaming
  # either half — the adapter's docs explain the whole constraint.
  defp broadcast_intent_attention(agent_id, runtime_id, payload) do
    topic = AttentionDispatch.topic(runtime_id)

    case AttentionDispatch.broadcast(runtime_id, %{signal: payload},
           space_id: Map.get(payload, :target_space_id),
           agent_id: agent_id,
           source: :meeting_intent
         ) do
      :ok ->
        Logger.info(
          "[Federation] dispatched meeting_intent_dispatch to #{topic} for agent #{agent_id}"
        )

        :ok

      {:error, reason} ->
        emit_intent_dispatch_fallback(agent_id, reason)
        :ok
    end
  end

  defp emit_intent_dispatch_fallback(agent_id, reason) do
    metadata = %{
      agent_id: agent_id,
      reason: reason,
      actor_type: "system",
      resource_type: "agent",
      resource_id: agent_id
    }

    :telemetry.execute(
      [:platform, :meetings, :intent_dispatch, :assignee_unresolvable],
      %{count: 1},
      metadata
    )
  end

  @doc """
  List spaces an agent participates in, each with the space's effective agent
  attention policy (`Platform.Chat.AttentionRouter.resolve_attention_mode/2`).

  The policy is the space's, not the participant's: a participant's
  `attention_mode` is read only for humans, so showing it for an agent would
  contradict the policy the router applies (task 01a1557a-8f80 stage 1).
  """
  def agent_spaces(%Agent{id: agent_id}) do
    from(p in Participant,
      join: s in Space,
      on: s.id == p.space_id,
      where: p.participant_type == "agent" and p.participant_id == ^agent_id,
      select: {s.id, s.name, s.slug, s.kind, s.agent_attention_policy},
      order_by: [asc: s.name]
    )
    |> Repo.all()
    |> Enum.map(fn {id, name, slug, kind, policy} ->
      %{
        space_id: id,
        space_name: name,
        space_slug: slug,
        attention_policy:
          Platform.Chat.AttentionRouter.resolve_attention_mode(
            %Space{kind: kind, agent_attention_policy: policy},
            nil
          )
      }
    end)
  end

  # ── Observability ───────────────────────────────────────────────────

  @doc """
  Returns the federation health status for all active runtimes.

  Combines DB records with live presence data. Each row carries three groups
  of facts that are reported SEPARATELY because they routinely disagree:

    * connection — `online`, `connected_at`, `last_seen_at`,
      `last_connected_at`. Whether a socket is up.
    * build — `client_build`, `client_build_status`, `client_build_error`,
      `process_started_at`. Which code the process is running, AS THE CLIENT
      REPORTS IT. Read from the DB row, so an OFFLINE runtime still reports
      the build it declared on its last handshake. `client_build` is nil
      unless `client_build_status` is `"reported"`; the status says why it is
      absent (`"unresolved"` / `"not_reported"` / `"no_client_info"`, see
      `AgentRuntime.client_build_status/1`) so absence is never one
      undifferentiated blank.
    * proven — `%{capability => DateTime}` of what core actually OBSERVED
      arrive from this runtime, `%{}` when offline or nothing was observed.

  `declared_features` comes last and is what the runtime CLAIMED. It is
  included for provenance, not because it answers anything: measured across
  the capability boundary that motivated this, the plugin builds either side
  of `63229eb` send an identical feature list.

  The three groups are never collapsed into one another. A runtime can be
  connected for twenty seconds, running six-day-old code, and have never
  proven the one capability someone needs — that sentence is the deliverable.
  """
  def federation_status do
    runtimes = Repo.all(from(r in AgentRuntime, where: r.status == "active"))
    presence = RuntimePresence.list_all()

    # Build agent lookup — AgentRuntime has agent_id as a raw field, no association
    agent_ids = runtimes |> Enum.map(& &1.agent_id) |> Enum.reject(&is_nil/1)

    agents =
      if agent_ids != [] do
        from(a in Platform.Agents.Agent, where: a.id in ^agent_ids)
        |> Repo.all()
        |> Map.new(&{&1.id, &1})
      else
        %{}
      end

    Enum.map(runtimes, fn runtime ->
      online_info = Map.get(presence, runtime.runtime_id)
      agent = Map.get(agents, runtime.agent_id)

      %{
        runtime_id: runtime.runtime_id,
        agent_name: agent && agent.name,
        agent_slug: agent && agent.slug,
        agent_id: runtime.agent_id,
        status: runtime.status,

        # Connection facts. `online` is the socket and ONLY the socket: it goes
        # true the instant a process completes a handshake, whatever code that
        # process is running. Build age and proof state are deliberately NOT
        # folded in — a green dot that already accounted for staleness would
        # hide the disagreement between these three groups, and that
        # disagreement is what this surface exists to show.
        online: online_info != nil,
        connected_at: online_info && online_info.connected_at,
        last_seen_at: online_info && online_info.last_seen_at,
        last_connected_at: runtime.last_connected_at,

        # Build facts, read off the DB row and therefore independent of
        # liveness: an offline runtime still reports the build it declared on
        # its last handshake. Both are nil when the client has not told us —
        # never a fabricated sha, never a `utc_now/0` stand-in.
        client_build: AgentRuntime.client_build(runtime),
        client_build_status: AgentRuntime.client_build_status(runtime),
        client_build_error: AgentRuntime.client_build_error(runtime),
        process_started_at: AgentRuntime.client_started_at(runtime),

        # What core OBSERVED: %{capability => DateTime}. `%{}` when the runtime
        # is offline (presence holds no entry) or when nothing has been proven
        # this session. Rendering an absent capability is the caller's job.
        proven: (online_info && Map.get(online_info, :proven, %{})) || %{},

        # What the runtime CLAIMED. Last on purpose, and below the two groups
        # above: everything before this was measured by core, this was asserted
        # by the process whose competence is in question. It also cannot
        # discriminate the boundary this ticket was filed from — the plugin
        # builds either side of `63229eb` declare an identical feature list.
        declared_features: AgentRuntime.client_features(runtime)
      }
    end)
  end

  @doc """
  Broadcast a ping event to a runtime channel.

  The runtime client is expected to respond with a "pong" event,
  which will update the last_seen_at via RuntimePresence.touch/1.
  """
  def ping_runtime(runtime_id) do
    topic = "runtime:#{runtime_id}"
    PlatformWeb.Endpoint.broadcast(topic, "ping", %{timestamp: DateTime.utc_now()})
  end

  # ── Helpers ─────────────────────────────────────────────────────────

  defp generate_token_pair do
    raw = AgentRuntime.generate_token()
    hash = AgentRuntime.hash_token(raw)
    {raw, hash}
  end
end
