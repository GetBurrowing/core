defmodule PlatformWeb.MeetingLive.CallStatus do
  @moduledoc """
  The phone meeting screen's call status line and its recovery states (task
  01a2bd9f stage 2, design canvas 01a2bda0 node `direction`).

  Coming back to Burrow from another app mid-call could show Join, which
  says you are out, while you were still talking. Join was decided only from
  server rows. This module puts one persistent status line directly under
  the meeting name and replaces Join with an honest state while the answer
  is not known.

  ## States (`status/1`)

    * `:in_call`: in the call, Room (or native call) confirmed.
      "In call · Mic on" / "In call · Mic off", or "In call · Microphone status
      unavailable" when the mic's state is not confirmed. A device whose state
      is unknown is never shown off.
    * `:checking`: "Checking call status". The viewer holds the call
      server-side (a call state row for this space, web or native, and a live
      participant row) and the page has not restored it yet, or, in the call,
      the browser's connection watcher (`meeting_bar_conn.js`) cannot see a
      Room. It never says the person is out. Moore's cap: after
      `cap_ms/0` (15 s) unresolved, a restore pending becomes `:rejoin_offer`.
    * `:interrupted`: in the call, the watcher saw the Room drop. The call
      client is still trying (or offering Reconnect in its own banner); this
      says so plainly and asserts nothing about the mic.
    * `:dropped`: a CONFIRMED drop. The page's call ended without the person
      leaving: `meeting_left` arrived while in the call, carrying
      `cause: "remote"`, which only the `meeting_return` island sets, and only
      when neither the call client nor the presence layer was leaving on
      purpose (browser), or the iOS app's plugin reports an end that was not
      the person's own (`ended(local)`). "Call disconnected", "You are no
      longer in this call.", and Rejoin with the intended mic and camera,
      adjustable, never unmuted.
    * `:rejoin_offer`: the 15 s cap ran out, or the page said at once it
      cannot restore (`not_held/1`). Rejoin or Close.
    * `:rejoin_unavailable`: the call is off, the meeting ended, or joining
      is not permitted. "Rejoin unavailable" and Close.

  Everything here is server-rendered; the only browser logic is the island's
  two reports (`meeting_call_conn` and the `cause` on `meeting_left`).
  """

  use Phoenix.Component

  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Platform.Meetings
  alias Platform.Meetings.State, as: MeetingState

  @cap_ms 15_000

  @doc "How long \"Checking call status\" may stand before Rejoin or Close (Moore's cap)."
  @spec cap_ms() :: pos_integer()
  def cap_ms, do: @cap_ms

  @doc """
  Seed the assigns and attach the hook that watches leaves and media reports.
  Must run BEFORE `MeetingHooks.attach/2`: its leave clauses `:halt` and reset
  the call, so only an earlier hook sees the call as it was. Idempotent.
  """
  @spec attach(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def attach(%{assigns: %{call_status_hooked?: true}} = socket), do: socket

  def attach(socket) do
    socket
    |> assign(:call_status_hooked?, true)
    |> assign(:call_status, nil)
    |> assign(:call_conn, nil)
    |> assign(:media_unknown, MapSet.new())
    |> assign(:rejoin_media, %{mic: false, camera: false})
    |> assign(:call_status_timer, nil)
    |> assign(:rejoin_reason, nil)
    |> attach_hook(:call_status, :handle_event, &on_event/3)
  end

  @doc false
  def on_event("meeting_leave", _params, socket), do: {:cont, clear(socket)}

  def on_event("meeting_join", _params, socket), do: {:cont, clear(socket)}

  def on_event("meeting_left", params, socket) do
    socket =
      if socket.assigns[:in_meeting] == true and confirmed_drop?(params),
        do: dropped(socket),
        else: clear(socket)

    {:cont, socket}
  end

  def on_event(event, params, socket)
      when event in ["native_call_attached", "native_media_state"] and is_map(params),
      do: {:cont, note_media(socket, params)}

  def on_event(_event, _params, socket), do: {:cont, socket}

  @doc """
  A `meeting_left` is a confirmed drop only when the island marked it
  `cause: "remote"`. No cause (an older page, or the island not loaded) is
  not confirmed, so the page falls back to Join as before.
  """
  @spec confirmed_drop?(map()) :: boolean()
  def confirmed_drop?(%{"cause" => "remote"} = params),
    do: params["reason"] != "duplicate_identity"

  def confirmed_drop?(_params), do: false

  @doc """
  The mount-time state: `:checking` while the viewer holds the call here
  and is not in it yet, with the cap armed on a connected socket.
  """
  @spec seed(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def seed(socket) do
    if socket.assigns[:in_meeting] != true and held?(socket) do
      socket |> assign(:call_status, :checking) |> arm()
    else
      socket
    end
  end

  @doc """
  Whether the viewer holds this meeting's call server-side: a live
  participant row in its space, and a call state row for that space (web OR
  native: the phone's own page restores a native row on its plugin's report)
  or none at all.

  None at all is still held (task 01a2bd9f stage 4, F1): the call state is
  in memory and a server restart wipes it while LiveKit and the participant
  row still have the person in the call. The first (static) render then
  said Join until the page's report restored the call. A row naming another
  space is that call's, and is not held here.
  """
  @spec held?(Phoenix.LiveView.Socket.t()) :: boolean()
  def held?(%{assigns: %{user_id: user_id, meeting: %{chat_space_id: space_id} = meeting}})
      when is_binary(user_id) and is_binary(space_id) do
    meeting.status != "ended" and
      match?(%{space_id: ^space_id}, MeetingState.get_for_user(user_id) || %{space_id: space_id}) and
      not is_nil(Meetings.active_participant_for_user_in_space(space_id, user_id))
  end

  def held?(_socket), do: false

  @doc """
  The page reported it can never restore (`call_not_held`: the
  `meeting_return` island found neither this tab's marker nor the iOS app's
  plugin, task 01a2bd9f stage 3, Moore's item 3): "Checking call status"
  resolves now, as the cap would, instead of after 15 s. The cap stays the
  limit only for a page that sends no report.
  """
  @spec not_held(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def not_held(socket) do
    if socket.assigns[:in_meeting] != true and socket.assigns[:call_status] == :checking do
      if ref = socket.assigns[:call_status_timer], do: Process.cancel_timer(ref)
      socket |> cap_reached() |> assign(:rejoin_reason, :not_held)
    else
      socket
    end
  end

  @doc "The cap's message arrived: a restore still pending becomes Rejoin or Close."
  @spec cap_reached(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def cap_reached(socket) do
    socket = assign(socket, :call_status_timer, nil)

    if socket.assigns[:in_meeting] != true and socket.assigns[:call_status] == :checking do
      socket
      |> assign(:rejoin_reason, :cap)
      |> assign(:rejoin_media, committed_media(socket))
      |> assign(
        :call_status,
        if(rejoin_permitted?(socket), do: :rejoin_offer, else: :rejoin_unavailable)
      )
    else
      socket
    end
  end

  @doc "The browser connection watcher's report (`meeting_call_conn`)."
  @spec put_conn(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def put_conn(socket, %{"state" => state}) when state in ["connected", "unknown", "lost"],
    do: assign(socket, :call_conn, state)

  def put_conn(socket, _params), do: socket

  @doc """
  A restore from the iOS app's plugin: a mic or camera the plugin reported
  as `null` is unknown until the native call confirms it.
  """
  @spec note_media(Phoenix.LiveView.Socket.t(), map()) :: Phoenix.LiveView.Socket.t()
  def note_media(socket, params) when is_map(params) do
    unknown =
      Enum.reduce([{"mic", :mic}, {"camera", :camera}], unknown(socket), fn {key, device}, acc ->
        case Map.fetch(params, key) do
          {:ok, value} when is_boolean(value) -> MapSet.delete(acc, device)
          {:ok, nil} -> MapSet.put(acc, device)
          _ -> acc
        end
      end)

    assign(socket, :media_unknown, unknown)
  end

  @doc "Flip the intended mic or camera shown before a rejoin is confirmed."
  @spec toggle_intent(Phoenix.LiveView.Socket.t(), String.t()) :: Phoenix.LiveView.Socket.t()
  def toggle_intent(socket, device) when device in ["mic", "camera"] do
    key = String.to_existing_atom(device)
    media = Map.update!(socket.assigns.rejoin_media, key, &(!&1))
    assign(socket, :rejoin_media, media)
  end

  def toggle_intent(socket, _device), do: socket

  @doc """
  The Rejoin press. `{:ok, socket, params}` with the intended pair as
  `MeetingHooks.restore_media/2` params (booleans, so never the first-join
  default), or `{:unavailable, socket}` when rejoin is no longer permitted
  (the state turns to `:rejoin_unavailable`).
  """
  @spec rejoin(Phoenix.LiveView.Socket.t()) ::
          {:ok, Phoenix.LiveView.Socket.t(), map()} | {:unavailable, Phoenix.LiveView.Socket.t()}
  def rejoin(socket) do
    if rejoin_permitted?(socket) do
      %{mic: mic, camera: camera} = socket.assigns.rejoin_media
      {:ok, clear(socket), %{"mic" => mic, "camera" => camera}}
    else
      {:unavailable, assign(socket, :call_status, :rejoin_unavailable)}
    end
  end

  @doc "Close, or any leave or join: back to the page's ordinary state."
  @spec clear(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def clear(socket) do
    if ref = socket.assigns[:call_status_timer], do: Process.cancel_timer(ref)

    socket
    |> assign(:call_status, nil)
    |> assign(:call_status_timer, nil)
    |> assign(:media_unknown, MapSet.new())
  end

  @doc """
  Rejoin may be offered: the meeting is not ended (re-read, not the mount's
  copy), its call is on, the join gate admits the viewer, and they are not in
  a call in another space.
  """
  @spec rejoin_permitted?(Phoenix.LiveView.Socket.t()) :: boolean()
  def rejoin_permitted?(%{assigns: %{user_id: user_id, meeting: %{id: id}}} = socket)
      when is_binary(user_id) do
    case Meetings.get_meeting(id) do
      %{status: status, chat_space_id: space_id} = meeting
      when status not in ["ended", "cancelled"] and is_binary(space_id) ->
        connected?(socket) and Meetings.call_enabled?(meeting) and
          Meetings.join_permitted?(space_id, user_id) and
          is_nil(Meetings.call_elsewhere(user_id, space_id))

      _ ->
        false
    end
  end

  def rejoin_permitted?(_socket), do: false

  @doc "What the status line shows now (see the moduledoc), or `nil` for nothing."
  @spec status(map()) ::
          :in_call
          | :checking
          | :interrupted
          | :dropped
          | :rejoin_offer
          | :rejoin_unavailable
          | nil
  def status(assigns) do
    cond do
      not Map.has_key?(assigns, :call_status) -> nil
      assigns[:in_meeting] == true -> in_call_status(assigns[:call_conn])
      true -> assigns[:call_status]
    end
  end

  defp in_call_status("unknown"), do: :checking
  defp in_call_status("lost"), do: :interrupted
  defp in_call_status(_conn), do: :in_call

  @doc """
  "Checking call status" before a restore (task 01a2bd9f stage 4, F1): the
  page does not know the call's mic or camera yet, so its controls say so
  (unknown, disabled) instead of the first-join default "Mic on" while the
  phone may hold the mic off.
  """
  @spec checking_restore?(map()) :: boolean()
  def checking_restore?(assigns),
    do: assigns[:in_meeting] != true and status(assigns) == :checking

  @doc "Whether the status replaces the room header's Join."
  @spec replaces_join?(map()) :: boolean()
  def replaces_join?(assigns), do: status(assigns) not in [nil, :in_call]

  # ── Internals ─────────────────────────────────────────────────────────

  defp arm(socket) do
    if connected?(socket) do
      if ref = socket.assigns[:call_status_timer], do: Process.cancel_timer(ref)
      assign(socket, :call_status_timer, Process.send_after(self(), :call_status_cap, @cap_ms))
    else
      socket
    end
  end

  # A confirmed drop. The intended rejoin pair is the CONFIRMED one: a device
  # whose state was unknown is off, never on (Moore's must 3).
  defp dropped(socket) do
    unknown = unknown(socket)

    media = %{
      mic: socket.assigns[:mic_enabled] == true and not MapSet.member?(unknown, :mic),
      camera: socket.assigns[:camera_enabled] == true and not MapSet.member?(unknown, :camera)
    }

    socket
    |> clear()
    |> assign(:rejoin_media, media)
    |> assign(
      :call_status,
      if(rejoin_permitted?(socket), do: :dropped, else: :rejoin_unavailable)
    )
  end

  # The pair the call last committed on its state row; nothing committed is
  # both off.
  defp committed_media(socket) do
    case MeetingState.media_intent(socket.assigns[:user_id]) do
      %{mic_enabled: mic, camera_enabled: camera} -> %{mic: mic == true, camera: camera == true}
      _ -> %{mic: false, camera: false}
    end
  end

  defp unknown(socket), do: socket.assigns[:media_unknown] || MapSet.new()

  # ── Markup ────────────────────────────────────────────────────────────

  attr(:status, :atom, required: true)
  attr(:mic_on, :boolean, default: false)
  attr(:mic_unknown, :boolean, default: false)
  attr(:camera_unknown, :boolean, default: false)
  attr(:native, :boolean, default: false)
  attr(:rejoin_media, :map, default: %{mic: false, camera: false})

  attr(:rejoin_reason, :atom,
    default: nil,
    doc: """
    Why Rejoin is offered (task 01a2bd9f stage 4, Moore's ruling on F2):
    `:not_held` when the page said it holds nothing (`not_held/1`: no marker,
    no plugin), read "You're not in this call on this tab"; otherwise the
    cap ran out with no report, "Call status unavailable".
    """
  )

  @doc """
  The status line (N1-N4) and, below it, the recovery block (N6/N7 and the
  cap's choice). Tokens only: base-100/base-content surface, `info` for the
  status dot, `primary` for Rejoin, `error` for the confirmed drop, every
  text on base-content (the palette guard bans hue on text).
  """
  def status_line(assigns) do
    ~H"""
    <div
      :if={@status}
      class="flex shrink-0 flex-col gap-2 border-b border-edge bg-base-100 px-3 py-2 text-base-content"
      data-role="meeting-call-status-row"
      data-status={@status}
    >
      <p
        :if={@status in [:in_call, :checking, :interrupted, :rejoin_offer]}
        role="status"
        aria-live="polite"
        data-role="meeting-call-status"
        class="m-0 flex min-h-6 items-center gap-2 text-sm font-medium"
      >
        <span
          class={[
            "size-2 shrink-0 rounded-full",
            if(@status == :in_call, do: "bg-info", else: "border-2 border-info")
          ]}
          aria-hidden="true"
        >
        </span>
        <span class="min-w-0">{line(@status, @mic_on, @mic_unknown, @rejoin_reason)}</span>
      </p>

      <%!-- N4/N5: a device the call has not confirmed is said to be
         unknown, never off, and its disabled control is explained here,
         visibly, with where to check. --%>
      <div
        :if={@status == :in_call and (@mic_unknown or @camera_unknown)}
        data-role="meeting-device-status"
        class="flex flex-col gap-0.5 text-xs"
      >
        <p :if={@camera_unknown} class="m-0">Camera status unavailable</p>
        <p class="m-0">{device_help(@native)}</p>
      </div>

      <div
        :if={@status in [:dropped, :rejoin_offer]}
        data-role="meeting-call-recovery"
        class={[
          "flex flex-col gap-2 rounded-box p-3",
          @status == :dropped && "border border-error/40 bg-error/15"
        ]}
      >
        <div :if={@status == :dropped} class="flex flex-col gap-0.5">
          <p
            class="m-0 flex items-center gap-2 text-sm font-semibold"
            data-role="meeting-call-dropped"
          >
            <span class="hero-phone-x-mark size-4 shrink-0 text-error" aria-hidden="true"></span>
            Call disconnected
          </p>
          <p class="m-0 text-sm">You are no longer in this call.</p>
        </div>
        <div class="flex flex-wrap items-center gap-2" data-role="meeting-rejoin-intent">
          <span class="text-xs">You'll rejoin with</span>
          <button
            type="button"
            phx-click="call_status_intent"
            phx-value-device="mic"
            data-role="meeting-rejoin-mic"
            data-on={to_string(@rejoin_media.mic)}
            aria-pressed={to_string(@rejoin_media.mic)}
            aria-label={
              if @rejoin_media.mic,
                do: "Mic on: rejoin muted instead",
                else: "Mic off: rejoin unmuted instead"
            }
            class="btn btn-sm min-h-11 rounded-field gap-1.5 border-edge bg-base-200 font-medium text-base-content"
          >
            <span
              class={[
                "size-4",
                if(@rejoin_media.mic, do: "hero-microphone", else: "hero-microphone-slash")
              ]}
              aria-hidden="true"
            >
            </span>
            {if @rejoin_media.mic, do: "Mic on", else: "Mic off"}
          </button>
          <button
            type="button"
            phx-click="call_status_intent"
            phx-value-device="camera"
            data-role="meeting-rejoin-camera"
            data-on={to_string(@rejoin_media.camera)}
            aria-pressed={to_string(@rejoin_media.camera)}
            aria-label={
              if @rejoin_media.camera,
                do: "Camera on: rejoin with it off instead",
                else: "Camera off: rejoin with it on instead"
            }
            class="btn btn-sm min-h-11 rounded-field gap-1.5 border-edge bg-base-200 font-medium text-base-content"
          >
            <span
              class={[
                "size-4",
                if(@rejoin_media.camera, do: "hero-video-camera", else: "hero-video-camera-slash")
              ]}
              aria-hidden="true"
            >
            </span>
            {if @rejoin_media.camera, do: "Camera on", else: "Camera off"}
          </button>
        </div>
        <div class="flex flex-wrap items-center gap-2">
          <button
            type="button"
            phx-click="call_status_rejoin"
            data-role="meeting-rejoin"
            class="btn btn-sm btn-primary min-h-11 whitespace-nowrap font-medium"
          >
            Rejoin meeting
          </button>
          <button
            :if={@status == :rejoin_offer}
            type="button"
            phx-click="call_status_close"
            data-role="meeting-call-status-close"
            class="btn btn-sm btn-ghost min-h-11 whitespace-nowrap font-medium text-base-content"
          >
            Close
          </button>
        </div>
      </div>

      <div
        :if={@status == :rejoin_unavailable}
        data-role="meeting-rejoin-unavailable"
        class="flex flex-wrap items-center justify-between gap-2"
      >
        <p class="m-0 flex items-center gap-2 text-sm font-medium" role="status">
          <span class="size-2 shrink-0 rounded-full border-2 border-info" aria-hidden="true"></span>
          Rejoin unavailable
        </p>
        <button
          type="button"
          phx-click="call_status_close"
          data-role="meeting-call-status-close"
          class="btn btn-sm btn-ghost min-h-11 whitespace-nowrap font-medium text-base-content"
        >
          Close
        </button>
      </div>
    </div>
    """
  end

  @doc "Where to check a device the call has not confirmed."
  @spec device_help(boolean()) :: String.t()
  def device_help(true),
    do: "Check the call on your phone, or Burrow's microphone and camera access in Settings."

  def device_help(_native),
    do: "Check this site's microphone and camera permissions in your browser, or Sound and video."

  @doc "The status line's words; a Rejoin offered on the page's own report says why."
  @spec line(atom(), boolean(), boolean(), atom()) :: String.t()
  def line(status, mic_on, unknown, reason \\ nil)

  def line(:rejoin_offer, _mic_on, _unknown, :not_held),
    do: "You're not in this call on this tab"

  def line(status, mic_on, unknown, _reason), do: line_for(status, mic_on, unknown)

  defp line_for(:in_call, _mic_on, true), do: "In call · Microphone status unavailable"
  defp line_for(:in_call, true, _unknown), do: "In call · Mic on"
  defp line_for(:in_call, _mic_on, _unknown), do: "In call · Mic off"
  defp line_for(:checking, _mic_on, _unknown), do: "Checking call status"
  defp line_for(:interrupted, _mic_on, _unknown), do: "Call connection interrupted"
  defp line_for(:rejoin_offer, _mic_on, _unknown), do: "Call status unavailable"
  defp line_for(_status, _mic_on, _unknown), do: ""
end
