defmodule PlatformWeb.HealthController do
  use PlatformWeb, :controller

  require Logger

  alias Platform.Hosting.CloudLink
  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings.Readiness
  alias Platform.SignInAdmin.Config, as: KeyConfig

  # Status stays 200 so status-only probes (the production quadlet's
  # `wget --spider`, `curl -fsS`, the router wiring test) are unaffected; the
  # body carries the build commit so an operator can read what is deployed
  # without dumping the container environment (task 01a089d5).
  #
  # Opt-in deep check (task 01a18f76): with `?deep=memory` AND
  # `Authorization: Bearer <the install's STATIC_API_KEY>`, the body also
  # carries `memory: "ok" | "unavailable"`, the outcome of one real search
  # through the configured memory provider (core -> memory-service ->
  # embeddings). The installer's runner polls it to tell a working memory path
  # from an embeddings crash loop. Anyone else gets exactly the plain body
  # and triggers no search, so this is not a free embed lever; a wrong key is
  # indistinguishable from no key (same status, same body).
  #
  # The key is core's copy of the install's pocket-id STATIC_API_KEY
  # (POCKET_ID_API_KEY, `Platform.SignInAdmin.Config.api_key/0`), compared in
  # constant time with `Plug.Crypto.secure_compare/2` as the agent-host socket
  # compares its token. No other STATIC_API_KEY comparison exists in core.
  #
  # Host updater (task 01a1b7b6 stage 3): when the updater is installed, the
  # body also carries `update: %{channel, auto_update, last_result,
  # last_checked_at, last_rollback, disk, updater_version, held}`
  # (`Platform.Updates.health_summary/0`),
  # so a fleet dashboard can read update state without a key. `held` (task
  # 01a24683 stage 1) is null or `%{since, changes, last_try, last_try_at}`
  # for a release the updater is holding. It never carries an image digest,
  # a path or a request id, and is absent when the updater is not installed.
  # `disk` (task 01a25c59 stage 3) is null or `%{free_bytes, floor_bytes,
  # low}`: free space against the floor the updater will not pull below
  # (`last_result` "low_disk" when it refused one). Byte counts, no paths.
  # `updater_version` (task 01a25c59 stage 4) is the host updater's own
  # version, null from an updater too old to replace itself.
  # These appear only on a core that has these changes: a core older than its
  # updater drops results and keys it does not know.
  # Status stays 200 and `status`/`commit` are unchanged.
  #
  # Meetings readiness (task 01a223a2 stage 1): the body also carries
  # `meetings: %{status, pieces: %{name => state word}}` from the cached
  # `Platform.Meetings.Readiness.summary/0`. State WORDS only: no reason
  # codes, hosts or keys, so it is safe unauthenticated. With `?deep=meetings`
  # and the same STATIC_API_KEY bearer as `?deep=memory`, `meetings` is
  # replaced by the active `Readiness.probe/0` result, each piece carrying
  # `%{state, reason}`. A wrong key gets the plain body. Status stays 200 and
  # `status` stays "ok" whatever the meetings state: a broken meeting piece
  # must never make a status-only probe restart a working core.
  #
  # Optional modules (task 01a252b4): when the build configures modules, the
  # body also carries `modules: %{app_name => "running" | "stopped"}`
  # (`Platform.ModuleAppWatch.states/0`), read from the configured extensions
  # and `Application.started_applications/0`. A module not in the build is
  # absent, never "stopped"; with no modules the key is omitted, so a
  # core-only body is unchanged. Status stays 200 and `status` stays "ok"
  # whatever a module's state: a stopped module leaves core serving, so it
  # must not make a status-only probe restart core. See
  # 0055-extension-contract-and-build-time-modules.md § A module cannot halt the node
  #
  # If the read itself raises, `modules` is "unavailable" (never dropped, which
  # would read as a build with no modules) and one warning names only the
  # exception module.
  #
  # Agent-host drift (task 01a27828 stage 4): when the install has an agent
  # host token (`Platform.AgentHost.configured?/0`), the body also carries
  # `agent_host: %{expected, running, in_sync}`. `expected` is the agent-host
  # tree id this release was built beside (`Platform.BuildInfo.agent_host_tree/0`),
  # `running` the tree id the connected host sent in its hello
  # (`Platform.AgentHost.host_build/0`: "unknown" from a host built before
  # it reported one, null when no host is connected). `in_sync` is null when
  # no host is connected or `expected` is "unknown", false when `running` is
  # "unknown" or differs, else true. Tree ids only: no paths, no hostnames.
  # Absent without a token, so a core-only body is unchanged. Status stays
  # 200 and `status` stays "ok" whatever the drift: a host running other code
  # leaves core serving, so a status-only probe must not restart core over it.
  # The updater's own view of the refresh (result, tree, setup_rewritten,
  # agents_restart_pending, ...) is `update.agent_host`
  # (`Platform.Updates.health_summary/0`).
  #
  # Gateway route (task 01a2aa81 stage 2): the body carries `gateway_route:
  # "unreadable"` on an install linked to Burrow Cloud whose stored gateway row
  # is there but can't be read or decrypted: the install then uses no gateway,
  # and no answer of Burrow Cloud is written over that row. That word only, and
  # the key is absent otherwise. Status stays 200 and `status` stays "ok".
  #
  # Resting workers (task 01a2aa81): the body always carries `workers_resting`,
  # how many background workers can't run right now or couldn't within the last 5
  # minutes (`Platform.BackgroundWorkers.resting/1`). The number only: this answer
  # is public, so no names. It counts THIS node: a web node runs no background
  # workers and always says 0, so ask the full node. In the first two minutes after a
  # start 0 says nothing yet. "unavailable" when the read fails, with one warning that
  # names only the exception. Status stays 200 and `status` stays "ok" whatever it
  # says, so that nothing restarts or rolls back a whole app for one worker; the
  # promotion to stable (`deployment/release/promote_stable.py`) stops at it.
  def index(conn, params) do
    body = %{
      status: "ok",
      commit: Platform.BuildInfo.commit(),
      meetings: meetings_public(),
      workers_resting: workers_resting()
    }

    body =
      case Platform.Updates.health_summary() do
        %{} = update -> Map.put(body, :update, update)
        nil -> body
      end

    body =
      if Platform.AgentHost.configured?(),
        do: Map.put(body, :agent_host, agent_host_drift()),
        else: body

    body =
      case module_states() do
        :unavailable -> Map.put(body, :modules, "unavailable")
        states when map_size(states) > 0 -> Map.put(body, :modules, states)
        _ -> body
      end

    body =
      if CloudLink.configured?() and GatewayRoute.unreadable?(),
        do: Map.put(body, :gateway_route, "unreadable"),
        else: body

    body =
      if params["deep"] == "memory" and key_matches?(conn),
        do: Map.put(body, :memory, memory_status()),
        else: body

    body =
      if params["deep"] == "meetings" and key_matches?(conn),
        do:
          Map.put(
            body,
            :meetings,
            # Install-level pieces plus the live rooms' service tiers (task
            # 01a223a2 stage 6): counts by tier and room ids, nothing else.
            Readiness.probe()
            |> Readiness.detailed_view()
            |> Map.put(:rooms, Platform.Meetings.ServiceState.summary())
            |> Map.put(:transcriber_redispatch, transcriber_redispatch())
          ),
        else: body

    json(conn, body)
  end

  @doc """
  204 when the database answers a trivial query, 503 when it doesn't
  (`Platform.DatabaseAway.Check`). Asked by `priv/static/page_retry.js`.
  """
  def ready(conn, _params) do
    conn
    |> put_resp_header("cache-control", "no-store")
    |> send_resp(if(Platform.DatabaseAway.Check.answers?(), do: 204, else: 503), "")
  end

  defp meetings_public do
    Readiness.public_view(Readiness.summary())
  rescue
    _ -> %{status: "down", pieces: %{}}
  end

  # Rooms the transcriber is being sent back into (task 01a2865d stage 3):
  # room ids, times, counts and closed result words only.
  defp transcriber_redispatch do
    rooms =
      for row <- Platform.Meetings.TranscriberRedispatcher.status() do
        Map.take(row, [:room_id, :waiting_since, :attempts, :last_result])
      end

    %{rooms_waiting: length(rooms), rooms: rooms}
  end

  defp agent_host_drift do
    expected = Platform.BuildInfo.agent_host_tree()
    running = Platform.AgentHost.host_build()
    %{expected: expected, running: running, in_sync: in_sync(expected, running)}
  end

  defp in_sync(_expected, nil), do: nil
  defp in_sync("unknown", _running), do: nil
  defp in_sync(_expected, "unknown"), do: false
  defp in_sync(expected, running), do: expected == running

  # The reader is `Platform.ModuleAppWatch.states/0`; the app-env override
  # exists only so a test can inject a failing read.
  defp module_states do
    reader =
      Application.get_env(
        :platform,
        :health_module_states_reader,
        &Platform.ModuleAppWatch.states/0
      )

    reader.()
  rescue
    e ->
      Logger.warning("health: module state read failed: #{inspect(e.__struct__)}")
      :unavailable
  end

  # The app-env override exists only so a test can inject a failing read.
  defp workers_resting do
    reader =
      Application.get_env(
        :platform,
        :health_workers_resting_reader,
        &Platform.BackgroundWorkers.resting/0
      )

    length(reader.())
  rescue
    e ->
      Logger.warning("health: resting workers read failed: #{inspect(e.__struct__)}")
      "unavailable"
  end

  defp key_matches?(conn),
    do: conn |> get_req_header("authorization") |> KeyConfig.bearer_matches?()

  # One word, so the embed itself is a fraction of a second even on the 4 GB
  # profile; the bound is for the wait behind work already queued on the
  # box's single embeddings slot (see deep_memory_timeout_ms/0).
  @probe_query "probe"

  defp memory_status do
    if Platform.Memory.enabled?() do
      timeout = deep_memory_timeout_ms()

      task =
        Task.Supervisor.async_nolink(Platform.TaskSupervisor, fn ->
          Platform.Memory.search(@probe_query, [limit: 1], timeout: timeout)
        end)

      case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, _hits}} -> "ok"
        _ -> "unavailable"
      end
    else
      "unavailable"
    end
  end

  @doc """
  How long the deep memory check waits (`config :platform, :health_deep_memory_timeout_ms`).

  20 s, not 5 s (task 01a18f76, declared): on the 4 GB profile memory-service
  runs ONE embed at a time (`MEMORY_EMBEDDING_MAX_CONCURRENCY=1`) and a
  search queues behind any ingest chunk already in flight. Measured on an
  s-2vcpu-4gb droplet (2026-10-31): the slowest single chunk took 17.4 s
  (600 CJK chars), and a search issued during two concurrent page ingests
  answered in 12.6 s. A 5 s bound would report a working memory path as
  unavailable whenever an ingest is running; the runner's three-in-a-row
  rule then only passes on an idle box. Embedding the probe word itself
  takes well under 1 s.
  """
  def deep_memory_timeout_ms,
    do: Application.get_env(:platform, :health_deep_memory_timeout_ms, 20_000)
end
