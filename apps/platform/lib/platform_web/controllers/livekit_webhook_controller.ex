defmodule PlatformWeb.LivekitWebhookController do
  @moduledoc """
  Receives LiveKit webhook events and processes transcription data.

  Handles:
  - `room_started` → auto-creates a transcript record for the meeting room
  - `room_finished` → finalizes the transcript and triggers the summary pipeline
  - `transcription` → appends transcription segments to the active transcript

  LiveKit sends webhooks as JSON with an `event` field indicating the event type.
  Signature verification uses the LiveKit API secret via HMAC-SHA256 on the
  `Authorization` header token (JWT-based), but is optional for initial integration.
  """

  use PlatformWeb, :controller

  alias Platform.Meetings

  require Logger

  # ── Handlers ─────────────────────────────────────────────────────────────

  @doc """
  Dispatch a LiveKit webhook on its `"event"` field.

  One clause per event type, in match order:

    * `room_started` — create the transcript record (phantom-room guarded).
    * `room_finished` — finalize the transcript and trigger the summary,
      sweeping phantom rows that have zero segments.
    * `transcription` — append segments to the active transcript.
    * `participant_joined` — upsert a resolvable `meeting_participants` row.
    * `participant_left` — set `left_at` on the matching active row.
    * any other `"event"` — logged and ignored.
    * no `"event"` key — ignored.

  Every clause answers `200` so LiveKit does not retry; "ignored" is carried
  in the response body, not the status. The reasoning specific to each clause
  is a comment on that clause, because `@doc` is per name/arity and a second
  one would be discarded by the compiler rather than appended.
  """
  # Handle `room_started` events — auto-create a transcript record.
  #
  # Guards on `Meetings.legit_room?/1` against the room payload so phantom
  # LiveKit rooms (auto-generated `RM_<random>` names produced without a
  # prior `CreateRoom`, or well-formed `space-<uuid>` names pointing at
  # non-existent spaces) never spawn transcripts. Task 019f3312 tightened
  # the guard from regex-only to regex + `chat_spaces` existence check
  # because the attacker-observed phantom-flood was hitting the webhook
  # with well-formed `space-<uuid>` names that satisfied the old regex.
  #
  # The persisted `room_id` prefers `name` over `sid` (flipped from the
  # previous `sid || name`) so legitimate rooms key transcript rows off
  # the stable app-controlled name; `sid` remains the fallback for
  # malformed / name-less payloads that somehow slip the guard.
  def handle(conn, %{"event" => "room_started", "room" => room} = _params) do
    room_id = room["name"] || room["sid"]
    room_name = room["name"]
    space_id = space_id_from_room_name(room_name)

    cond do
      not Meetings.legit_room?(room) ->
        # `:warning` (not `:info`) because a phantom-room delivery is a
        # signal worth noticing in prod — either LiveKit materialised
        # a room without our `CreateRoom` (mis-scoped token, webhook
        # replay after GC) or a client bypassed the app-controlled
        # naming contract.
        Logger.warning(
          "[LiveKit] Ignoring room_started for unregistered room #{inspect(room_name)} (sid=#{inspect(room["sid"])})"
        )

        conn |> put_status(:ok) |> json(%{status: "ignored", reason: "unregistered room"})

      room_id ->
        # Room activation is not proof of new capture. Replayed room_started
        # must leave a completed transcript and its filed completion untouched.
        case Meetings.ensure_transcript(%{
               room_id: room_id,
               space_id: space_id,
               capture_started: false
             }) do
          {:ok, transcript} ->
            Logger.info("[LiveKit] Created transcript #{transcript.id} for room #{room_id}")

            conn
            |> put_status(:created)
            |> json(%{status: "created", transcript_id: transcript.id})

          {:error, reason} ->
            Logger.warning(
              "[LiveKit] Failed to create transcript for room #{room_id}: #{inspect(reason)}"
            )

            conn
            |> put_status(:unprocessable_entity)
            |> json(%{status: "error", reason: inspect(reason)})
        end

      true ->
        conn |> put_status(:ok) |> json(%{status: "ignored", reason: "no room identifier"})
    end
  end

  # Handle `room_finished` events — finalize transcript and trigger summary.
  #
  # Includes a defensive post-hoc sweep for phantom transcripts: if the room
  # is not app-registered AND the transcript has zero segments, delete the
  # row outright instead of finalizing. Stage 2's `room_started` +
  # `transcription` guards should prevent phantom transcripts from being
  # created in the first place, but this belt-and-suspenders sweep catches
  # historical rows (created before this task shipped) or any case where a
  # phantom room slipped past the source filter. A phantom room that
  # somehow accumulated segments still gets finalized — that's not the
  # common case, but it's the safer default than silently dropping data.
  def handle(conn, %{"event" => "room_finished", "room" => room} = params) do
    room_id = room["name"] || room["sid"]

    # Deactivation symmetry for task 019e4b3e v4 stage 1: a real join flips
    # the room "active" (MeetingHooks.do_join → Meetings.activate_room).
    # LiveKit's `room_finished` is the canonical empty-room signal, so flip
    # the room back to "idle" + mark stragglers left here, otherwise rooms
    # would leak as "active" forever once the join-path activation lands.
    room_row = lookup_room(params)

    # Task 01a2865d stage 2: a finished room needs no transcriber.
    if room_row, do: note_room_closed(room_row)

    case room_row do
      %Meetings.Room{status: status} = active_room when status in ["active", "recording"] ->
        Meetings.finish_room(active_room)

      _ ->
        :ok
    end

    # End-meeting symmetry: `Meetings.start_meeting/1` drives a meeting
    # scheduled → live on auto-join, but nothing transitions it live → ended.
    # `room_finished` is LiveKit's canonical empty-room signal (fires ~20-30s
    # after the last participant leaves), so end the space's live meeting here
    # — otherwise it stays "Live now" forever. The status_changeset rejects
    # illegal transitions, but we still guard on the live lookup so a space
    # with only scheduled/ended meetings is a clean no-op.
    #
    # A DM or group-DM call (task 01a2391c stage 2, ADR 0067) is a `dm_call`
    # row that `get_live_meeting_for_space/1` never returns; its room
    # emptying ends it the same way.
    room_space_id = space_id_from_room_name(room["name"])

    case Meetings.get_live_meeting_for_space(room_space_id) ||
           Meetings.get_live_dm_call_for_space(room_space_id) do
      %Meetings.Meeting{} = live_meeting -> Meetings.end_meeting(live_meeting)
      _ -> :ok
    end

    result =
      cond do
        # A Voice tab 1:1 session is not a meeting (task 01a174e2): no summary,
        # no failure notice, no `:meeting_finished`. Checked BEFORE transcript
        # selection so nothing below can pick the voice row up.
        Meetings.voice_1to1_room?(room_row) ->
          discard_voice_1to1_transcripts(conn, room_row, room_id)

        room_id ->
          finalize_room_transcript(conn, room, room_id)

        true ->
          conn |> put_status(:ok) |> json(%{status: "ignored", reason: "no room identifier"})
      end

    if room_row && not Meetings.voice_1to1_room?(room_row) do
      Platform.Meetings.Completion.capture_finished_for_space(room_row.space_id)
    end

    result
  end

  # Handle `transcription` events — append segments to the active transcript.
  #
  # LiveKit sends transcription segments with participant identity, text,
  # start/end times, and language. Each segment is appended to the transcript's
  # JSONB segments array.
  def handle(conn, %{"event" => "transcription", "room" => room} = params) do
    room_id = room["name"] || room["sid"]
    room_name = room["name"]
    space_id = space_id_from_room_name(room_name)
    raw_segments = params["segments"] || []

    cond do
      not Meetings.legit_room?(room) ->
        # See `room_started` handler for the `:warning` (not `:info`)
        # rationale — same phantom-room signal, same operational value.
        Logger.warning(
          "[LiveKit] Ignoring transcription for unregistered room #{inspect(room_name)} (sid=#{inspect(room["sid"])})"
        )

        conn |> put_status(:ok) |> json(%{status: "ignored", reason: "unregistered room"})

      room_id && raw_segments != [] ->
        # `ensure_transcript/1` now reattaches to the room's existing row
        # (reopening it when a rejoin arrives after it left `recording`),
        # so segments land on the room's real transcript instead of on a
        # freshly created shadow. It covers the create-if-absent case too,
        # which is why the previous "look up, else ensure" pair collapsed
        # into a single call.
        case Meetings.ensure_transcript(%{room_id: room_id, space_id: space_id}) do
          {:ok, transcript} ->
            append_segments(conn, transcript.id, raw_segments, room_id)

          {:error, reason} ->
            Logger.warning(
              "[LiveKit] Failed to ensure transcript for room #{room_id}: #{inspect(reason)}"
            )

            conn
            |> put_status(:unprocessable_entity)
            |> json(%{status: "error", reason: inspect(reason)})
        end

      true ->
        conn
        |> put_status(:ok)
        |> json(%{status: "ignored", reason: "no room identifier or empty segments"})
    end
  end

  # Handle `participant_joined` events — upsert a resolvable
  # `meeting_participants` row so the rail/gallery render the joiner's real
  # name (not the literal "User"). The webhook is the only server-side
  # signal that a participant actually connected to the LiveKit room.
  def handle(conn, %{"event" => "participant_joined"} = params) do
    participant = normalize_participant(params)

    if Meetings.companion_identity?(participant["identity"]) do
      ignore_companion(conn, "participant_joined")
    else
      handle_participant_joined(conn, params, participant)
    end
  end

  # Handle `participant_left` events — set `left_at` on the matching active
  # row. Tolerates a leave for a participant we never recorded.
  def handle(conn, %{"event" => "participant_left"} = params) do
    participant = normalize_participant(params)

    if Meetings.companion_identity?(participant["identity"]) do
      ignore_companion(conn, "participant_left")
    else
      handle_participant_left(conn, params, participant)
    end
  end

  # Catch-all for unhandled event types.
  def handle(conn, %{"event" => event} = _params) do
    Logger.debug("[LiveKit] Ignoring event: #{event}")
    conn |> put_status(:ok) |> json(%{status: "ignored", reason: "unhandled event: #{event}"})
  end

  def handle(conn, _params) do
    conn |> put_status(:ok) |> json(%{status: "ignored", reason: "no event field"})
  end

  # `room_finished` for a room stamped `"voice_1to1"` (task 01a174e2).
  #
  # The transcriber is still dispatched into a voice session's room (it rides
  # on room creation and a later DM call needs it), so the room holds a
  # `recording` row. Every such row is taken out of the summary path WITHOUT
  # `complete_transcript/2`: that call is not silent (Scribe attention, the
  # briefing refresh), and a `complete` row holding segments would be chosen
  # by `get_summarizable_transcript_for_room/1` on the NEXT call's
  # `room_finished`, which would then answer "already finalized" and never
  # summarize that call.
  #
  #   * a row created during this session (inserted at or after the stamp) or
  #     holding no segments is deleted;
  #   * an older row that `ensure_transcript/1` re-opened goes back to
  #     `failed` with reason `:voice_1to1_session`. `fail_transcript/3` posts
  #     nothing to the space (telemetry + audit only).
  #
  # `maybe_trigger_summary/1` is skipped entirely, which also skips the
  # `:meeting_finished` broadcast (the responsibility router's second summary
  # path). Nothing is left in `processing`, so SummarizerSweeper has nothing
  # to post a fallback for. The mode is cleared last.
  # The fallback summary (task 01a1b6c3): a Voice tab session the LiveView
  # never closed (tab killed, crash) gets its one summary row here.
  # `VoiceSession.finish/1` is idempotent per session, so a session the
  # LiveView already closed posts nothing. Never fails the webhook.
  defp finish_voice_sessions(%Meetings.Room{space_id: space_id}) when is_binary(space_id) do
    {:ok, posted} = Platform.Meetings.VoiceSession.finish_unfinished(space_id)
    posted
  rescue
    e ->
      Logger.warning("[LiveKit] voice summary fallback failed: #{Exception.message(e)}")
      0
  end

  defp finish_voice_sessions(_room_row), do: 0

  defp discard_voice_1to1_transcripts(conn, room_row, room_id) do
    since = Meetings.session_mode_started_at(room_row)

    {deleted, failed} =
      room_id
      |> Meetings.list_transcripts_for_room()
      |> Enum.filter(&(&1.status == "recording"))
      |> Enum.reduce({0, 0}, fn transcript, {deleted, failed} ->
        if voice_session_row?(transcript, since) do
          _ = Meetings.delete_transcript(transcript)
          {deleted + 1, failed}
        else
          _ = Meetings.fail_transcript(transcript.id, nil, :voice_1to1_session)
          {deleted, failed + 1}
        end
      end)

    {:ok, _} = Meetings.clear_session_mode(room_row)
    summaries = finish_voice_sessions(room_row)

    Logger.info(
      "[LiveKit] room_finished for voice_1to1 room #{inspect(room_id)}: no meeting " <>
        "finalization (deleted=#{deleted} failed=#{failed} voice_summaries=#{summaries})"
    )

    conn
    |> put_status(:ok)
    |> json(%{
      status: "ignored",
      reason: "voice_1to1_session",
      deleted_transcripts: deleted,
      failed_transcripts: failed
    })
  end

  defp voice_session_row?(%{segments: segments}, _since) when segments in [nil, []], do: true

  defp voice_session_row?(%{inserted_at: inserted_at}, %DateTime{} = since),
    do: DateTime.compare(inserted_at, since) != :lt

  defp voice_session_row?(_transcript, _since), do: false

  defp finalize_room_transcript(conn, room, room_id) do
    room_name = room["name"]

    # Room-wide selection, not "the newest recording row": the row that
    # should be finalized and summarised is the one HOLDING THE CONTENT.
    # A late rejoin can leave an empty row sitting beside the populated
    # one, and summarising the empty one is what produced user-visible
    # prose claiming no transcript arrived while a full transcript for
    # the same room sat in the database.
    case Meetings.get_summarizable_transcript_for_room(room_id) do
      nil ->
        Logger.debug("[LiveKit] No active transcript for room #{room_id} on room_finished")

        conn
        |> put_status(:ok)
        |> json(%{status: "ignored", reason: "no active transcript"})

      %{status: status} = transcript when status in ["processing", "complete"] ->
        # Already finalized or summarised. `get_summarizable_transcript_for_room/1`
        # deliberately returns rows in any status (the caller decides), so a
        # re-delivered `room_finished` is absorbed here rather than pushing a
        # completed row back into `processing` and dispatching a second
        # summary. `failed` is NOT absorbed: re-running a failed row is
        # recovery, which is the outcome this task wants.
        Logger.debug(
          "[LiveKit] Transcript #{transcript.id} for room #{room_id} already #{status}"
        )

        conn
        |> put_status(:ok)
        |> json(%{status: "ignored", reason: "transcript already finalized"})

      transcript ->
        cond do
          # Whole-room emptiness, not this row's. Deleting an empty row
          # while a populated sibling exists is fine; deleting on a
          # per-row check when the ROOM does hold content is the same
          # class of bug as summarising the empty row.
          not Meetings.legit_room?(room) and not Meetings.room_has_segments?(room_id) ->
            # Phantom room with no accumulated audio: drop the row entirely
            # rather than finalize + dispatch a summary. This is the
            # sweep half of stage 2's source-filter — anything that got
            # in before stage 2's guards existed, or that races past
            # them, gets cleaned up here.
            Logger.info(
              "[LiveKit] Deleting phantom transcript #{transcript.id} for unregistered room " <>
                "#{inspect(room_name)} (sid=#{inspect(room["sid"])}) with 0 segments"
            )

            case Meetings.delete_transcript(transcript) do
              {:ok, deleted} ->
                conn
                |> put_status(:ok)
                |> json(%{
                  status: "deleted",
                  reason: "phantom_empty_transcript",
                  transcript_id: deleted.id
                })

              {:error, reason} ->
                Logger.warning(
                  "[LiveKit] Failed to delete phantom transcript #{transcript.id}: #{inspect(reason)}"
                )

                conn
                |> put_status(:unprocessable_entity)
                |> json(%{status: "error", reason: inspect(reason)})
            end

          true ->
            case Meetings.finalize_transcript(transcript.id) do
              {:ok, finalized} ->
                Logger.info("[LiveKit] Finalized transcript #{finalized.id} for room #{room_id}")

                # Trigger async LLM summary generation
                maybe_trigger_summary(finalized)

                # Report the transcript's RESULTING status: the summary
                # path can mark a zero-segment transcript failed when a
                # transcriber was present, and a flat "finalized" here
                # would report that delivery failure as a clean run.
                transcript_status =
                  case Meetings.get_transcript(finalized.id) do
                    nil -> finalized.status
                    current -> current.status
                  end

                conn
                |> put_status(:ok)
                |> json(%{
                  status: "finalized",
                  transcript_status: transcript_status,
                  transcript_id: finalized.id,
                  segment_count: length(finalized.segments)
                })

              {:error, reason} ->
                Logger.warning(
                  "[LiveKit] Failed to finalize transcript #{transcript.id}: #{inspect(reason)}"
                )

                conn
                |> put_status(:unprocessable_entity)
                |> json(%{status: "error", reason: inspect(reason)})
            end
        end
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  defp append_segments(conn, transcript_id, raw_segments, room_id) do
    results =
      Enum.map(raw_segments, fn seg ->
        segment = normalize_segment(seg)
        Meetings.append_segment(transcript_id, segment)
      end)

    errors = Enum.filter(results, &match?({:error, _}, &1))

    if errors == [] do
      Logger.debug(
        "[LiveKit] Appended #{length(raw_segments)} segments to transcript for room #{room_id}"
      )

      conn
      |> put_status(:ok)
      |> json(%{
        status: "appended",
        transcript_id: transcript_id,
        segments_appended: length(raw_segments)
      })
    else
      Logger.warning(
        "[LiveKit] #{length(errors)} segment(s) failed for room #{room_id}: #{inspect(errors)}"
      )

      conn
      |> put_status(:ok)
      |> json(%{
        status: "partial",
        transcript_id: transcript_id,
        segments_appended: length(raw_segments) - length(errors),
        segments_failed: length(errors)
      })
    end
  end

  # Resolve the meeting room from a webhook payload. Room name lives at
  # `room["name"]` (e.g. `"space-<uuid>"`); returns nil when absent or
  # when no room row exists yet.
  defp lookup_room(%{"room" => %{"name" => name}}) when is_binary(name) do
    Meetings.get_room_by_name(name)
  end

  defp lookup_room(_params), do: nil

  # LiveKit nests the participant under `participant`; older/flattened
  # payloads put `identity`/`name` at the top level. Mirror the
  # `seg["participant_identity"] || seg["identity"]` fallback in
  # normalize_segment/1.
  defp normalize_participant(%{"participant" => participant}) when is_map(participant),
    do: participant

  defp normalize_participant(params), do: params

  defp normalize_segment(seg) do
    %{
      "participant_identity" => seg["participant_identity"] || seg["identity"],
      "speaker_name" => seg["speaker_name"] || seg["name"],
      "text" => seg["text"] || "",
      "start_time" => seg["start_time"] || 0,
      "end_time" => seg["end_time"] || 0,
      "language" => seg["language"],
      "final" => seg["final"] != false
    }
    |> then(fn normalized ->
      case seg["id"] do
        id when is_binary(id) and id != "" -> Map.put(normalized, "id", id)
        _ -> normalized
      end
    end)
  end

  defp maybe_trigger_summary(transcript) do
    _ = Platform.Meetings.Summarizer.summarize_async(transcript)

    # M8 stage 3: broadcast the canonical `:meeting_finished` event so
    # the responsibility router can fire `meetings.summarize`.
    #
    # It used to be UNCONDITIONAL, on the reasoning that a broadcast is
    # a notification and subscribers decide whether to act. Task
    # 019ff6f3 stage 3: for a ZERO-SEGMENT row in a room that holds
    # transcribed content on another row, no subscriber has the
    # information to make that decision. The router fires
    # `meetings.summarize` for whichever transcript_id it is handed, and
    # an empty row handed to a summariser produces prose denying the
    # meeting had content — while the populated sibling goes
    # unsummarised. `Summarizer.summarize_async/1` above now refuses the
    # same case; broadcasting anyway would just route around that
    # refusal through the other dispatch path.
    #
    # Why the check is room-scoped and not row-scoped: a negative claim
    # about a room ("nothing was said here") is only true if it holds
    # for every row in that room. This row's emptiness is not evidence
    # about the room.
    if suppress_meeting_finished?(transcript) do
      Logger.warning(
        "[LiveKit] Suppressing meeting_finished broadcast for empty transcript " <>
          "#{transcript.id}: room #{transcript.room_id} holds transcribed content on " <>
          "another row, which is the row that should be summarised"
      )
    else
      Platform.Meetings.PubSub.broadcast_meeting_finished(transcript.room_id, %{
        transcript_id: transcript.id,
        room_id: transcript.room_id,
        space_id: Map.get(transcript, :space_id)
      })
    end

    :ok
  end

  # REACHABILITY, stated honestly: with stage 2's
  # `Meetings.get_summarizable_transcript_for_room/1` selecting the row
  # this function is handed, a room that holds content elsewhere hands
  # us the POPULATED row, so this guard does not fire on the webhook
  # path today. It is belt-and-braces at a second seam, not the primary
  # fix — the primary fix is the selector, and `Summarizer` carries the
  # same refusal for callers that reach it another way. Kept because the
  # selector is one line away from being changed by somebody who does
  # not know this, and because an unconditional broadcast is what let a
  # summary get dispatched for an empty row in the first place.
  #
  # Zero segments on THIS row AND content somewhere else in the room.
  # Either half alone is fine: an empty room broadcasts (genuine
  # silence is a real outcome), and a populated row always broadcasts.
  defp suppress_meeting_finished?(%{segments: segments, room_id: room_id})
       when is_list(segments) and is_binary(room_id) do
    segments == [] and Platform.Meetings.room_has_segments?(room_id)
  end

  defp suppress_meeting_finished?(_), do: false

  # LiveKit room names in Burrow follow `space-<uuid>` — recover the space
  # UUID from the name so transcripts can be linked back to their space.
  defp space_id_from_room_name("space-" <> uuid) do
    if String.length(uuid) == 36, do: uuid, else: nil
  end

  defp space_id_from_room_name(_), do: nil

  # A companion (`video:user:<uuid>`, the iOS app's video-only second
  # connection, task 01a13ca2) is the same person as their `user:` connection
  # and owns no roster row: writing one would broadcast a join, count toward
  # attendance and show up in the agent-visible roster. So its join and leave
  # write nothing, broadcast nothing and start nothing. The debug line
  # carries NO identity: the identity holds a user uuid.
  defp ignore_companion(conn, event) do
    Logger.debug("[LiveKit] #{event} ignored: companion connection")
    conn |> put_status(:ok) |> json(%{status: "ignored", reason: "companion"})
  end

  defp handle_participant_joined(conn, params, participant) do
    case lookup_room(params) do
      nil ->
        conn |> put_status(:ok) |> json(%{status: "ignored", reason: "unknown room"})

      room ->
        case Meetings.upsert_live_participant(room, %{
               identity: participant["identity"],
               name: participant["name"],
               sid: participant["sid"],
               # LiveKit itself reports this joiner: the row is confirmed
               # (task 01a28136, `Platform.Meetings.DmCall`'s unconfirmed cap).
               livekit_seen_at: DateTime.utc_now() |> DateTime.to_iso8601()
             }) do
          {:ok, p} ->
            Logger.info(
              "[LiveKit] participant_joined room=#{room.livekit_room_name} " <>
                "identity=#{participant["identity"]} participant_id=#{p.id}"
            )

            note_service_presence(room, p, true)
            # Back after its call state was released (task 01a2bd9f stage 3,
            # Moore's item 2): only when the person has none at all.
            Meetings.restore_call_state(room.space_id, p.user_id)

            conn |> put_status(:ok) |> json(%{status: "ok", participant_id: p.id})

          {:error, reason} ->
            Logger.warning(
              "[LiveKit] participant_joined upsert failed for room #{room.livekit_room_name}: " <>
                inspect(reason)
            )

            conn |> put_status(:unprocessable_entity) |> json(%{status: "error"})
        end
    end
  end

  defp handle_participant_left(conn, params, participant) do
    case lookup_room(params) do
      nil ->
        conn |> put_status(:ok) |> json(%{status: "ignored", reason: "unknown room"})

      room ->
        case Meetings.mark_live_participant_left(room, %{
               identity: participant["identity"],
               name: participant["name"],
               sid: participant["sid"],
               # protojson names it `disconnectReason`; accept the proto
               # name too so a server configured for proto names still works.
               disconnect_reason:
                 participant["disconnectReason"] || participant["disconnect_reason"]
             }) do
          {:ok, p} ->
            note_service_presence(room, p, false)
            # The person's call state goes with the row (task 01a2bd9f,
            # Moore's must (b)), only while it names this space and they
            # have no open row left there.
            Meetings.release_call_state(room.space_id, p.user_id)
            conn |> put_status(:ok) |> json(%{status: "ok", participant_id: p.id})

          # An older LiveKit session of an identity that has since rejoined
          # (DUPLICATE_IDENTITY, by sid or by the reported disconnectReason);
          # the row belongs to the newer session.
          {:error, :superseded} ->
            conn
            |> put_status(:ok)
            |> json(%{status: "ignored", reason: "superseded participant session"})

          {:error, :not_found} ->
            conn |> put_status(:ok) |> json(%{status: "ignored", reason: "participant not found"})
        end
    end
  end

  # Task 01a223a2 stage 3: the room's service state hears every join (its
  # first sight seeds it from Readiness) and the transcriber's own joins and
  # leaves; the re-dispatch loop hears them too. Never fails the webhook.
  defp note_room_closed(%Meetings.Room{id: room_id}) do
    Platform.Meetings.TranscriberRedispatcher.room_closed(room_id)
  rescue
    error ->
      Logger.warning("[LiveKit] transcriber re-dispatch stop failed: #{Exception.message(error)}")
      :ok
  end

  defp note_service_presence(room, participant, joined?) do
    _ = Platform.Meetings.ServiceState.open(room)

    if Meetings.transcriber_participant?(participant) do
      Platform.Meetings.ServiceState.transcriber_present(room, joined?)

      # Task 01a2865d stage 2: a transcriber job that ended while humans are
      # still in the room is dispatched again until its join is seen.
      if joined?,
        do: Platform.Meetings.TranscriberRedispatcher.transcriber_joined(room),
        else: Platform.Meetings.TranscriberRedispatcher.transcriber_left(room)
    end

    :ok
  rescue
    error ->
      Logger.warning("[LiveKit] service state update failed: #{Exception.message(error)}")
      :ok
  end
end
