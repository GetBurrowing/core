defmodule PlatformWeb.MeetingBarLive do
  @moduledoc """
  LiveComponent rendering the in-call top bar (task 01a1e82a stage 1; it
  replaced the bottom mini-bar ribbon).

  Displayed at the top of the shell's main column whenever the current user
  is in an active call, on every page except the call room. Renders the
  server-confirmed mic/camera state and the call duration timer. The bar persists across page navigations because it
  lives in the shell layout, not inside any specific LiveView.

  ## Required assigns (from parent)

    * `:meeting_active` — boolean, whether to show the bar
    * `:meeting_space_id` — the space ID of the active meeting
    * `:meeting_space_name` — display name of the meeting space
    * `:meeting_space_slug` — URL slug for the meeting space
    * `:meeting_slug` — slug of the active `%Platform.Meetings.Meeting{}` row,
      for a `:meeting` call only (nil for a chat or DM call)
    * `:meeting_call_kind` — `:meeting | :chat_call | :dm_call`, which decides
      the Return-to-call target (`return_to_call_path/1`)
    * `:meeting_started_at` — `DateTime` the MEETING started (its row's
      `started_at`; task 01a1e82a remediation), falling back to the join time
      for an ad-hoc room with no meeting row
    * `:in_call_room` — boolean, true only in the call room (computed once,
      by `PlatformWeb.MeetingBarPresence.in_call_room?/3`)
    * `:meeting_roster` — up to four `%{id, name, initials}` faces
    * `:meeting_here_count` — how many participants are in the call
    * `:meeting_can_end` — the viewer hosts the meeting. Only for a
      `:meeting` call does the bar then offer "End call for everyone", behind
      a confirmation (the server re-checks the host); a chat or DM call has
      no host and never gets it
    * `:current_user_id` — the viewer, for Leave (below)

  ## Leave is durable in the event itself

  The strip's Leave closes the participant row and clears `MeetingState` in
  `handle_event("leave_meeting", ...)`, then sends the host its
  `:meeting_bar_leave` for the toast and the shell reset. It must not rely
  on that message alone: a navigation right after the tap queues the
  channel's `phx_leave` ahead of it, the LiveView stops first, and the leave
  was lost (the row stayed open and the next page showed the strip again).
  The reply carries `meeting_bar_left`, which tells the MeetingBar hook the
  server has the leave and the media can drop (hooks/meeting_bar.js).

  ## The "Sound and video" panel (task 01a1f4c5 stage 4)

  At `sm` and up the Mute and Cam controls are split buttons: a caret
  (`data-bar-mic-devices` / `data-bar-camera-devices`) opens the shared
  `DevicePanel.device_panel/1` popover under the bar, on that section. Below
  `sm` the phone strip has Return, Mute and Leave (task 01a2ba9f stage 2)
  but NO device control and no camera; those live in the call.

  The panel is a FUNCTION-COMPONENT child rendered inside this
  LiveComponent's template (`devices/1` below), and its markup carries no
  `phx-target`. That is deliberate and safe: the `MeetingDevicePanel` hook
  pushes no server events at all, and device ids and labels never reach the
  server. Do not "fix" it into a `phx-target={@myself}` or a LiveComponent
  of its own: there is no event for it to target, and a hook's `pushEvent`
  ignores `phx-target` anyway (see `CallShell`'s moduledoc).

  The device-switched strap renders under the bar
  (`meeting-bar-device-notice`), because a person on another page is the one
  most likely to miss a fallback; it gives way to a call surface's own strap
  on the same page (`data-devices-notice="when-alone"`).

  Never in the iOS app: the carets and the panel are left out while the
  native call owns media (`@native`), and the MeetingBar hook hides them when
  the page learns it first (`nativeCallOwnsMedia`).
  """

  use PlatformWeb, :live_component

  alias Platform.Meetings
  alias Platform.Meetings.State, as: MeetingState
  alias PlatformWeb.Components.Meetings.DevicePanel

  # The panel root's DOM id; the bar names it in `data-bar-devices`.
  @devices_id "meeting-bar-devices"

  @impl true
  def mount(socket) do
    {:ok,
     socket
     # Task 01a2ba9f stage 3: nil until the page or the call REPORTS the
     # microphone. A fresh strip never claims "Microphone on" unconfirmed.
     |> assign(:mic_on, nil)
     |> assign(:camera_on, false)
     # Task 01a2ba9f stage 3: what this page can see of the call, from the
     # `meeting_bar_conn` island (`connected | unknown | lost`) and the
     # shell's View call check (`unavailable`). See `conn_copy/2`.
     |> assign(:conn, "connected")
     |> assign(:reconnect, true)
     # Task 01a13c62 stage 3: the native call's capabilities while the
     # Burrow iOS app owns the media (else nil), and whether a page mute is
     # waiting for the native call to confirm it. Both arrive with the
     # `:meeting_media_state` `send_update/2` from ShellLive.
     |> assign(:native, nil)
     |> assign(:mic_pending, false)
     |> assign(:confirm_end, false)}
  end

  @impl true
  def update(assigns, socket) do
    # Stage 3 (task 019ee06b): `mic_on`/`camera_on` are pushed in via
    # `send_update/2` from ShellLive's `:meeting_media_state` handler. They
    # are NOT part of the regular shell-meeting assigns the parent passes on
    # every render, so we use `Map.has_key?/2` (not `assigns[:mic_on] || ...`)
    # to apply them only when the parent explicitly sends them — otherwise
    # a normal parent re-render would silently clobber them with `nil`, and
    # a `false` from the server would be lost to the `||` short-circuit.
    #
    # Stage 4 (task 019ee06b): the SAME `Map.has_key?/2` pattern applies to
    # EVERY assign on a partial `send_update/2` — when ShellLive's
    # `:meeting_media_state` handler calls `send_update(__MODULE__, id:, mic_on:,
    # camera_on:)`, the other shell-meeting keys (`:meeting_active`,
    # `:meeting_space_id`, etc.) are absent. The prior `assigns[:meeting_active]
    # || false` shape silently flipped the bar to hidden on every toggle.
    # Treat ANY shell-meeting key the same way: assign only if present.
    socket =
      Enum.reduce(
        [
          {:meeting_active, :meeting_active},
          {:meeting_space_id, :space_id},
          {:meeting_space_name, :space_name},
          {:meeting_space_slug, :space_slug},
          {:meeting_slug, :meeting_slug},
          {:meeting_call_kind, :call_kind},
          {:meeting_started_at, :started_at},
          {:in_call_room, :in_call_room},
          {:meeting_roster, :roster},
          {:meeting_here_count, :here_count},
          {:meeting_can_end, :can_end},
          {:current_user_id, :user_id},
          {:id, :id},
          {:mic_on, :mic_on},
          {:camera_on, :camera_on},
          {:native, :native},
          {:mic_pending, :mic_pending},
          {:conn, :conn},
          {:tab_in_call, :tab_in_call},
          {:reconnect, :reconnect},
          {:meeting_ended, :ended}
        ],
        socket,
        fn {from_key, to_key}, acc ->
          if Map.has_key?(assigns, from_key) do
            assign(acc, to_key, assigns[from_key])
          else
            acc
          end
        end
      )

    {:ok, socket}
  end

  @impl true
  # Task 01a2ba9f stage 2 (direction canvas 01a2baa1, node `body`): a quiet
  # base-100 strip that says, in words, which call you are in and what your
  # microphone is doing, with Return, Mute and Leave at EVERY width.
  #
  #   phone (below `sm`), three rows:
  #     ● In call · <call name>
  #       Microphone on
  #     [Return to call] [Mute] [Leave]
  #   desktop, one row:
  #     ● In call · <call name> · Microphone on   [Return to call] [Mute] [Leave]
  #
  # The dot (info) supports the words, never replaces them. The microphone
  # line and the Mute label change only when the server confirms
  # (`:meeting_media_state`); a native toggle still waiting on the call
  # (`@mic_pending`) reads "Microphone status unavailable" and its button is
  # pending, never done.
  #
  # One element for both widths, deliberately: the MeetingBar hook ticks the
  # FIRST `[data-timer]` under its root and binds every `[data-bar-*]`.
  #
  # `data-state` / `data-lost` are the reconnect contract (task 01a1e82a
  # stage 2): JS sets them and `JS.ignore_attributes/1` keeps a server patch
  # from resetting them. Stage 3 of task 01a2ba9f restyles those states.
  def render(assigns) do
    assigns =
      assigns
      |> assign_new(:in_call_room, fn -> false end)
      |> assign_new(:roster, fn -> [] end)
      |> assign_new(:here_count, fn -> 0 end)
      |> assign_new(:can_end, fn -> false end)
      |> assign_new(:confirm_end, fn -> false end)
      |> assign_new(:conn, fn -> "connected" end)
      |> assign_new(:reconnect, fn -> true end)
      |> assign_new(:ended, fn -> nil end)
      |> assign(
        :return_path,
        return_to_call_path(%{
          kind: assigns[:call_kind],
          meeting_slug: assigns[:meeting_slug],
          space_slug: assigns[:space_slug],
          space_id: assigns[:space_id]
        })
      )
      |> assign(:name, assigns[:space_name] || "Call")
      |> assign(:ended_name, (assigns[:ended] || %{})[:name] || "Call")
      |> assign(:mic_state, mic_state(assigns))
      |> assign(
        :mute?,
        assigns[:conn] in [nil, "connected"] and
          (is_nil(assigns[:native]) or assigns[:native][:mic] == true)
      )
      |> assign(:connected?, assigns[:conn] in [nil, "connected"])
      |> assign(:end_for_everyone?, end_for_everyone?(assigns))
      |> assign(:devices_id, @devices_id)
      |> assign(:devices?, is_nil(assigns[:native]))

    ~H"""
    <div id="meeting-bar-mount" class="contents">
      <div
        :if={@meeting_active && !@in_call_room}
        id="meeting-top-bar"
        phx-hook="MeetingBar"
        phx-mounted={JS.ignore_attributes(["data-state", "data-lost"])}
        data-state="connected"
        data-conn={@conn}
        data-started-at={@started_at && DateTime.to_iso8601(@started_at)}
        data-bar-devices={@devices? && @devices_id}
        data-tab-call={to_string(assigns[:tab_in_call] == true)}
        role="region"
        aria-label="In call"
        class={[
          "group relative flex shrink-0 flex-col gap-2 px-3.5 py-2.5 text-sm",
          "sm:flex-row sm:flex-wrap sm:items-center sm:gap-x-3 sm:gap-y-2 sm:py-1.5 sm:pl-5 sm:pr-4",
          "border-b border-edge bg-base-100 text-base-content",
          "data-[state=reconnecting]:bg-warning data-[state=reconnecting]:text-warning-content",
          "data-[conn=lost]:bg-warning data-[conn=lost]:text-warning-content"
        ]}
      >
        <div
          data-role="meeting-status"
          class="flex min-w-0 flex-col gap-0.5 sm:grow sm:flex-row sm:items-center sm:gap-2 xl:basis-0"
        >
          <p class="flex min-w-0 items-start gap-2 sm:items-center">
            <%!-- The info dot pulses only for a live call; in the other
                 states it is still, and lost (on warning) has none. --%>
            <span
              :if={@conn != "lost"}
              aria-hidden="true"
              class={[
                "mt-1.5 size-2.5 shrink-0 rounded-full bg-info sm:mt-0",
                @connected? && "motion-safe:animate-pulse group-data-[lost=true]:hidden"
              ]}
            />
            <%!-- Two lines, then the ellipsis. The full name stays in
                 `title`, in Return's accessible name and on the call view.
                 No display utility here: it would undo the clamp's
                 -webkit-box.

                 From sm the status takes its CONTENT width (`sm:grow`, basis
                 auto), not `flex-1`'s zero basis: a status that does not fit
                 beside the actions sends the actions to their own row
                 (`flex-wrap`) instead of being squeezed to "In call ·…" (at
                 768 with a 70-character name; task 01a2ba9f stage 4 review).
                 From xl the zero basis is back, so a desktop strip stays one
                 row and a long name takes its two lines there. --%>
            <span
              data-role="meeting-title"
              title={@name}
              class="min-w-0 line-clamp-2 [overflow-wrap:anywhere]"
            >
              <%!-- A connected strip the reconnect contract marks lost
                   (`data-lost`, meeting_presence.js after 30 s) says
                   Disconnected here too, never "In call" over a second line
                   that says Disconnected (Moore, task 01a2ba9f stage 4). --%>
              <span
                data-role="meeting-conn-title"
                class={@connected? && "group-data-[lost=true]:hidden"}
              >
                {conn_title(@conn)}
              </span>
              <span
                :if={@connected?}
                data-role="meeting-lost-title"
                class="hidden group-data-[lost=true]:inline"
              >
                {conn_title("lost")}
              </span>
              <span aria-hidden="true">{" · "}</span>
              <span data-role="meeting-name">
                {@name}
              </span>
            </span>
          </p>
          <p
            :if={@conn != "unavailable"}
            class="flex min-w-0 flex-wrap items-center gap-x-2 pl-[18px] sm:shrink-0 sm:pl-0"
          >
            <span aria-hidden="true" class="hidden sm:inline">·</span>
            <%!-- Lost (the island's report): whether reconnecting is possible
                 now, in words. --%>
            <span
              :if={@conn == "lost"}
              data-role="meeting-reconnect-state"
              class="font-medium"
            >
              {if @reconnect,
                do: "Reconnection available",
                else: "Reconnection unavailable while offline"}
            </span>
            <%!-- A phone stacks the two facts; the dot only joins them inline. --%>
            <span :if={@conn == "lost"} aria-hidden="true" class="hidden sm:inline">·</span>
            <span
              data-role="meeting-mic-state"
              data-mic={@mic_state}
              role="status"
              aria-live="polite"
              class="font-medium group-data-[lost=true]:hidden"
            >
              {mic_copy(@mic_state)}
            </span>
            <%!-- Ticked by the MeetingBar hook from `data-started-at`. While
                 reconnecting (meeting_presence.js) the clock gives way to
                 "Reconnecting… 0:07", and after 30s to "Disconnected". --%>
            <span
              :if={@connected?}
              data-timer
              class="hidden shrink-0 tabular-nums sm:inline group-data-[state=reconnecting]:hidden"
            >
              0:00
            </span>
            <span
              :if={@connected?}
              data-role="meeting-conn-status"
              class="hidden shrink-0 tabular-nums group-data-[state=reconnecting]:inline"
            >
              <span class="group-data-[lost=true]:hidden">
                Reconnecting… <span data-conn-timer>0:00</span>
              </span>
              <span class="hidden font-semibold group-data-[lost=true]:inline">
                Disconnected <span aria-hidden="true">·</span> Reconnection available
              </span>
            </span>
          </p>
        </div>

        <span :if={@roster != []} data-role="meeting-faces" class="hidden shrink-0 pl-1.5 lg:flex">
          <span
            :for={face <- @roster}
            aria-hidden="true"
            title={face.name}
            class="-ml-1.5 grid size-[22px] place-items-center rounded-full border-2 border-base-100 bg-base-300 text-[9px] font-bold text-base-content"
          >
            {face.initials}
          </span>
        </span>
        <span
          :if={@here_count > 0}
          data-role="meeting-here"
          class="hidden shrink-0 lg:inline"
        >
          {@here_count} here
        </span>

        <%!-- Actions. They wrap to another row before they crowd, and a
             label never truncates (`whitespace-nowrap`). --%>
        <div data-role="meeting-actions" class="flex flex-wrap items-center gap-2">
          <%!-- Unknown (no Room once a normal connect would have finished):
               View call asks the server whether the call is still held, and
               goes to it (which restores it) or says "Call unavailable". --%>
          <button
            :if={@conn == "unknown"}
            type="button"
            data-role="meeting-view-call"
            phx-click="view_call"
            phx-target={@myself}
            aria-label={"View call: " <> @name}
            class={[action_class(), "bg-primary text-primary-content"]}
          >
            View call
          </button>

          <%!-- Lost (the island's report): Reconnect is the reconnect
               contract's `data-bar-rejoin` (meeting_presence.js), offered
               only while reconnecting is possible. A raised neutral well, as
               the contract's Rejoin was: a primary fill would barely part
               from the warning surface. --%>
          <button
            :if={@conn == "lost" && @reconnect}
            type="button"
            data-bar-rejoin
            data-role="meeting-reconnect"
            class={[action_class(), neutral_class()]}
          >
            Reconnect
          </button>

          <%!-- Call unavailable: never a dead end. Close clears the stale
               call record and takes the strip away. --%>
          <button
            :if={@conn == "unavailable"}
            type="button"
            data-role="meeting-close"
            phx-click="dismiss_unavailable"
            phx-target={@myself}
            class={[action_class(), neutral_class()]}
          >
            Close
          </button>

          <.link
            :if={@connected?}
            navigate={@return_path}
            data-role="meeting-return"
            aria-label={"Return to call: " <> @name}
            class={[
              action_class(),
              "bg-primary text-primary-content group-data-[lost=true]:hidden"
            ]}
          >
            Return to call
          </.link>

          <%!-- Mute. No `phx-click`: the MeetingBar hook binds `[data-bar-mic]`
               and pushes `meeting_toggle_mic` to the active LiveView (task
               019ee06b stage 4). The label is the server-confirmed state; a
               native toggle in flight is disabled and says so. A native build
               whose page cannot drive the mic gets no Mute. --%>
          <span
            :if={@mute?}
            data-role="meeting-mute"
            class="inline-flex shrink-0 items-stretch group-data-[lost=true]:hidden"
          >
            <button
              type="button"
              data-bar-mic
              phx-mounted={@devices? && JS.ignore_attributes(["title"])}
              data-devices-toggle={@devices? && @devices_id}
              data-on={@devices? && to_string(@mic_on)}
              aria-label={@devices? && mute_label(@mic_on, @mic_pending)}
              disabled={@mic_pending or is_nil(@mic_on)}
              aria-busy={if @mic_pending, do: "true"}
              class={[
                action_class(),
                neutral_class(),
                "min-w-24",
                @devices? && "sm:rounded-r-none"
              ]}
              title={if @mic_on == false, do: "Unmute mic", else: "Mute mic"}
            >
              {mute_label(@mic_on, @mic_pending)}
            </button>
            <.caret
              :if={@devices?}
              data-bar-mic-devices
              devices_id={@devices_id}
              kind="audioinput"
              label="Choose microphone"
              on={@mic_on}
            />
          </span>

          <%!-- Camera, desktop only. Same hook pathway as the mic. --%>
          <span
            :if={@connected? and (is_nil(@native) or @native.camera)}
            class="hidden shrink-0 items-stretch sm:inline-flex group-data-[lost=true]:hidden"
          >
            <button
              type="button"
              data-bar-camera
              aria-pressed={if @camera_on, do: "true", else: "false"}
              class={[action_class(), neutral_class(), @devices? && "rounded-r-none"]}
              title={if @camera_on, do: "Turn off camera", else: "Turn on camera"}
            >
              {if @camera_on, do: "Cam on", else: "Cam off"}
            </button>
            <.caret
              :if={@devices?}
              data-bar-camera-devices
              devices_id={@devices_id}
              kind="videoinput"
              label="Choose camera"
              on={@camera_on}
            />
          </span>

          <%!-- Lost after 30s of reconnecting (meeting_presence.js sets
               `data-lost`): Reconnect at both widths. --%>
          <span :if={@connected?} class="hidden group-data-[lost=true]:contents">
            <button
              type="button"
              data-bar-rejoin
              class={[action_class(), neutral_class()]}
            >
              Reconnect
            </button>
          </span>

          <%!-- Leave: direct, one tap, every width; in every state that can
               act (not once the call is unavailable). --%>
          <button
            :if={@conn != "unavailable"}
            type="button"
            phx-click="leave_meeting"
            phx-target={@myself}
            data-bar-leave
            class={[action_class(), "bg-error text-error-content"]}
            title="Leave call"
          >
            Leave
          </button>

          <%!-- Only a calendar meeting's host may end it for everyone, and
               only through the confirmation below. Chat and DM calls have no
               host: they never get it. --%>
          <button
            :if={@connected? && @end_for_everyone? && !@confirm_end}
            type="button"
            data-bar-end-ask
            phx-click="ask_end"
            phx-target={@myself}
            aria-expanded="false"
            aria-controls="meeting-bar-end-confirm"
            class={[action_class(), neutral_class()]}
          >
            <%!-- The palette rule (R3): the hue on the glyph, never the label. --%>
            <span class="hero-phone-x-mark size-4 shrink-0 text-error" aria-hidden="true" />
            End call for everyone
          </button>
        </div>

        <div
          :if={@connected? && @end_for_everyone? && @confirm_end}
          id="meeting-bar-end-confirm"
          role="group"
          aria-labelledby="meeting-bar-end-confirm-title"
          class="flex flex-wrap items-center gap-2 rounded-box border border-edge bg-base-200 p-2.5 text-base-content sm:basis-full"
        >
          <p id="meeting-bar-end-confirm-title" class="min-w-0 flex-1 basis-56">
            End the call for everyone in {@name}? Everyone is disconnected.
          </p>
          <button
            type="button"
            data-bar-end-cancel
            phx-click="cancel_end"
            phx-target={@myself}
            phx-mounted={JS.focus()}
            class={[action_class(), neutral_class()]}
          >
            Keep the call
          </button>
          <button
            type="button"
            data-bar-end
            phx-click={JS.push("meeting_presence_end")}
            class={[action_class(), "bg-error text-error-content"]}
          >
            End call for everyone
          </button>
        </div>
      </div>
      <%!-- Task 01a2ba9f stage 3: the call ended (a meeting's host ended it,
           or the last person left). "Call ended" for a moment, then the
           shell takes it away (`ShellLive`'s `:meeting_bar_ended_clear`).
           No hook and no actions: there is nothing left to return to. --%>
      <div
        :if={@ended && !(@meeting_active && !@in_call_room)}
        id="meeting-ended-strip"
        data-role="meeting-ended"
        role="status"
        aria-live="polite"
        class="flex shrink-0 items-center gap-2 border-b border-edge bg-base-100 px-3.5 py-2.5 text-sm text-base-content sm:py-1.5 sm:pl-5 sm:pr-4"
      >
        <span aria-hidden="true" class="size-2.5 shrink-0 rounded-full bg-info" />
        <span class="min-w-0 truncate">
          <span class="font-medium">Call ended</span><span aria-hidden="true">{" · "}</span>{@ended_name}
        </span>
      </div>
      <.devices :if={@meeting_active && !@in_call_room && @devices?} id={@devices_id} />
    </div>
    """
  end

  # "on" | "off" | "unknown". Unknown whenever the page cannot vouch for the
  # microphone: a native toggle the call has not confirmed yet, or a native
  # build whose page cannot read or drive the mic. Never imply privacy.
  defp mic_state(assigns) do
    native = assigns[:native]

    cond do
      assigns[:conn] not in [nil, "connected"] -> "unknown"
      assigns[:mic_pending] == true -> "unknown"
      is_map(native) and native[:mic] != true -> "unknown"
      assigns[:mic_on] == false -> "off"
      assigns[:mic_on] == true -> "on"
      # Not reported yet (a fresh strip): never "on" unconfirmed.
      true -> "unknown"
    end
  end

  # The status word ahead of the call name (direction canvas 01a2baa1).
  defp conn_title("unknown"), do: "Call status unavailable"
  defp conn_title("lost"), do: "Disconnected"
  defp conn_title("unavailable"), do: "Call unavailable"
  defp conn_title(_connected), do: "In call"

  @doc false
  def mic_copy("on"), do: "Microphone on"
  def mic_copy("off"), do: "Microphone off"
  def mic_copy(_), do: "Microphone status unavailable"

  # Mute keeps its place and becomes Unmute; in flight it says so.
  defp mute_label(true, true), do: "Muting…"
  defp mute_label(false, true), do: "Unmuting…"
  defp mute_label(false, _pending), do: "Unmute"
  # On, or not reported yet (the button is disabled until it is).
  defp mute_label(_on, _pending), do: "Mute"

  defp end_for_everyone?(assigns),
    do: assigns[:call_kind] == :meeting and assigns[:can_end] == true

  attr(:id, :string, required: true)

  # The panel root: a function component, NOT a LiveComponent, with no
  # `phx-target` (see the moduledoc). A SIBLING of the bar, in the mount's
  # `contents`, so the notice slot is the next item of the shell's column,
  # directly under the bar, and the fixed popover is not inside the bar's
  # `relative` band. `phx-update="ignore"`: the hook owns everything in it.
  defp devices(assigns) do
    ~H"""
    <div
      id={@id}
      phx-hook="MeetingDevicePanel"
      phx-update="ignore"
      phx-mounted={JS.ignore_attributes(["hidden"])}
      data-role="meeting-devices"
      data-devices-surface="meeting"
      data-devices-notice="when-alone"
      class="contents"
    >
      <div
        id={"#{@id}-notice"}
        data-role="meeting-bar-device-notice"
        role="status"
        aria-live="polite"
        class="w-full shrink-0 empty:sr-only"
      >
      </div>
      <DevicePanel.device_panel id={"#{@id}-popover"} container={:popover} />
      <DevicePanel.device_panel id={"#{@id}-sheet"} container={:sheet} />
    </div>
    """
  end

  attr(:devices_id, :string, required: true)
  attr(:kind, :string, required: true)
  attr(:label, :string, required: true)
  attr(:on, :boolean, required: true)
  attr(:rest, :global, include: ~w(data-bar-mic-devices data-bar-camera-devices))

  # The caret half of a split Mute / Cam control, desktop only (the phone
  # strip carries no device control): the control's own neutral well, so the
  # pair reads as one control, with a full-height hit area from an `after:`
  # box. `aria-expanded` and `hidden` belong to the hooks, so a LiveView patch
  # (every mute) keeps them.
  defp caret(assigns) do
    ~H"""
    <button
      type="button"
      data-devices-for={@devices_id}
      data-devices-container="popover"
      data-devices-section={@kind}
      data-devices-placement="below"
      phx-mounted={JS.ignore_attributes(["aria-expanded", "hidden"])}
      aria-haspopup="dialog"
      aria-expanded="false"
      aria-controls={"#{@devices_id}-popover"}
      aria-label={@label}
      title={@label}
      class={[
        action_box(),
        neutral_class(),
        "relative hidden rounded-l-none border-l-0 px-1.5 sm:inline-flex",
        "after:absolute after:inset-x-0 after:-inset-y-2 after:content-['']"
      ]}
      {@rest}
    >
      <span class="hero-chevron-down size-3.5" aria-hidden="true"></span>
    </button>
    """
  end

  # Every bar action: field radius, medium Public Sans, never truncated, and
  # at least 44px tall to tap. Only a fine pointer at `sm` and up gets the
  # compact 36px row.
  defp action_class, do: "inline-flex " <> action_box()

  # The same, with no display utility, for a control that sets its own.
  defp action_box,
    do:
      "shrink-0 items-center justify-center gap-1.5 whitespace-nowrap rounded-field px-3 min-h-11 sm:pointer-fine:min-h-9 text-sm font-medium transition-opacity lg:hover:opacity-90 disabled:cursor-progress disabled:opacity-70"

  # Mute, camera, Rejoin and the host's End call for everyone: a raised
  # neutral well, so Return (primary) and Leave (error) stay the two hues.
  defp neutral_class, do: "border border-edge bg-base-200 text-base-content"

  @doc """
  The ONE Return-to-call target (task 01a2ba9f stage 1). Every caller goes
  through it: this bar's two links, the shell's `#meeting-presence`
  `data-return-path` ("Back to call"), and, through `rejoin_path/1`, the
  "left" toast's Rejoin (`PlatformWeb.MeetingPresenceEvents.left_payload/1`).

    * `:meeting` — the meeting room, `/meetings/<meeting_slug>`.
    * `:chat_call` / `:dm_call` — the call's own chat with `?call=open`,
      which ChatLive's `handle_params` turns into the server-held
      `:call_view_open` and then strips from the URL. Never `/meetings`: a
      chat call has no meeting row, and its space slug is not a meeting slug.

  Tapping it only navigates; it never joins or opens a second Room.
  """
  @spec return_to_call_path(map()) :: String.t()
  def return_to_call_path(%{kind: :meeting, meeting_slug: slug}) when is_binary(slug),
    do: "/meetings/#{slug}"

  def return_to_call_path(%{kind: kind} = call) when kind in [:chat_call, :dm_call] do
    case chat_path(call) do
      nil -> "/meetings"
      path -> path <> "?call=open"
    end
  end

  def return_to_call_path(_call), do: "/meetings"

  @doc """
  Where the "left" toast's Rejoin goes: the call room's path, with no query.
  `meeting_presence.js` compares it with `location.pathname` to decide whether
  to push `join_meeting` now or after navigating, so a `?call=open` here would
  never match. ChatLive answers `join_meeting` with its explicit join.
  """
  @spec rejoin_path(map()) :: String.t()
  def rejoin_path(call), do: call |> return_to_call_path() |> URI.parse() |> Map.fetch!(:path)

  defp chat_path(call) do
    case call[:space_slug] || call[:space_id] do
      seg when is_binary(seg) and seg != "" -> "/chat/#{seg}"
      _ -> nil
    end
  end

  @impl true
  def handle_event("meeting_bar_state", %{"mic" => mic, "camera" => camera} = _params, socket) do
    # Sync state pushed from JS hook reading LiveKit room (initial _syncState
    # + livekit:room-connected events). This is a passive mirror, not a
    # user-initiated toggle — kept so a fresh bar mount learns the truth
    # from the live LiveKit room rather than the assign default.
    {:noreply,
     socket
     |> assign(:mic_on, mic)
     |> assign(:camera_on, camera)}
  end

  # Stage 4 (task 019ee06b): `toggle_meeting_mic` / `toggle_meeting_camera`
  # phx-click bindings are gone — `data-bar-mic` / `data-bar-camera` are now
  # driven by the MeetingBar JS hook, which pushes `meeting_toggle_mic` /
  # `meeting_toggle_camera` at the active LiveView (ChatLive on /chat,
  # ShellLive fallback elsewhere). The component-local toggles that used to
  # live here were the source of the bar/in-chat drift this stage fixes.
  # Likewise, `mic_toggled`/`camera_toggled` arrived from the JS hook's
  # post-LiveKit `pushEventTo`, which is also gone.

  # The host's End call for everyone asks first (task 01a2ba9f stage 2). The
  # confirmation's own button pushes the host-checked `meeting_presence_end`
  # to the parent LiveView; these two only open and close it.
  def handle_event("ask_end", _params, socket), do: {:noreply, assign(socket, :confirm_end, true)}

  # Task 01a2ba9f stage 3: what the page can see of the call, from the
  # `meeting_bar_conn` island (assets/js/lib/meeting_bar_conn.js). Only a
  # connected Room takes the strip out of "Call unavailable"; the island
  # re-reporting what it already saw never puts View call back.
  def handle_event("meeting_bar_conn", %{"state" => state} = params, socket)
      when state in ["connected", "unknown", "lost"] do
    socket =
      if socket.assigns[:conn] == "unavailable" and state != "connected",
        do: socket,
        else: assign(socket, :conn, state)

    {:noreply, assign(socket, :reconnect, params["reconnect"] != false)}
  end

  def handle_event("meeting_bar_conn", _params, socket), do: {:noreply, socket}

  # View call: the shell checks the call is still held and goes to it, or
  # answers with `conn: "unavailable"`. Close clears the stale call.
  def handle_event("view_call", _params, socket) do
    send(self(), :meeting_bar_view_call)
    {:noreply, socket}
  end

  def handle_event("dismiss_unavailable", _params, socket) do
    send(self(), :meeting_bar_dismiss)
    {:noreply, socket}
  end

  def handle_event("cancel_end", _params, socket),
    do: {:noreply, assign(socket, :confirm_end, false)}

  # See "Leave is durable in the event itself" in the moduledoc. The host's
  # message goes first, so it still finds the call and says "You left";
  # the `:meeting_left` the broadcast loops back to this process comes after
  # its reset and is not announced again.
  def handle_event("leave_meeting", _params, socket) do
    send(self(), :meeting_bar_leave)
    space_id = socket.assigns[:space_id]
    user_id = socket.assigns[:user_id]

    if is_binary(space_id) and is_binary(user_id) do
      Meetings.leave_for_user(space_id, user_id)
      MeetingState.broadcast_left(user_id)
    end

    {:noreply, push_event(socket, "meeting_bar_left", %{})}
  end
end
