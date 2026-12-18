defmodule PlatformWeb.SettingsLive.MeetingRing do
  @moduledoc """
  Settings → Notifications: "Ring my phone for meetings I'm invited to"
  (task 01a2805f stage 3). `PlatformWeb.SettingsLive` mounts it, routes
  `set_meeting_ring` here and draws `row/1` inside its Notifications sheet,
  so the page's surface budget holds (scripts/surface-budgets.txt).

  The state is `Platform.Accounts.meeting_ring?/1` (default on), the setting
  `Platform.Meetings.Ringing` reads for every meeting that is not a DM call.
  `set/2` writes it through `Platform.Accounts.put_meeting_ring/2` and shows
  what is STORED: on success the new value and its helper render in the same
  round trip (no spinner, no toast, no confirm); on failure the switch stays
  on the stored value and the status region, present and empty from mount,
  receives the line that matches it. Events run in order, so the last write
  wins and its result is what shows. The value is known at mount, so there is
  no loading state, and there is no live sync from other sessions.

  The switch's accessible name is the label alone: the helper and the
  constant DM line sit outside the button and are named by
  `aria-describedby`. Those lines, the failure line and the iOS
  notifications-off line are base-content at the label's size, never grey
  or smaller, because they carry the rule; only the failure icon is
  error-coloured (a non-text mark).
  """
  use Phoenix.Component

  alias Platform.Accounts
  alias PlatformWeb.Components.NotificationState

  @label "Ring my phone for meetings I'm invited to"
  @on_helper "Rings when a meeting you're invited to starts, or when you're added to one that's live."
  @off_helper "You'll get a notification with a Join link instead."
  @dm_line "Calls from a direct message ring as usual, whatever this is set to."
  @noperm "Notifications are off for Burrow, so you won't get meeting alerts on this device."

  @doc false
  # The mount-time assigns.
  def mount(socket) do
    socket
    |> assign(:meeting_ring?, Accounts.meeting_ring?(socket.assigns[:current_user_record]))
    |> assign(:meeting_ring_error, nil)
  end

  @doc false
  # `set_meeting_ring`: write, then show the STORED value.
  def set(socket, params) do
    enabled? = params["enabled"] in ["true", true]

    with %Accounts.User{id: user_id} <- socket.assigns[:current_user_record],
         {:ok, user} <- Accounts.put_meeting_ring(user_id, enabled?) do
      socket
      |> assign(:current_user_record, user)
      |> assign(:meeting_ring?, Accounts.meeting_ring?(user))
      |> assign(:meeting_ring_error, nil)
    else
      _ -> assign(socket, :meeting_ring_error, fail_line(socket.assigns[:meeting_ring?]))
    end
  end

  @doc "The R-fail line for the value the switch returns to."
  @spec fail_line(boolean()) :: String.t()
  def fail_line(false), do: "Couldn't save. Meetings still won't ring your phone."
  def fail_line(_on), do: "Couldn't save. Meetings will still ring your phone."

  attr :on?, :boolean, required: true
  attr :error, :string, default: nil
  attr :push_state, :atom, required: true
  attr :row_class, :string, required: true, doc: "the sheet's row class"
  attr :track_class, :any, required: true, doc: "the page's switch track"
  attr :knob_class, :any, required: true, doc: "the page's switch knob"

  @doc "The row: switch button, helper, DM line, status region, iOS line."
  def row(assigns) do
    assigns =
      assigns
      |> assign(:label, @label)
      |> assign(:helper, if(assigns.on?, do: @on_helper, else: @off_helper))
      |> assign(:dm_line, @dm_line)
      |> assign(:noperm, @noperm)

    ~H"""
    <div data-role="settings-meeting-ring" data-state={if(@on?, do: "on", else: "off")} class="pt-2">
      <button
        type="button"
        role="switch"
        aria-checked={to_string(@on?)}
        aria-describedby="settings-meeting-ring-helper settings-meeting-ring-dm"
        phx-click="set_meeting_ring"
        phx-value-enabled={to_string(!@on?)}
        data-role="settings-meeting-ring-switch"
        class={[@row_class, "items-start"]}
      >
        <span data-role="settings-meeting-ring-label" class="min-w-0 font-medium">{@label}</span>
        <span class={[@track_class, "self-start"]} aria-hidden="true">
          <span class={@knob_class}></span>
        </span>
      </button>
      <div class="px-[18px] pb-3 text-[15px] text-base-content">
        <p id="settings-meeting-ring-helper" data-role="settings-meeting-ring-helper">{@helper}</p>
        <p id="settings-meeting-ring-dm" data-role="settings-meeting-ring-dm" class="mt-1">
          {@dm_line}
        </p>
        <p
          role="status"
          id="settings-meeting-ring-status"
          data-role="settings-meeting-ring-error"
          class={["flex items-start gap-2", @error && "mt-2"]}
        >
          <span
            :if={@error}
            class="hero-exclamation-circle mt-0.5 size-5 shrink-0 text-error"
            aria-hidden="true"
          >
          </span>
          <span :if={@error}>{@error}</span>
        </p>
        <div
          :if={@push_state == :ios_off and not @on?}
          data-role="settings-meeting-ring-noperm"
          class="mt-3"
        >
          <p>{@noperm}</p>
          <NotificationState.open_settings_button
            id="settings-meeting-ring-open-settings"
            label="Open Settings"
            class="mt-1 min-h-11 font-semibold text-base-content underline underline-offset-2 focus-visible-ring"
          />
        </div>
      </div>
    </div>
    """
  end
end
