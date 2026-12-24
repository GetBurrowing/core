defmodule Platform.Meetings.ServiceState do
  @moduledoc """
  What each shared meeting service is running on, per room, right now (task
  01a223a2 stage 3): transcription, spoken replies and the meeting
  assistant, plus any open transcription gap.

  An ETS table keyed by `meeting_rooms.id`, written only through this
  GenServer so every transition is serial, read directly by anyone. Every
  transition broadcasts `{:meeting_service_state, room_id, state}` on the
  room's existing topic (`Platform.Meetings.PubSub.room_topic/1`). Stage 4
  renders the notices from it; this module renders nothing.

  Each service is `%{tier, since, reason}` with a tier of `:normal`,
  `:switched` (a backup is serving), `:reduced` (running with less) or
  `:down`. Transcription also carries its `source` (`"primary"`, `"backup"`
  or `"device"`) and `recovered_at`, set once when it comes back from a
  `:down` ("Transcription is back."); every other return to normal is quiet.

  ## Inputs

    * `transcriber_present/2`: the transcriber's presence, from the
      LiveKit webhook. Absent past `transcriber_presence_threshold_seconds`
      with at least one human joined means `:down`, and a gap opens at the
      moment it left.
    * `segment_source/2`: a persisted segment's `metadata.stt_source`.
      `backup` is `:switched`, `device` is `:reduced`, and `primary` (or no
      `stt_source`, which is every transcriber before its fallback task
      ships) is `:normal`. A source change writes a gap marker.
    * `open/1`: the first sight of a room reads `Platform.Meetings.Readiness`.
      With no server transcription route (`transcription_primary` missing
      or reduced: hosted with no key, a tier too small for local speech)
      the room starts on the device tier at once, never waiting on the
      threshold.
    * `Platform.Hosting.GatewayRoute.subscribe/0`: when the refusal that
      stopped the rooms no longer stands (credits bought, an invoice paid), they
      go back to normal quietly: whether transcription is back shows with the next
      piece.
    * `assistant/3` and `spoken_replies/3`: the assistant hand-off
      (`Platform.Meetings.AssistantFallback`) and the voice runtime's
      `meeting_activity_push` service reports.

  Gap markers are written with `Platform.Meetings.TranscriptGap` through
  `Meetings.append_segment/2`, into the room's one transcript row.
  """

  use GenServer

  require Logger

  # What a database call exits with when its connection goes away while it waits for
  # one: no exception, so `rescue` alone lets it through. This process holds every
  # open room's state and must outlive it. Any other exit goes on.
  defmacrop database_exit, do: quote(do: {_reason, {DBConnection.Holder, :checkout, _args}})

  alias Platform.Hosting.GatewayRoute
  alias Platform.Meetings
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.Readiness
  alias Platform.Meetings.Room
  alias Platform.Meetings.TranscriptGap

  @table :meeting_service_state
  @tiers [:normal, :switched, :reduced, :down]
  @source_tier %{"primary" => :normal, "backup" => :switched, "device" => :reduced}
  @default_threshold_s 120

  # Why a room seeded on the device tier is the install's DESIGNED mode, not
  # a fault (task 01a23a63 stage 1): no server route was ever set up, or the
  # install declares on-device transcription. Closed list. NOT here:
  # `:stt_key_source_missing` (a hosted route was rendered and its key went
  # missing: configured, then lost) and any `transcription_primary :down`
  # reason (set up, not answering).
  @baseline_reasons [
    :stt_not_rendered,
    :stt_primary_none,
    :no_stt_route,
    :no_server_transcription,
    :stt_endpoint_required,
    :local_speech_tier_too_small,
    :local_speech_off,
    :pending_key,
    :mac_voice_unsupported,
    :transcription_off
  ]

  # Readiness reasons that positively declare, at the moment the transcriber
  # joins, that the install has no server route: the join is then not a
  # switch back (a relay install with credits off still gets a transcriber
  # dispatched, and its relay answers `no_stt_route`).
  @declared_no_route_reasons [
    :no_stt_route,
    :stt_primary_none,
    :stt_endpoint_required,
    :local_speech_tier_too_small,
    :local_speech_off,
    :pending_key,
    :mac_voice_unsupported,
    :transcription_off
  ]

  # Why an assistant seeded offline is the install's normal setup, not an
  # outage (task 01a23a63): no meeting voice runtime was ever connected (or
  # the assistant was never created) AND there is no text backup at all.
  # Closed list. NOT here: `:voice_runtime_offline` (a runtime exists and is
  # not answering), `:assistant_ambiguous`, and a backup that exists but
  # cannot answer (`:backup_not_answerable`).
  @assistant_baseline_runtime_reasons [:voice_runtime_missing, :assistant_not_seeded]

  @type tier :: :normal | :switched | :reduced | :down

  # ── Client API ────────────────────────────────────────────────────────

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Every tier, mildest first."
  def tiers, do: @tiers

  @doc "The room's current state; all normal for a room never seen."
  @spec get(binary()) :: map()
  def get(room_id) when is_binary(room_id) do
    case :ets.lookup(@table, room_id) do
      [{^room_id, state}] -> state
      [] -> initial(DateTime.utc_now())
    end
  rescue
    ArgumentError -> initial(DateTime.utc_now())
  end

  @doc "True when server transcription is serving normally (device segments are then refused)."
  @spec server_transcription_normal?(binary()) :: boolean()
  def server_transcription_normal?(room_id), do: get(room_id).transcription.tier == :normal

  @doc """
  True when a transcription map is on the device tier as the install's
  baseline: seeded there because the install was never given a server route,
  or declares on-device transcription (task 01a23a63 stage 1). False for a
  real fall from server transcription (a device segment after primary, the
  route going away, the transcriber absent past the threshold), for a lost
  key, and for every stop. The tier is `:reduced` either way, so what
  transcribes is unchanged; this only says whether it is the normal setup.
  """
  @spec baseline?(map()) :: boolean()
  def baseline?(%{tier: :reduced, source: "device", baseline: true}), do: true
  def baseline?(_transcription), do: false

  @doc """
  True when an assistant map is offline as the install's baseline: seeded
  there because the install has no meeting voice runtime and no text backup
  at all (task 01a23a63). False for a runtime that exists and is not
  answering, for a backup that cannot answer, and after any later report
  about the assistant (a failed hand-off included), which drops the flag.
  """
  @spec assistant_baseline?(map()) :: boolean()
  def assistant_baseline?(%{tier: :down, reason: :no_backup, baseline: true}), do: true
  def assistant_baseline?(_assistant), do: false

  @doc "First sight of a room: seed it from Readiness, once."
  def open(%Room{id: room_id}), do: call({:open, room_id})

  @doc "The transcriber joined (`true`) or left (`false`) the room."
  def transcriber_present(%Room{} = room, present?) when is_boolean(present?),
    do: call({:transcriber_present, room, present?})

  @doc "A segment was persisted from `source` (`metadata.stt_source`; nil reads as primary)."
  def segment_source(%Room{} = room, source), do: call({:segment_source, room, source})

  @doc "The assistant's tier, with a reason code."
  def assistant(room_id, tier, reason) when tier in @tiers,
    do: call({:service, room_id, :assistant, tier, reason})

  @doc "Spoken replies' tier, with a reason code."
  def spoken_replies(room_id, tier, reason) when tier in @tiers,
    do: call({:service, room_id, :spoken_replies, tier, reason})

  @doc "A client reported its device cannot transcribe: transcription is down."
  def device_unavailable(%Room{} = room), do: call({:device_unavailable, room})

  @doc """
  The live rooms' service tiers for `/health?deep=meetings`: counts by tier
  per service, and the ids of rooms not normal. Room ids and tier words
  only: no names, no text.
  """
  @spec summary() :: map()
  def summary do
    rooms = :ets.tab2list(@table)

    by = fn key ->
      Enum.reduce(rooms, %{}, fn {_id, state}, acc ->
        Map.update(acc, to_string(state[key].tier), 1, &(&1 + 1))
      end)
    end

    not_normal =
      for {id, state} <- rooms,
          Enum.any?([:transcription, :spoken_replies, :assistant], &(state[&1].tier != :normal)),
          do: id

    %{
      count: length(rooms),
      transcription: by.(:transcription),
      spoken_replies: by.(:spoken_replies),
      assistant: by.(:assistant),
      not_normal: not_normal
    }
  rescue
    ArgumentError ->
      %{count: 0, transcription: %{}, spoken_replies: %{}, assistant: %{}, not_normal: []}
  end

  @runtime_kinds %{"stt" => :assistant, "tts" => :spoken_replies}
  @runtime_tiers %{"normal" => :normal, "switched" => :switched, "down" => :down}
  @runtime_reasons %{normal: nil, switched: :voice_runtime_backup, down: :voice_runtime_down}

  @doc """
  The meeting voice runtime's STT/TTS fallback report
  (`meeting_activity_push`'s `service` argument): `%{"kind" => "stt" | "tts",
  "tier" => "normal" | "switched" | "down"}`. STT moves the assistant's tier
  (it can no longer hear), TTS moves spoken replies. Closed word lists: any
  other value is refused, never coerced. Returns the tool's result map or
  its error map.
  """
  @spec report_runtime(Platform.Meetings.Meeting.t(), map()) :: {:ok, map()} | {:error, map()}
  def report_runtime(%Platform.Meetings.Meeting{} = meeting, service) when is_map(service) do
    with {:ok, key} <- Map.fetch(@runtime_kinds, Map.get(service, "kind")),
         {:ok, tier} <- Map.fetch(@runtime_tiers, Map.get(service, "tier")),
         %Room{} = room <- Meetings.get_live_room(meeting.chat_space_id) do
      reason = Map.fetch!(@runtime_reasons, tier)

      _ =
        case key do
          :assistant -> assistant(room.id, tier, reason)
          :spoken_replies -> spoken_replies(room.id, tier, reason)
        end

      {:ok,
       %{
         meeting_id: meeting.id,
         service: %{kind: Map.get(service, "kind"), tier: Atom.to_string(tier)}
       }}
    else
      nil ->
        {:error,
         %{
           error: "meeting_activity_push: the meeting has no live room",
           recoverable: true,
           suggestion: "Report the service state while the meeting is live."
         }}

      _ ->
        {:error,
         %{
           error:
             "meeting_activity_push: service must be %{kind: \"stt\" | \"tts\", tier: \"normal\" | \"switched\" | \"down\"}",
           recoverable: false,
           suggestion: "Pass exactly those words; anything else is refused, not coerced."
         }}
    end
  end

  @doc """
  The usage gateway refused this install's transcription (task 01a22918
  stage 1, `PlatformWeb.MeetingSttRelayController`): transcription STOPS in
  every room this node holds (`:down`, reason = the code) and a gap opens.
  It never moves to the device tier: canvas 01a22e21 rev 11, "No fallback
  hides a refusal" (task 01a22918 stage 4). `details` is
  `GatewayRoute.last_refusal/0`'s map; its closed-list fields (`limit`,
  `raised_by`, `action`, `notice`, `mode`, `cap_millicredits`) ride on the
  state as `transcription.refusal` so the notice can say why and who can fix
  it, by role. A room already stopped for the same refusal is unchanged.
  `stt_recovered/0` (the next success) or the next server segment
  (`segment_source/2`) brings a room back with "Transcription is back.".
  `code` is one of `GatewayRoute.refusal_codes/0`.
  """
  @spec stt_refused(atom(), map()) :: :ok | {:error, :unavailable}
  def stt_refused(code, details \\ %{}) when is_atom(code) and is_map(details),
    do: call({:stt_refused, code, refusal_details(details)})

  @doc """
  The relay's next gateway success after a refusal: every room stopped by a
  refusal comes back to normal (`recovered_at` set, so "Transcription is
  back."), and its gap closes.
  """
  @spec stt_recovered() :: :ok | {:error, :unavailable}
  def stt_recovered do
    if refused_rooms() == [], do: :ok, else: call(:stt_recovered)
  rescue
    # No table: the process isn't running.
    ArgumentError -> {:error, :unavailable}
  end

  @doc """
  The install's server transcription route went away while rooms were live
  (task 01a22918 stage 5): agent credits turned off, or the link answered
  with no route, so the relay answers `503 no_stt_route`. Hosted with credits
  off is on-device transcription only (Dalton's ruling (b), 1 Dec), so every
  room this node holds moves to the device tier with reason `:no_stt_route`,
  the same tier `open/1` seeds a new room on. A standing refusal and a stale
  "Transcription is back." both clear. Each participant's recognizer then
  starts; a browser without one reports `device_unavailable/1`, which reads
  "Transcription stopped. Audio and video continue.".

  Unchanged: a room already on the device tier (or waiting for it), a room
  whose devices already failed (`:device_transcription_unavailable`), and a
  room whose owner switched transcription off.
  """
  @spec stt_route_gone() :: :ok | {:error, :unavailable}
  def stt_route_gone, do: call(:stt_route_gone)

  @doc "True when `reason` is a usage gateway refusal code."
  @spec refusal_reason?(term()) :: boolean()
  def refusal_reason?(reason),
    do: is_atom(reason) and reason in Map.values(Platform.Hosting.GatewayRoute.refusal_codes())

  @refusal_keys [:limit, :raised_by, :action, :notice, :mode, :cap_millicredits]

  defp refusal_details(details) do
    Map.new(@refusal_keys, fn key -> {key, Map.get(details, key)} end)
  end

  @doc "Test seam: drop a room's state."
  def reset(room_id), do: call({:reset, room_id})

  defp call(message) do
    GenServer.call(__MODULE__, message)
  catch
    :exit, reason ->
      Logger.warning("[ServiceState] call failed: #{inspect(reason, limit: 5)}")
      {:error, :unavailable}
  end

  # ── Server ────────────────────────────────────────────────────────────

  @impl GenServer
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    # The device-segment rate window lives with the room state it guards.
    :ets.new(Platform.Meetings.DeviceTranscription.rate_table(), [:named_table, :public, :set])
    _ = GatewayRoute.subscribe()
    {:ok, %{}}
  end

  @impl GenServer
  def handle_call({:open, room_id}, _from, state) do
    {:reply, ensure_opened(room_id), state}
  end

  def handle_call({:transcriber_present, room, true}, _from, state) do
    current = ensure_opened(room.id)
    transcription = Map.delete(current.transcription, :absent_since)

    next =
      case current.transcription do
        %{tier: :down, reason: :transcriber_absent} ->
          now = DateTime.utc_now()
          close_gap(room, current.gap, now, nil)

          %{
            current
            | transcription:
                transcription
                |> Map.delete(:baseline)
                |> Map.merge(%{
                  tier: :normal,
                  since: now,
                  source: "primary",
                  reason: nil,
                  recovered_at: now
                }),
              gap: nil
          }

        # The device was transcribing while the server transcriber was gone:
        # its return is the switch back, logged now rather than on the next
        # primary segment (v3 stage 5, review F3b). Quiet, like every
        # recovery from reduced. Whatever Readiness says.
        %{source: "device", reason: :no_server_transcription} ->
          apply_source(room, %{current | transcription: transcription}, "primary")

        # Any other device-tier room (seeded `:stt_not_rendered`, a lost key,
        # ...) switches back on the join too, unless the install declares
        # right now that it has no server route (task 01a23a63 stage 1).
        # Otherwise device segments would be accepted while the transcriber
        # also transcribes, until its first primary segment.
        %{tier: :reduced, source: "device"} ->
          if declared_no_route?(),
            do: %{current | transcription: transcription},
            else: apply_source(room, %{current | transcription: transcription}, "primary")

        # Back inside the threshold (task 01a2865d stage 3): the notice
        # never moved, but the leave-to-rejoin span went untranscribed. One
        # marker for it, from the leave to now; past the threshold the
        # presence check has already dropped `:absent_since` and the down
        # branch above writes the one marker instead.
        %{absent_since: %DateTime{} = left_at} ->
          _ = write_gap(room, left_at, DateTime.utc_now(), "primary")
          %{current | transcription: transcription}

        _ ->
          %{current | transcription: transcription}
      end

    _ = put_state(room.id, current, next)
    {:reply, :ok, state}
  end

  def handle_call({:transcriber_present, room, false}, _from, state) do
    current = ensure_opened(room.id)
    now = DateTime.utc_now()

    next =
      if current.transcription.source == "device" or current.transcription.tier == :down,
        do: current,
        else: %{current | transcription: Map.put(current.transcription, :absent_since, now)}

    if next != current do
      Process.send_after(self(), {:presence_check, room, now}, threshold_ms())
    end

    _ = put_state(room.id, current, next)
    {:reply, :ok, state}
  end

  def handle_call({:segment_source, room, source}, _from, state) do
    source = if Map.has_key?(@source_tier, source), do: source, else: "primary"
    current = ensure_opened(room.id)
    _ = put_state(room.id, current, apply_source(room, current, source))
    {:reply, :ok, state}
  end

  def handle_call({:service, room_id, key, tier, reason}, _from, state) do
    current = ensure_opened(room_id)
    service = Map.fetch!(current, key)

    # A report about a baseline service is a real event even when the tier
    # and reason repeat (a hand-off that found no backup): it replaces the
    # map, which drops `baseline` (task 01a23a63).
    baseline? = Map.has_key?(service, :baseline)

    next =
      if service.tier == tier and service.reason == reason and not baseline?,
        do: current,
        else: Map.put(current, key, %{tier: tier, since: DateTime.utc_now(), reason: reason})

    _ = put_state(room_id, current, next)
    {:reply, :ok, state}
  end

  def handle_call({:device_unavailable, room}, _from, state) do
    current = ensure_opened(room.id)

    next =
      if not device_tier?(current.transcription) do
        # Normal or switched (a server route is serving): one browser's
        # recognizer failing changes nothing for the room (review round 2).
        current
      else
        now = DateTime.utc_now()

        # Stopped, never baseline.
        %{
          current
          | transcription:
              current.transcription
              |> Map.delete(:baseline)
              |> Map.merge(%{
                tier: :down,
                since: now,
                reason: :device_transcription_unavailable,
                recovered_at: nil
              }),
            gap: current.gap || %{started_at: now}
        }
      end

    _ = put_state(room.id, current, next)
    {:reply, :ok, state}
  end

  def handle_call({:stt_refused, code, details}, _from, state) do
    now = DateTime.utc_now()

    for {room_id, current} <- :ets.tab2list(@table) do
      t = current.transcription

      unless t.tier == :down and t.reason == code and Map.get(t, :refusal) == details do
        transcription =
          t
          |> Map.drop([:absent_since, :baseline])
          |> Map.merge(%{
            tier: :down,
            since: if(t.tier == :down and t.reason == code, do: t.since, else: now),
            reason: code,
            refusal: details,
            recovered_at: nil
          })

        put_state(room_id, current, %{
          current
          | transcription: transcription,
            gap: current.gap || %{started_at: now}
        })
      end
    end

    {:reply, :ok, state}
  end

  def handle_call(:stt_recovered, _from, state) do
    refusal_over(refused_rooms(), DateTime.utc_now())
    {:reply, :ok, state}
  rescue
    error ->
      Logger.warning("[ServiceState] recovery failed: #{Exception.message(error)}")
      {:reply, :ok, state}
  catch
    :exit, database_exit() ->
      Logger.warning("[ServiceState] recovery failed: no database connection")
      {:reply, :ok, state}
  end

  def handle_call(:stt_route_gone, _from, state) do
    now = DateTime.utc_now()

    for {room_id, current} <- :ets.tab2list(@table), route_gone_moves?(current.transcription) do
      # A refusal's open gap ends here: the devices take over.
      case current.gap && Meetings.get_room(room_id) do
        %Room{} = room -> close_gap(room, current.gap, now, "device")
        _ -> :ok
      end

      transcription =
        current.transcription
        |> Map.drop([:absent_since, :refusal, :baseline])
        |> Map.merge(%{
          tier: :reduced,
          since: now,
          source: "device",
          reason: :no_stt_route,
          recovered_at: nil
        })

      put_state(room_id, current, %{current | transcription: transcription, gap: nil})
    end

    {:reply, :ok, state}
  rescue
    error ->
      Logger.warning("[ServiceState] route-gone failed: #{Exception.message(error)}")
      {:reply, :ok, state}
  catch
    :exit, database_exit() ->
      Logger.warning("[ServiceState] route-gone failed: no database connection")
      {:reply, :ok, state}
  end

  def handle_call({:reset, room_id}, _from, state) do
    :ets.delete(@table, room_id)
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({:presence_check, room, left_at}, state) do
    current = get(room.id)

    if current.transcription[:absent_since] == left_at and humans_present?(room) do
      next = %{
        current
        | transcription:
            current.transcription
            |> Map.drop([:absent_since, :baseline])
            |> Map.merge(%{
              tier: :down,
              since: DateTime.utc_now(),
              reason: :transcriber_absent,
              recovered_at: nil
            }),
          gap: current.gap || %{started_at: left_at}
      }

      put_state(room.id, current, next)
    end

    {:noreply, state}
  rescue
    error ->
      Logger.warning("[ServiceState] presence check failed: #{Exception.message(error)}")
      {:noreply, state}
  catch
    :exit, database_exit() ->
      Logger.warning("[ServiceState] presence check failed: no database connection")
      {:noreply, state}
  end

  # The refusal that stopped the rooms may be over (`GatewayRoute.subscribe/0`).
  # Another node may have written that. Without a stopped room nothing is read; a
  # room opened from now on is seeded from a fresh `Readiness`. A route that is gone
  # is `stt_route_gone/0`'s.
  #
  # A room stopped by the monthly transcription limit waits for the next piece that
  # comes through: the record holds one refusal, and one of an agent may have taken
  # its place and ended.
  def handle_info(:hosting_entitlement, state) do
    Readiness.Cache.clear()

    rooms =
      Enum.reject(
        refused_rooms(),
        &match?({_id, %{transcription: %{refusal: %{limit: "dictation"}}}}, &1)
      )

    if rooms != [] do
      GatewayRoute.reset_cache()

      if GatewayRoute.unrefused?(), do: refusal_over(rooms, nil)
    end

    {:noreply, state}
  rescue
    error ->
      Logger.warning("[ServiceState] refusal check failed: #{Exception.message(error)}")
      {:noreply, state}
  catch
    :exit, database_exit() ->
      Logger.warning("[ServiceState] refusal check failed: no database connection")
      {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  # ── Transitions ───────────────────────────────────────────────────────

  defp refused_rooms do
    for {_id, %{transcription: %{tier: :down, reason: reason}}} = row <- :ets.tab2list(@table),
        refusal_reason?(reason),
        do: row
  end

  # These rooms, stopped by a refusal, go back to normal and their gaps close.
  # `recovered_at` set says "Transcription is back.".
  defp refusal_over(rooms, recovered_at) do
    now = DateTime.utc_now()

    for {room_id, current} <- rooms do
      case Meetings.get_room(room_id) do
        %Room{} = room -> close_gap(room, current.gap, now, nil)
        nil -> :ok
      end

      transcription =
        current.transcription
        |> Map.delete(:refusal)
        |> Map.merge(%{
          tier: :normal,
          since: now,
          source: "primary",
          reason: nil,
          recovered_at: recovered_at
        })

      put_state(room_id, current, %{current | transcription: transcription, gap: nil})
    end
  end

  defp apply_source(room, current, source) do
    t = current.transcription
    now = DateTime.utc_now()
    tier = Map.fetch!(@source_tier, source)

    if t.source == source and t.tier == tier do
      %{current | transcription: Map.delete(t, :absent_since)}
    else
      # Every source change is logged at the switch (v3 stage 5, review
      # F3b): a backup or the device taking over, and the primary coming
      # back, which nothing took over from (`took_over: "primary"`).
      took_over = source
      gap_start = if current.gap, do: current.gap.started_at, else: now
      write_gap(room, gap_start, now, took_over)

      # Whether this change lost speech ("About 1 minute wasn't
      # transcribed.") or not ("Nothing was missed.").
      missed = DateTime.compare(gap_start, now) == :lt

      recovered_at = if t.tier == :down and tier == :normal, do: now

      transcription =
        t
        |> Map.drop([:absent_since, :refusal, :baseline])
        |> Map.merge(%{
          tier: tier,
          since: now,
          source: source,
          reason: source_reason(source),
          recovered_at: recovered_at,
          missed: missed
        })

      %{current | transcription: transcription, gap: nil}
    end
  end

  defp source_reason("primary"), do: nil
  defp source_reason("backup"), do: :primary_unavailable
  defp source_reason("device"), do: :no_server_transcription

  defp close_gap(_room, nil, _now, _took_over), do: :ok

  defp close_gap(room, %{started_at: started_at}, now, took_over),
    do: write_gap(room, started_at, now, took_over)

  # Into the room's ONE transcript row, through the same append path every
  # segment takes (lock, dedupe, broadcast). Never fatal to the transition.
  defp write_gap(%Room{} = room, started_at, ended_at, took_over) do
    with name when is_binary(name) <- room.livekit_room_name,
         {:ok, transcript} <-
           Meetings.ensure_transcript(%{room_id: name, space_id: room.space_id}) do
      start_time =
        case transcript.started_at do
          %DateTime{} = t0 -> DateTime.diff(started_at, t0, :millisecond)
          _ -> 0
        end

      entry =
        TranscriptGap.build(%{
          started_at: started_at,
          ended_at: ended_at,
          took_over: took_over,
          start_time: start_time
        })

      with {:ok, _} = ok <- Meetings.append_segment(transcript.id, entry) do
        # The live transcript panes draw it (task 01a223a2 stage 4).
        broadcast_event(room.id, {:meeting_transcript_gap, room.id, entry})
        ok
      end
    end
  rescue
    error ->
      Logger.warning(
        "[ServiceState] gap write failed room=#{room.id}: #{Exception.message(error)}"
      )

      :error
  catch
    :exit, database_exit() ->
      Logger.warning("[ServiceState] gap write failed room=#{room.id}: no database connection")
      :error
  end

  defp ensure_opened(room_id) do
    case :ets.lookup(@table, room_id) do
      [{^room_id, state}] ->
        state

      [] ->
        state = seed(DateTime.utc_now())
        :ets.insert(@table, {room_id, state})
        broadcast(room_id, state)
        state
    end
  end

  # The device tier at once for every "no server route" reason; down only
  # when the owner switched transcription off. The assistant starts from its
  # runtime and backup pieces (task 01a223a2 stage 6). A device-tier room
  # seeded for one of `@baseline_reasons` carries `baseline: true` (task
  # 01a23a63 stage 1): the install's normal setup, not a fall.
  defp seed(now) do
    base = initial(now)
    pieces = readiness_pieces()

    transcription =
      case pieces[:transcription_primary] do
        %{state: :down, reason: :disabled_by_owner} ->
          %{base.transcription | tier: :down, reason: :disabled_by_owner}

        # A standing gateway refusal: stopped, with why (task 01a22918
        # stage 4), never the device tier.
        %{state: :down, reason: reason} = piece when is_atom(reason) ->
          if refusal_reason?(reason),
            do:
              base.transcription
              |> Map.merge(%{tier: :down, reason: reason, refusal: standing_refusal()}),
            else: %{base.transcription | tier: :reduced, source: "device", reason: piece.reason}

        %{state: state, reason: reason} when state in [:missing, :reduced] ->
          base.transcription
          |> Map.merge(%{tier: :reduced, source: "device", reason: reason})
          |> put_baseline(reason)

        %{state: :down, reason: reason} ->
          %{base.transcription | tier: :reduced, source: "device", reason: reason}

        _ ->
          base.transcription
      end

    # An answerable backup is not a switch until a hand-off happens
    # (`AssistantFallback.hand_off/3` moves it): the assistant starts normal
    # (v3 stage 5, review F2c). With no backup at all it is offline from the
    # start.
    assistant =
      case {pieces[:assistant_runtime], pieces[:assistant_backup]} do
        {%{state: :ok}, _} ->
          base.assistant

        {_, %{state: :ok}} ->
          base.assistant

        # Never set up: no runtime, no backup. Offline, as the baseline.
        {%{state: :missing, reason: runtime}, %{state: :missing, reason: :no_backup}}
        when runtime in @assistant_baseline_runtime_reasons ->
          Map.merge(base.assistant, %{tier: :down, reason: :no_backup, baseline: true})

        {%{}, %{}} ->
          %{base.assistant | tier: :down, reason: :no_backup}

        _ ->
          base.assistant
      end

    %{base | transcription: transcription, assistant: assistant}
  end

  defp put_baseline(transcription, reason) when reason in @baseline_reasons,
    do: Map.put(transcription, :baseline, true)

  defp put_baseline(transcription, _reason), do: transcription

  # The install positively declares, right now, that it has no server route.
  defp declared_no_route? do
    case readiness_pieces()[:transcription_primary] do
      %{state: state, reason: reason} when state in [:reduced, :missing] ->
        reason in @declared_no_route_reasons

      _ ->
        false
    end
  end

  defp standing_refusal do
    refusal_details(GatewayRoute.last_refusal() || %{})
  rescue
    _ -> refusal_details(%{})
  catch
    :exit, database_exit() -> refusal_details(%{})
  end

  # Whether a room moves to the device tier when the server route goes away.
  defp route_gone_moves?(t) do
    not device_tier?(t) and
      not match?(%{tier: :down, reason: :device_transcription_unavailable}, t) and
      not match?(%{tier: :down, reason: :disabled_by_owner}, t)
  end

  # The device is transcribing (reduced on the device), or about to (the
  # server transcriber is gone).
  defp device_tier?(%{tier: :reduced, source: "device"}), do: true
  defp device_tier?(%{tier: :down, reason: :transcriber_absent}), do: true
  defp device_tier?(_), do: false

  defp readiness_pieces do
    Readiness.summary().pieces
  rescue
    _ -> %{}
  catch
    :exit, database_exit() -> %{}
  end

  defp initial(now) do
    %{
      transcription: %{
        tier: :normal,
        since: now,
        source: "primary",
        reason: nil,
        recovered_at: nil,
        missed: false
      },
      spoken_replies: %{tier: :normal, since: now, reason: nil},
      assistant: %{tier: :normal, since: now, reason: nil},
      gap: nil
    }
  end

  defp put_state(room_id, current, next) do
    :ets.insert(@table, {room_id, next})
    if public_view(next) != public_view(current), do: broadcast(room_id, next)
    next
  end

  # `absent_since` is bookkeeping, not a notice: changing it is not a transition.
  defp public_view(state), do: update_in(state.transcription, &Map.delete(&1, :absent_since))

  defp broadcast(room_id, state),
    do: broadcast_event(room_id, {:meeting_service_state, room_id, public_view(state)})

  # The room topic (`/meetings` holds it) and the narrow service topic (the
  # chat-embedded call subscribes to that one only, so it never receives the
  # room topic's participant events).
  defp broadcast_event(room_id, event) do
    Phoenix.PubSub.broadcast(Platform.PubSub, MeetingsPubSub.room_topic(room_id), event)
    Phoenix.PubSub.broadcast(Platform.PubSub, MeetingsPubSub.service_topic(room_id), event)
  end

  @doc """
  Whether at least one human is active in `room`: the test the presence
  check uses, shared with `Platform.Meetings.TranscriberRedispatcher`. A
  plain read; it does not go through this process.
  """
  def humans_present?(%Room{id: room_id}) do
    room_id |> Meetings.active_participants() |> Enum.any?(&(not is_nil(&1.user_id)))
  end

  defp threshold_ms do
    Application.get_env(:platform, :transcriber_presence_threshold_seconds, @default_threshold_s) *
      1000
  end
end
