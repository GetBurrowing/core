defmodule Platform.Mobile.NativeCall do
  @moduledoc """
  The native iOS app's meeting join and leave (task 01a10db7), served by
  `PlatformWeb.AppMeetingsController` under `/api/app/meetings/:id`.

  Deliberately thin. Everything that makes a join a join — the external-user
  gate, the chat participant row, the room and its activation, the live
  `meeting_participants` row and the LiveKit token — is
  `Platform.Meetings.join_for_user/3`, the same function the web join
  (`PlatformWeb.ChatLive.MeetingHooks`) calls. This module only resolves the
  meeting the app addressed by id and handles its lifecycle:

    * the meeting must be visible to the user
      (`Meetings.get_meeting_for_user/2`, the listing rule the app's meeting
      list uses), else `{:error, :not_found}`;
    * an `ended` or `cancelled` meeting is `{:error, :meeting_over}`;
    * a person still in a call in ANOTHER space is `{:error,
      :in_another_call}` (`Meetings.call_elsewhere/2`, the web join's
      one-call-at-a-time guard), with nothing started or written, unless
      they were rung for this call: answering moves them over, closing the
      held call only after this join succeeds (task 01a2ba9f);
    * a `scheduled` meeting is started, stamping `started_by_user_id`, exactly
      as MeetingLive's auto-join does;
    * a callee who holds a ring on a `dm_call` is answering it: the join
      reaches that call or fails `{:error, :meeting_over}`, and never
      creates or rings a new one (task 01a28136 stage 1).

  The returned token is a bearer credential for the room: never log it.
  """

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.Space
  alias Platform.Meetings
  alias Platform.Meetings.DmCall
  alias Platform.Meetings.Meeting
  alias Platform.Meetings.Ringing
  alias Platform.Meetings.State

  require Logger

  @over_statuses ~w(ended cancelled)

  @type join_result :: %{
          token: String.t(),
          url: String.t() | nil,
          room_name: String.t(),
          identity: String.t(),
          meeting: %{
            id: String.t(),
            slug: String.t(),
            name: String.t(),
            space_id: String.t(),
            status: String.t(),
            started_at: DateTime.t() | nil,
            kind: String.t(),
            chat_path: String.t() | nil
          }
        }

  @doc """
  Join `user` to meeting `meeting_id`'s call. See the moduledoc.
  """
  @spec join(User.t(), term()) ::
          {:ok, join_result()}
          | {:error,
             :not_found
             | :meeting_over
             | :join_not_permitted
             | :call_disabled
             | :in_another_call
             | term()}
  def join(%User{} = user, meeting_id) do
    with {:ok, meeting} <- Meetings.get_meeting_for_user(user, meeting_id),
         :ok <- refuse_over(meeting),
         # Before `ensure_started/2`: a call that is off must not flip its
         # meeting live (task 01a1b8a5 stage 4). `join_for_user/3` refuses
         # it as well; this keeps the refusal free of side effects.
         :ok <- refuse_call_off(meeting),
         # One call at a time (task 01a2ba9f stage 4 review), the web join's
         # own guard (`Meetings.call_elsewhere/2`): a person still in a call
         # in another space is refused before anything is started or
         # written, so no second room or participant row opens beside it.
         {:ok, held} <- call_elsewhere(meeting, user),
         {:ok, meeting} <- ensure_started(meeting, user),
         {:ok, joined} <-
           Meetings.join_for_user(
             meeting.chat_space_id,
             user.id,
             display_name(user),
             join_opts(meeting, user)
           ) do
      # Only now, with every check passed and call 2 joined, is call 1
      # touched: a failure above leaves it exactly as it was. Then the
      # per-user call state row names call 2, marked native (task 01a2bd9f
      # stage 1): the phone holds it, so no browser page takes it on load.
      joined_meeting = joined.dm_call || meeting
      move_over(held, user)
      broadcast_joined(joined_meeting, user)

      {:ok,
       %{
         token: joined.token,
         url: Meetings.livekit_url(),
         room_name: joined.room.livekit_room_name,
         identity: joined.identity,
         # The row the join landed in, not the one loaded above: an emptied
         # DM call is ended and replaced inside the join (task 01a285a2).
         meeting: meeting_summary(joined_meeting, user)
       }}
    end
  end

  @doc """
  Leave meeting `meeting_id`'s call: stamps the user's live participant row
  left through `Meetings.leave_for_user/3`, the web leave's own helper, and
  clears the user's `MeetingState` entry while it names this meeting's space.

  `opts[:disconnect_reason]` is the app's LiveKit disconnect reason, when it
  has one. `"duplicate_identity"` means the user's other connection (a
  browser tab) replaced this one and is still in the call, so the row and
  the state entry stay (task 01a2391c stage 6).
  """
  @spec leave(User.t(), term(), keyword()) :: :ok | {:error, :not_found}
  def leave(%User{} = user, meeting_id, opts \\ []) do
    with {:ok, meeting} <- Meetings.get_meeting_for_user(user, meeting_id) do
      :ok = Meetings.leave_for_user(meeting.chat_space_id, user.id, opts)
      leave_state(meeting.chat_space_id, user.id, Keyword.get(opts, :disconnect_reason))
    end
  end

  # The person's `MeetingState` entry goes with the call it names (task
  # 01a2ba9f, brought forward from 01a2bd9f). After a move-over the entry is
  # the one the native join wrote (`broadcast_joined/2`), and no web page holds
  # that call, so nothing else would delete it: every page kept "In call"
  # after the phone hung up. Deleted (with the left broadcast the web leave
  # sends) only while it still names this meeting's space, so call 1's late
  # leave never takes call 2's entry; and kept on a `duplicate_identity`
  # leave, whose other connection is still in the call.
  defp leave_state(space_id, user_id, reason) do
    with false <- Meetings.replaced_connection?(reason),
         %{space_id: ^space_id} <- State.get_for_user(user_id) do
      State.broadcast_left(user_id)
    end

    :ok
  end

  defp refuse_over(%Meeting{status: status}) when status in @over_statuses,
    do: {:error, :meeting_over}

  defp refuse_over(%Meeting{}), do: :ok

  # One call at a time, with one exception (task 01a2ba9f, the Switch
  # finding): a person answering a ring for THIS call while holding a call
  # in another space moves over to it. The app's Switch ends call 1 and sends
  # this join at once, while call 1's leave waits for its media to close, so
  # the held call is usually still there; refusing left the person in
  # neither call. Every other join while a call is held (Join tapped on the
  # phone during a call on a computer) is still refused.
  #
  # `{:ok, nil}` is a free join; `{:ok, held}` moves over from `held` (the
  # `MeetingState` entry) once the join succeeds, see `move_over/2`.
  defp call_elsewhere(%Meeting{id: id, chat_space_id: space_id}, %User{id: user_id}) do
    case Meetings.call_elsewhere(user_id, space_id) do
      nil ->
        {:ok, nil}

      held ->
        if Ringing.rung?(id, user_id), do: {:ok, held}, else: {:error, :in_another_call}
    end
  end

  # Close call 1 for the person (participant row, then the state entry's
  # left broadcast; the join's `broadcast_joined/2` right after names call 2,
  # so every banner follows to it), then
  # take their own identity off call 1's LiveKit room. Closing the row alone
  # would leave a computer tab connected with its mic live while Burrow says
  # the call is over. The removal is asynchronous: the answer is not held
  # up by LiveKit, and a failure is logged.
  defp move_over(nil, _user), do: :ok

  defp move_over(%{space_id: held_space_id}, %User{id: user_id}) do
    held_room = Meetings.get_active_room(held_space_id)

    :ok = Meetings.leave_for_user(held_space_id, user_id)
    State.broadcast_left(user_id)

    with %{livekit_room_name: room_name} when is_binary(room_name) <- held_room do
      remove_own_identity(room_name, "user:" <> user_id)
    end

    :ok
  end

  defp broadcast_joined(%Meeting{chat_space_id: space_id} = meeting, %User{id: user_id} = user) do
    space = Chat.get_space(space_id)

    {kind, slug} =
      if meeting.kind == "dm_call", do: {:dm_call, nil}, else: {:meeting, meeting.slug}

    # Marked native (task 01a2bd9f stage 1): the phone holds this call, so a
    # browser page restores it only on its own plugin's report
    # (`State.native_join?/1`).
    State.broadcast_joined(
      user_id,
      space_id,
      summary_name(meeting, user),
      space && space.slug,
      slug,
      kind,
      native: true
    )
  end

  defp remove_own_identity(room_name, identity) do
    Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
      case Meetings.remove_livekit_participant(room_name, identity) do
        :ok ->
          :ok

        # Already gone (the held connection closed first): nothing to do.
        {:error, :not_found} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[NativeCall] could not remove #{identity} from #{room_name} on move-over: " <>
              inspect(reason)
          )
      end
    end)
  end

  defp refuse_call_off(%Meeting{} = meeting),
    do: if(Meetings.call_enabled?(meeting), do: :ok, else: {:error, :call_disabled})

  # A callee who was rung for this DM call is ANSWERING it (task 01a28136
  # stage 1): the join reaches the rung call or fails `:meeting_over`, and
  # never creates a new call that would ring the caller back. The caller's
  # own join and the web-to-native hand-off hold no ring and keep the
  # create-or-reuse path.
  # The phone holds this call (`Meetings.join_for_user/4`'s `:holder`, task
  # 01a2bd9f): a LiveKit reconnect after the release restores it native.
  defp join_opts(%Meeting{kind: "dm_call", id: meeting_id}, %User{id: user_id}) do
    if Ringing.rung?(meeting_id, user_id),
      do: [holder: :native, dm_call: [only: meeting_id]],
      else: [holder: :native]
  end

  defp join_opts(%Meeting{}, %User{}), do: [holder: :native]

  defp ensure_started(%Meeting{status: "scheduled"} = meeting, %User{id: user_id}) do
    Meetings.start_meeting(meeting, started_by_user_id: user_id)
  end

  defp ensure_started(%Meeting{} = meeting, _user), do: {:ok, meeting}

  # The same fallbacks as the web join's resolved name: the user's name, then
  # email, then a neutral default. A real participant-row name still wins
  # inside `join_for_user/3`.
  defp display_name(%User{name: name}) when is_binary(name) and name != "", do: name
  defp display_name(%User{email: email}) when is_binary(email) and email != "", do: email
  defp display_name(%User{}), do: "Guest"

  defp meeting_summary(%Meeting{} = m, %User{} = user) do
    %{
      id: m.id,
      slug: m.slug,
      name: summary_name(m, user),
      space_id: m.chat_space_id,
      status: m.status,
      started_at: m.started_at,
      kind: m.kind,
      chat_path: chat_path(m)
    }
  end

  # The web page the app's in-call button opens for a DM call (task
  # 01a27cea): a DM call has no /meetings page, its home is the DM chat.
  # The same formula as the busy and missed notices' url in
  # `Platform.Meetings.Ringing`. Sent for every kind; nil when the space is
  # gone, so a join never crashes on it.
  defp chat_path(%Meeting{chat_space: %Space{} = space}), do: chat_path_for(space)

  defp chat_path(%Meeting{chat_space_id: space_id}) when is_binary(space_id),
    do: space_id |> Chat.get_space() |> chat_path_for()

  defp chat_path(%Meeting{}), do: nil

  defp chat_path_for(%Space{} = space), do: "/chat/" <> Chat.space_path_segment(space)
  defp chat_path_for(_), do: nil

  # The app shows `name` on the caller's own CallKit call, the call screen
  # and iOS Recents. A DM call (task 01a2391c stage 3, ADR 0067) is named
  # for the JOINING user: the other member in a DM, the group's name or
  # title in a group DM. Its stored "Call with ..." is the caller's view and
  # would show the callee their own name.
  defp summary_name(%Meeting{kind: "dm_call"} = m, %User{id: user_id}),
    do: DmCall.name_for_viewer(m, user_id)

  defp summary_name(%Meeting{name: name}, _user), do: name
end
