defmodule Platform.Meetings.DmCall do
  @moduledoc """
  Starting, reusing and ending the `dm_call` meeting row of a DM or group DM
  (task 01a2391c stage 2, ADR 0067).

  Reached through `Platform.Meetings.ensure_dm_call/2` (from
  `Meetings.join_for_user/3`, the one join sequence every surface runs) and
  `Platform.Meetings.end_stale_dm_calls/1` (from the meeting sweep tick in
  `Platform.Meetings.MeetingSweeper`).

  ## ensure/2

  A no-op `{:ok, nil}` unless meetings are enabled and the space is a `dm`
  or `group`. Otherwise:

    * a live DM call is REUSED (`{:ok, meeting, :reused}`) only while a
      HUMAN user participant is un-left in its room: a `user:` identity,
      i.e. a `meeting_participants` row with a `user_id`. That covers the
      callee answering, the caller's web-to-native hand-off and a second
      tab;
    * a live DM call whose only un-left rows are agents, the transcriber or
      other workers (or which has none at all: the LiveKit `room_finished`
      webhook never arrived, which is always the case in dev) is stale: the
      worker rows are stamped `left_at`, the call is ended and a new one is
      created, so the callee is rung again. A worker row can outlive the
      humans by minutes (the transcriber's has been observed up to ~3 min
      after both people hung up), and reusing the call then would join the
      caller to an empty call without ringing anyone;
    * a new row is created with `Meeting.dm_call_changeset/2` (the slug is
      the row's own id, core #342), and in the same transaction one
      `meeting_invites` row per OTHER user participant of the space (agents
      and the caller excluded) is written directly, never through
      `Meetings.invite_user/3`: that path runs `InviteDelivery` (inbox row,
      alert push, invitation email) and the live-invite ring. Each row is
      stamped `delivered_at` and `delivery_carrier: "dm_call_ring"`, so no
      delivery path ever claims it; the ring IS its delivery.
    * two members pressing call at once race the partial unique index
      `meetings_live_dm_call_per_space_index`; the loser adopts the winner's
      row and answers `:reused`, as `ensure_room/1` does for rooms.

  The caller rings (`Ringing.ring_for_start/1`) only on `:created`, and only
  after its token step succeeded; see `Meetings.join_for_user/3`.

  ## end_stale/1

  `room_finished` ends a DM call when its room empties. When that webhook
  never arrives, `ensure/2` only notices on the next call press, so the
  meeting sweep ends any live DM call that has had no human in it for 120
  seconds (`@stale_grace_seconds`, `stale_grace_seconds/0`): it started
  before the cutoff and no HUMAN participant row of its space's room is
  un-left or left after the cutoff. Agent, transcriber and other worker
  rows are ignored, exactly as in `ensure/2`. Ending one releases the call
  state (`Platform.Meetings.State`) of everyone who had a human row in it,
  only where that state names the call's space (task 01a2bd9f stage 3).

  Both callers read the same predicate, the private builder
  `human_participant_rows/0` (rows with a non-nil `user_id`): it is the
  one place that rule is defined. Guest and phone rows carry no `user_id`,
  so they do not keep a DM call alive on their own either.

  ## Unconfirmed human rows age out (task 01a28136)

  A human row can be written and never left: `join_for_user/3` writes it
  BEFORE the client connects, so a connect that fails, a closed tab or a
  killed app leaves it un-left for good. Counting it forever makes every
  later press `:reused` and rings nobody. So an un-left human row counts as
  "in the call" only while it is LiveKit-confirmed (the `participant_joined`
  webhook stamped `metadata["livekit_seen_at"]` on it) OR it joined less
  than 60 seconds ago (`@unconfirmed_row_cap_seconds`,
  `unconfirmed_row_cap_seconds/0`). Both `ensure/2` and the un-left half of
  `end_stale/1` apply it; `leave_worker_rows/1` does not (an aged-out human
  row is not stamped left). An environment without LiveKit webhooks (dev)
  never stamps a row, so there every human row ages out after the cap and a
  press past it ends the call and rings again.
  """

  import Ecto.Query

  require Logger

  alias Platform.Chat
  alias Platform.Chat.Space
  alias Platform.Meetings
  alias Platform.Meetings.Config
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Participant
  alias Platform.Meetings.Room
  alias Platform.Repo

  @call_kinds ~w(dm group)

  @stale_grace_seconds 120

  @unconfirmed_row_cap_seconds 60

  @delivery_carrier "dm_call_ring"

  @doc "Seconds a live DM call may sit with an empty room before the sweep ends it."
  @spec stale_grace_seconds() :: pos_integer()
  def stale_grace_seconds, do: @stale_grace_seconds

  @doc """
  Seconds an un-left human row that LiveKit never confirmed still counts as
  in the call. See the moduledoc.
  """
  @spec unconfirmed_row_cap_seconds() :: pos_integer()
  def unconfirmed_row_cap_seconds, do: @unconfirmed_row_cap_seconds

  @doc "The `delivery_carrier` stamped on a DM call's invite rows."
  @spec delivery_carrier() :: String.t()
  def delivery_carrier, do: @delivery_carrier

  @doc """
  Create or reuse the live DM call of `space_id` for `caller_user_id`.
  See the moduledoc. `ensure(space_id, caller_user_id, [])`.
  """
  @spec ensure(binary(), binary()) ::
          {:ok, nil} | {:ok, Meeting.t(), :created | :reused} | {:error, term()}
  def ensure(space_id, caller_user_id), do: ensure(space_id, caller_user_id, [])

  @doc """
  `ensure/2` with options (task 01a28136 stage 1).

    * `only: meeting_id` — the joiner is ANSWERING a ring on `meeting_id`.
      This mode never creates a call and never rings: when the live DM call
      of the space is `meeting_id` and a human is still in it, it is
      `{:ok, live, :reused}`; otherwise `{:error, :meeting_over}`. A live
      `meeting_id` nobody is in any more is ended first, exactly as the
      call-back path ends it. A different live call is left alone: the
      ring was for a call that is over.
  """
  @spec ensure(binary(), binary(), keyword()) ::
          {:ok, nil} | {:ok, Meeting.t(), :created | :reused} | {:error, term()}
  def ensure(space_id, caller_user_id, opts)
      when is_binary(space_id) and is_binary(caller_user_id) and is_list(opts) do
    with true <- Config.enabled?(),
         %Space{kind: kind} = space when kind in @call_kinds <- Chat.get_space(space_id) do
      live = Meetings.get_live_dm_call_for_space(space.id)

      case Keyword.get(opts, :only) do
        nil -> ensure_any(space, live, caller_user_id)
        meeting_id -> ensure_only(space, live, meeting_id)
      end
    else
      _ -> {:ok, nil}
    end
  end

  def ensure(_space_id, _caller_user_id, _opts), do: {:ok, nil}

  defp ensure_any(%Space{} = space, nil, caller_user_id), do: create(space, caller_user_id)

  defp ensure_any(%Space{} = space, %Meeting{} = live, caller_user_id) do
    if human_in_call?(space.id) do
      {:ok, live, :reused}
    else
      # A concurrent end is harmless: the create below then either
      # inserts or adopts whichever row is live.
      _ = end_call(live)
      create(space, caller_user_id)
    end
  end

  # An answer joins the rung call or nothing: it never reaches `create/2`,
  # so a callee answering a ring that outlived its call rings nobody.
  defp ensure_only(%Space{} = space, %Meeting{id: meeting_id} = live, meeting_id) do
    if human_in_call?(space.id) do
      {:ok, live, :reused}
    else
      _ = end_call(live)
      {:error, :meeting_over}
    end
  end

  defp ensure_only(%Space{}, _live, _meeting_id), do: {:error, :meeting_over}

  @doc """
  End every live DM call whose room has been empty for longer than
  `stale_grace_seconds/0` as of `now`. Returns how many were ended.
  """
  @spec end_stale(DateTime.t()) :: non_neg_integer()
  def end_stale(%DateTime{} = now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@stale_grace_seconds, :second)
    unconfirmed_cutoff = DateTime.add(now, -@unconfirmed_row_cap_seconds, :second)

    human_recently_in_call =
      human_participant_rows()
      |> where(
        [participant: p, room: r],
        r.space_id == parent_as(:meeting).chat_space_id and
          ((is_nil(p.left_at) and
              (fragment("(?->>'livekit_seen_at') IS NOT NULL", p.metadata) or
                 p.joined_at >= ^unconfirmed_cutoff)) or
             p.left_at >= ^cutoff)
      )
      |> select(1)

    from(m in Meeting,
      as: :meeting,
      where: m.kind == "dm_call" and m.status == "live" and m.started_at < ^cutoff,
      where: not exists(subquery(human_recently_in_call))
    )
    |> Repo.all()
    |> Enum.count(fn meeting ->
      people = call_people(meeting)

      case end_call(meeting) do
        {:ok, _} ->
          release_people(meeting.chat_space_id, people)
          true

        _ ->
          false
      end
    end)
  end

  # The people who had a HUMAN row in `meeting`'s call: un-left, or left
  # after it started (task 01a2bd9f stage 3, Moore's item 4).
  defp call_people(%Meeting{chat_space_id: space_id, started_at: started_at}) do
    human_participant_rows()
    |> where(
      [participant: p, room: r],
      r.space_id == ^space_id and (is_nil(p.left_at) or p.left_at >= ^started_at)
    )
    |> distinct(true)
    |> select([participant: p], p.user_id)
    |> Repo.all()
  end

  # The sweep ended the call, so each person's call state goes with it, by
  # `release_call_state/2`'s space rule: only a state naming THIS space; one
  # naming another space is that call's and is never touched. A row the
  # sweep counted as gone (unconfirmed, aged out) is still un-left, so the
  # open-row half of that rule does not apply here.
  defp release_people(space_id, people) do
    Enum.each(people, fn user_id ->
      case Platform.Meetings.State.get_for_user(user_id) do
        %{space_id: ^space_id} -> Platform.Meetings.State.broadcast_left(user_id)
        _ -> :ok
      end
    end)
  end

  @doc """
  Ring the invitees of a DM call that was just created, through the same
  `:ringing_module` seam (default `Platform.Meetings.Ringing`) every other
  ring uses. A raise is logged and swallowed: a ring failure never fails
  the caller's join.
  """
  @spec ring(Meeting.t()) :: :ok
  def ring(%Meeting{} = meeting) do
    Application.get_env(:platform, :ringing_module, Platform.Meetings.Ringing)
    |> apply(:ring_for_start, [meeting])

    :ok
  rescue
    error ->
      Logger.warning(
        "[DmCall] ringing raised — meeting=#{meeting.id}: " <> Exception.message(error)
      )

      :ok
  end

  # ── Viewer-relative names (stage 3) ──────────────────────────────────────

  @doc """
  The name a DM call reads as for `viewer_user_id`: what a person sees on a
  CallKit call, in iOS Recents, on the native call screen and in every ring
  notice (task 01a2391c stage 3).

    * **DM**: the other member as the viewer's sidebar names them,
      `Chat.display_name_for_space/3`. When that is its `"DM"` fallback, the
      other user's account name, else `"Someone"`.
    * **group DM**: the group's own name when it has one, else the title the
      viewer's sidebar shows (`Chat.display_name_for_space/3`: the other
      members, comma-joined, truncated at 40 characters).

  It never reads `meeting.name`. That stored "Call with ..." is built from
  the CALLER's view, so a callee reading it would see their own name.
  """
  @spec name_for_viewer(Meeting.t() | Space.t(), binary() | nil) :: String.t()
  def name_for_viewer(%Meeting{chat_space_id: space_id}, viewer_user_id) do
    case Chat.get_space(space_id) do
      %Space{} = space -> name_for_viewer(space, viewer_user_id)
      _ -> "Someone"
    end
  end

  def name_for_viewer(%Space{} = space, viewer_user_id) do
    name_for_viewer(space, Chat.list_participants(space.id), viewer_user_id)
  end

  @doc "`name_for_viewer/2` with the space's participants already read."
  @spec name_for_viewer(Space.t(), list(), binary() | nil) :: String.t()
  def name_for_viewer(%Space{kind: "group", name: name} = space, participants, viewer_user_id) do
    if blank?(name),
      do: Chat.display_name_for_space(space, participants, viewer_user_id),
      else: String.trim(name)
  end

  def name_for_viewer(%Space{kind: "dm"} = space, participants, viewer_user_id) do
    case Chat.display_name_for_space(space, participants, viewer_user_id) do
      "DM" ->
        participants
        |> Enum.find(&(&1.participant_type == "user" and &1.participant_id != viewer_user_id))
        |> case do
          %{participant_id: id} -> account_name(id) || "Someone"
          _ -> "Someone"
        end

      name ->
        name
    end
  end

  def name_for_viewer(%Space{} = space, participants, viewer_user_id),
    do: Chat.display_name_for_space(space, participants, viewer_user_id)

  @doc """
  How `user_id` is named inside the DM call's space: their participant
  `display_name` there, else their account name, else `"Someone"`. The
  caller in a ring notice body and the callee in the caller's decline
  toast both read through this.
  """
  @spec member_name(list(), binary() | nil) :: String.t()
  def member_name(participants, user_id) do
    case Enum.find(participants, &(&1.participant_id == user_id)) do
      %{display_name: name} when is_binary(name) and name != "" -> name
      _ -> account_name(user_id) || "Someone"
    end
  end

  defp blank?(name), do: not is_binary(name) or String.trim(name) == ""

  defp account_name(user_id), do: Platform.Accounts.display_name_or_email(user_id)

  # ── Internals ────────────────────────────────────────────────────────────

  # The single definition of "a person is in this call", shared by
  # `human_in_call?/1` (ensure/2) and the sweep in `end_stale/1`: participant
  # rows with a `user_id`, i.e. a `user:` identity (`identity_fk/1` in
  # `Platform.Meetings`). An allow-list of humans, not a deny-list of known
  # workers: the transcriber, agents, an unresolved voice worker and any
  # worker shape nobody has named yet never keep a DM call alive. The
  # consequence: guest and phone rows (no FK) count as workers too, so
  # guest-only rows do not keep a DM call alive on their own.
  defp human_participant_rows do
    from(p in Participant,
      as: :participant,
      join: r in Room,
      as: :room,
      on: r.id == p.room_id,
      where: not is_nil(p.user_id)
    )
  end

  # ensure/2's reuse test: a HUMAN row (per `human_participant_rows/0`) in
  # the space's room is un-left. Agent, transcriber and other worker rows do
  # not count (the transcriber's can outlive the humans' by minutes), so a
  # call-back after everyone hung up ends the old call and is a new, ringing
  # call. The caller's own row is written AFTER this check in
  # `join_for_user/3`, so it cannot make a stale call look active. An
  # un-left row counts only while LiveKit-confirmed or younger than
  # `@unconfirmed_row_cap_seconds` (moduledoc): a row whose client never
  # connected must not keep the call "live" forever.
  defp human_in_call?(space_id) do
    unconfirmed_cutoff = DateTime.add(DateTime.utc_now(), -@unconfirmed_row_cap_seconds, :second)

    human_participant_rows()
    |> where(
      [participant: p, room: r],
      r.space_id == ^space_id and is_nil(p.left_at) and
        (fragment("(?->>'livekit_seen_at') IS NOT NULL", p.metadata) or
           p.joined_at >= ^unconfirmed_cutoff)
    )
    |> Repo.exists?()
  end

  # End a DM call no person is in any more, from either caller. The rows
  # still un-left in its room are, by the predicate above, workers; they are
  # stamped `left_at` first, as `Meetings.finish_room/1` does on a normal
  # `room_finished` end. The room itself is NOT finished: a space has one
  # room, shared by every call in it, and on the ensure/2 path the call-back
  # is joining it right now.
  defp end_call(%Meeting{} = meeting) do
    leave_worker_rows(meeting.chat_space_id)
    Meetings.end_meeting(meeting)
  end

  defp leave_worker_rows(space_id) do
    # Worker rows: the complement of `human_participant_rows/0` (no `user_id`).
    from(p in Participant,
      join: r in Room,
      on: r.id == p.room_id,
      where: r.space_id == ^space_id and is_nil(p.left_at) and is_nil(p.user_id)
    )
    |> Repo.update_all(set: [left_at: DateTime.utc_now()])
  end

  @doc false
  # Public only so the race-adoption branch can be driven directly in a test;
  # call `ensure/2`.
  @spec create(Space.t(), binary()) :: {:ok, Meeting.t(), :created | :reused} | {:error, term()}
  def create(%Space{} = space, caller_user_id) do
    participants = Chat.list_participants(space.id)
    now = DateTime.utc_now()

    attrs = %{
      chat_space_id: space.id,
      name: "Call with " <> Chat.display_name_for_space(space, participants, caller_user_id),
      status: "live",
      started_at: now,
      started_by_user_id: caller_user_id,
      livekit_room_name: "meeting-#{Ecto.UUID.generate()}"
    }

    callees =
      participants
      |> Enum.filter(&(&1.participant_type == "user" and &1.participant_id != caller_user_id))
      |> Enum.uniq_by(& &1.participant_id)

    Repo.transaction(fn ->
      with {:ok, meeting} <- %Meeting{} |> Meeting.dm_call_changeset(attrs) |> Repo.insert(),
           :ok <- insert_invites(meeting, callees, now) do
        meeting
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, meeting} -> {:ok, meeting, :created}
      {:error, reason} -> adopt_concurrent_call(reason, space.id)
    end
  end

  defp insert_invites(meeting, callees, now) do
    Enum.reduce_while(callees, :ok, fn participant, :ok ->
      %Invite{}
      |> Invite.changeset(%{
        meeting_id: meeting.id,
        user_id: participant.participant_id,
        display_name: participant.display_name,
        delivered_at: now,
        delivery_carrier: @delivery_carrier
      })
      |> Repo.insert()
      |> case do
        {:ok, _invite} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # The loser of two concurrent creates trips the one-live-DM-call-per-space
  # index. The winner's row is the call both of them want.
  defp adopt_concurrent_call(%Ecto.Changeset{errors: errors} = changeset, space_id) do
    unique? =
      Enum.any?(errors, fn {field, {_msg, opts}} ->
        field == :chat_space_id and opts[:constraint] == :unique
      end)

    case unique? && Meetings.get_live_dm_call_for_space(space_id) do
      %Meeting{} = winner -> {:ok, winner, :reused}
      _ -> {:error, changeset}
    end
  end

  defp adopt_concurrent_call(reason, _space_id), do: {:error, reason}
end
