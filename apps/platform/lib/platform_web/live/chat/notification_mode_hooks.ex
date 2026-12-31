defmodule PlatformWeb.ChatLive.NotificationModeHooks do
  @moduledoc """
  Lifecycle hook module for the space sheet's Notifications picker in
  `PlatformWeb.ChatLive` (task 01a14a91 stage 3, canvas 01a16962).

  Owns:

    * Assigns: `:notification_undo` (`nil | %{space_id, previous, mode, name,
      undoable?, ref}`), the toast `Partials.SpaceSheet.notification_undo_toast/1`
      renders. It also writes `:current_participant` after a change.
    * Events:  `"notification_mode_set"` (`mode`) and `"notification_mode_undo"`.
    * Info:    `{:notification_undo_expired, ref}` (halted) and `:sidebar_changed`
      (re-reads the viewer's own row for the space on screen and
      `:muted_space_ids`, then CONTINUES so ChatLive's own handler still runs).
    * After this session's own set or undo it also re-reads `:muted_space_ids`
      (stage 4's Chat list marker).

  ## Own row only

  `"notification_mode_set"` reads ONLY `"mode"`. Every other param
  (`participant_id`, `space_id`, `user_id`) is ignored: the user is
  `socket.assigns.user_id` and the space is ALWAYS
  `socket.assigns.active_space.id`, and `Chat.set_notification_mode/3` takes
  no participant id. A forged event can therefore change only the viewer's
  own row in the space on screen.

  Choosing the value already IN EFFECT writes nothing and shows no toast.
  "In effect" is `SpaceSheet.effective_notification/3`, the same
  `Chat.effective_notification_mode/3` the picker shows (task 01a2c911): a
  member of a people-only group who never chose is on All, so choosing All
  writes nothing and they stay on the default. An invalid mode, or a viewer
  with no row, flashes an error and changes nothing.

  ## Undo

  A successful change arms a toast for 6 seconds (`Process.send_after/3`,
  mirroring `PinnedReorderHooks`). Undo writes `previous` back through the
  same writer, for the space the change was made in. When the viewer was
  following the space's default (no explicit-choice marker), `previous` is
  `:default` and Undo calls `Chat.reset_notification_mode/2` instead, so it
  returns to following the default rather than to an explicit Mentions. A
  previous value the writer cannot take (a legacy "heartbeat" or "active"
  row) offers no Undo.

  ## Other windows

  The writer broadcasts `:sidebar_changed` on the user's own topic. Every
  ChatLive of that user re-reads its `:current_participant` here, so a
  second window's Notifications row shows the new value with no reload.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  alias Platform.Chat
  alias Platform.Chat.Participant
  alias PlatformWeb.ChatLive.Partials.SpaceSheet

  @undo_ms 6_000
  # `:default`: the viewer followed the default; Undo resets to it.
  @restorable ["all", "mention", "off", :default]
  @failed "Couldn't change notifications. Try again."

  @doc "How long the undo toast stays, in milliseconds."
  def undo_ms, do: @undo_ms

  @doc """
  Seed `@notification_undo` and attach the handlers. `SpaceSheetHooks.attach/1`
  calls this, so `ChatLive.mount/3` needs no line of its own.
  """
  def attach(socket) do
    socket
    |> assign(:notification_undo, nil)
    |> attach_hook(:notification_mode_events, :handle_event, &handle_event/3)
    |> attach_hook(:notification_mode_info, :handle_info, &handle_info/2)
  end

  defp handle_event("notification_mode_set", params, socket) do
    {:halt, set(socket, Map.get(params, "mode"))}
  end

  defp handle_event("notification_mode_undo", _params, socket), do: {:halt, undo(socket)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_info({:notification_undo_expired, ref}, socket) do
    case socket.assigns[:notification_undo] do
      %{ref: ^ref} -> {:halt, assign(socket, :notification_undo, nil)}
      _ -> {:halt, socket}
    end
  end

  defp handle_info(:sidebar_changed, socket),
    do: {:cont, socket |> refresh_participant() |> refresh_muted()}

  defp handle_info(_msg, socket), do: {:cont, socket}

  defp set(socket, mode) do
    user_id = socket.assigns[:user_id]
    space = socket.assigns[:active_space]
    {current, source} = own_mode(socket)
    previous = if source == :default, do: :default, else: current

    cond do
      is_nil(space) or not is_binary(user_id) ->
        socket

      is_binary(mode) and mode == current ->
        socket

      true ->
        case Chat.set_notification_mode(user_id, space.id, mode) do
          {:ok, participant} ->
            socket
            |> assign(:current_participant, participant)
            |> refresh_muted()
            |> arm_undo(space.id, previous, participant.attention_mode)

          {:error, _reason} ->
            put_flash(socket, :error, @failed)
        end
    end
  end

  defp undo(socket) do
    user_id = socket.assigns[:user_id]

    case socket.assigns[:notification_undo] do
      %{space_id: space_id, previous: previous, undoable?: true} when is_binary(user_id) ->
        case restore(user_id, space_id, previous) do
          {:ok, participant} ->
            socket
            |> maybe_assign_participant(participant)
            |> refresh_muted()
            |> assign(:notification_undo, nil)

          {:error, _reason} ->
            socket
            |> assign(:notification_undo, nil)
            |> put_flash(:error, @failed)
        end

      _ ->
        socket
    end
  end

  defp restore(user_id, space_id, :default), do: Chat.reset_notification_mode(user_id, space_id)
  defp restore(user_id, space_id, mode), do: Chat.set_notification_mode(user_id, space_id, mode)

  defp arm_undo(socket, space_id, previous, mode) do
    ref = make_ref()
    Process.send_after(self(), {:notification_undo_expired, ref}, @undo_ms)

    assign(socket, :notification_undo, %{
      space_id: space_id,
      previous: previous,
      mode: mode,
      # The masked, prefixed name the sheet titles itself with.
      name: SpaceSheet.display_name(socket.assigns),
      undoable?: previous in @restorable,
      ref: ref
    })
  end

  # The viewer's own row for the space on screen, re-read after another
  # session (or this one) changed it.
  defp refresh_participant(socket) do
    with %{id: space_id} <- socket.assigns[:active_space],
         user_id when is_binary(user_id) <- socket.assigns[:user_id],
         %Participant{} = participant <- own_row(space_id, user_id) do
      assign(socket, :current_participant, participant)
    else
      _ -> socket
    end
  end

  # The Chat list's Off markers (task 01a14a91 stage 4): re-read after this
  # session's own set or undo, so the acting tab does not wait for its own
  # broadcast, and on every `:sidebar_changed`.
  defp refresh_muted(socket) do
    case socket.assigns[:user_id] do
      user_id when is_binary(user_id) ->
        assign(socket, :muted_space_ids, Chat.muted_space_ids_for_user(user_id))

      _ ->
        socket
    end
  end

  # Only the space on screen's row replaces `:current_participant`: an undo
  # landing after the viewer moved on must not swap in another space's row.
  defp maybe_assign_participant(socket, %Participant{space_id: space_id} = participant) do
    case socket.assigns[:active_space] do
      %{id: ^space_id} -> assign(socket, :current_participant, participant)
      _ -> socket
    end
  end

  # The viewer's mode in effect and its source, `{mode, :default | :chosen}`,
  # the same pair the picker renders (task 01a2c911).
  defp own_mode(socket) do
    case socket.assigns[:current_participant] do
      %Participant{participant_type: "user"} = participant ->
        SpaceSheet.effective_notification(
          participant,
          socket.assigns[:active_space],
          socket.assigns[:space_participants] || []
        )

      _ ->
        {nil, nil}
    end
  end

  defp own_row(space_id, user_id) do
    space_id
    |> Chat.list_participants()
    |> Enum.find(&(&1.participant_type == "user" and &1.participant_id == user_id))
  end
end
