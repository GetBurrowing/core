defmodule PlatformWeb.ChatLive.ComposerSuggestionHooks do
  @moduledoc """
  Lifecycle hook module for the composer's next-message suggestion (task
  01a2b499). The suggestion itself is `Platform.Chat.ComposerSuggest`; this
  module decides WHEN to ask for one and hands the answer to the composer.

  ## Assigns owned

    * `:composer_suggestion` — nil, or `%{text, key, space_id}`. The
      composer renders it into `#compose-suggestion`'s data attributes; the
      `ComposeSuggestion` JS hook paints it as ghost text (fine pointer) or a
      chip (touch). `key` is the id of the message it follows, so the client
      can tell a fresh suggestion from one the person already dismissed.
    * `:composer_suggestion_token` — the pending refresh's token. A timer or
      an async answer carrying any other token is stale and dropped.

  ## When it refreshes

    * On entering a space (`enter_space/2`), after a short delay.
    * On `{:new_message, msg}` for the active space's top level from someone
      else: the shown suggestion is cleared at once (it answered the previous
      message) and a refresh is scheduled, debounced, so a burst of messages
      costs one call.
    * On the viewer's own `send_message`: cleared, and nothing scheduled.
      The next message from someone else asks again.

  Nothing is scheduled on a disconnected mount, without a participant row,
  on an archived space, or when no provider is configured
  (`ComposerSuggest.enabled?/0`): the feature is then silently off and the
  composer renders exactly as before. The per-user switch
  (`Accounts.composer_suggestions?/1`) is read inside the async task, so a
  change made in Settings applies on the next refresh without a remount.

  The provider call runs in `start_async/3`, never in this process, so a slow
  model cannot hold up typing or any other event.

  Debounce: app env `:composer_suggest_debounce_ms` (default 1500ms; the
  enter-space delay is a third of it). Tests set it low.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, start_async: 3]

  alias Platform.Accounts
  alias Platform.Chat.ComposerSuggest

  @async :composer_suggestion
  @default_debounce_ms 1_500

  @doc "Default the assigns and attach the handlers. Call from `ChatLive.mount/3`."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> assign(:composer_suggestion, nil)
    |> assign(:composer_suggestion_token, nil)
    |> attach_hook(:composer_suggestion_info, :handle_info, &handle_info/2)
    |> attach_hook(:composer_suggestion_events, :handle_event, &handle_event/3)
    |> attach_hook(:composer_suggestion_async, :handle_async, &handle_async/3)
  end

  @doc """
  Called when the active space changes: drop the previous space's suggestion
  and schedule one for this space.
  """
  @spec enter_space(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def enter_space(socket, _space) do
    socket
    |> assign(:composer_suggestion, nil)
    |> schedule(div(debounce_ms(), 3))
  end

  # ── Handlers ────────────────────────────────────────────────────────

  defp handle_info({:new_message, %{space_id: space_id} = msg}, socket) do
    if active_space_id(socket) == space_id and is_nil(Map.get(msg, :thread_id)) do
      socket = assign(socket, :composer_suggestion, nil)

      if own_message?(msg, socket),
        do: {:cont, assign(socket, :composer_suggestion_token, nil)},
        else: {:cont, schedule(socket, debounce_ms())}
    else
      {:cont, socket}
    end
  end

  defp handle_info({:composer_suggestion_refresh, token}, socket) do
    if token == socket.assigns[:composer_suggestion_token],
      do: {:halt, run(socket, token)},
      else: {:halt, socket}
  end

  defp handle_info(_msg, socket), do: {:cont, socket}

  defp handle_event("send_message", _params, socket) do
    {:cont,
     socket
     |> assign(:composer_suggestion, nil)
     |> assign(:composer_suggestion_token, nil)}
  end

  defp handle_event(_event, _params, socket), do: {:cont, socket}

  defp handle_async(@async, {:ok, {token, space_id, result}}, socket) do
    socket =
      with true <- token == socket.assigns[:composer_suggestion_token],
           true <- space_id == active_space_id(socket),
           {:ok, %{text: text, key: key}} <- result do
        assign(socket, :composer_suggestion, %{text: text, key: key, space_id: space_id})
      else
        _ -> socket
      end

    {:halt, socket}
  end

  defp handle_async(@async, {:exit, _reason}, socket), do: {:halt, socket}

  defp handle_async(_name, _result, socket), do: {:cont, socket}

  # ── Scheduling ──────────────────────────────────────────────────────

  defp schedule(socket, delay) do
    if eligible?(socket) do
      token = make_ref()
      Process.send_after(self(), {:composer_suggestion_refresh, token}, delay)
      assign(socket, :composer_suggestion_token, token)
    else
      assign(socket, :composer_suggestion_token, nil)
    end
  end

  defp eligible?(socket) do
    space = socket.assigns[:active_space]

    connected?(socket) and ComposerSuggest.enabled?() and
      is_map(socket.assigns[:current_participant]) and
      is_map(space) and is_nil(Map.get(space, :archived_at)) and
      is_map(socket.assigns[:current_user_record])
  end

  defp run(socket, token) do
    if eligible?(socket) do
      space = socket.assigns.active_space
      participant = socket.assigns.current_participant
      user = socket.assigns.current_user_record
      scope = socket.assigns[:external_scope]

      start_async(socket, @async, fn ->
        result =
          if Accounts.composer_suggestions?(user.id),
            do: ComposerSuggest.suggest(space, participant, user, scope: scope),
            else: {:error, :opted_out}

        {token, space.id, result}
      end)
    else
      socket
    end
  end

  defp own_message?(msg, socket) do
    user_id =
      case socket.assigns[:current_user_record] do
        %{id: id} -> id
        _ -> socket.assigns[:user_id]
      end

    participant_id =
      case socket.assigns[:current_participant] do
        %{id: id} -> id
        _ -> nil
      end

    (is_binary(user_id) and Map.get(msg, :author_user_id) == user_id) or
      (is_binary(participant_id) and Map.get(msg, :participant_id) == participant_id)
  end

  defp active_space_id(socket) do
    case socket.assigns[:active_space] do
      %{id: id} -> id
      _ -> nil
    end
  end

  defp debounce_ms,
    do: Application.get_env(:platform, :composer_suggest_debounce_ms, @default_debounce_ms)
end
