defmodule PlatformWeb.MeetingLive.MoveMeeting do
  @moduledoc """
  The state behind `PlatformWeb.Components.Meetings.MoveMeeting` (task
  01a23c2b stage 3), shared as plain functions over a socket by every
  LiveView that renders a meeting's Project row: `PlatformWeb.MeetingLive`
  (the room and the /meetings detail) and `PlatformWeb.CalendarLive`. Two
  LiveViews are separate processes, so sharing the handlers this way is how
  both behave identically (the `LiveInvites` precedent).

  ## The one assign: `:meeting_move`

      %{meeting_id, project_id, project_name, can_move, targets, live?,
        state, selected_id, error, moved, from_name}

  `state` is `:closed | :open | :moving | :error`. `moved` is the m5/m8
  line, kept for the meeting until the page leaves it (a different
  selection resets it).

  ## What the caller owns

  Which meeting is shown or selected. `sync/3` takes it from the caller's
  own viewer-scoped assigns; no event payload ever names a meeting.

  ## The server decides

  `submit/3` calls `Platform.Meetings.move_meeting_for_user/3` and nothing
  else: it does not consult `can_move`, `targets` or the dialog state, so a
  forged `move_meeting` event is refused by the same rule as a real one.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [start_async: 3]

  alias Platform.Meetings
  alias Platform.Meetings.Meeting

  @closed %{
    meeting_id: nil,
    project_id: nil,
    project_name: nil,
    can_move: false,
    targets: [],
    live?: false,
    state: :closed,
    selected_id: nil,
    error: nil,
    moved: nil,
    from_name: nil
  }

  @doc "No meeting, dialog closed."
  def seed(socket), do: assign(socket, :meeting_move, @closed)

  @doc """
  Point the row at `meeting` (or nothing). The same meeting in the same
  project keeps its state; the same meeting in a NEW project (a move) keeps
  its dialog state and its `moved` line and recomputes the row; a different
  meeting starts fresh.
  """
  def sync(socket, nil, _viewer), do: seed(socket)

  def sync(socket, %Meeting{} = meeting, viewer) do
    current = socket.assigns[:meeting_move] || @closed

    cond do
      current.meeting_id == meeting.id and current.project_id == meeting.project_id ->
        assign(socket, :meeting_move, %{current | live?: meeting.status == "live"})

      current.meeting_id == meeting.id ->
        assign(socket, :meeting_move, Map.merge(current, row(meeting, viewer)))

      true ->
        assign(socket, :meeting_move, Map.merge(@closed, row(meeting, viewer)))
    end
  end

  @doc """
  The row facts for `meeting` as `viewer` sees them. `targets` is computed
  whatever `can_move` says: the component, not this function, applies the
  people rule to the button.
  """
  def row(%Meeting{} = meeting, viewer) do
    %{
      meeting_id: meeting.id,
      project_id: meeting.project_id,
      project_name: project_name(meeting.project_id),
      can_move: Meetings.can_move_meeting?(meeting, viewer),
      targets: Meetings.move_targets_for_user(meeting, viewer),
      live?: meeting.status == "live"
    }
  end

  @doc "Open the dialog on `Choose a project` (m3). Only for a mover with targets."
  def open(socket) do
    case socket.assigns[:meeting_move] do
      %{meeting_id: id, can_move: true, targets: [_ | _], state: state} = move
      when is_binary(id) and state != :moving ->
        assign(socket, :meeting_move, %{
          move
          | state: :open,
            selected_id: nil,
            error: nil,
            live?: live_now?(id, move.live?)
        })

      _ ->
        socket
    end
  end

  @doc "A pick in the select. Blank is `Choose a project` again."
  def pick(socket, project_id) do
    case socket.assigns[:meeting_move] do
      %{state: state} = move when state in [:open, :error] ->
        selected = if project_id in [nil, ""], do: nil, else: project_id

        assign(socket, :meeting_move, %{
          move
          | state: :open,
            selected_id: selected,
            error: nil,
            live?: live_now?(move.meeting_id, move.live?)
        })

      _ ->
        socket
    end
  end

  # Whether a call is going on in the meeting NOW (m7). Read from the rows
  # when the dialog opens and on every pick, not kept from mount: a viewer
  # who joins makes the room live without this LiveView being told, and a
  # meeting started elsewhere arrives on whatever topic it arrives on. Live
  # is the meeting's `live` status or an active LiveKit room for its space,
  # the room bar's own signal (`MeetingLive.room_live?/1`).
  defp live_now?(meeting_id, fallback) do
    case Meetings.get_meeting(meeting_id) do
      %Meeting{status: "live"} ->
        true

      %Meeting{chat_space_id: space_id} when is_binary(space_id) ->
        match?(%Platform.Meetings.Room{}, Meetings.get_active_room(space_id))

      %Meeting{} ->
        false

      nil ->
        fallback
    end
  end

  @doc "Close the dialog, unless a move is in flight."
  def close(socket) do
    case socket.assigns[:meeting_move] do
      %{state: :moving} -> socket
      %{} = move -> assign(socket, :meeting_move, %{move | state: :closed, error: nil})
      _ -> socket
    end
  end

  @doc """
  The `move_meeting` event. The meeting is the row's own; the target is the
  payload's, and both go to `Platform.Meetings.move_meeting_for_user/3`,
  which re-checks the viewer, the people rule, the target list, the
  target's writability and the link. Blank or a move already in flight does
  nothing.
  """
  def submit(socket, project_id, viewer) do
    case socket.assigns[:meeting_move] do
      %{meeting_id: id, state: state} = move
      when is_binary(id) and is_binary(project_id) and project_id != "" and state != :moving ->
        socket
        |> assign(:meeting_move, %{
          move
          | state: :moving,
            selected_id: project_id,
            error: nil,
            from_name: move.project_name
        })
        |> start_async(:move_meeting, fn ->
          Meetings.move_meeting_for_user(id, project_id, viewer)
        end)

      _ ->
        socket
    end
  end

  @doc """
  Settle a `:move_meeting` async result. `{:ok, meeting, socket}` closes the
  dialog with `Moved from <A>.` (m5); the caller then refreshes its own data
  and calls `sync/3` with the moved meeting. Anything else keeps the dialog
  open with the reason (m6) and returns `{:error, socket}`.
  """
  def settle(socket, {:ok, {:ok, %Meeting{} = meeting}}) do
    move = socket.assigns.meeting_move
    from = move.from_name || move.project_name

    {:ok, meeting,
     assign(socket, :meeting_move, %{
       move
       | state: :closed,
         error: nil,
         moved: "Moved from #{from}."
     })}
  end

  def settle(socket, {:ok, {:error, reason}}), do: {:error, put_error(socket, reason)}
  def settle(socket, _exit), do: {:error, put_error(socket, :unknown)}

  defp put_error(socket, reason) do
    move = socket.assigns.meeting_move
    assign(socket, :meeting_move, %{move | state: :error, error: reason})
  end

  @doc """
  A `{:meeting_moved, meeting, info}` broadcast for the row's meeting: the
  line names who moved it (m8), or `Moved from <A>.` when it was this
  viewer (their own tab, or the echo of this tab's move). Another meeting's
  broadcast changes nothing here.
  """
  def note_move(socket, %Meeting{id: id}, %{} = info, viewer) do
    case socket.assigns[:meeting_move] do
      %{meeting_id: ^id} = move ->
        assign(socket, :meeting_move, %{move | moved: moved_line(info, viewer, move)})

      _ ->
        socket
    end
  end

  def note_move(socket, _meeting, _info, _viewer), do: socket

  defp moved_line(%{by_user_id: by} = info, %{id: by}, _move),
    do: "Moved from #{project_name(info[:from_project_id])}."

  defp moved_line(info, _viewer, _move) do
    "Moved to #{project_name(info[:to_project_id])} by #{person_name(info[:by_user_id])}."
  end

  defp project_name(id) when is_binary(id) do
    case Platform.Tasks.get_project(id) do
      %{name: name} -> name
      _ -> nil
    end
  end

  defp project_name(_), do: nil

  defp person_name(id) when is_binary(id) do
    case Platform.Accounts.get_user(id) do
      %{name: name} when is_binary(name) and name != "" -> name
      %{email: email} when is_binary(email) -> email
      _ -> "someone"
    end
  end

  defp person_name(_), do: "someone"
end
