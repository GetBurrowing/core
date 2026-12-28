defmodule PlatformWeb.ChatLive.ComposerSuggestionHooks do
  @moduledoc """
  Lifecycle hook module for the composer's next-message suggestion (task
  01a2b499). The suggestion itself is `Platform.Chat.ComposerSuggest`; this
  module decides WHEN to ask for one and hands the answer to the composer.

  ## Assigns owned

    * `:composer_suggestion` — nil, or `%{text, key, space_id}`. The
      composer renders it into `#compose-suggestion`'s data attributes; the
      `ComposeSuggestion` JS hook paints it. `key` is the id of the message it
      follows, so the client can tell a fresh suggestion from one the person
      dismissed.
    * `:composer_suggestion_token` — the pending refresh's token. A timer or
      an async answer carrying any other token is stale and dropped, and
      leaves this token (and its timer) alone.
    * `:composer_suggestion_inflight` — the token of the request whose async
      task is running, or nil. Lets an exit (which carries no token) tell
      whether it is the pending request.
    * `:composer_suggest_wanted?` — something happened that a new suggestion
      should answer (entering a space, a message from someone else) and no
      request has been made for it yet.
    * `:composer_page_visible?` / `:composer_box_empty?` — reported by the
      JS hook (`composer_suggest_state`): `document.visibilityState` and
      whether the composer holds any text. Both default to false, so nothing
      is asked for until a hook has said the page is on screen with an empty
      box.

  ## The gates, in order, all before any message is read

    1. Wanted: entered a space, or a top-level message arrived from someone
       else. The viewer's own message (or `send_message`) clears it.
    2. Eligible: connected, a provider and key configured
       (`ComposerSuggest.enabled?/0`), a participant row, an unarchived
       space.
    3. On screen: the page is visible AND the box is empty. A hidden tab or a
       half-written message just keeps the want; the next state report that
       opens the gate schedules the request.
    4. Debounce (`:composer_suggest_debounce_ms`, default 1500ms; a third of
       it on entering a space), so a burst of messages costs one request.
    5. The per-user throttle (`ComposerSuggest.Throttle`): at most one
       request per user per 30 seconds across all their tabs. A throttled
       request is retried when the window ends, re-checking every gate.

  Only a request that passes all five starts the async task, which reads the
  per-user switch (`Accounts.composer_suggestions?/1`) and then calls
  `ComposerSuggest.suggest/4`. So a message in a busy channel does not make
  every open page re-read the history: hidden tabs, tabs with text in the box
  and tabs inside the throttle window read nothing.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1, start_async: 3]

  alias Platform.Accounts
  alias Platform.Chat.ComposerSuggest
  alias Platform.Chat.ComposerSuggest.Throttle

  @async :composer_suggestion
  @default_debounce_ms 1_500

  @doc "Default the assigns and attach the handlers. Call from `ChatLive.mount/3`."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> assign(:composer_suggestion, nil)
    |> assign(:composer_suggestion_token, nil)
    |> assign(:composer_suggestion_inflight, nil)
    |> assign(:composer_suggest_wanted?, false)
    |> assign(:composer_page_visible?, false)
    |> assign(:composer_box_empty?, false)
    |> attach_hook(:composer_suggestion_info, :handle_info, &handle_info/2)
    |> attach_hook(:composer_suggestion_events, :handle_event, &handle_event/3)
    |> attach_hook(:composer_suggestion_async, :handle_async, &handle_async/3)
  end

  @doc """
  Called when the active space changes: drop the previous space's suggestion
  and want one for this space.
  """
  @spec enter_space(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def enter_space(socket, _space) do
    socket
    |> assign(:composer_suggestion, nil)
    |> want(div(debounce_ms(), 3))
  end

  # ── Handlers ────────────────────────────────────────────────────────

  defp handle_info({:new_message, %{space_id: space_id} = msg}, socket) do
    if active_space_id(socket) == space_id and is_nil(Map.get(msg, :thread_id)) do
      socket = assign(socket, :composer_suggestion, nil)

      if own_message?(msg, socket),
        do: {:cont, unwant(socket)},
        else: {:cont, want(socket, debounce_ms())}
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

  defp handle_event("composer_suggest_state", params, socket) do
    socket =
      socket
      |> assign(:composer_page_visible?, params["visible"] in [true, "true"])
      |> assign(:composer_box_empty?, params["empty"] in [true, "true"])

    socket =
      if socket.assigns.composer_suggest_wanted? and
           is_nil(socket.assigns.composer_suggestion_token),
         do: maybe_schedule(socket, div(debounce_ms(), 3)),
         else: socket

    {:halt, socket}
  end

  defp handle_event("send_message", _params, socket) do
    {:cont, socket |> assign(:composer_suggestion, nil) |> unwant()}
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

    {:halt, settle(socket, token)}
  end

  # An exit carries no token, so match it against the request in flight.
  # LiveView drops the result of a task a later `start_async` replaced, so
  # an exit is always for the request recorded in `:composer_suggestion_inflight`.
  defp handle_async(@async, {:exit, _reason}, socket),
    do: {:halt, settle(socket, socket.assigns[:composer_suggestion_inflight])}

  defp handle_async(_name, _result, socket), do: {:cont, socket}

  # The request for `token` is done. Clear the pending token only if it is
  # still this request's: a message that arrived while the request ran has
  # already scheduled a newer token and timer, and clearing it here would make
  # that timer's refresh look stale and drop it.
  defp settle(socket, token) do
    socket = assign(socket, :composer_suggestion_inflight, nil)

    if token == socket.assigns[:composer_suggestion_token],
      do: assign(socket, :composer_suggestion_token, nil),
      else: socket
  end

  # ── Gates ───────────────────────────────────────────────────────────

  defp want(socket, delay) do
    socket
    |> assign(:composer_suggest_wanted?, true)
    |> maybe_schedule(delay)
  end

  defp unwant(socket) do
    socket
    |> assign(:composer_suggest_wanted?, false)
    |> assign(:composer_suggestion_token, nil)
  end

  # Gates 2 and 3, then the debounce timer. Without them the want is kept
  # and any pending timer is dropped.
  defp maybe_schedule(socket, delay) do
    if eligible?(socket) and on_screen?(socket) do
      token = make_ref()
      Process.send_after(self(), {:composer_suggestion_refresh, token}, delay)
      assign(socket, :composer_suggestion_token, token)
    else
      assign(socket, :composer_suggestion_token, nil)
    end
  end

  defp on_screen?(socket),
    do:
      socket.assigns[:composer_page_visible?] == true and
        socket.assigns[:composer_box_empty?] == true

  defp eligible?(socket) do
    space = socket.assigns[:active_space]

    connected?(socket) and ComposerSuggest.enabled?() and
      is_map(socket.assigns[:current_participant]) and
      is_map(space) and is_nil(Map.get(space, :archived_at)) and
      is_map(socket.assigns[:current_user_record])
  end

  # The timer fired: re-check every gate, then the throttle, then ask.
  defp run(socket, token) do
    user = socket.assigns[:current_user_record]

    if socket.assigns.composer_suggest_wanted? and eligible?(socket) and on_screen?(socket) do
      case Throttle.claim(user.id) do
        :ok ->
          socket
          |> assign(:composer_suggest_wanted?, false)
          |> start(token)

        {:error, {:throttled, retry_in}} ->
          Process.send_after(self(), {:composer_suggestion_refresh, token}, retry_in)
          socket
      end
    else
      assign(socket, :composer_suggestion_token, nil)
    end
  end

  defp start(socket, token) do
    space = socket.assigns.active_space
    participant = socket.assigns.current_participant
    user = socket.assigns.current_user_record
    scope = socket.assigns[:external_scope]

    socket
    |> assign(:composer_suggestion_inflight, token)
    |> start_async(@async, fn ->
      result =
        if Accounts.composer_suggestions?(user.id),
          do: ComposerSuggest.suggest(space, participant, user, scope: scope),
          else: {:error, :opted_out}

      {token, space.id, result}
    end)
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
