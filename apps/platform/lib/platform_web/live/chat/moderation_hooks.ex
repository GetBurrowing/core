defmodule PlatformWeb.ChatLive.ModerationHooks do
  @moduledoc """
  Report and block from a message (task 01a1934d stage 3, App Store guideline
  1.2). Attached by `PlatformWeb.ChatLive.MessageActionsHooks.attach/1`, so it
  needs no line in `chat_live.ex`. The sheets render from ONE assign in
  `PlatformWeb.ChatLive.Partials.Overlays.moderation_sheet/1`.

  ## Assign owned

    * `:moderation_sheet` — nil when closed, else one of
      * `%{kind: :report, message_id, name}` — the reason picker;
      * `%{kind: :report_sent, admins_notified}` — the confirmation that the
        admins were told;
      * `%{kind: :block, message_id, name}` — Block a person, confirm;
      * `%{kind: :mute, message_id, name}` — Mute an agent, confirm;
      * plus `error: true` when the last submit failed.

  ## Events

  Every event carries only a `message-id`. The server re-reads the message,
  which must be live and in the active space, and decides who wrote it from
  the author's participant row (`Platform.Chat.Moderation`), so a forged
  event cannot block an agent, mute a person or report the viewer's own
  message.

    * `open_report_message` / `submit_report` {message-id, reason, note}
    * `open_block_author` / `confirm_block` {message-id} — a person's message
    * `open_mute_agent` / `confirm_mute` {message-id} — an agent's message
    * `close_moderation_sheet`

  After a block, mute or report the reader's hidden set is re-read and the
  window reloaded (`MessagesHooks.enter_space/3`), so the hidden messages
  leave the screen at once; the live stream drops new ones from then on.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, put_flash: 3]

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.Message
  alias Platform.Chat.Moderation
  alias PlatformWeb.ChatLive.MessagesHooks

  @doc "Attach the report and block handlers."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> assign(:moderation_sheet, nil)
    |> attach_hook(:moderation_events, :handle_event, &handle_event/3)
  end

  defp handle_event("open_report_message", %{"message-id" => id}, socket) when is_binary(id) do
    case others_message(socket, id) do
      {%Message{} = msg, _author} ->
        {:halt, open(socket, %{kind: :report, message_id: msg.id, name: name(msg)})}

      nil ->
        {:halt, socket}
    end
  end

  defp handle_event("submit_report", %{"message-id" => id} = params, socket)
       when is_binary(id) do
    with {%Message{} = msg, _author} <- others_message(socket, id),
         %User{} = user <- viewer(socket),
         {:ok, %{admins_notified: n}} <-
           Moderation.report_message(user, msg, %{
             reason: params["reason"],
             note: params["note"]
           }) do
      {:halt,
       socket
       |> reload()
       |> open(%{kind: :report_sent, admins_notified: n})}
    else
      _ -> {:halt, mark_error(socket)}
    end
  end

  defp handle_event("open_block_author", %{"message-id" => id}, socket) when is_binary(id) do
    case others_message(socket, id) do
      {%Message{} = msg, :user} ->
        {:halt, open(socket, %{kind: :block, message_id: msg.id, name: name(msg)})}

      _ ->
        {:halt, socket}
    end
  end

  defp handle_event("confirm_block", %{"message-id" => id}, socket) when is_binary(id) do
    with {%Message{} = msg, :user} <- others_message(socket, id),
         viewer_id when is_binary(viewer_id) <- MessagesHooks.viewer_user_id(socket),
         {:ok, _block} <- Moderation.block_author(viewer_id, msg) do
      {:halt,
       socket
       |> reload()
       |> assign(:moderation_sheet, nil)
       |> put_flash(:info, "Blocked #{name(msg)}. You can unblock them in Settings.")}
    else
      _ -> {:halt, mark_error(socket)}
    end
  end

  defp handle_event("open_mute_agent", %{"message-id" => id}, socket) when is_binary(id) do
    case others_message(socket, id) do
      {%Message{} = msg, :agent} ->
        {:halt, open(socket, %{kind: :mute, message_id: msg.id, name: name(msg)})}

      _ ->
        {:halt, socket}
    end
  end

  defp handle_event("confirm_mute", %{"message-id" => id}, socket) when is_binary(id) do
    with {%Message{} = msg, :agent} <- others_message(socket, id),
         viewer_id when is_binary(viewer_id) <- MessagesHooks.viewer_user_id(socket),
         agent_id when is_binary(agent_id) <- agent_id(msg),
         {:ok, _mute} <- Moderation.mute_agent(viewer_id, agent_id) do
      {:halt,
       socket
       |> reload()
       |> assign(:moderation_sheet, nil)
       |> put_flash(:info, "Muted #{name(msg)}. You can unmute it in Settings.")}
    else
      _ -> {:halt, mark_error(socket)}
    end
  end

  defp handle_event("close_moderation_sheet", _params, socket),
    do: {:halt, assign(socket, :moderation_sheet, nil)}

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # The message, if it is live, in the active space and NOT the viewer's own,
  # with its author's kind (`:user` / `:agent`) from the participant row.
  defp others_message(socket, id) do
    viewer = socket.assigns[:current_participant]

    with %{id: space_id} <- socket.assigns[:active_space],
         %Message{deleted_at: nil, space_id: ^space_id} = msg <- Chat.get_message(id),
         false <- not is_nil(viewer) and msg.participant_id == viewer.id,
         kind when kind in [:user, :agent] <- author_kind(msg) do
      {msg, kind}
    else
      _ -> nil
    end
  end

  defp author_kind(%Message{participant_id: pid} = msg) do
    case pid && Chat.get_participant(pid) do
      %{participant_type: "user"} -> :user
      %{participant_type: "agent"} -> :agent
      _ -> snapshot_kind(msg)
    end
  end

  defp snapshot_kind(%Message{author_agent_id: id}) when is_binary(id), do: :agent
  defp snapshot_kind(%Message{author_user_id: id}) when is_binary(id), do: :user
  defp snapshot_kind(_msg), do: nil

  defp agent_id(%Message{participant_id: pid} = msg) do
    case pid && Chat.get_participant(pid) do
      %{participant_type: "agent", participant_id: id} -> id
      _ -> msg.author_agent_id
    end
  end

  defp name(%Message{} = msg),
    do: Chat.human_author_name(msg) || msg.author_display_name || "Someone"

  defp viewer(socket) do
    case socket.assigns[:current_user_record] do
      %User{} = user -> user
      _ -> Accounts.get_user(MessagesHooks.viewer_user_id(socket))
    end
  end

  defp open(socket, sheet) do
    socket
    |> assign(:open_message_actions_id, nil)
    |> assign(:open_message_actions_msg, nil)
    |> assign(:moderation_sheet, sheet)
  end

  defp mark_error(socket) do
    case socket.assigns[:moderation_sheet] do
      %{} = sheet -> assign(socket, :moderation_sheet, Map.put(sheet, :error, true))
      nil -> socket
    end
  end

  # Re-read the hidden set, then rebuild the window without what it hides.
  defp reload(socket) do
    socket = MessagesHooks.refresh_moderation_hidden(socket)

    case socket.assigns[:active_space] do
      %{} = space ->
        MessagesHooks.enter_space(socket, space, socket.assigns[:current_participant])

      nil ->
        socket
    end
  end
end
