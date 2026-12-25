defmodule Platform.Agents.MeetingHistorianHandler do
  @moduledoc """
  GenServer that subscribes to every project's `meeting_ended` PubSub
  topic and dispatches the Historian on `:meeting_ended` (ADR-0041 / T6).

  Sibling fire path to `Platform.Agents.SystemEventScheduler` — both
  delegate the actual dispatch pipeline to
  `Platform.Agents.HistorianDispatcher` so the (template_slug, metadata)
  pair is the only thing each call site picks.

  ## Subscription strategy

  On `init/1` the handler:

    1. Lists every project via `Platform.Tasks.list_projects_unscoped/1` and
       subscribes to `Platform.Meetings.project_meetings_topic(project.id)`
       for each — covers projects that existed at boot.
    2. Subscribes to the meta-topic
       `Platform.Meetings.project_meetings_meta_topic/0`
       — covers projects whose first meeting is created after boot.
       `Platform.Meetings.create_meeting/1` broadcasts
       `{:project_meetings_topic_added, project_id}` on that topic, and
       the handler subscribes to the new project topic in response.

  ## Default: withheld (task 01a0a12e)

  The meeting-ended curation dispatch does NOT fire by default. It fires
  only when `Application.get_env(:platform, :meeting_historian_curation)`
  is exactly the atom `:dispatch`, read at fire time. Every other value —
  unset, the string `"dispatch"`, `true` — withholds. It fails closed.

  Why: the dispatch is blind to what kind of conversation the meeting was.
  `Platform.Meetings.Meeting` carries no conversation-kind signal, so a
  candid one-to-one and a sprint planning call produce byte-identical
  instructions, and the Historian writes org-wide pages. Whether a
  meeting's content is fit for org-wide curation cannot be decided here,
  so the code that fires declines by default instead of relying on the
  curator happening to recognise a meeting id. No heuristic (meeting id,
  name, participant count) is used; this is a default-off gate, not a
  classifier. The key is deliberately absent from `config/*.exs`.

  On withhold the handler:

    * does not call `HistorianDispatcher`;
    * emits `[:platform, :agents, :historian, :meeting_curation_withheld]`
      with `%{count: 1}` and `%{meeting_id, project_id, org_id, reason:
      :default_withheld}` — `org_id` (from the meeting's project) is what
      lets `Platform.Audit.TelemetryHandler` persist it as an audit row
      rather than drop it for missing scope;
    * logs one info line naming the meeting and the config key;
    * records the meeting in the debounce map, so a re-delivery inside the
      window is debounced rather than re-emitting the withheld event.

  ## Dispatch metadata

  When opted in (`:dispatch`), on `{:meeting_ended, %Meeting{}}` the
  handler dispatches via
  `HistorianDispatcher.dispatch("historian", "historian.meeting_ended",
  %{trigger: "meeting_ended", meeting_id: m.id, project_id: m.project_id,
  chat_space_id: m.chat_space_id, meeting_summary: @unknown_summary})` —
  the Historian's prompt template interpolates the scope IDs so the agent's
  `memory_search` calls filter to that meeting / project / space namespace.

  `meeting_summary` is always the explicit UNKNOWN sentence. The handler
  has no summary source at meeting-end time (the summarizer runs
  separately), and a missing template var renders as `""`, which reads as
  "nothing was decided" rather than "not known".

  ## Failure isolation

  Dispatch failures are logged but do not crash the handler. A project
  that has no Historian-flagged agent yields `:ok` from the dispatcher
  (the "no eligible agent" path) — the handler stays subscribed.

  ## Per-meeting debounce

  Because the same meeting can emit `{:meeting_ended, %Meeting{}}` more than
  once (webhook re-delivery, replay, an operator manually re-ending a stuck
  meeting), the handler tracks a last-fired timestamp per `meeting_id` and
  refuses to re-dispatch inside the debounce window. The window defaults to
  15 minutes and is configurable via
  `Application.get_env(:platform, :meeting_historian_debounce_ms, 900_000)`.
  When a fire is skipped the handler emits the
  `[:platform, :agents, :historian, :dispatch_debounced]` telemetry event
  (audit handler wired in stage 5) with `%{meeting_id, project_id,
  elapsed_ms}` metadata. Stale meeting IDs (last-fired > 2× the debounce
  window ago) are pruned on every fire so the map does not grow without
  bound over a long-lived BEAM.

  ## Configuration

  Disabled in test env via `config :platform, :start_meeting_historian_handler, false`.
  Tests start their own instance under `start_supervised/1`.
  """

  use GenServer

  require Logger

  alias Platform.Agents.HistorianDispatcher
  alias Platform.BackgroundSweep
  alias Platform.Meetings
  alias Platform.Meetings.Meeting
  alias Platform.Tasks

  @historian_event "historian"
  @meeting_ended_template "historian.meeting_ended"

  # 15 minutes — the same meeting_id firing more than once inside this
  # window is treated as a duplicate delivery and the Historian dispatch
  # is skipped. Override via
  # `config :platform, :meeting_historian_debounce_ms, <ms>`.
  @default_debounce_ms 15 * 60 * 1_000

  @dispatch_debounced_event [:platform, :agents, :historian, :dispatch_debounced]
  @curation_withheld_event [:platform, :agents, :historian, :meeting_curation_withheld]

  @curation_config_key :meeting_historian_curation

  @unknown_summary "UNKNOWN — no summary was available when this dispatch was composed. " <>
                     "This is not evidence that nothing was decided; write nothing on the " <>
                     "strength of this section."

  # ── Public API ────────────────────────────────────────────────────────────

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  The `meeting_summary` sentence every opted-in meeting-ended dispatch
  carries. Public so the `historian.meeting_ended` template tests render
  with exactly what the handler sends.
  """
  @spec unknown_summary() :: String.t()
  def unknown_summary, do: @unknown_summary

  @doc "Returns the set of project_ids the handler is currently subscribed to."
  @spec subscribed_projects() :: MapSet.t()
  def subscribed_projects do
    GenServer.call(__MODULE__, :subscribed_projects)
  end

  # ── GenServer callbacks ────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    # Subscribe to the meta-topic FIRST so projects created during the
    # `list_projects_unscoped/1` call (or just after) don't slip past. The
    # ordering is deliberate and asymmetric: a missed project is unrecoverable
    # (no later event re-announces it), while the overlap costs at worst a
    # duplicate subscribe on a topic.
    #
    # That duplicate is a REAL duplicate delivery, not a no-op. `Phoenix.PubSub`
    # does NOT dedup within a single pid — its registry is started with
    # `keys: :duplicate` (deps/phoenix_pubsub/lib/phoenix/pubsub/supervisor.ex)
    # and `subscribe/3` is a bare `Registry.register/3`
    # (deps/phoenix_pubsub/lib/phoenix/pubsub.ex), so a second call from this
    # process for the same topic adds a SECOND registration and every later
    # broadcast on it arrives twice.
    #
    # What makes the ordering safe is the MapSet guard, not PubSub: the dynamic
    # `{:project_meetings_topic_added, _}` clause and the enumeration both go
    # through `subscribe_project/2`, which returns state unchanged on a hit, so a
    # project caught by both the boot enumeration and the meta-topic is
    # subscribed once. Do not delete that check believing
    # `Phoenix.PubSub` covers it — it does not.
    #
    # Do NOT "fix" this by pairing an unsubscribe with the subscribe. One
    # `Registry.unregister/2` takes this pid's count for the key to 0, not n-1,
    # dropping ALL of its entries for that topic. Guard the subscribe instead.
    :ok = Meetings.subscribe_to_project_meetings_meta()

    {:ok, subscribe_projects(%{subscribed: MapSet.new(), last_dispatched_at: %{}})}
  end

  # With the database away the process starts all the same and asks for the list
  # again; `subscribe_project/2` skips the projects the meta-topic brought in the
  # meantime.
  defp subscribe_projects(state) do
    case BackgroundSweep.turn(__MODULE__, "no projects yet", &Tasks.list_projects_unscoped/0) do
      {:ok, projects} ->
        state = Enum.reduce(projects, state, &subscribe_project(&2, &1.id))

        Logger.info(
          "[MeetingHistorianHandler] started — subscribed to " <>
            "#{MapSet.size(state.subscribed)} project meeting topic(s) + meta-topic"
        )

        state

      :database_away ->
        Process.send_after(self(), :subscribe_projects, BackgroundSweep.again_ms())
        state
    end
  end

  defp subscribe_project(state, project_id) do
    if MapSet.member?(state.subscribed, project_id) do
      state
    else
      :ok = Meetings.subscribe_to_project_meetings(project_id)
      %{state | subscribed: MapSet.put(state.subscribed, project_id)}
    end
  end

  @impl GenServer
  def handle_call(:subscribed_projects, _from, state) do
    {:reply, state.subscribed, state}
  end

  @impl GenServer
  def handle_info({:meeting_ended, %Meeting{} = meeting}, state) do
    lost = "meeting_ended #{meeting.id} not handled"

    # An event that wasn't handled is not in `last_dispatched_at`, so its
    # repetition isn't taken for a duplicate.
    case BackgroundSweep.turn(__MODULE__, lost, fn -> meeting_ended(meeting, state) end) do
      {:ok, reply} -> reply
      :database_away -> {:noreply, state}
    end
  end

  def handle_info(:subscribe_projects, state), do: {:noreply, subscribe_projects(state)}

  # Cover projects created after boot: the `Meetings.create_meeting/1`
  # broadcast on the meta-topic prompts a dynamic subscribe so the next
  # `{:meeting_ended, _}` for that project routes here.
  def handle_info({:project_meetings_topic_added, project_id}, state) do
    subscribed = subscribe_project(state, project_id)

    if subscribed != state,
      do: Logger.info("[MeetingHistorianHandler] dynamically subscribed to project=#{project_id}")

    {:noreply, subscribed}
  end

  # We share the project lifecycle topic with other consumers — ignore
  # everything we don't care about (e.g. :meeting_created, :meeting_started).
  def handle_info(other, state) do
    Logger.debug("[MeetingHistorianHandler] ignoring #{inspect(other)}")
    {:noreply, state}
  end

  # ── Dispatch + debounce internals ─────────────────────────────────────────

  defp meeting_ended(meeting, state) do
    now = DateTime.utc_now()
    debounce = debounce_ms()

    case Map.get(state.last_dispatched_at, meeting.id) do
      %DateTime{} = last ->
        elapsed_ms = DateTime.diff(now, last, :millisecond)

        if elapsed_ms >= debounce do
          fire_dispatch(meeting, now, debounce, state)
        else
          skip_dispatch(meeting, elapsed_ms, debounce, state)
        end

      nil ->
        fire_dispatch(meeting, now, debounce, state)
    end
  end

  defp fire_dispatch(%Meeting{} = meeting, %DateTime{} = now, debounce, state) do
    # Read at fire time, not compile time. Only the exact atom `:dispatch`
    # fires; anything else withholds (fail closed). See "Default: withheld".
    if Application.get_env(:platform, @curation_config_key, :withheld) === :dispatch do
      do_dispatch(meeting)
    else
      withhold_dispatch(meeting)
    end

    new_last =
      state.last_dispatched_at
      |> Map.put(meeting.id, now)
      |> prune_stale(now, debounce)

    {:noreply, %{state | last_dispatched_at: new_last}}
  end

  defp withhold_dispatch(%Meeting{} = meeting) do
    Logger.info(
      "[MeetingHistorianHandler] meeting_ended curation withheld — meeting=#{meeting.id} " <>
        "(config :platform, #{inspect(@curation_config_key)} is not :dispatch)"
    )

    :telemetry.execute(
      @curation_withheld_event,
      %{count: 1},
      %{
        meeting_id: meeting.id,
        project_id: meeting.project_id,
        org_id: project_org_id(meeting.project_id),
        reason: :default_withheld,
        action: "meeting_curation_withheld",
        actor_type: "system"
      }
    )
  end

  # The audit handler drops `[:platform, :agents, :historian | _]` events
  # that carry neither workspace_id nor org_id, so derive the org from the
  # meeting's project. `nil` (no project row) still emits; it is then
  # dropped by the audit handler with a logged warning, never silently.
  defp project_org_id(nil), do: nil

  # `project_id` comes off a `%Meeting{}` loaded from the database (a
  # `belongs_to` binary_id), never from a request boundary.
  defp project_org_id(project_id) do
    case Tasks.get_project(project_id) do
      %{org_id: org_id} -> org_id
      nil -> nil
    end
  end

  defp do_dispatch(%Meeting{} = meeting) do
    metadata = %{
      trigger: "meeting_ended",
      meeting_id: meeting.id,
      project_id: meeting.project_id,
      chat_space_id: meeting.chat_space_id,
      meeting_summary: @unknown_summary
    }

    Logger.info(
      "[MeetingHistorianHandler] meeting_ended — meeting=#{meeting.id} " <>
        "project=#{meeting.project_id} space=#{meeting.chat_space_id}"
    )

    case HistorianDispatcher.dispatch(@historian_event, @meeting_ended_template, metadata) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[MeetingHistorianHandler] historian dispatch failed for meeting " <>
            "#{meeting.id}: #{inspect(reason)}"
        )
    end
  end

  defp skip_dispatch(%Meeting{} = meeting, elapsed_ms, debounce, state) do
    Logger.info(
      "[MeetingHistorianHandler] debounced meeting_ended — meeting=#{meeting.id} " <>
        "elapsed=#{elapsed_ms}ms < window=#{debounce}ms"
    )

    :telemetry.execute(
      @dispatch_debounced_event,
      %{elapsed_ms: elapsed_ms, debounce_ms: debounce},
      %{meeting_id: meeting.id, project_id: meeting.project_id}
    )

    {:noreply, state}
  end

  # Prune entries whose last-fired timestamp is older than 2× the debounce
  # window — safely past the point where the same meeting_id could still
  # be debounced. Keeps the map from growing across a long-lived BEAM.
  defp prune_stale(last_dispatched_at, %DateTime{} = now, debounce) do
    cutoff_ms = debounce * 2

    Enum.reduce(last_dispatched_at, %{}, fn {meeting_id, ts}, acc ->
      if DateTime.diff(now, ts, :millisecond) < cutoff_ms do
        Map.put(acc, meeting_id, ts)
      else
        acc
      end
    end)
  end

  defp debounce_ms do
    Application.get_env(:platform, :meeting_historian_debounce_ms, @default_debounce_ms)
  end
end
