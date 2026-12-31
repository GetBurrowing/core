defmodule PlatformWeb.ChatLive.SharedChannelHooks do
  @moduledoc """
  Lifecycle hook module for the "Shared with <install>" row and its sheet in
  `PlatformWeb.ChatLive` (task 01a2b37e stage 3, ADR 0054 "Mentions between
  installs"). `Partials.SharedChannelSheet` renders both.

  Owns:

    * Assigns: `:shared_channel` (`Peers.shared_channel/2` for the space on
      screen, or nil: not shared, or an external viewer),
      `:ended_share` (the other install's name when the share was revoked,
      else nil), `:shared_channel_open`, and `:shared_channel_save`, the last choice made
      here: nil, `{:saving, value}` or `{:failed, value}`
    * Events:  `"shared_channel_open"`, `"shared_channel_close"`,
      `"inbound_mentions_set"` (`setting`; the Retry button sends the attempted
      value again)
    * Info:    `{:shared_space_changed, space_id}` (re-reads the setting, so
      every open window follows), also broadcast when the other install sent
      which of its members can be mentioned. `MentionsHooks` reads those from
      `:shared_channel` on each query.

  The space id is ALWAYS `socket.assigns.active_space.id`, never a client
  param, and `Peers.set_inbound_mentions/3` decides whether the viewer may
  change it. The write runs in `start_async/3`, so the sheet can say it is
  saving; the shown choice is always the stored one, re-read after the write,
  and only changes once the write succeeded.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, start_async: 3]

  alias Platform.Federation.Peers

  @async :inbound_mentions_save

  @doc "Attach the handlers. Call from `ChatLive.mount/3`."
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(socket) do
    socket
    |> assign(:shared_channel, nil)
    |> assign(:ended_share, nil)
    |> assign(:shared_channel_open, false)
    |> assign(:shared_channel_save, nil)
    |> attach_hook(:shared_channel_events, :handle_event, &handle_event/3)
    |> attach_hook(:shared_channel_info, :handle_info, &handle_info/2)
    |> attach_hook(:shared_channel_async, :handle_async, &handle_async/3)
  end

  @doc """
  Load the setting and shut the sheet. Called on space entry, after
  `:active_space` is assigned.
  """
  @spec resolve_for_space(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def resolve_for_space(socket) do
    socket
    |> assign(:shared_channel_open, false)
    |> assign(:shared_channel_save, nil)
    |> refresh()
  end

  # ── Handlers ──────────────────────────────────────────────────────────

  defp handle_event("shared_channel_open", _params, socket) do
    socket = socket |> assign(:shared_channel_save, nil) |> refresh()
    {:halt, assign(socket, :shared_channel_open, socket.assigns.shared_channel != nil)}
  end

  defp handle_event("shared_channel_close", _params, socket),
    do: {:halt, assign(socket, :shared_channel_open, false)}

  # One write at a time: a click while one is under way is dropped.
  defp handle_event(
         "inbound_mentions_set",
         _params,
         %{assigns: %{shared_channel_save: {:saving, _}}} = socket
       ),
       do: {:halt, socket}

  defp handle_event("inbound_mentions_set", %{"setting" => value}, socket)
       when is_binary(value) do
    case socket.assigns do
      %{active_space: %{id: space_id}, shared_channel: %{}, user_id: user_id} ->
        {:halt,
         socket
         |> assign(:shared_channel_save, {:saving, value})
         |> start_async(@async, fn ->
           {space_id, Peers.set_inbound_mentions(user_id, space_id, value)}
         end)}

      _not_shared ->
        {:halt, socket}
    end
  end

  defp handle_event("inbound_mentions_set", _params, socket), do: {:halt, socket}
  defp handle_event(_event, _params, socket), do: {:cont, socket}

  # A change made elsewhere also ends a failure notice: "the setting hasn't
  # changed" is no longer true. A new member list from the other install, the
  # same broadcast, leaves it standing.
  defp handle_info({:shared_space_changed, space_id}, socket) do
    if active_space_id(socket) == space_id do
      before = own_setting(socket)
      socket = refresh(socket)

      if match?({:failed, _}, socket.assigns.shared_channel_save) and
           own_setting(socket) != before,
         do: {:halt, assign(socket, :shared_channel_save, nil)},
         else: {:halt, socket}
    else
      {:halt, socket}
    end
  end

  defp handle_info(_msg, socket), do: {:cont, socket}

  # `resolve_for_space/1` clears the save, so the result of a write made in a
  # space the viewer has left finds nothing to settle.
  defp handle_async(@async, {:ok, {space_id, result}}, socket) do
    if active_space_id(socket) == space_id,
      do: {:halt, settle(socket, match?({:ok, _}, result))},
      else: {:halt, socket}
  end

  defp handle_async(@async, {:exit, _reason}, socket), do: {:halt, settle(socket, false)}
  defp handle_async(_name, _result, socket), do: {:cont, socket}

  # ── Helpers ───────────────────────────────────────────────────────────

  defp settle(%{assigns: %{shared_channel_save: {:saving, value}}} = socket, saved?) do
    socket
    |> assign(:shared_channel_save, if(saved?, do: nil, else: {:failed, value}))
    |> refresh()
  end

  defp settle(socket, _saved?), do: socket

  defp refresh(socket) do
    {state, ended} =
      case socket.assigns do
        %{external?: true} -> {nil, nil}
        %{active_space: %{} = space, user_id: user_id} -> Peers.channel_share(space, user_id)
        _no_space -> {nil, nil}
      end

    socket = socket |> assign(:shared_channel, state) |> assign(:ended_share, ended)
    if state, do: socket, else: assign(socket, :shared_channel_open, false)
  end

  defp own_setting(socket) do
    with %{} = shared <- socket.assigns.shared_channel,
         do: {shared.inbound_mentions, shared.chosen?}
  end

  defp active_space_id(socket) do
    case socket.assigns[:active_space] do
      %{id: id} -> id
      _none -> nil
    end
  end
end
