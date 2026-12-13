defmodule Platform.Social.AnalyticsSync do
  @moduledoc """
  Bounded analytics polling, disabled outside production unless opted in.
  A locked SyncState row serializes each org across workers. Each request,
  absolute snapshots and cursor/checkpoint commit together; a crash rolls
  them all back. Capture the feed cursor BEFORE the historical baseline.

  Analytics postId differs from publisher latePostId. Only a matching
  baseline can establish analytics_external_id. Delta requires this ID, platform post, account, profile and org. Feed
  order wins even when syncedAt goes backwards. Empty pages persist both
  nextCursor and the prior request position, replayed for settling writes.
  Retry deadlines survive restarts, with no immediate network retry.
  """
  use GenServer
  require Logger
  import Ecto.Query
  alias Platform.BackgroundSweep
  alias Platform.Repo
  alias Platform.Social.{Account, Post, Profile}
  alias Platform.Social.Analytics.{AccountScope, Backoff, SyncState, Zernio}

  @interval 60_000
  @pace 1_100

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  def child_spec(opts),
    do: %{id: Keyword.get(opts, :name, __MODULE__), start: {__MODULE__, :start_link, [opts]}}

  @impl true
  def init(opts) do
    defaults = [start: Application.get_env(:platform, :env) == :prod]
    configured = Keyword.merge(defaults, Application.get_env(:social, :analytics_sync, []))
    opts = Keyword.merge(configured, opts)

    # Delayed (jittered), never immediate: a boot sweep that raises during a
    # database stall crash-loops the worker and spends Social's restart
    # budget (task 01a2522c).
    if opts[:start] == true and Keyword.get(opts, :boot_sweep, true) do
      boot_delay = BackgroundSweep.boot_delay(Keyword.get(opts, :boot_delay_ms, 5_000))
      Process.send_after(self(), :sweep, boot_delay)
    end

    {:ok, opts}
  end

  # The state stays the option list `init/1` returns. A run of failed sweeps
  # is counted under `:sweep_failures`, which a successful sweep removes again.
  @impl true
  def handle_info(:sweep, opts) do
    if opts[:start] == true do
      case BackgroundSweep.run(__MODULE__, fn -> timed_sweep(opts) end, opts[:notify]) do
        {:ok, _} ->
          Process.send_after(self(), :sweep, Keyword.get(opts, :interval_ms, @interval))
          opts = Keyword.delete(opts, :sweep_failures)
          if opts[:notify], do: send(opts[:notify], {:analytics_swept, self()})
          {:noreply, opts}

        {:error, _exception} ->
          failures = Keyword.get(opts, :sweep_failures, 0) + 1

          Process.send_after(
            self(),
            :sweep,
            BackgroundSweep.retry_delay(retry_base(opts), failures)
          )

          {:noreply, Keyword.put(opts, :sweep_failures, failures)}
      end
    else
      if opts[:notify], do: send(opts[:notify], {:analytics_swept, self()})
      {:noreply, opts}
    end
  end

  defp retry_base(opts) do
    case Keyword.get(opts, :retry_base_ms, Keyword.get(opts, :interval_ms, @interval)) do
      ms when is_integer(ms) -> ms
      _ -> @interval
    end
  end

  # Fault seam (task 01a2522c): `:sweep`, a 0-arity function read from this
  # instance's opts only (never app env), replaces the timed sweep body.
  defp timed_sweep(opts) do
    case Keyword.get(opts, :sweep) do
      sweep when is_function(sweep, 0) -> sweep.()
      _ -> sweep_orgs(opts)
    end
  end

  defp sweep_orgs(opts) do
    for org <- connected_orgs() do
      sync_org(org, opts)
      sync_followers(org, opts)
      sync_publications(org, opts)
    end
  end

  defp sync_publications(org_id, opts) do
    Platform.Social.PublicationSync.step(org_id, opts)
  rescue
    error ->
      Logger.error(
        "[Social.AnalyticsSync] publication_step_failed exception=#{inspect(error.__struct__)}"
      )

      {:error, :exception}
  end

  # Only unexpected exceptions from the new follower transaction are isolated.
  # Exits (including supervisor shutdown) are deliberately not caught.
  defp sync_followers(org_id, opts) do
    Platform.Social.FollowerSync.sync_org(org_id, opts)
  rescue
    error ->
      frames =
        Enum.take(__STACKTRACE__, 3)
        |> Enum.map(fn {mod, fun, arity, _} ->
          {mod, fun, if(is_list(arity), do: length(arity), else: arity)}
        end)

      Logger.error(
        "[Social.AnalyticsSync] follower_step_failed org=#{org_id} exception=#{inspect(error.__struct__)} frames=#{inspect(frames)}"
      )

      {:error, :exception}
  end

  @doc "Explicit bounded work for one org; never an ordinary dev/test startup hook."
  def sync_org(org_id, opts \\ []) do
    Enum.reduce_while(1..max(Keyword.get(opts, :max_requests, 10), 1), :ok, fn _, _ ->
      case step(org_id, opts) do
        {:ok, :more} -> {:cont, :ok}
        {:ok, result} -> {:halt, {:ok, result}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp connected_orgs do
    provider = AccountScope.provider_filter()

    Repo.all(
      from(a in Account,
        as: :analytics_account,
        join: p in Profile,
        on: p.id == a.profile_id,
        where: ^provider,
        where:
          a.status == "connected" and is_nil(a.archived_at) and
            not is_nil(a.provider_account_ref) and a.provider_account_ref != "" and
            not is_nil(p.provider_profile_ref) and p.provider_profile_ref != "",
        distinct: true,
        select: p.org_id
      )
    )
  end

  defp posts(org_id) do
    provider = AccountScope.provider_filter()

    from(po in Post,
      join: a in Account,
      as: :analytics_account,
      on: po.account_id == a.id,
      join: p in Profile,
      on: a.profile_id == p.id,
      where: ^provider,
      where:
        p.org_id == ^org_id and a.status == "connected" and
          is_nil(a.archived_at) and po.status == "published" and
          not is_nil(po.external_id) and po.external_id != "" and
          not is_nil(po.platform_post_id) and po.platform_post_id != "" and
          not is_nil(a.provider_account_ref) and a.provider_account_ref != "" and
          not is_nil(p.provider_profile_ref) and p.provider_profile_ref != "",
      select: {po, a, p}
    )
  end

  defp step(org_id, opts) do
    Repo.transaction(
      fn ->
        Repo.insert!(%SyncState{org_id: org_id}, on_conflict: :nothing)
        state = Repo.one!(from(s in SyncState, where: s.org_id == ^org_id, lock: "FOR UPDATE"))

        if state.retry_at && DateTime.compare(state.retry_at, DateTime.utc_now()) == :gt,
          do: :deferred,
          else: do_step(state, opts)
      end,
      timeout: 60_000
    )
  end

  defp do_step(%{cursor: nil} = state, opts) do
    case request(fn -> Zernio.delta() end, opts) do
      {:ok, page} ->
        save(state,
          cursor: page.next_cursor,
          replay_cursor: nil,
          cursor_captured_at: DateTime.utc_now(),
          bootstrap_after_post_id: nil,
          bootstrap_complete: false,
          pending_baseline_ids: [],
          baseline_retry_at: nil,
          retry_at: nil,
          post_refresh_error: nil
        )

        :more

      {:error, reason} ->
        defer(state, reason)
    end
  end

  defp do_step(state, opts) do
    query = posts(state.org_id)

    query =
      if state.bootstrap_complete do
        from([po, _, _] in query,
          where: is_nil(po.analytics_external_id) and po.id not in ^state.pending_baseline_ids
        )
      else
        if state.bootstrap_after_post_id do
          from([po, _, _] in query, where: po.id > ^state.bootstrap_after_post_id)
        else
          query
        end
      end

    case Repo.one(from([po, _, _] in query, order_by: po.id, limit: 1)) do
      nil when not state.bootstrap_complete ->
        do_step(save(state, bootstrap_complete: true), opts)

      nil ->
        retry_pending_or_delta(state, opts)

      {post, account, _profile} ->
        baseline(state, post, account, opts)
    end
  end

  defp baseline(state, post, account, opts) do
    case request(fn -> Zernio.post(post.external_id) end, opts) do
      {:ok, result} ->
        matching =
          if result.late_post_id == post.external_id or result.post_id == post.external_id do
            Enum.filter(result.data, fn snapshot ->
              snapshot.post_id == result.post_id and
                snapshot.account_id == account.provider_account_ref and
                snapshot.platform == vendor_platform(account.platform) and
                snapshot.platform_post_id == post.platform_post_id
            end)
          else
            []
          end

        for snapshot <- matching,
            do: write_metrics(post, snapshot, analytics_external_id: result.post_id)

        if matching == [] do
          pending_baseline(state, post, :baseline_pending)
        else
          changes = [
            pending_baseline_ids: List.delete(state.pending_baseline_ids, post.id),
            retry_at: nil,
            post_refresh_error: nil
          ]

          changes =
            if state.bootstrap_complete,
              do: changes,
              else: Keyword.put(changes, :bootstrap_after_post_id, post.id)

          save(state, changes)
          :more
        end

      {:error, {:retry_after, _, _} = reason} ->
        defer(state, reason)

      {:error, {:provider_deferred, _} = reason} ->
        defer(state, reason)

      {:error, reason} ->
        pending_baseline(state, post, reason)
    end
  end

  # A pending/unavailable post must not starve its org's already-correlated
  # posts. Keep unfinished baselines in a durable round-robin queue while
  # the feed continues, with a separate retry deadline from vendor limits.
  defp pending_baseline(state, post, _reason) do
    pending = List.delete(state.pending_baseline_ids, post.id) ++ [post.id]

    changes = [
      pending_baseline_ids: pending,
      baseline_retry_at: DateTime.add(DateTime.utc_now(), 60)
    ]

    changes =
      if state.bootstrap_complete,
        do: changes,
        else: Keyword.put(changes, :bootstrap_after_post_id, post.id)

    save(state, changes)
    :more
  end

  defp retry_pending_or_delta(state, opts) do
    due =
      is_nil(state.baseline_retry_at) or
        DateTime.compare(state.baseline_retry_at, DateTime.utc_now()) != :gt

    case {state.pending_baseline_ids, due} do
      {[post_id | rest], true} ->
        case Repo.one(from([po, _, _] in posts(state.org_id), where: po.id == ^post_id)) do
          nil ->
            save(state, pending_baseline_ids: rest)
            :more

          {post, account, _} ->
            baseline(state, post, account, opts)
        end

      _ ->
        delta(state, opts)
    end
  end

  defp delta(state, opts) do
    cursor = state.replay_cursor || state.cursor

    case request(fn -> Zernio.delta(cursor) end, opts) do
      {:ok, page} ->
        for snapshot <- page.data, not snapshot.deleted? do
          query =
            from([po, a, p] in posts(state.org_id),
              where:
                po.analytics_external_id == ^snapshot.post_id and
                  po.platform_post_id == ^snapshot.platform_post_id and
                  a.platform == ^local_platform(snapshot.platform) and
                  a.provider_account_ref == ^snapshot.account_id and
                  p.provider_profile_ref == ^snapshot.profile_id
            )

          for {post, _, _} <- Repo.all(query), do: write_metrics(post, snapshot)
        end

        save(state,
          cursor: page.next_cursor,
          replay_cursor: if(page.data == [], do: cursor),
          retry_at: nil,
          post_refresh_error: nil
        )

        if page.has_more and page.data != [], do: :more, else: :caught_up

      {:error, {:http_status, 400}} ->
        # Zernio documents expired cursors as 400; take a fresh cursor first.
        save(state,
          cursor: nil,
          replay_cursor: nil,
          bootstrap_complete: false,
          bootstrap_after_post_id: nil,
          pending_baseline_ids: [],
          baseline_retry_at: nil,
          retry_at: nil
        )

        :more

      {:error, reason} ->
        defer(state, reason)
    end
  end

  defp local_platform("twitter"), do: "x"
  defp local_platform(platform), do: platform
  defp vendor_platform("x"), do: "twitter"
  defp vendor_platform(platform), do: platform

  defp write_metrics(post, snapshot, extra \\ []) do
    post
    |> Ecto.Changeset.change(
      [metrics: snapshot.metrics, metrics_synced_at: snapshot.synced_at] ++ extra
    )
    |> Repo.update!()
  end

  defp save(state, changes), do: state |> Ecto.Changeset.change(changes) |> Repo.update!()

  defp defer(state, reason) do
    seconds =
      case reason do
        {:retry_after, _, seconds} -> Backoff.delay(seconds)
        {:provider_deferred, at} -> max(DateTime.diff(at, DateTime.utc_now()), 1)
        _ -> 60
      end

    error =
      case reason do
        {:retry_after, _, _} -> "rate_limited"
        {:provider_deferred, _} -> "pending"
        {:transport, _} -> "transport"
        {:http_status, _} -> "http_error"
        :sync_pending -> "pending"
        :analytics_unavailable -> "unavailable"
        :credentials_unavailable -> "credentials_unavailable"
        _ -> "invalid_response"
      end

    changes = [
      retry_at: DateTime.add(DateTime.utc_now(), seconds, :second),
      post_refresh_error: error
    ]

    changes =
      if match?({:retry_after, _, _}, reason),
        do: Keyword.put(changes, :provider_retry_at, changes[:retry_at]),
        else: changes

    save(state, changes)

    {:deferred, reason}
  end

  defp request(fun, opts) do
    # Install-wide lock spaces analytics requests across orgs and nodes.
    Repo.query!("SELECT pg_advisory_xact_lock(734002911)")

    case Backoff.deadline(DateTime.utc_now()) do
      nil ->
        Process.sleep(max(Keyword.get(opts, :pace_ms, @pace), 0))
        fun.()

      at ->
        {:error, {:provider_deferred, at}}
    end
  end
end
