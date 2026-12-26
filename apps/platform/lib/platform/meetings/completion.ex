defmodule Platform.Meetings.Completion do
  @moduledoc """
  One persisted completion run per meeting. Capture and summarization finish
  before the scribe sees an ordered snapshot; only the triage officer files.
  Dispatch delivery is not completion: callbacks advance the durable run.
  """
  import Ecto.Query
  alias Platform.{Repo, Meetings}

  alias Platform.Meetings.{
    Meeting,
    Transcript,
    Room,
    CompletionRun,
    CompletionPrompt,
    Triage,
    MeetingBriefing,
    MeetingBriefings,
    MeetingCandidate
  }

  alias Platform.Chat.Canvas
  alias Platform.Responsibilities.RuntimeGate

  # Task 01a28658 stage 1: redelivery is bounded. A role-phase (scribe, then
  # triage) gets at most this many DELIVERED frames; a failed delivery (role
  # unassigned, runtime offline, empty prompt) does not count. The wait before
  # delivery n+1 is `@first_backoff_seconds * 2^(n-1)`: 2, 4, 8, 16 minutes,
  # and after the last one the same 32-minute wait before the run parks.
  @max_delivery_attempts 5
  @first_backoff_seconds 120

  @parked_statuses ~w(scribe_failed triage_failed)

  # Swept at every tick; older ones once an hour (`sweep/1`).
  @recent_seconds 48 * 3600
  @waiting_seconds 7 * 86_400

  # Only a real meeting opens a completion run: a `dm_call` (ADR 0067) has no
  # scribe, triage, brief synthesis or briefing canvas, so it answers like a
  # meeting that has not ended.
  def resume(meeting_id) do
    with %Meeting{status: "ended", kind: "meeting"} = meeting <- Repo.get(Meeting, meeting_id) do
      Repo.insert!(%CompletionRun{meeting_id: meeting.id},
        on_conflict: :nothing,
        conflict_target: :meeting_id
      )

      outcome = locked(meeting.id, fn run -> advance(run, meeting) end)
      Platform.Responsibilities.Handlers.MeetingBriefSynthesis.run(meeting.id)
      refresh_briefing(meeting)
      outcome
    else
      _ -> {:error, :meeting_not_ended}
    end
  end

  def transcript_changed(%Transcript{space_id: nil}), do: :ok

  def transcript_changed(%Transcript{meeting_id: meeting_id}) when is_binary(meeting_id) do
    case Repo.get(Meeting, meeting_id) do
      %Meeting{status: "ended"} -> resume(meeting_id)
      _ -> :ok
    end
  end

  def transcript_changed(%Transcript{space_id: space_id} = transcript) do
    started_at = transcript.started_at || transcript.inserted_at

    case Repo.one(
           from(m in Meeting,
             where: m.chat_space_id == ^space_id and m.status == "ended",
             where: m.started_at <= ^started_at and m.ended_at >= ^started_at,
             order_by: [desc: m.started_at],
             limit: 1
           )
           |> Meeting.only_meetings()
         ) do
      nil -> :ok
      meeting -> resume(meeting.id)
    end
  end

  def capture_finished_for_space(space_id) do
    case Repo.one(
           from(m in Meeting,
             where: m.chat_space_id == ^space_id and m.status == "ended",
             order_by: [desc: m.started_at],
             limit: 1
           )
           |> Meeting.only_meetings()
         ) do
      nil ->
        :ok

      meeting ->
        case Repo.transaction(fn ->
               Meetings.lock_transcript_space(meeting)
               finish_capture(meeting, space_id)
             end) do
          {:ok, result} -> result
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp finish_capture(meeting, space_id) do
    resume(meeting.id)

    Repo.all(from(t in Transcript, where: t.space_id == ^space_id and t.status == "recording"))
    |> Enum.filter(&(&1.segments != [] and belongs_to_meeting?(&1, meeting)))
    |> Enum.each(fn transcript ->
      case Meetings.finalize_transcript(transcript.id) do
        {:ok, finalized} -> Platform.Meetings.Summarizer.summarize_async(finalized)
        _ -> :ok
      end
    end)

    Repo.update_all(
      from(r in CompletionRun,
        where: r.meeting_id == ^meeting.id and is_nil(r.capture_finished_at)
      ),
      set: [capture_finished_at: DateTime.utc_now()]
    )

    resume(meeting.id)
  end

  # Called only inside the successful capture/segment write transaction. The
  # space lock orders input writes against snapshots and callback acceptance.
  def input_changed(transcript, opts \\ [])
  def input_changed(%Transcript{space_id: nil}, _opts), do: :ok

  def input_changed(%Transcript{} = transcript, opts) do
    meeting =
      if transcript.meeting_id do
        Repo.get(Meeting, transcript.meeting_id)
      else
        Repo.all(
          from(m in Meeting,
            where: m.chat_space_id == ^transcript.space_id,
            order_by: [desc: m.started_at]
          )
          |> Meeting.only_meetings()
        )
        |> Enum.find(&belongs_to_meeting?(transcript, &1))
      end

    if meeting, do: reopened(meeting.id, opts), else: :ok
  end

  def reopened(meeting_id, opts \\ []) do
    locked(meeting_id, fn run ->
      # Coalesce input within an already-open capture. Replayed capture starts
      # do not mint a new callback identity, but a late append after a snapshot does.
      if run.status != "waiting" or not is_nil(run.capture_finished_at) do
        save(run,
          generation: run.generation + 1,
          capture_finished_at:
            if(Keyword.get(opts, :capture_started, false), do: nil, else: run.capture_finished_at),
          dispatched_at: nil,
          status: "waiting",
          snapshot_hash: nil
        )
      end

      :ok
    end)

    :ok
  end

  @doc """
  Retry what no event will: a role that was away, a parked run, the briefing
  deadline, a delivery that failed.

  ONE query decides who needs it (`due_query/1`), so a meeting that is filed and
  delivered costs nothing, however many there are. `older?: false` looks only at
  meetings that ended in the last #{div(@recent_seconds, 3600)} hours; the older
  ones are for `Platform.Meetings.MeetingSweeper` to ask for once an hour.

  A run that is still "waiting" #{div(@waiting_seconds, 86_400)} days after its meeting ended leaves the sweep:
  most such meetings never had a transcript and never will. It is not lost. A
  transcript that comes later calls `resume/1` itself (`transcript_changed/1`). A
  PARKED run stays for good: it waits for a role to change hands, and no event
  tells it.

  So nothing may count on the sweep to bring a CHANGE into a delivered briefing:
  the place that makes the change delivers it (`transcript_changed/1`,
  `synthesis_changed/4`, `MeetingBriefings.refresh_for_candidate/1` and
  `refresh_for_task/1`).
  """
  @spec sweep(keyword()) :: :ok
  def sweep(opts \\ []) do
    opts
    |> Keyword.get(:older?, true)
    |> due_query()
    |> Repo.all()
    |> Enum.each(&retry/1)
  end

  # One meeting that raises must not cost the others their turn.
  defp retry(meeting_id) do
    resume(meeting_id)
  rescue
    error ->
      require Logger
      Logger.warning("Meeting #{meeting_id} retry failed: #{Platform.LogShape.of(error)}")
      :ok
  end

  # The ended meetings with something left to do: not filed, a synthesis nobody
  # has started, or a briefing that is not with every attendee. A synthesis that
  # was started and never came back is not retried by `resume/1`; it only holds the
  # briefing until the deadline, which the last condition covers.
  defp due_query(older?) do
    waiting_since = DateTime.add(DateTime.utc_now(), -@waiting_seconds)

    unfinished =
      dynamic(
        [_m, r, _b],
        is_nil(r.id) or r.status != "filed" or
          fragment(
            "(? ->> 'status' = 'pending' AND ? ->> 'snapshot_hash' = ? AND ? ->> 'claimed' IS DISTINCT FROM 'true')",
            r.synthesis,
            r.synthesis,
            r.snapshot_hash,
            r.synthesis
          ) or ^MeetingBriefings.undelivered()
      )

    from(m in Meeting,
      left_join: r in CompletionRun,
      on: r.meeting_id == m.id,
      left_join: b in MeetingBriefing,
      on: b.meeting_id == m.id,
      where: m.status == "ended",
      where: is_nil(r.id) or r.status != "waiting" or m.ended_at >= ^waiting_since,
      where: ^unfinished,
      order_by: [asc: m.ended_at, asc: m.id],
      select: m.id
    )
    |> Meeting.only_meetings()
    |> recent(older?)
  end

  defp recent(query, true), do: query

  defp recent(query, false) do
    since = DateTime.add(DateTime.utc_now(), -@recent_seconds)
    where(query, [m], m.ended_at >= ^since)
  end

  def scribe_complete(agent_id, params) do
    callback(agent_id, "meeting_scribe", params, fn run, meeting, canvas ->
      cond do
        run.status == "filed" ->
          result(run)

        run.canvas_id && run.canvas_id != canvas.id ->
          {:error, :canvas_mismatch}

        true ->
          # Scribe → triage hands the run to a new role-phase with its own
          # delivery budget. A repeated scribe callback on a run already in
          # triage keeps triage's count, so it cannot reset a triage park.
          phase_reset =
            if run.status in ["triage_pending", "triage_dispatched", "triage_failed"],
              do: [],
              else: [dispatch_attempts: 0, dispatched_agent_id: nil] ++ unparked()

          run =
            save(
              run,
              [canvas_id: canvas.id, status: "triage_pending", last_error: nil] ++ phase_reset
            )

          :ok = synthesis_changed(meeting.id, run.id, run.snapshot_hash, "pending")
          dispatch_triage(run, meeting)
          result(Repo.get!(CompletionRun, run.id))
      end
    end)
  end

  def triage_file(agent_id, params) do
    outcome =
      callback(agent_id, "triage_officer", params, fn run, meeting, canvas ->
        with true <- run.canvas_id == canvas.id || {:error, :canvas_mismatch},
             true <-
               run.status in ["triage_pending", "triage_dispatched", "triage_failed", "filed"] ||
                 {:error, :scribe_incomplete},
             items when is_list(items) <- params["action_items"],
             :ok <- validate_priorities(items),
             :ok <- validate_items(items, run, canvas),
             :ok <- validate_candidate_provenance(items, run, meeting) do
          {ledger, errors} =
            Enum.reduce(items, {run.item_results, []}, fn item, {ledger, errors} ->
              key = item["item_id"]

              cond do
                Map.has_key?(ledger, key) ->
                  {ledger, errors}

                item["decision"] in ["duplicate", "conflict", "exclude"] ->
                  {Map.put(ledger, key, %{
                     "status" => item["decision"],
                     "candidate_ids" => item["candidate_ids"] || []
                   }), errors}

                true ->
                  case Triage.file_tasks_from_canvas(canvas,
                         project_id: meeting.project_id,
                         meeting_id: meeting.id,
                         transcript_id: run.transcript_id,
                         agent_id: agent_id,
                         action_items: [triage_item(item)],
                         render_junk_control: false,
                         extra_metadata: %{
                           "completion_run_id" => run.id,
                           "completion_item_id" => key,
                           "source_segment_ids" => item["source_segment_ids"]
                         }
                       ) do
                    {:ok, %{errors: []} = filed} ->
                      entry = %{
                        "status" => "processed",
                        "candidate_ids" => item["candidate_ids"] || [],
                        "task_ids" => Enum.map(filed.filed, & &1.id),
                        "existing_task_ids" => Enum.map(filed.skipped, & &1.existing_task_id)
                      }

                      {Map.put(ledger, key, entry), errors}

                    {:ok, failure} ->
                      {ledger, [inspect(failure.errors) | errors]}

                    {:error, reason} ->
                      {ledger, [inspect(reason) | errors]}
                  end
              end
            end)

          run =
            save(
              run,
              [
                item_results: ledger,
                status: if(errors == [], do: "filed", else: "triage_pending"),
                last_error: if(errors == [], do: nil, else: Enum.join(errors, "; "))
              ] ++ if(errors == [], do: unparked(), else: [])
            )

          result(run)
        else
          {:error, _} = error -> error
          _ -> {:error, :invalid_action_items}
        end
      end)

    # CanvasServer may persist synchronously. Call it after the filing
    # transaction commits, so its own connection can see the ledger and does
    # not wait on the callback's checked-out database connection.
    ensure_run_control(outcome)
  end

  defp ensure_run_control({:ok, %{task_ids: [_ | _]} = response}) do
    canvas = %{id: response.canvas_id}

    case Triage.ensure_completion_batch_control(canvas, response.run_id) do
      :ok ->
        {:ok, response}

      {:error, reason} ->
        locked(response.meeting_id, fn run ->
          run
          |> save(status: "triage_pending", last_error: "batch control: #{inspect(reason)}")
          |> result()
        end)
    end
  end

  defp ensure_run_control(outcome), do: outcome

  @doc "Register or complete an optional synthesis prerequisite for a specific captured snapshot."
  def synthesis_changed(meeting_id, run_id, snapshot_hash, status)
      when status in ["pending", "complete"] do
    outcome =
      locked(meeting_id, fn run ->
        with %Meeting{status: "ended"} = meeting <-
               Repo.one(from(m in Meeting, where: m.id == ^meeting_id, lock: "FOR UPDATE")),
             true <- run.id == run_id and run.snapshot_hash == snapshot_hash,
             {:ok, current, _} <- snapshot(meeting),
             true <- snapshot_hash(run, current) == snapshot_hash do
          save(run, synthesis: %{"snapshot_hash" => snapshot_hash, "status" => status})
          :ok
        else
          _ -> {:error, :stale_snapshot}
        end
      end)

    if outcome == :ok, do: refresh_briefing(Repo.get!(Meeting, meeting_id))
    outcome
  end

  defp refresh_briefing(meeting) do
    Platform.Meetings.MeetingBriefings.deliver(meeting)
  rescue
    error ->
      require Logger
      Logger.warning("Meeting briefing retry failed: #{Exception.message(error)}")
      :ok
  end

  defp callback(agent_id, role, params, fun) do
    with true <-
           (is_binary(agent_id) and Platform.Roles.agent_id_for_role(role) == agent_id) ||
             {:error, :unauthorized_role},
         true <-
           Enum.all?(
             ~w(meeting_id run_id transcript_id canvas_id),
             &Platform.UUID.valid?(params[&1])
           ) || {:error, :invalid_identity},
         %Meeting{status: "ended"} = meeting <- Repo.get(Meeting, params["meeting_id"]),
         %Canvas{deleted_at: nil} = canvas <- Repo.get(Canvas, params["canvas_id"]),
         true <- canvas.space_id == meeting.chat_space_id || {:error, :foreign_canvas} do
      outcome =
        locked(meeting.id, fn run ->
          current = Repo.one!(from(m in Meeting, where: m.id == ^meeting.id, lock: "FOR UPDATE"))

          with true <- current.status == "ended" || {:error, :meeting_not_finalized},
               true <- not is_nil(run.capture_finished_at) || {:error, :capture_active},
               true <-
                 (run.id == params["run_id"] and run.transcript_id == params["transcript_id"] and
                    run.snapshot_hash == params["snapshot_hash"]) || {:error, :run_mismatch},
               {:ok, snapshot, _} <- snapshot(meeting),
               true <-
                 snapshot_hash(run, snapshot) == run.snapshot_hash ||
                   {:error, :transcript_changed} do
            fun.(run, meeting, canvas)
          end
        end)

      Platform.Responsibilities.Handlers.MeetingBriefSynthesis.run(meeting.id)
      refresh_briefing(meeting)
      outcome
    else
      {:error, _} = error -> error
      _ -> {:error, :meeting_not_finalized}
    end
  end

  defp validate_items(items, run, canvas) do
    item_ids = canvas_item_ids(canvas.document) |> MapSet.new()
    segments = MapSet.new(Enum.map(run.snapshot["segments"] || [], & &1["id"]))

    valid =
      Enum.all?(items, fn item ->
        is_map(item) and is_binary(item["item_id"]) and MapSet.member?(item_ids, item["item_id"]) and
          (item["decision"] in ["duplicate", "conflict", "exclude"] or
             (is_binary(item["title"]) and String.trim(item["title"]) != "" and
                is_binary(item["description"]) and String.trim(item["description"]) != "" and
                is_list(item["source_segment_ids"]) and item["source_segment_ids"] != [] and
                Enum.all?(item["source_segment_ids"], &MapSet.member?(segments, &1))))
      end)

    if valid and length(Enum.uniq_by(items, & &1["item_id"])) == length(items),
      do: :ok,
      else: {:error, :ungrounded_action_item}
  end

  defp validate_priorities(items) do
    if Enum.all?(items, fn item ->
         is_map(item) and
           (not Map.has_key?(item, "priority") or
              item["priority"] in ~w(low medium high critical))
       end),
       do: :ok,
       else: {:error, :invalid_priority}
  end

  defp triage_item(item) do
    # The validated association is authoritative; do not let a separate,
    # unvalidated singular identity redirect the existing reconciler.
    item = item |> Map.delete("candidate_id") |> Map.put_new("priority", "medium")

    case item["candidate_ids"] do
      [id] -> Map.put(item, "candidate_id", id)
      _ -> item
    end
  end

  # An officer must explicitly account for accepted actions. Transcript-only
  # actions use an empty list; guessing identities from title resemblance is
  # forbidden. Legacy callbacks remain valid when there are no accepted actions.
  defp validate_candidate_provenance(items, run, meeting) do
    accepted = MapSet.new(accepted_actions(meeting), & &1.id)

    valid =
      Enum.all?(items, fn item ->
        ids = item["candidate_ids"]
        previous = (run.item_results || %{})[item["item_id"]]

        (is_list(ids) or (is_nil(ids) and MapSet.size(accepted) == 0)) and
          Enum.all?(ids || [], &MapSet.member?(accepted, &1)) and
          (is_nil(previous) or Enum.sort(previous["candidate_ids"] || []) == Enum.sort(ids || []))
      end)

    covered =
      MapSet.new(
        Enum.flat_map(items, fn item ->
          if is_list(item["candidate_ids"]), do: item["candidate_ids"], else: []
        end) ++
          Enum.flat_map(run.item_results || %{}, fn {_key, entry} ->
            entry["candidate_ids"] || []
          end)
      )

    if valid and MapSet.subset?(accepted, covered),
      do: :ok,
      else: {:error, :invalid_candidate_provenance}
  end

  defp accepted_actions(meeting) do
    Repo.all(
      from(c in MeetingCandidate,
        where: c.meeting_id == ^meeting.id and c.disposition == :accepted,
        where: c.classified_intent == "action_items",
        where:
          is_nil(c.closed_reason) or c.closed_reason not in [:retracted, :duplicate, :vetoed],
        order_by: [asc: c.inserted_at, asc: c.id],
        select: %{id: c.id, quote: c.evidence_quote, canvas_id: c.canvas_id}
      )
    )
  end

  defp canvas_item_ids(%{"type" => "checklist_item", "id" => id} = node),
    do: [id | Enum.flat_map(Map.get(node, "children", []), &canvas_item_ids/1)]

  defp canvas_item_ids(map) when is_map(map),
    do: Enum.flat_map(Map.values(map), &canvas_item_ids/1)

  defp canvas_item_ids(list) when is_list(list), do: Enum.flat_map(list, &canvas_item_ids/1)
  defp canvas_item_ids(_), do: []

  defp advance(%CompletionRun{status: "filed"} = run, _meeting), do: result(run)

  defp advance(run, meeting) do
    case if(run.capture_finished_at, do: snapshot(meeting), else: {:error, :capture_active}) do
      {:ok, snap, transcript} ->
        run =
          if snapshot_hash(run, snap) != run.snapshot_hash,
            do:
              save(
                run,
                [
                  snapshot: snap,
                  snapshot_hash: snapshot_hash(run, snap),
                  transcript_id: transcript.id,
                  status: "scribe_pending",
                  dispatched_at: nil,
                  dispatch_attempts: 0,
                  dispatched_agent_id: nil
                ] ++ unparked()
              ),
            else: run

        run = maybe_unpark(run)

        cond do
          run.status == "filed" ->
            result(run)

          # A parked run sends nothing until its role holder changes or a new
          # snapshot arrives (both handled above). Its one notice is retried
          # here only if the first emit did not land.
          run.status in @parked_statuses ->
            notify_parked(run, meeting)

          backing_off?(run) ->
            result(run)

          run.dispatch_attempts >= @max_delivery_attempts ->
            park(run, meeting)

          run.canvas_id && run.status in ["triage_pending", "triage_dispatched"] ->
            dispatch_triage(run, meeting)

          true ->
            dispatch(
              run,
              meeting,
              "meeting_scribe",
              fn agent ->
                payload = payload(run, meeting)
                {:ok, prompt} = CompletionPrompt.render(:scribe, payload, meeting)
                prompt = CompletionPrompt.prepend_delivery(prompt, :scribe, payload)

                Platform.Federation.dispatch_scribe_attention(
                  agent,
                  payload
                  |> Map.put(:reason, "meeting_scribe_completion")
                  |> Map.put(:prompt, prompt)
                )
              end,
              "scribe_dispatched"
            )
        end

      {:error, reason} ->
        save(run, status: "waiting", last_error: Atom.to_string(reason))
        {:error, reason}
    end
  end

  @doc "Current bounded, owned transcript snapshot, shared with briefing readiness."
  def snapshot(meeting) do
    room = Repo.get_by(Room, space_id: meeting.chat_space_id)

    transcripts =
      Repo.all(
        from(t in Transcript,
          where: t.space_id == ^meeting.chat_space_id,
          order_by: [asc: t.started_at, asc: t.id]
        )
      )
      |> Enum.filter(&belongs_to_meeting?(&1, meeting))

    canonical = Enum.find(Enum.reverse(transcripts), &(&1.status == "complete"))

    # The room-finished fence is capture completion. Recording `processing`
    # means MP4/file finalization after capture stopped, not pending speech;
    # it must not hold an already-final transcript hostage.
    cond do
      room && room.status != "idle" ->
        {:error, :capture_active}

      Enum.any?(
        transcripts,
        &(&1.status == "processing" or (&1.status == "recording" and &1.segments != []))
      ) ->
        {:error, :transcription_pending}

      is_nil(canonical) ->
        {:error, :transcription_pending}

      true ->
        segments =
          Enum.flat_map(transcripts, fn t ->
            Enum.map(
              t.segments || [],
              &Map.put(&1, "source_transcript_id", t.id)
            )
          end)
          |> Enum.sort_by(&{&1["spoken_at"] || "", &1["start_time"] || 0, &1["id"] || ""})

        {:ok,
         %{"source_transcript_ids" => Enum.map(transcripts, & &1.id), "segments" => segments},
         canonical}
    end
  end

  def belongs_to_meeting?(%Transcript{meeting_id: id}, %Meeting{id: id}) when not is_nil(id),
    do: true

  def belongs_to_meeting?(%Transcript{meeting_id: id}, _) when not is_nil(id), do: false

  def belongs_to_meeting?(transcript, meeting) do
    started_at = transcript.started_at || transcript.inserted_at

    not is_nil(meeting.started_at) and DateTime.compare(started_at, meeting.started_at) != :lt and
      (is_nil(meeting.ended_at) or DateTime.compare(started_at, meeting.ended_at) != :gt)
  end

  defp dispatch_triage(run, meeting) do
    dispatch(
      run,
      meeting,
      "triage_officer",
      fn _agent ->
        Meetings.on_scribe_canvas_created(
          Repo.get!(Transcript, run.transcript_id),
          Repo.get!(Canvas, run.canvas_id)
        )
      end,
      "triage_dispatched"
    )
  end

  def dispatch_payload(transcript_id),
    do: transcript_id |> dispatch_payload_with_meeting() |> elem(0)

  @doc """
  `dispatch_payload/1` plus the meeting it was built from (`nil` when the
  transcript has no completion run), so the triage dispatch can render its
  prompt without re-querying the meeting.
  """
  def dispatch_payload_with_meeting(transcript_id) do
    case Repo.one(from(r in CompletionRun, where: r.transcript_id == ^transcript_id)) do
      nil ->
        {%{}, nil}

      run ->
        meeting = Repo.get!(Meeting, run.meeting_id)
        {payload(run, meeting), meeting}
    end
  end

  defp payload(run, meeting),
    do: %{
      meeting_id: meeting.id,
      run_id: run.id,
      space_id: meeting.chat_space_id,
      room_id: meeting.livekit_room_name,
      transcript_id: run.transcript_id,
      canvas_id: run.canvas_id,
      snapshot_hash: run.snapshot_hash,
      completion_transcript: run.snapshot["segments"],
      source_transcript_ids: run.snapshot["source_transcript_ids"],
      accepted_action_candidates: accepted_actions(meeting),
      candidate_provenance_instructions:
        "For each accepted_action_candidates entry, preserve its id in the final checklist note and submit that id in candidate_ids on the matching meeting_triage_file action item. #{Platform.Meetings.CandidateGuidance.sentence()}",
      delivery_attempt: (run.dispatch_attempts || 0) + 1,
      max_delivery_attempts: @max_delivery_attempts
    }

  @doc "The most frames one role-phase of a completion run is delivered."
  def max_delivery_attempts, do: @max_delivery_attempts

  @doc """
  Seconds to wait after delivery `n` (n >= 1) before the next one, or before
  parking once `n` is the last: 120 s * 2^(n-1).
  """
  def backoff_seconds(n) when is_integer(n) and n >= 1,
    do: @first_backoff_seconds * Integer.pow(2, n - 1)

  defp backing_off?(%CompletionRun{dispatched_at: nil}), do: false
  defp backing_off?(%CompletionRun{dispatch_attempts: n}) when n < 1, do: false

  defp backing_off?(run),
    do:
      DateTime.diff(DateTime.utc_now(), run.dispatched_at) <
        backoff_seconds(run.dispatch_attempts)

  defp unparked, do: [parked_at: nil, parked_reason: nil, parked_notified_at: nil]

  defp phase_role("scribe_failed"), do: "meeting_scribe"
  defp phase_role("triage_failed"), do: "triage_officer"

  defp phase_role(status) when status in ["triage_pending", "triage_dispatched"],
    do: "triage_officer"

  defp phase_role(_), do: "meeting_scribe"

  # A parked run whose role now has a different holder starts that phase over:
  # attempts back to zero, parked fields cleared, and it dispatches this sweep.
  # A run parked because its holder could not call the completion tool is
  # re-checked every sweep: once the same holder can call it, the run resumes
  # with its delivery count untouched (the park never spent a delivery).
  defp maybe_unpark(%CompletionRun{status: status} = run) when status in @parked_statuses do
    role = phase_role(status)
    holder = Platform.Roles.agent_id_for_role(role)
    resumed = if(status == "scribe_failed", do: "scribe_pending", else: "triage_pending")

    cond do
      holder && holder != run.dispatched_agent_id ->
        save(
          run,
          [status: resumed, dispatch_attempts: 0, dispatched_at: nil] ++ unparked()
        )

      holder && capability_park?(run) && is_nil(RuntimeGate.missing_tool(role, holder)) ->
        save(run, [status: resumed, dispatched_at: nil] ++ unparked())

      true ->
        run
    end
  end

  defp maybe_unpark(run), do: run

  defp capability_park?(run),
    do: run.parked_reason == capability_reason(phase_role(run.status))

  defp capability_reason("triage_officer"),
    do: "the triage officer can't call meeting_triage_file"

  defp capability_reason(_), do: "the scribe can't call meeting_scribe_complete"

  # The holder cannot call the phase's completion tool, so a frame would only
  # loop. Park at once without spending a delivery; one notice, same guard.
  defp park_incapable(run, meeting, role, agent_id) do
    run
    |> save(
      status: if(role == "triage_officer", do: "triage_failed", else: "scribe_failed"),
      dispatched_at: nil,
      dispatched_agent_id: agent_id,
      parked_at: DateTime.utc_now(),
      parked_reason: capability_reason(role)
    )
    |> notify_parked(meeting)
  end

  defp park(run, meeting) do
    {status, reason} =
      if phase_role(run.status) == "triage_officer",
        do:
          {"triage_failed",
           "triage could not finish: no meeting_triage_file after #{@max_delivery_attempts} deliveries"},
        else:
          {"scribe_failed",
           "scribe could not finish: no meeting_scribe_complete after #{@max_delivery_attempts} deliveries"}

    run
    |> save(status: status, parked_at: DateTime.utc_now(), parked_reason: reason)
    |> notify_parked(meeting)
  end

  # One notice per park, sent inside the caller's locked/2 transaction and
  # guarded by `parked_notified_at`, so concurrent sweeps cannot both send it.
  # The stamp is written only when the row landed; a failed emit is retried on
  # the next sweep rather than silently dropped.
  defp notify_parked(%CompletionRun{parked_notified_at: nil} = run, meeting) do
    with user_id when is_binary(user_id) <- parked_recipient(meeting),
         {:ok, _item} <- Platform.Inbox.emit(parked_notice(run, meeting, user_id)) do
      run |> save(parked_notified_at: DateTime.utc_now()) |> result()
    else
      _ -> result(run)
    end
  end

  defp notify_parked(run, _meeting), do: result(run)

  # The person who ran the meeting is the one waiting for its notes; the
  # install's first admin is the fallback `SignInNotices` already uses.
  defp parked_recipient(meeting) do
    meeting.started_by_user_id || meeting.created_by_user_id ||
      case Platform.Accounts.install_admins() do
        [%{id: id} | _] -> id
        [] -> nil
      end
  end

  defp parked_notice(run, meeting, user_id) do
    role = phase_role(run.status)
    role_name = if role == "triage_officer", do: "triage officer", else: "scribe"

    agent =
      case run.dispatched_agent_id && Platform.Agents.get_agent(run.dispatched_agent_id) do
        %{name: name} when is_binary(name) -> name
        _ -> "the #{role_name}"
      end

    %{
      user_id: user_id,
      kind: "meeting_completion_parked",
      source_type: "meeting",
      source_id: meeting.id,
      title: "#{meeting.name}: notes could not be finished",
      body:
        "The #{role_name} role (#{agent}) did not finish: #{run.parked_reason}. " <>
          "To get the notes, reassign the role or fix the agent and it will retry.",
      url: "/meetings?meeting=#{meeting.id}"
    }
  end

  defp dispatch(run, meeting, role, fun, status) do
    agent_id = Platform.Roles.agent_id_for_role(role)

    outcome =
      case agent_id do
        nil ->
          {:error, :role_unassigned}

        agent ->
          case RuntimeGate.missing_tool(role, agent) do
            nil -> fun.(agent)
            tool -> {:missing_tool, tool}
          end
      end

    case outcome do
      {:missing_tool, _tool} ->
        park_incapable(run, meeting, role, agent_id)

      :ok ->
        # Only a delivered frame counts toward the phase's budget.
        save(run,
          status: status,
          last_error: nil,
          dispatched_at: DateTime.utc_now(),
          dispatch_attempts: (run.dispatch_attempts || 0) + 1,
          dispatched_agent_id: agent_id
        )
        |> result()

      {:error, reason} ->
        save(run, last_error: inspect(reason), dispatched_at: nil)
        {:error, reason}
    end
  end

  defp locked(meeting_id, fun) do
    case Repo.transaction(fn ->
           Meetings.lock_transcript_space(Repo.get!(Meeting, meeting_id))

           case Repo.one(
                  from(r in CompletionRun, where: r.meeting_id == ^meeting_id, lock: "FOR UPDATE")
                ) do
             nil -> {:error, :run_not_found}
             run -> fun.(run)
           end
         end) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp save(run, attrs), do: run |> Ecto.Changeset.change(attrs) |> Repo.update!()

  @doc "Callback identity includes the persisted reopen generation, even when speech is unchanged."
  # A real capture restart can keep the exact same transcript snapshot. A
  # content-only hash would then admit a prior-capture scribe or triage callback;
  # generation is the callback epoch fence, not a reason to invalidate on viewing.
  def snapshot_hash(run, snapshot),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary({run.generation, snapshot})) |> Base.encode16()

  defp result(run),
    do:
      {:ok,
       %{
         meeting_id: run.meeting_id,
         run_id: run.id,
         status: run.status,
         canvas_id: run.canvas_id,
         task_ids: Enum.flat_map(run.item_results, fn {_, v} -> v["task_ids"] || [] end)
       }}
end
