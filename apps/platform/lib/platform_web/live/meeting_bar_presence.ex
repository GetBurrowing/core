defmodule PlatformWeb.MeetingBarPresence do
  @moduledoc """
  Shell-side state for the in-call top bar (`PlatformWeb.MeetingBarLive`).

  Task 01a1e82a stage 1. Two jobs, kept out of `PlatformWeb.ShellLive` so
  that file does not grow again:

    * `in_call_room?/3` is the ONE definition of "this page is the call
      room". The bar hides only there: `/meetings/<meeting_slug>` for a
      meeting, and for a chat or DM call (task 01a2ba9f stage 1) the call's
      own chat WHILE its call view is open (the server-held
      `:call_view_open`, never the URL). Every other authenticated page
      shows it, a meeting's own chat and a minimized chat call included.
    * The roster behind the bar's avatars and "<N> here": read from the
      meeting participant rows (`Meetings.active_participants_for_space/1`)
      and refreshed on the existing per-space presence topic
      (`MeetingsPubSub.presence_topic/1`). No new transport.

  ## Why the subscription is deferred and checked

  ChatLive's `MeetingHooks.attach/2` and MeetingLive already subscribe this
  same process to presence topics. Phoenix.PubSub delivers once per
  subscription, so subscribing again would hand those hosts every update
  twice. The shell's `on_mount` runs before the host's `mount/3`, so it
  cannot know yet. `schedule_subscribe/1` therefore sends itself a message
  that runs after mount; `subscribe/1` then subscribes only when the process
  is not already registered on the topic, and records whether it owns the
  subscription. `owns_update?/2` tells the shell whether to halt an update
  (shell-owned: no host handler expects it) or let it continue to the host.
  """

  import Phoenix.Component, only: [assign: 3]

  alias Platform.Meetings
  alias Platform.Meetings.PubSub, as: MeetingsPubSub

  @max_faces 4
  @pubsub Platform.PubSub

  @doc """
  True only on the call room. `call` is the shell's call (see `call/1`):

    * `:meeting` — `/meetings/<meeting_slug>`.
    * `:chat_call` / `:dm_call` — the call's own chat (`/chat/<slug>` or
      `/chat/<space id>`), and only while `call_view_open?`. Minimizing does
      not change the URL, so the path alone can never say the view is up.
  """
  @spec in_call_room?(String.t() | nil, map() | nil, boolean()) :: boolean()
  def in_call_room?(path, call, call_view_open? \\ false)

  def in_call_room?(path, %{kind: :meeting, meeting_slug: slug}, _open?)
      when is_binary(path) and is_binary(slug),
      do: path == "/meetings/#{slug}"

  def in_call_room?(path, %{kind: kind} = call, true)
      when is_binary(path) and kind in [:chat_call, :dm_call],
      do: path in chat_paths(call)

  def in_call_room?(_path, _call, _open?), do: false

  defp chat_paths(call) do
    for seg <- [call[:space_slug], call[:space_id]], is_binary(seg), do: "/chat/#{seg}"
  end

  @doc """
  The shell's active call as one map, the input to `in_call_room?/3` and
  `PlatformWeb.MeetingBarLive.return_to_call_path/1`. nil when not in a call.
  """
  @spec call(map()) :: map() | nil
  def call(%{meeting_active: true} = assigns) do
    %{
      kind: assigns[:meeting_call_kind],
      meeting_slug: assigns[:meeting_slug],
      space_slug: assigns[:meeting_space_slug],
      space_id: assigns[:meeting_space_id]
    }
  end

  def call(_assigns), do: nil

  @doc """
  Whether `user_id` still HOLDS a joined call in `space_id`: a MeetingState
  row for that space and a live participant row (task 01a2ba9f stage 3, the
  strip's View call). The same test the call rooms' restore makes, so a
  `true` here means the return target will restore the call.
  """
  @spec holds_call?(binary() | nil, binary() | nil) :: boolean()
  def holds_call?(user_id, space_id) when is_binary(user_id) and is_binary(space_id) do
    with true <- Platform.UUID.valid?(space_id),
         %{space_id: ^space_id} <- Platform.Meetings.State.get_for_user(user_id),
         %{} <- Meetings.active_participant_for_user_in_space(space_id, user_id) do
      true
    else
      _ -> false
    end
  end

  def holds_call?(_user_id, _space_id), do: false

  @doc """
  Recompute `:in_call_room` from the shell's call, `:current_path` and the
  host's server-held `:call_view_open` (ChatLive's; absent elsewhere). The
  shell calls it on every navigation and join; ChatLive calls it whenever
  it opens or minimizes the call view, because its `handle_params` runs
  after the shell's `:track_path` hook.
  """
  @spec refresh_in_call_room(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def refresh_in_call_room(socket) do
    a = socket.assigns

    assign(
      socket,
      :in_call_room,
      in_call_room?(a[:current_path], call(a), a[:call_view_open] == true)
    )
  end

  @doc "Default assigns for a shell with no active meeting."
  @spec reset(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def reset(socket) do
    socket
    |> assign(:meeting_roster, [])
    |> assign(:meeting_here_count, 0)
    |> assign(:meeting_other_names, [])
  end

  @doc """
  Reload the roster for the shell's active meeting space. A space id that is
  not a UUID (or no space) yields an empty roster rather than a cast error.
  """
  @spec assign_roster(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assign_roster(socket) do
    space_id = socket.assigns[:meeting_space_id]

    participants =
      if Platform.UUID.valid?(space_id),
        do: Meetings.active_participants_for_space(space_id),
        else: []

    uid = socket.assigns[:current_user_id]

    # Everyone but the viewer, for the lock-screen card (task 01a1e82a
    # stage 3): "Sam and Lee · mic on".
    other_names =
      participants
      |> Enum.reject(&(is_binary(uid) and &1.user_id == uid))
      |> Enum.map(&display_name/1)

    socket
    |> assign(:meeting_roster, participants |> Enum.take(@max_faces) |> Enum.map(&face/1))
    |> assign(:meeting_here_count, length(participants))
    |> assign(:meeting_other_names, other_names)
  end

  @doc """
  Queue `subscribe/1` to run after the host LiveView has mounted. Skipped in
  MeetingLive: that is the call room, where the bar never shows, and
  MeetingLive takes the presence topic itself at mount and later
  (`enter_guest_topics/2`), on the assumption that it is the topic's only
  subscriber in its process.
  """
  @spec schedule_subscribe(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def schedule_subscribe(socket) do
    if Phoenix.LiveView.connected?(socket) and socket.view != PlatformWeb.MeetingLive and
         is_binary(socket.assigns[:meeting_space_id]) do
      send(self(), :meeting_bar_presence_subscribe)
    end

    socket
  end

  @doc """
  Subscribe to the active meeting space's presence topic unless the process
  already is, and record `{space_id, owned?}` in `:meeting_presence_sub`.
  """
  @spec subscribe(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def subscribe(socket) do
    socket = release(socket)

    case socket.assigns[:meeting_space_id] do
      space_id when is_binary(space_id) ->
        topic = MeetingsPubSub.presence_topic(space_id)
        owned? = topic not in Registry.keys(@pubsub, self())
        if owned?, do: MeetingsPubSub.subscribe_presence(space_id)
        assign(socket, :meeting_presence_sub, {space_id, owned?})

      _ ->
        socket
    end
  end

  @doc "Drop the shell's own presence subscription, if it holds one."
  @spec release(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def release(socket) do
    case socket.assigns[:meeting_presence_sub] do
      {space_id, true} -> MeetingsPubSub.unsubscribe_presence(space_id)
      _ -> :ok
    end

    assign(socket, :meeting_presence_sub, nil)
  end

  @doc "True when the shell itself subscribed to `space_id`'s presence topic."
  @spec owns_update?(Phoenix.LiveView.Socket.t(), String.t()) :: boolean()
  def owns_update?(socket, space_id),
    do: socket.assigns[:meeting_presence_sub] == {space_id, true}

  defp face(participant) do
    name = display_name(participant)
    %{id: participant.id, name: name, initials: initials(name)}
  end

  @doc "A meeting participant's display name, as the bar's faces show it."
  @spec display_name(map()) :: String.t()
  def display_name(%{display_name: name}) when is_binary(name) and name != "", do: name
  def display_name(%{user: %{name: name}}) when is_binary(name) and name != "", do: name
  def display_name(%{agent: %{name: name}}) when is_binary(name) and name != "", do: name
  def display_name(_), do: "?"

  defp initials(name) do
    name
    |> String.split(~r/\s+/, trim: true)
    |> Enum.take(2)
    |> Enum.map_join(&String.first/1)
    |> String.upcase()
  end
end
