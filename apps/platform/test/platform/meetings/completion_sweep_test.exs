defmodule Platform.Meetings.CompletionSweepTest do
  @moduledoc """
  What the completion sweep costs, and what it still brings (task 01a2b0b2).

  Wrong changes and what goes red:

    * sweep filed and delivered meetings -> "finished meetings cost one query";
    * decide in a loop instead of in the query -> the same test;
    * drop the check for a missing Inbox row, or for a briefing that was only
      made by a finding -> "a delivery that failed" goes red;
    * look at the older meetings at every tick, or never -> "a parked run of an
      old meeting" goes red;
    * keep old waiting runs, or stop looking at recent ones -> "a waiting run"
      goes red;
    * broadcast when nothing changed, or only when the row did -> "open pages"
      goes red;
    * let one meeting's error end the sweep, or write its text to the log -> "a
      meeting that raises" goes red;
    * drop a call of `refresh_for_candidate/1` or `refresh_for_task/1` -> "a
      change after the delivery" goes red.
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog
  import Platform.TenancyFixtures

  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.{Chat, Inbox, Meetings, Repo, Roles, Tasks}
  alias Platform.Inbox.Item

  alias Platform.Meetings.{
    Candidates,
    Completion,
    CompletionRun,
    Meeting,
    MeetingBriefing,
    MeetingBriefings,
    MeetingCandidate,
    MeetingSweeper,
    Participant,
    Room,
    Transcript,
    Triage
  }

  alias Platform.Tenancy.OrgMembership

  defmodule Recorder do
    def fan_out_to_user(user_id, _payload, _opts \\ []) do
      send(:persistent_term.get(__MODULE__), {:push, user_id})
      :ok
    end
  end

  @day 86_400

  setup do
    :persistent_term.put(Recorder, self())
    Application.put_env(:platform, :notifications_module, Recorder)

    on_exit(fn ->
      Application.delete_env(:platform, :notifications_module)
      :persistent_term.erase(Recorder)
    end)

    {:ok, project} =
      Tasks.create_project(%{
        name: "Sweep #{System.unique_integer([:positive])}",
        org_id: acme_org_id()
      })

    %{project: project}
  end

  # ── Fixtures ──────────────────────────────────────────────────────────

  defp user! do
    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{email: "sweep-#{n}@example.com", name: "S #{n}", oidc_sub: "sweep-#{n}"})

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: acme_org_id(), role: "member"})
    |> Repo.insert!()

    user
  end

  # A meeting that ended `ago` seconds ago with `users` in it and no run yet.
  defp ended!(project, ago, users) do
    ended_at = DateTime.add(DateTime.utc_now(), -ago)

    {:ok, meeting} =
      Meetings.create_meeting(%{
        project_id: project.id,
        name: "Sweep #{System.unique_integer([:positive])}"
      })

    room =
      Repo.insert!(%Room{
        space_id: meeting.chat_space_id,
        livekit_room_name: "space-#{meeting.chat_space_id}",
        status: "idle"
      })

    for user <- users do
      Repo.insert!(%Participant{
        room_id: room.id,
        user_id: user.id,
        display_name: user.name,
        joined_at: DateTime.add(ended_at, -600)
      })
    end

    meeting
    |> Ecto.Changeset.change(
      status: "ended",
      started_at: DateTime.add(ended_at, -3600),
      ended_at: ended_at
    )
    |> Repo.update!()
  end

  defp transcript!(meeting, attrs \\ []) do
    transcript =
      %Transcript{
        meeting_id: meeting.id,
        space_id: meeting.chat_space_id,
        room_id: meeting.livekit_room_name,
        status: "complete",
        summary: "What was agreed",
        started_at: DateTime.add(meeting.ended_at, -60),
        completed_at: DateTime.utc_now(),
        segments: [%{"id" => Ecto.UUID.generate(), "text" => "Agreed"}]
      }
      |> struct!(attrs)
      |> Repo.insert!()

    transcript
    |> Ecto.Changeset.change(summary_input_hash: Transcript.summary_fingerprint(transcript))
    |> Repo.update!()
  end

  defp run!(meeting, attrs) do
    Repo.insert!(
      struct!(
        %CompletionRun{meeting_id: meeting.id, capture_finished_at: DateTime.utc_now()},
        attrs
      )
    )
  end

  defp filed!(meeting) do
    transcript = transcript!(meeting)
    run = run!(meeting, [])
    {:ok, snapshot, _} = Completion.snapshot(meeting)

    run
    |> Ecto.Changeset.change(
      status: "filed",
      snapshot: snapshot,
      snapshot_hash: Completion.snapshot_hash(run, snapshot),
      transcript_id: transcript.id
    )
    |> Repo.update!()

    meeting
  end

  defp parked!(meeting) do
    transcript = transcript!(meeting)
    run = run!(meeting, [])
    {:ok, snapshot, _} = Completion.snapshot(meeting)

    run
    |> Ecto.Changeset.change(
      status: "scribe_failed",
      snapshot: snapshot,
      snapshot_hash: Completion.snapshot_hash(run, snapshot),
      transcript_id: transcript.id,
      dispatch_attempts: 5,
      dispatched_agent_id: Ecto.UUID.generate(),
      parked_at: DateTime.utc_now(),
      parked_notified_at: DateTime.utc_now(),
      parked_reason: "no answer"
    )
    |> Repo.update!()
  end

  # Ended, filed, and with every attendee.
  defp finished!(project, ago, users) do
    meeting = project |> ended!(ago, users) |> filed!()
    count = length(users)
    {:ok, %{created: ^count}} = MeetingBriefings.deliver(meeting)
    for _ <- users, do: assert_received({:push, _})
    meeting
  end

  defp rows(user) do
    Repo.all(from(i in Item, where: i.user_id == ^user.id and i.kind == "meeting_briefing"))
  end

  defp briefing(meeting), do: Repo.get_by(MeetingBriefing, meeting_id: meeting.id)

  # The SQL this process sends while `fun` runs.
  defp statements(fun) do
    me = self()
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:platform, :repo, :query],
      fn _event, _measurements, %{query: query}, _config ->
        if self() == me, do: send(me, {:sql, query})
      end,
      nil
    )

    fun.()
    :telemetry.detach(id)
    flush([])
  end

  defp flush(acc) do
    receive do
      {:sql, query} -> flush([query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp listen(users), do: for(user <- users, do: :ok = Inbox.subscribe(user.id))

  defp touched?(meeting), do: not is_nil(Repo.get_by(CompletionRun, meeting_id: meeting.id))

  # ── What it costs ─────────────────────────────────────────────────────

  test "finished meetings cost one query, however many, and write and lock nothing", ctx do
    users = [user!(), user!()]

    few = for _ <- 1..3, do: finished!(ctx.project, 3600, users)
    few_sql = statements(fn -> Completion.sweep() end)
    for i <- 1..200, do: finished!(ctx.project, i * div(@day, 4), users)
    listen(users)

    for older? <- [false, true] do
      many_sql = statements(fn -> Completion.sweep(older?: older?) end)
      assert length(many_sql) == length(few_sql)
      assert [select] = many_sql
      assert select =~ "SELECT"
      refute select =~ ~r/FOR UPDATE|INSERT|DELETE/
    end

    refute_received {:inbox_changed, _}
    refute_received {:push, _}

    # Control: the same sweep sees a meeting that isn't finished.
    Repo.update_all(from(r in CompletionRun, where: r.meeting_id == ^hd(few).id),
      set: [status: "triage_pending"]
    )

    assert Enum.any?(statements(fn -> Completion.sweep() end), &(&1 =~ "FOR UPDATE"))
  end

  test "an attendee whose account is gone does not keep a briefing in the sweep", ctx do
    meeting = finished!(ctx.project, 3600, [user!()])

    meeting
    |> briefing()
    |> Ecto.Changeset.change(attendee_user_ids: [Ecto.UUID.generate()])
    |> Repo.update!()

    assert [_] = statements(fn -> Completion.sweep() end)
  end

  # ── What it still brings ──────────────────────────────────────────────

  test "a delivery that failed for one person, or before it began, still arrives", ctx do
    [a, b] = [user!(), user!()]

    for {ago, opts} <- [{3600, [older?: false]}, {30 * @day, []}] do
      meeting = finished!(ctx.project, ago, [a, b])
      id = briefing(meeting).id
      Repo.delete_all(from(i in Item, where: i.user_id == ^b.id and i.source_id == ^id))
      Completion.sweep(opts)
      assert Enum.any?(rows(b), &(&1.source_id == id))
      assert_received {:push, who}
      assert who == b.id
      refute_received {:push, _}

      # A finding made the row; nothing was built, so nobody has it.
      unbuilt = ctx.project |> ended!(ago, [a]) |> filed!()
      Repo.insert!(%MeetingBriefing{meeting_id: unbuilt.id})
      Completion.sweep(opts)
      assert briefing(unbuilt).attendee_user_ids == [a.id]
      assert_received {:push, _}
    end
  end

  test "a meeting that raises costs the others nothing, and the log only its shape", ctx do
    raises = ended!(ctx.project, 7200, [])
    said = "What somebody said in the meeting"

    # A ledger that can't be read: `task_ids` is a list.
    parked!(raises)
    |> Ecto.Changeset.change(item_results: %{"one" => %{"task_ids" => said}})
    |> Repo.update!()

    next = ended!(ctx.project, 3600, [])
    log = capture_log(fn -> Completion.sweep() end)
    assert log =~ "Meeting #{raises.id} retry failed: "
    refute log =~ said
    assert briefing(next), "the later meeting had no turn"
  end

  test "a synthesis nobody started is started, one that is running is left alone", ctx do
    meeting = finished!(ctx.project, 3600, [user!()])
    run = Repo.get_by!(CompletionRun, meeting_id: meeting.id)
    pending = %{"snapshot_hash" => run.snapshot_hash, "status" => "pending"}
    run |> Ecto.Changeset.change(synthesis: Map.put(pending, "claimed", true)) |> Repo.update!()
    assert [_] = statements(fn -> Completion.sweep() end)

    Repo.get!(CompletionRun, run.id)
    |> Ecto.Changeset.change(synthesis: pending)
    |> Repo.update!()

    assert length(statements(fn -> Completion.sweep() end)) > 1
  end

  test "a parked run of an old meeting wakes up when its role changes hands: at the hourly pass",
       ctx do
    old = ended!(ctx.project, 60 * @day, [])
    run = parked!(old)

    holder =
      Repo.insert!(%Agent{
        slug: "sweep-#{System.unique_integer([:positive])}",
        name: "Scribe",
        status: "active"
      })

    :ok = Roles.unassign_role("meeting_scribe")
    {:ok, _} = Roles.assign_role("meeting_scribe", holder.id)
    now = System.monotonic_time(:millisecond)
    status = fn -> Repo.get!(CompletionRun, run.id).status end

    # Its turn was a moment ago.
    assert {:noreply, ^now} = MeetingSweeper.handle_info(:tick, now)
    assert status.() == "scribe_failed"

    # An hour ago, and at the first tick after a start.
    assert {:noreply, later} = MeetingSweeper.handle_info(:tick, now - 3_600_000)
    assert later >= now
    assert status.() == "scribe_pending"
    assert {:noreply, at} = MeetingSweeper.handle_info(:tick, nil)
    assert is_integer(at)
  end

  test "a waiting run leaves the sweep after seven days, and a late transcript still brings its briefing",
       ctx do
    user = user!()
    old = ended!(ctx.project, 8 * @day, [user])
    run!(old, status: "waiting")
    week = ended!(ctx.project, 6 * @day, [])
    run!(week, status: "waiting")

    Completion.sweep()
    assert briefing(old) == nil
    assert briefing(week)
    assert rows(user) == []

    late = transcript!(old, status: "processing", summary: nil, completed_at: nil)

    {:ok, _} =
      Meetings.complete_transcript(late.id, "It was late", Transcript.summary_fingerprint(late))

    assert briefing(old).summary == "It was late"
    assert [_] = rows(user)
    # And the run goes on: it asked for the scribe.
    refute Repo.get_by!(CompletionRun, meeting_id: old.id).status == "waiting"
  end

  test "an old meeting from before there were runs gets one, once", ctx do
    old = ended!(ctx.project, 30 * @day, [])
    Completion.sweep(older?: false)
    refute touched?(old)
    Completion.sweep()
    assert touched?(old)
    assert [_] = statements(fn -> Completion.sweep() end)
  end

  # ── Open pages ────────────────────────────────────────────────────────

  test "open pages hear of a change, also when the row reads the same, and of nothing else",
       ctx do
    [a, b] = users = [user!(), user!()]
    meeting = finished!(ctx.project, 3600, users)
    listen(users)

    assert {:ok, %{created: 0, updated: 2}} = MeetingBriefings.deliver(meeting)
    refute_received {:inbox_changed, _}

    transcript = Repo.get_by!(Transcript, meeting_id: meeting.id)
    transcript |> Ecto.Changeset.change(summary: "Corrected") |> Repo.update!()
    before = rows(a)
    assert {:ok, _} = MeetingBriefings.deliver(meeting)
    assert rows(a) == before
    for %{id: id} <- [a, b], do: assert_received({:inbox_changed, ^id})
    refute_received {:inbox_changed, _}
  end

  # ── Changes no transcript or callback reports ─────────────────────────

  test "a change after the delivery reaches the briefing without the sweep", ctx do
    user = user!()
    meeting = finished!(ctx.project, 3600, [user])

    {:ok, scribe} =
      Chat.add_participant(meeting.chat_space_id, %{
        participant_type: "agent",
        participant_id: Ecto.UUID.generate(),
        display_name: "Scribe",
        joined_at: DateTime.utc_now()
      })

    {:ok, canvas} =
      Chat.create_canvas(%{
        "space_id" => meeting.chat_space_id,
        "created_by" => scribe.id,
        "title" => "Actions"
      })

    candidate = fn intent, quote ->
      Repo.insert!(%MeetingCandidate{
        meeting_id: meeting.id,
        state: :heard,
        classified_intent: intent,
        evidence_quote: quote
      })
    end

    shown = fn key ->
      for %{"text" => text} <- briefing(meeting).items["_content"][key], do: text
    end

    question = candidate.("open_question", "Who owns it?")
    {:ok, _} = Candidates.record_disposition(question, :accepted)
    assert shown.("open_questions") == ["Who owns it?"]
    {:ok, _} = Candidates.close(question.id, :retracted)
    assert shown.("open_questions") == []

    # A task that is deleted leaves its action item unfiled.
    action = candidate.("action_items", "Repair it")
    {:ok, _} = Candidates.record_disposition(action, :accepted)

    file = fn title ->
      {:ok, %{filed: [task]}} =
        Triage.file_tasks_from_canvas(canvas,
          project_id: ctx.project.id,
          meeting_id: meeting.id,
          action_items: [%{title: title}],
          extra_metadata: %{"candidate_id" => action.id}
        )

      assert shown.("unfiled_action_items") == []
      task
    end

    {:ok, _} = Tasks.soft_delete_task(file.("Repair the callback"))
    assert shown.("unfiled_action_items") == ["Repair it"]

    task = file.("Write the runbook")
    key = MeetingBriefings.node_key("task:" <> task.id)
    scope = Platform.Access.scope_for(user)
    {:ok, _} = MeetingBriefings.act(briefing(meeting), key, :revert, scope)
    assert shown.("unfiled_action_items") == ["Repair it"]

    file.("Something else altogether")
    {:ok, 1} = Triage.junk_batch(canvas.id, actor_id: user.id)
    assert shown.("unfiled_action_items") == ["Repair it"]
    assert %Meeting{} = Repo.get(Meeting, meeting.id)
  end
end
