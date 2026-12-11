defmodule PlatformWeb.Components.Voice do
  @moduledoc """
  Function components for the Voice tab, `PlatformWeb.VoiceLive` (task
  01a1557a-eab7 stage 2). Each one is a node of the masters' screen `home`
  (master-mobile.html :559-589, sheets :727-740):

    * `partner_pill/1` (#partner, #partner-avatar) and `context_pill/1` (#ctx);
    * `thread_line/1` (#thread-line);
    * `turn/1`: a transcript stream item, a `.day` note or an agent bubble
      (`.bubble.agent`, the greeting carries `data-partner-greeting`);
    * `turn/1` also renders your own turn (`.bubble.me`, meta
      "🎙️ transcribed · {time}" plus " · posted to {ctx}");
    * `pending_turn/1`: the live bubble while you talk (`.bubble.me.live`),
      the thinking dots and the failed reply (stage 3);
    * `voice_area/1`: #listen-line, #meter and #mic, in every
      talk state (idle, listening, toggled, thinking, blocked, unavailable,
      mic_failed). For mic_failed, #listen-text carries the hook's reason in
      `data-mic-failure`.
      It carries the `VoiceTab` hook (stage 3);
    * `partner_sheet/1` (#partner-sheet) and `context_sheet/1` (#ctx-sheet).
      `variant: :sheet` (the default) is a bottom sheet at every width;
      `variant: :popover` (stage 4, what VoiceLive renders) is the same
      bottom sheet on a phone and, at lg and up, a popover anchored under its
      pill (direction canvas 01a1705c state 9). One component, one markup:
      the variant only stamps `voice-popover` / `data-variant` / `data-anchor`
      (the lg geometry is CSS) and gives the rows `lg:hover:bg-base-200`.
      Escape, the focus trap and focus return are the `Sheet` hook's; each
      sheet names its pill in `data-return-focus` for browsers whose click
      does not focus the pill.

  Colour: semantic tokens only. Agent identity is `data-agent-slot`, which
  app.css turns into `--ag`, `--ag-text` and `--ag-tint`; the `.voice-*`
  rules that read them are held by
  `test/platform/design/voice_tab_contrast_guard_test.exs`. Text is
  text-base-content or text-subtle, plus text-error for the unreachable line.
  The mic's "Sound and video" control (task 01a1f4c5 stage 4) is the
  shared `DevicePanel` with MICROPHONE and SPEAKER only, opened by a caret
  beside #mic at `sm` with a fine pointer and by a 44px button on a phone.

  The on-device states (task 01a20dc5 stage 2) render ONLY when VoiceLive's
  `@on_device?` is true: `native_pending/1` (#voice-native-pending, filled by
  the hook), the speaking outline on #partner-avatar (`speaking`), the
  reply's "Stopped" / "Reply shown as text" note, the on-device listen line
  ("Release to send", "Tap to send", "Microphone in use by another app"),
  the permission card (#voice-permission) with "Type instead" beneath it,
  the test caption (#voice-native-caption) and the reply-voice picker
  (#voice-native-voice, the phone's on-device voices, with a note when the
  remembered voice is no longer installed). With `@on_device?` false
  every component renders exactly what it rendered before.

  The Mac app (task 01a22e19 stage 2): `desktop_notice/1` is the one notice
  line (copy from `PlatformWeb.Voice.DesktopNotice`), and `voice_area/1`'s
  `desktop_mic` hides #mic (`:hidden`) or marks it `aria-disabled`
  (`:disabled`), drops the listen line, offers "Type instead", and never
  renders the LiveKit device control. With `desktop?` false nothing changes.

  No `hover:` classes: these are phone surfaces. The one exception is
  `lg:hover:bg-base-200` on the popover variant's rows, which only exist as
  popovers at lg. The pills' focus-visible ring is a primary outline.
  """
  use Phoenix.Component

  import PlatformWeb.CoreComponents, only: [icon: 1, input: 1]
  import PlatformWeb.Components.Sheet, only: [sheet: 1]

  alias Phoenix.LiveView.JS
  alias PlatformWeb.Components.Meetings.DevicePanel
  alias PlatformWeb.Voice.DesktopNotice

  @idle_line "hold to talk · tap to toggle"

  @doc "The listen line's idle copy."
  def idle_line, do: @idle_line

  # ── avatar ────────────────────────────────────────────────────────────

  attr :name, :string, required: true
  attr :slot, :string, required: true
  attr :id, :string, default: nil
  attr :class, :string, default: "size-7 text-xs"
  attr :speaking, :boolean, default: false

  def avatar(assigns) do
    ~H"""
    <span
      id={@id}
      class={[
        "voice-avatar inline-flex flex-none items-center justify-center rounded-full font-semibold",
        @class,
        @speaking && "outline-2 outline-offset-2 outline-primary"
      ]}
      data-agent-slot={@slot}
      data-speaking={@speaking && "true"}
      aria-hidden="true"
    >
      {initial(@name)}
    </span>
    """
  end

  # ── pills ─────────────────────────────────────────────────────────────

  attr :partner, :map, default: nil, doc: "%{agent, slot, reachable?} or nil"

  attr :speaking, :boolean,
    default: false,
    doc: "on-device only: the reply is playing (canvas state 9)"

  def partner_pill(assigns) do
    ~H"""
    <button
      type="button"
      id="partner"
      class="inline-flex h-9 items-center gap-2 rounded-full border border-edge bg-base-100 pl-1 pr-3 text-[15px] text-base-content active:bg-base-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
      aria-haspopup="dialog"
      aria-label={partner_aria(@partner)}
      phx-click="open_sheet"
      phx-value-sheet="partner"
    >
      <%= if @partner do %>
        <.avatar
          id="partner-avatar"
          name={@partner.agent.name}
          slot={@partner.slot}
          speaking={@speaking}
        />
        <b id="partner-name" class="font-semibold">{@partner.agent.name}</b>
      <% else %>
        <b id="partner-name" class="pl-2 font-medium text-subtle">No voice partner</b>
      <% end %>
      <.icon name="hero-chevron-down" class="size-3.5 text-subtle" />
    </button>
    """
  end

  attr :context, :map, default: nil, doc: "%{id, name} or nil"

  def context_pill(assigns) do
    ~H"""
    <button
      type="button"
      id="ctx"
      class="inline-flex h-9 min-w-0 max-w-[190px] items-center gap-2 rounded-full border border-edge bg-base-100 pl-2.5 pr-3 text-[15px] text-base-content active:bg-base-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
      data-ctx={if @context, do: "set", else: "none"}
      aria-haspopup="dialog"
      aria-label={context_aria(@context)}
      phx-click="open_sheet"
      phx-value-sheet="context"
    >
      <span class="text-sm text-subtle">in:</span>
      <b
        id="ctx-name"
        class={[
          "min-w-0 truncate",
          if(@context, do: "font-semibold", else: "font-medium text-subtle")
        ]}
      >
        {if @context, do: @context.name, else: "No context"}
      </b>
      <.icon name="hero-chevron-down" class="size-3.5 flex-none text-subtle" />
    </button>
    """
  end

  attr :text, :string, default: nil, doc: "a fallback line, word for word, or nil"

  attr :tone, :atom,
    default: :switched,
    values: [:switched, :reduced],
    doc: ":switched (another voice speaks) or :reduced (no voice can speak)"

  @doc """
  The Voice tab's fallback line (task 01a223a2 stage 4), under the partner
  name and above the transcript: the same words the meeting strap uses, e.g.
  "Spoken replies are using the system voice." Nothing when nil.

  Task 01a22e7c stage 3 (canvas 01a22e7e, N-style): a 4px leading bar and an
  icon in a semantic slot, `info` when another voice is speaking (switched,
  medium weight) and `warning` when none can (reduced, semibold). It wraps
  and never truncates.
  """
  def service_notice(assigns) do
    ~H"""
    <p
      :if={@text}
      data-role="voice-service-notice"
      data-tone={@tone}
      role="status"
      aria-live="polite"
      class={[
        "mx-auto mb-1 flex w-full max-w-2xl flex-none items-start gap-2 border-l-4 px-3 py-1 text-sm text-base-content",
        @tone == :switched && "border-info font-medium",
        @tone == :reduced && "border-warning font-semibold"
      ]}
    >
      <span
        :if={@tone == :switched}
        class="hero-information-circle mt-0.5 size-4 flex-none text-info"
        aria-hidden="true"
      >
      </span>
      <span
        :if={@tone == :reduced}
        class="hero-exclamation-triangle mt-0.5 size-4 flex-none text-warning"
        aria-hidden="true"
      >
      </span>
      <span class="min-w-0 flex-1">{@text}</span>
    </p>
    """
  end

  attr :desktop?, :boolean, default: false, doc: "inside the Burrow Mac app"
  attr :reason, :atom, default: nil, doc: "a `PlatformWeb.Voice.DesktopNotice` reason, or nil"
  attr :agent_name, :string, default: nil, doc: "the Voice partner's name, for the typing suffix"
  attr :percent, :integer, default: nil, doc: ":assets_missing: the download's whole percent"
  attr :live, :string, default: "polite", doc: "\"polite\" (present on open) or \"assertive\""

  @doc """
  The Mac app's notice line (task 01a22e19 stage 2), under the partner name
  and above the transcript, where `service_notice/1` sits. Down tier: the
  `error` x-in-disc, a 4px leading `error` bar and a 1px `error` edge, 600
  `base-content` text on `base-100`, and a `base-content` text button (Open
  System Settings, Retry); no orange. The download line is `secondary`, 400,
  small, tabular figures, with no mark, and only its start is announced.

  #voice-desktop-notice-text is the live region and stays in the DOM for the
  whole Mac session (VoiceTab clears and re-sets it to re-announce). Nothing
  renders outside the Mac app.
  """
  def desktop_notice(assigns) do
    assigns =
      assigns
      |> assign(:tier, assigns.reason && DesktopNotice.tier(assigns.reason))
      |> assign(:action, assigns.reason && DesktopNotice.action(assigns.reason))

    ~H"""
    <div
      :if={@desktop?}
      id="voice-desktop-notice"
      data-role="voice-desktop-notice"
      data-reason={@reason}
      data-tier={@tier}
      class={["mx-auto w-full max-w-2xl flex-none px-4 pb-1", is_nil(@reason) && "hidden"]}
    >
      <div class={[
        "flex flex-wrap items-center gap-x-2 gap-y-1 rounded-field bg-base-100 py-1.5 pr-1 pl-3",
        @tier == :down && "border border-l-4 border-error text-base font-semibold text-base-content",
        @tier == :progress && "text-sm font-normal text-secondary"
      ]}>
        <span
          :if={@tier == :down}
          class="hero-x-circle size-5 shrink-0 text-error"
          data-role="voice-desktop-notice-mark"
          aria-hidden="true"
        >
        </span>
        <span
          id="voice-desktop-notice-text"
          data-role="voice-desktop-notice-text"
          class="min-w-0 break-words"
          aria-live={@live}
          aria-atomic="true"
        >
          {if @reason, do: DesktopNotice.line(@reason, @agent_name)}
        </span>
        <span
          :if={@tier == :progress and is_integer(@percent)}
          data-role="voice-desktop-notice-percent"
          class="tabular-nums"
          aria-hidden="true"
        >
          {@percent}%
        </span>
        <button
          :if={@action}
          type="button"
          data-role="voice-desktop-notice-action"
          data-desktop-action={action_value(@action)}
          class="btn btn-ghost btn-sm min-h-11 px-2 font-semibold text-base-content underline"
        >
          {elem(@action, 1)}
        </button>
      </div>
    </div>
    """
  end

  defp action_value({:open_settings, _label}), do: "open-settings"
  defp action_value({:retry, _label}), do: "retry"

  attr :partner, :map, default: nil
  attr :context, :map, default: nil

  def thread_line(assigns) do
    ~H"""
    <div
      id="thread-line"
      class="flex-none truncate px-[18px] pb-1 text-center text-sm text-subtle"
    >
      <b id="thread-pair" class="font-semibold text-base-content">{thread_pair(@partner)}</b><span id="thread-ctx">{thread_ctx(@context)}</span>
    </div>
    """
  end

  # ── transcript ────────────────────────────────────────────────────────

  attr :id, :string, required: true
  attr :turn, :map, required: true

  def turn(%{turn: %{kind: :day}} = assigns) do
    ~H"""
    <div id={@id} class="day my-1.5 self-center text-xs text-subtle">{@turn.text}</div>
    """
  end

  def turn(%{turn: %{kind: :agent}} = assigns) do
    ~H"""
    <div
      id={@id}
      class="bubble agent voice-bubble-agent max-w-[82%] self-start rounded-2xl rounded-bl-sm px-3.5 py-2.5 text-[15px] leading-snug text-base-content break-words"
      data-agent-slot={@turn.slot}
      data-partner-greeting={@turn[:greeting?] && "true"}
    >
      <span class="from voice-bubble-from mb-0.5 block text-xs font-bold tracking-wide">
        {@turn.from}
      </span>{@turn.text}<span
        :if={@turn[:note]}
        class="voice-reply-note mt-1 block text-xs text-secondary"
        data-reply-note
      >{@turn[:note]}</span>
      <span
        :if={@turn[:meta]}
        class="meta mt-1 block text-xs text-subtle"
        data-reply-from
      >
        {@turn[:meta]}
      </span>
    </div>
    """
  end

  def turn(%{turn: %{kind: :me}} = assigns) do
    ~H"""
    <div
      id={@id}
      class="bubble me max-w-[82%] self-end rounded-2xl rounded-br-sm border border-edge bg-base-100 px-3.5 py-2.5 text-[15px] leading-snug text-base-content break-words"
    >
      {@turn.text}<span class="meta mt-1 block text-xs text-subtle">{@turn.meta}</span>
    </div>
    """
  end

  # ── the turn in flight ────────────────────────────────────────────────

  attr :state, :atom, required: true
  attr :partner, :map, default: nil
  attr :line, :string, default: nil, doc: ":declined only: the failure notice's line"

  @doc """
  What sits under the transcript while a turn is in flight: your live bubble
  (dashed primary edge and a caret) while listening, the partner's thinking
  dots after release, "Didn't get an answer." with "Try again", or, once the
  agent's reply failed (`:declined`), the failure notice's line.
  """
  def pending_turn(%{state: state} = assigns) when state in [:listening, :toggled] do
    ~H"""
    <div
      id="voice-live"
      class="bubble me live voice-bubble-live max-w-[82%] self-end rounded-2xl rounded-br-sm bg-base-100 px-3.5 py-2.5 text-[15px] leading-snug text-base-content"
      aria-live="polite"
      aria-label="listening"
    >
      <span class="voice-caret" aria-hidden="true"></span>
    </div>
    """
  end

  def pending_turn(%{state: :thinking, partner: %{}} = assigns) do
    ~H"""
    <div
      id="voice-thinking"
      class="bubble agent voice-bubble-agent self-start rounded-2xl rounded-bl-sm px-3.5 py-3 text-subtle"
      data-agent-slot={@partner.slot}
      role="status"
      aria-label={"#{@partner.agent.name} is thinking"}
    >
      <span class="voice-dots flex gap-1" aria-hidden="true"><i></i><i></i><i></i></span>
    </div>
    """
  end

  def pending_turn(%{state: :failed, partner: %{}} = assigns) do
    ~H"""
    <div
      id="voice-failed"
      class="bubble agent voice-bubble-agent max-w-[82%] self-start rounded-2xl rounded-bl-sm px-3.5 py-2.5 text-[15px] leading-snug text-base-content"
      data-agent-slot={@partner.slot}
      role="status"
    >
      <span class="from voice-bubble-from mb-0.5 block text-xs font-bold tracking-wide">
        {@partner.agent.name}
      </span>
      Didn't get an answer.
      <button
        type="button"
        id="voice-retry"
        class="mt-2 block rounded-full border border-edge bg-base-100 px-3 py-1 text-sm font-semibold text-base-content active:bg-base-200"
        phx-click="voice_retry"
      >
        Try again
      </button>
    </div>
    """
  end

  def pending_turn(%{state: :declined, partner: %{}, line: line} = assigns)
      when is_binary(line) and line != "" do
    ~H"""
    <div
      id="voice-declined"
      class="bubble agent voice-bubble-agent max-w-[82%] self-start rounded-2xl rounded-bl-sm px-3.5 py-2.5 text-[15px] leading-snug text-base-content"
      data-agent-slot={@partner.slot}
      role="status"
    >
      <span class="from voice-bubble-from mb-0.5 block text-xs font-bold tracking-wide">
        {@partner.agent.name}
      </span>
      {@line}
    </div>
    """
  end

  def pending_turn(assigns), do: ~H""

  @doc """
  On-device only: the container the hook fills with the words still forming,
  "Sending", "Not sent" and Retry. `phx-update="ignore"`, so what the hook
  draws survives re-renders and still shows with the socket down.
  """
  def native_pending(assigns) do
    ~H"""
    <div
      id="voice-native-pending"
      phx-update="ignore"
      class="flex flex-col gap-2 text-secondary"
      data-native-pending
    >
    </div>
    """
  end

  # ── mic area ──────────────────────────────────────────────────────────

  attr :partner, :map, default: nil
  attr :toast, :string, default: nil
  attr :state, :atom, default: :idle
  attr :mic_failure, :string, default: nil
  attr :declined_line, :string, default: nil, doc: ":declined: the failure notice's line"
  attr :typing?, :boolean, default: false
  attr :type_form, :any, default: nil
  attr :user_id, :string, default: nil
  attr :on_device?, :boolean, default: false
  attr :native_mic, :atom, default: :ready, doc: "on-device: :ready, :in_use or :preparing"
  attr :mic_permission, :atom, default: nil, doc: "on-device: :denied after a refusal"
  attr :caption, :string, default: nil, doc: "on-device test caption, test builds only"
  attr :announce, :string, default: nil, doc: "on-device live region, \"{partner} replied\""
  attr :voices, :list, default: [], doc: "on-device reply voices, best first"
  attr :voice, :string, default: nil, doc: "on-device: the reply voice in use"
  attr :voice_sheet?, :boolean, default: false, doc: "on-device: the reply-voice sheet is open"
  attr :desktop?, :boolean, default: false, doc: "inside the Burrow Mac app (task 01a22e19)"

  attr :desktop_mic, :atom,
    default: nil,
    doc: "Mac notice up: :hidden or :disabled (aria-disabled); nil otherwise"

  attr :speaking, :string,
    default: nil,
    doc: "on-device: the voice really speaking (task 01a22e7c)"

  attr :speaking_for, :string,
    default: nil,
    doc: "on-device: the chosen voice that event was about"

  attr :fallback, :string, default: nil, doc: "on-device: why the chosen voice is not speaking"

  attr :availability, :map,
    default: %{state: :ok},
    doc:
      "who can answer (task 01a23353): `state` :checking | :failed | :admin_none | " <>
        ":member_none | :unreachable | :ok, plus `other` (an :unreachable way out) and " <>
        "`admin_name`; only :ok draws the live mic"

  attr :state_live, :string, default: nil, doc: "the one polite region's text for the state"

  def voice_area(assigns) do
    assigns =
      assigns
      |> assign(:card?, assigns.on_device? and assigns.mic_permission == :denied)
      |> assign(:desktop_type?, not is_nil(assigns.desktop_mic) and not assigns.typing?)

    ~H"""
    <%= if @on_device? do %>
      <.native_voice_area {assigns} />
    <% else %>
      <.web_voice_area {assigns} />
    <% end %>
    """
  end

  # The on-device mic area (task 01a20dc5 stage 2): the same structure as
  # `web_voice_area/1`, with the on-device listen line, the permission card in
  # place of #mic after a refusal, the test caption under the mic, and a
  # polite live region for "{partner} replied" (canvas state 18).
  defp native_voice_area(assigns) do
    ~H"""
    <div
      id="voice-area"
      class="voice-area relative flex flex-none flex-col items-center gap-2.5 px-[18px] pt-1.5 pb-3"
      phx-hook="VoiceTab"
      data-state={@state}
      data-live={live?(@state) && "true"}
      data-user-id={@user_id}
      data-partner-id={@partner && @partner.agent.id}
      data-on-device="true"
      data-native-mic={@native_mic}
    >
      <div
        :if={@toast}
        id="voice-toast"
        role="status"
        class="absolute bottom-full mb-2 max-w-[calc(100%-2rem)] rounded-xl border border-edge bg-base-100 px-3 py-2 text-center text-sm text-base-content shadow-lg"
      >
        {@toast}
      </div>
      <div id="voice-native-announce" class="sr-only" aria-live="polite">{@announce}</div>
      <.state_live text={@state_live} />
      <.capability_state availability={@availability} partner={@partner} />
      <div
        :if={@availability.state == :ok and not @card? and is_nil(@desktop_mic)}
        id="listen-line"
        class={[
          "flex min-h-[18px] flex-wrap items-center justify-center gap-x-2 gap-y-1 text-center text-sm text-subtle",
          live?(@state) && "on"
        ]}
        aria-live="polite"
      >
        <span
          class={[
            "size-[7px] flex-none rounded-full",
            if(live?(@state), do: "bg-primary", else: "bg-edge")
          ]}
          aria-hidden="true"
        >
        </span>
        <span
          id="listen-text"
          class={native_listen_class(@native_mic)}
        >
          {native_listen_text(@partner, @state, @native_mic, @declined_line)}
        </span>
      </div>
      <div
        :if={@availability.state == :ok and @card?}
        id="voice-permission"
        class="flex w-full max-w-sm flex-col items-center gap-3 rounded-2xl border border-edge bg-base-100 p-4 text-center"
        role="group"
        aria-labelledby="voice-permission-text"
      >
        <p id="voice-permission-text" class="text-[15px] text-base-content">
          Burrow needs the microphone to hear you.
        </p>
        <button
          type="button"
          id="voice-open-settings"
          class="min-h-11 rounded-full bg-primary px-4 py-2 text-sm font-semibold text-primary-content"
          data-native-action="open-settings"
        >
          Open Settings
        </button>
      </div>
      <button
        :if={@availability.state == :ok and ((@card? and not @typing?) or @desktop_type?)}
        type="button"
        id="voice-type-instead"
        class="rounded-full border border-edge bg-base-100 px-2.5 py-0.5 text-sm font-semibold text-base-content active:bg-base-200"
        phx-click="voice_type_open"
      >
        Type instead
      </button>
      <.type_form :if={@typing? and @type_form} form={@type_form} />
      <div
        :if={@availability.state == :ok}
        id="meter"
        class="voice-meter flex h-[30px] items-center gap-[3px]"
        phx-update="ignore"
        aria-hidden="true"
      >
        <i :for={_ <- 1..14} data-meter-bar></i>
      </div>
      <.voice_ring
        availability={@availability}
        partner={@partner}
        mic?={not @card? and @desktop_mic != :hidden}
      >
        <button
          :if={not @card? and @desktop_mic != :hidden}
          type="button"
          id="mic"
          aria-disabled={@desktop_mic == :disabled && "true"}
          class={[
            "voice-mic flex size-24 items-center justify-center rounded-full disabled:opacity-60 aria-disabled:opacity-60",
            cond do
              live?(@state) -> "on scale-[1.06] bg-primary text-primary-content"
              @native_mic == :in_use -> "bg-base-100 text-secondary"
              @native_mic == :preparing -> "preparing bg-base-100 text-secondary"
              true -> "bg-base-100 text-base-content"
            end
          ]}
          aria-pressed={if live?(@state), do: "true", else: "false"}
          aria-label={mic_aria(@partner)}
          disabled={not talkable?(@partner) or @native_mic in [:in_use, :preparing]}
        >
          <.icon name="hero-microphone" class="size-10" />
        </button>
        <.voice_settings_trigger :if={not @card? and @desktop_mic != :hidden and @voices != []} />
      </.voice_ring>
      <p
        :if={@caption}
        id="voice-native-caption"
        class="text-xs text-secondary"
      >
        {@caption}
      </p>
      <.voice_settings_sheet
        :if={@voices != []}
        open={@voice_sheet?}
        voices={@voices}
        voice={@voice}
        speaking={@speaking}
        speaking_for={@speaking_for}
        fallback={@fallback}
      />
      <div id="voice-audio" class="hidden" phx-update="ignore"></div>
    </div>
    """
  end

  attr :form, :any, required: true

  defp type_form(assigns) do
    ~H"""
    <.form
      for={@form}
      id="voice-type-form"
      class="flex w-full max-w-md items-center gap-2"
      phx-submit="voice_type"
    >
      <.input
        field={@form[:text]}
        id="voice-type-input"
        type="text"
        placeholder="Type to the partner"
        aria-label="Type instead of talking"
        autocomplete="off"
        class="input input-sm w-full rounded-full placeholder:text-subtle"
      />
      <button
        type="submit"
        id="voice-type-send"
        class="flex-none rounded-full bg-primary px-3 py-1 text-sm font-semibold text-primary-content"
      >
        Send
      </button>
    </.form>
    """
  end

  # Today's mic area, unchanged, for every client that is not on the
  # on-device path (web, Android, incompatible iPhones, older app builds).
  defp web_voice_area(assigns) do
    ~H"""
    <div
      id="voice-area"
      class="voice-area relative flex flex-none flex-col items-center gap-2.5 px-[18px] pt-1.5 pb-3"
      phx-hook="VoiceTab"
      data-state={@state}
      data-live={live?(@state) && "true"}
      data-user-id={@user_id}
      data-partner-id={@partner && @partner.agent.id}
    >
      <div
        :if={@toast}
        id="voice-toast"
        role="status"
        class="absolute bottom-full mb-2 max-w-[calc(100%-2rem)] rounded-xl border border-edge bg-base-100 px-3 py-2 text-center text-sm text-base-content shadow-lg"
      >
        {@toast}
      </div>
      <.state_live text={@state_live} />
      <.capability_state availability={@availability} partner={@partner} />
      <div
        :if={@availability.state == :ok and is_nil(@desktop_mic)}
        id="listen-line"
        class={[
          "flex min-h-[18px] flex-wrap items-center justify-center gap-x-2 gap-y-1 text-center text-sm text-subtle",
          live?(@state) && "on"
        ]}
        aria-live="polite"
      >
        <span
          :if={@state not in [:blocked, :unavailable, :mic_failed]}
          class={[
            "size-[7px] flex-none rounded-full",
            if(live?(@state), do: "bg-primary", else: "bg-edge")
          ]}
          aria-hidden="true"
        >
        </span>
        <span
          id="listen-text"
          class={listen_class(@partner, @state)}
          data-mic-failure={@state == :mic_failed && (@mic_failure || "unknown")}
        >
          {listen_text(@partner, @state, @declined_line)}
        </span>
        <button
          :if={@state == :blocked and not @typing?}
          type="button"
          id="voice-type-instead"
          class="rounded-full border border-edge bg-base-100 px-2.5 py-0.5 text-sm font-semibold text-base-content active:bg-base-200"
          phx-click="voice_type_open"
        >
          Type instead
        </button>
      </div>
      <button
        :if={@availability.state == :ok and @desktop_type?}
        type="button"
        id="voice-type-instead"
        class="rounded-full border border-edge bg-base-100 px-2.5 py-0.5 text-sm font-semibold text-base-content active:bg-base-200"
        phx-click="voice_type_open"
      >
        Type instead
      </button>
      <.form
        :if={@typing? and @type_form}
        for={@type_form}
        id="voice-type-form"
        class="flex w-full max-w-md items-center gap-2"
        phx-submit="voice_type"
      >
        <.input
          field={@type_form[:text]}
          id="voice-type-input"
          type="text"
          placeholder="Type to the partner"
          aria-label="Type instead of talking"
          autocomplete="off"
          class="input input-sm w-full rounded-full placeholder:text-subtle"
        />
        <button
          type="submit"
          id="voice-type-send"
          class="flex-none rounded-full bg-primary px-3 py-1 text-sm font-semibold text-primary-content"
        >
          Send
        </button>
      </.form>
      <div
        :if={@availability.state == :ok}
        id="meter"
        class="voice-meter flex h-[30px] items-center gap-[3px]"
        phx-update="ignore"
        aria-hidden="true"
      >
        <i :for={_ <- 1..14} data-meter-bar></i>
      </div>
      <%!-- #mic and its device control (task 01a1f4c5 stage 4). The control
           is a SIBLING of #mic, never inside it: VoiceTab starts a turn only
           for a pointerdown whose target is #mic or inside it, so a press on
           the caret can never start a turn or steal the hold gesture. It
           sits to the right of the centred mic without moving it. --%>
      <.voice_ring availability={@availability} partner={@partner} mic?={@desktop_mic != :hidden}>
        <button
          :if={@desktop_mic != :hidden}
          type="button"
          id="mic"
          aria-disabled={@desktop_mic == :disabled && "true"}
          class={[
            "voice-mic flex size-24 items-center justify-center rounded-full disabled:opacity-60 aria-disabled:opacity-60",
            if(live?(@state),
              do: "on scale-[1.06] bg-primary text-primary-content",
              else: "bg-base-100 text-base-content"
            )
          ]}
          aria-pressed={if live?(@state), do: "true", else: "false"}
          aria-label={mic_aria(@partner)}
          disabled={not talkable?(@partner)}
        >
          <.icon name="hero-microphone" class="size-10" />
        </button>
        <.voice_devices_triggers :if={@desktop_mic != :hidden and not @desktop?} />
      </.voice_ring>
      <.voice_devices :if={@availability.state == :ok and not @desktop?} />
      <div id="voice-audio" class="hidden" phx-update="ignore"></div>
    </div>
    """
  end

  # ── who can talk (task 01a23353 stage 4) ──────────────────────────────
  #
  # Design canvas 01a2616b-a849-7000-b964-34012e473dd1 ("Voice tab: when no
  # agent can talk"): before anyone speaks the tab says whether anyone can
  # hear. The ring is ONE element in every state, the size of the mic plus
  # its 2px edge, so a state change changes what fills it and nothing moves:
  # empty in base-content while checking or after a failed check, empty in
  # info (teal) when nobody can answer, an unavailable base-content mic on
  # base-200 inside warning (amber) when the partner is unreachable, and the
  # live primary mic in V0. No state uses the error colour: red stays for a
  # turn that actually failed.

  attr :availability, :map, required: true
  attr :partner, :map, default: nil
  attr :mic?, :boolean, default: true, doc: "V0 only: whether the live mic is drawn at all"
  slot :inner_block

  defp voice_ring(assigns) do
    ~H"""
    <div
      :if={@availability.state != :ok or @mic?}
      class="relative flex flex-col items-center gap-1.5"
    >
      <div
        id="voice-ring"
        data-role="voice-ring"
        data-ring={ring_slot(@availability.state)}
        class={[
          "relative flex size-[100px] items-center justify-center rounded-full border-2",
          ring_border(@availability.state)
        ]}
      >
        <%= if @availability.state == :ok do %>
          {render_slot(@inner_block)}
        <% end %>
        <button
          :if={@availability.state == :unreachable}
          type="button"
          id="mic"
          aria-disabled="true"
          aria-label={"Microphone, unavailable: #{partner_name(@partner)} isn't reachable"}
          class="voice-mic flex size-24 items-center justify-center rounded-full bg-base-200 text-base-content"
        >
          <.icon name="hero-microphone" class="size-10" />
        </button>
      </div>
      <%!-- Its space is held in every state, so the ring never moves. --%>
      <span
        data-role="voice-mic-unavailable-label"
        class={[
          "text-[0.8125rem] font-medium text-base-content",
          @availability.state != :unreachable && "invisible"
        ]}
        aria-hidden="true"
      >
        Unavailable
      </span>
    </div>
    """
  end

  defp ring_slot(:ok), do: "primary"
  defp ring_slot(state) when state in [:admin_none, :member_none], do: "info"
  defp ring_slot(:unreachable), do: "warning"
  defp ring_slot(_checking_or_failed), do: "base-content"

  defp ring_border(:ok), do: "border-transparent"
  defp ring_border(state) when state in [:admin_none, :member_none], do: "border-info"
  defp ring_border(:unreachable), do: "border-warning"
  defp ring_border(_checking_or_failed), do: "border-base-content"

  defp partner_name(%{agent: %{name: name}}) when is_binary(name), do: name
  defp partner_name(_), do: "Your agent"

  attr :text, :string, default: nil

  # The one polite live region for the capability states: it carries the
  # state's text on every change, including recovery to V0.
  defp state_live(assigns) do
    ~H"""
    <div id="voice-state-live" data-role="voice-state-live" class="sr-only" aria-live="polite">
      {@text}
    </div>
    """
  end

  attr :availability, :map, required: true
  attr :partner, :map, default: nil

  @doc false
  def capability_state(assigns) do
    assigns = assign(assigns, :copy, capability_copy(assigns.availability, assigns.partner))

    ~H"""
    <div
      :if={@availability.state != :ok}
      id="voice-state"
      data-role="voice-state"
      data-voice-state={@availability.state}
      class="flex max-w-sm flex-col items-center gap-2 text-center text-base-content"
    >
      <p
        :if={@availability.state == :checking}
        id="voice-status"
        data-role="voice-status"
        tabindex="-1"
        class="text-[0.8125rem] font-medium text-base-content"
      >
        Checking who can talk…
      </p>
      <h2
        :if={@copy.heading}
        id="voice-state-heading"
        data-role="voice-state-heading"
        tabindex="-1"
        class="text-[1.5rem] font-semibold leading-tight text-base-content"
      >
        {@copy.heading}
      </h2>
      <p
        :if={@copy.body}
        data-role="voice-state-body"
        class="text-base font-normal text-base-content"
      >
        {@copy.body}
      </p>
      <div
        :if={@availability.state in [:failed, :admin_none, :unreachable]}
        class="mt-1 flex flex-wrap items-center justify-center gap-2"
      >
        <button
          :if={@availability.state in [:failed, :unreachable]}
          type="button"
          id="voice-try-again"
          data-role="voice-try-again"
          phx-click="voice_try_again"
          class="btn btn-sm rounded-full border-edge bg-base-100 font-semibold text-base-content"
        >
          Try again
        </button>
        <button
          :if={@availability.state == :unreachable and @availability[:other]}
          type="button"
          id="voice-talk-to-other"
          data-role="voice-talk-to-other"
          phx-click="pick_partner"
          phx-value-id={@availability[:other] && @availability.other.agent.id}
          class="btn btn-sm rounded-full border-edge bg-base-100 font-semibold text-base-content"
        >
          Talk to {@availability[:other] && @availability.other.agent.name}
        </button>
        <.link
          :if={@availability.state == :admin_none}
          id="voice-connect-ai"
          data-role="voice-connect-ai"
          navigate="/setup/connect-ai"
          class="btn btn-sm rounded-full border-0 bg-primary font-semibold text-primary-content"
        >
          Connect your AI
        </.link>
      </div>
    </div>
    """
  end

  @doc """
  The heading and body a capability state shows (verbatim from the design
  canvas), and the text its live region announces.
  """
  def capability_copy(%{state: :checking}, _partner),
    do: %{heading: nil, body: nil, announce: "Checking who can talk…"}

  def capability_copy(%{state: :failed}, _partner),
    do: %{
      heading: "Couldn't check who can talk",
      body: "Voice can't tell yet whether an agent is available.",
      announce: "Couldn't check who can talk. Voice can't tell yet whether an agent is available."
    }

  def capability_copy(%{state: :admin_none}, _partner),
    do: %{
      heading: "No agent can talk yet",
      body: "Connect an AI and Voice will work here.",
      announce: "No agent can talk yet. Connect an AI and Voice will work here."
    }

  def capability_copy(%{state: :member_none} = availability, _partner) do
    who =
      case availability[:admin_name] do
        name when is_binary(name) and name != "" -> "Your admin, #{name},"
        _ -> "Your admin"
      end

    body = "#{who} can set this up. Voice will work here once they connect an AI."
    %{heading: "No agent can talk yet", body: body, announce: "No agent can talk yet. " <> body}
  end

  def capability_copy(%{state: :unreachable}, partner) do
    name = partner_name(partner)
    heading = "#{name} isn't reachable right now"
    body = "Voice will come back here when #{name} is reachable."
    %{heading: heading, body: body, announce: heading <> ". " <> body}
  end

  def capability_copy(_availability, _partner), do: %{heading: nil, body: nil, announce: nil}

  # ── sound and video (task 01a1f4c5 stage 4) ─────────────────────────────

  @voice_devices_id "voice-devices"

  # Desktop (`sm` with a fine pointer): a caret beside #mic opens the
  # popover on MICROPHONE. Phone: one 44px "Sound and video" button opens
  # the bottom sheet. Both are outside #mic (see voice_area/1).
  defp voice_devices_triggers(assigns) do
    assigns = assign(assigns, :id, @voice_devices_id)

    ~H"""
    <div class="absolute left-full ml-3 flex items-center">
      <button
        type="button"
        data-role="voice-devices-caret"
        data-devices-for={@id}
        data-devices-container="popover"
        data-devices-section="audioinput"
        phx-mounted={JS.ignore_attributes(["aria-expanded"])}
        aria-haspopup="dialog"
        aria-expanded="false"
        aria-controls={"#{@id}-popover"}
        aria-label="Choose microphone"
        title="Choose microphone"
        class="btn btn-sm btn-square hidden rounded-field border-edge bg-base-100 font-normal text-base-content sm:pointer-fine:inline-flex"
      >
        <span class="hero-chevron-up size-4" aria-hidden="true"></span>
      </button>
      <button
        type="button"
        data-role="voice-devices"
        data-devices-for={@id}
        data-devices-container="sheet"
        data-devices-section="audioinput"
        phx-mounted={JS.ignore_attributes(["aria-expanded"])}
        aria-haspopup="dialog"
        aria-expanded="false"
        aria-controls={"#{@id}-sheet"}
        aria-label="Sound and video"
        class="btn btn-sm btn-square min-h-11 min-w-11 rounded-field border-edge bg-base-100 font-normal text-base-content sm:pointer-fine:hidden"
      >
        <span class="hero-adjustments-horizontal size-5" aria-hidden="true"></span>
      </button>
    </div>
    """
  end

  # The panel root. MICROPHONE and SPEAKER only: the Voice tab has no
  # video, so there is no CAMERA section. `data-devices-surface="voice"`:
  # the panel drives the Voice tab's OWN registered room, never the
  # meeting's (`window.__livekit_room`); before the first press there is
  # no room and a pick only persists. No notice slot: the strap belongs to
  # the meeting surfaces.
  defp voice_devices(assigns) do
    assigns = assign(assigns, id: @voice_devices_id, sections: ~w(audioinput audiooutput))

    ~H"""
    <div
      id={@id}
      phx-hook="MeetingDevicePanel"
      phx-update="ignore"
      data-role="meeting-devices"
      data-devices-surface="voice"
      class="contents"
    >
      <DevicePanel.device_panel id={"#{@id}-popover"} container={:popover} sections={@sections} />
      <DevicePanel.device_panel id={"#{@id}-sheet"} container={:sheet} sections={@sections} />
    </div>
    """
  end

  # ── sheets ────────────────────────────────────────────────────────────

  attr :open, :boolean, default: false
  attr :partners, :list, required: true
  attr :current_id, :string, default: nil
  attr :default_slug, :string, required: true

  attr :variant, :atom,
    default: :sheet,
    values: [:sheet, :popover],
    doc: "`:popover` is a bottom sheet on a phone and a popover under #partner at lg"

  def partner_sheet(assigns) do
    {front, others} = Enum.split_with(assigns.partners, &(&1.agent.slug == assigns.default_slug))
    assigns = assign(assigns, front: front, others: others)

    ~H"""
    <.sheet
      id="partner-sheet"
      open={@open}
      on_close="close_sheet"
      handle_close
      swipe_dismiss
      class={sheet_class(@variant)}
      data-variant={@variant}
      data-anchor="start"
      data-return-focus="#partner"
    >
      <:title>Voice with</:title>
      <h2 class="px-2.5 pt-1 pb-2.5 text-base font-semibold text-base-content" aria-hidden="true">
        Voice with
      </h2>
      <div id="partner-list" class="flex flex-col">
        <.partner_opt
          :for={p <- @front}
          partner={p}
          current_id={@current_id}
          default_slug={@default_slug}
          variant={@variant}
        />
        <p
          :if={@front != [] and @others != []}
          id="partner-group-label"
          class="px-2.5 pt-3 pb-1 text-xs text-subtle"
        >
          Or talk to one agent
        </p>
        <.partner_opt
          :for={p <- @others}
          partner={p}
          current_id={@current_id}
          default_slug={@default_slug}
          variant={@variant}
        />
      </div>
    </.sheet>
    """
  end

  attr :partner, :map, required: true
  attr :current_id, :string, default: nil
  attr :default_slug, :string, required: true
  attr :variant, :atom, required: true

  defp partner_opt(assigns) do
    ~H"""
    <button
      type="button"
      id={"partner-opt-#{@partner.agent.id}"}
      class={[
        "opt flex w-full items-center gap-3 rounded-lg px-2.5 py-3 text-left active:bg-base-200",
        row_hover(@variant)
      ]}
      data-current={@partner.agent.id == @current_id && "true"}
      phx-click="pick_partner"
      phx-value-id={@partner.agent.id}
    >
      <.avatar name={@partner.agent.name} slot={@partner.slot} class="size-9 text-sm" />
      <span class="min-w-0 flex-1">
        <b class="block text-[15px] font-semibold text-base-content">{@partner.agent.name}</b>
        <small class="block text-xs text-subtle">
          {partner_subtitle(@partner, @default_slug)}
        </small>
      </span>
      <small :if={@partner.agent.id == @current_id} class="text-sm text-subtle">current</small>
    </button>
    """
  end

  attr :open, :boolean, default: false
  attr :spaces, :list, required: true, doc: "the spaces matching the search"
  attr :query, :string, default: ""
  attr :form, :any, required: true
  attr :context, :map, default: nil
  attr :partner_name, :string, default: nil

  attr :variant, :atom,
    default: :sheet,
    values: [:sheet, :popover],
    doc: "`:popover` is a bottom sheet on a phone and a popover under #ctx at lg"

  def context_sheet(assigns) do
    ~H"""
    <.sheet
      id="ctx-sheet"
      open={@open}
      on_close="close_sheet"
      handle_close
      swipe_dismiss
      class={sheet_class(@variant)}
      data-variant={@variant}
      data-anchor="end"
      data-return-focus="#ctx"
    >
      <:title>Talking about</:title>
      <h2 class="px-2.5 pt-1 pb-2.5 text-base font-semibold text-base-content" aria-hidden="true">
        Talking about
      </h2>
      <.form for={@form} id="ctx-search-form" phx-change="ctx_search" phx-submit="ctx_search_submit">
        <.input
          field={@form[:q]}
          id="ctx-search"
          type="search"
          placeholder="Search spaces"
          aria-label="Search contexts"
          autocomplete="off"
          phx-debounce="150"
          class="input input-sm mb-2 w-full rounded-full placeholder:text-subtle"
        />
      </.form>
      <div id="ctx-list" class="flex flex-col">
        <button
          :if={blank?(@query)}
          type="button"
          id="ctx-opt-none"
          class={[
            "opt flex w-full items-center gap-3 rounded-lg px-2.5 py-3 text-left text-[15px] text-base-content active:bg-base-200",
            row_hover(@variant),
            is_nil(@context) && "bg-base-200"
          ]}
          data-selected={is_nil(@context) && "true"}
          phx-click="pick_context"
          phx-value-id=""
        >
          <.icon name="hero-no-symbol" class="size-5 text-subtle" />
          <span>No context</span>
          <small class="ml-auto text-sm text-subtle">
            just a chat with {@partner_name || "nobody"}
          </small>
        </button>
        <%= if @spaces != [] do %>
          <div class="section-label px-2.5 pt-2.5 pb-1 text-xs font-semibold uppercase tracking-widest text-subtle">
            Spaces
          </div>
          <button
            :for={s <- @spaces}
            type="button"
            id={"ctx-opt-#{s.id}"}
            class={[
              "opt flex w-full items-center gap-3 rounded-lg px-2.5 py-3 text-left active:bg-base-200",
              row_hover(@variant),
              @context && @context.id == s.id && "bg-base-200"
            ]}
            data-selected={@context && @context.id == s.id && "true"}
            phx-click="pick_context"
            phx-value-id={s.id}
          >
            <span class="min-w-0 flex-1">
              <b class="block truncate text-[15px] font-semibold text-base-content">{s.name}</b>
              <small :if={s.subtitle} class="block truncate text-xs text-subtle">{s.subtitle}</small>
            </span>
            <span class="kind text-xs uppercase tracking-wider text-subtle">space</span>
          </button>
        <% end %>
        <div
          :if={@spaces == [] and not blank?(@query)}
          id="ctx-empty"
          class="empty p-5 text-center text-sm text-subtle"
        >
          No match.
        </div>
      </div>
    </.sheet>
    """
  end

  # ── copy ──────────────────────────────────────────────────────────────

  @doc "The partner pill's accessible name."
  def partner_aria(nil), do: "Voice partner: none. Tap to choose"
  def partner_aria(%{agent: agent}), do: "Voice partner: #{agent.name}. Tap to change"

  @doc "The context pill's accessible name."
  def context_aria(nil), do: "Context: none. Tap to choose where this transcript posts"
  def context_aria(%{name: name}), do: "Context: #{name}. Tap to change"

  defp thread_pair(nil), do: "you"
  defp thread_pair(%{agent: agent}), do: "#{agent.name} ↔ you"

  defp thread_ctx(nil), do: " · nothing posted anywhere — pick a context above"
  defp thread_ctx(%{name: name}), do: " · #{name}"

  @doc "The mic's accessible name."
  def mic_aria(nil), do: "No voice partner"

  def mic_aria(%{agent: agent}),
    do: "Hold to talk to #{agent.name}. Short tap toggles listening."

  @doc "Whether the mic is enabled for this partner."
  def talkable?(%{reachable?: true}), do: true
  def talkable?(_), do: false

  @doc "Whether the talk state is a live turn (the mic is on)."
  def live?(state), do: state in [:listening, :toggled]

  @blocked_line "Microphone is blocked. Allow it in your browser or app settings."

  # A local failure: never the partner's fault, so never cant_talk/1.
  @mic_failed_line "Couldn't start the microphone. Hold to try again."

  @doc """
  The listen line's copy for a partner in a talk state. `line` is the
  failure notice's line, shown in `:declined`.
  """
  def listen_text(partner, state, line \\ nil)
  def listen_text(nil, _state, _line), do: "No voice partner"
  def listen_text(%{reachable?: false, agent: agent}, _state, _line), do: cant_talk(agent)
  def listen_text(%{agent: agent}, :unavailable, _line), do: cant_talk(agent)
  def listen_text(_partner, :blocked, _line), do: @blocked_line
  def listen_text(_partner, :mic_failed, _line), do: @mic_failed_line
  def listen_text(_partner, :listening, _line), do: "listening…"
  def listen_text(_partner, :toggled, _line), do: "listening… tap again to stop"
  def listen_text(%{agent: agent}, :thinking, _line), do: "#{agent.name} is thinking…"
  def listen_text(_partner, :declined, line) when is_binary(line) and line != "", do: line
  def listen_text(_partner, _state, _line), do: @idle_line

  defp cant_talk(agent), do: "#{agent.name} can't talk right now."

  # The voice settings button on the device (task 01a20fdd stage 4): the same
  # 44px "Sound and video" control main shows to the right of #mic, a SIBLING
  # of #mic so a press on it never starts a turn. On the device it opens the
  # reply-voice sheet (the phone's own mic and speaker need no browser picker).
  defp voice_settings_trigger(assigns) do
    ~H"""
    <div class="absolute left-full ml-3 flex items-center">
      <button
        type="button"
        id="voice-settings"
        phx-click="open_sheet"
        phx-value-sheet="voice"
        aria-haspopup="dialog"
        aria-controls="voice-settings-sheet"
        aria-label="Sound and video"
        class="btn btn-sm btn-square min-h-11 min-w-11 rounded-field border-edge bg-base-100 font-normal text-base-content"
      >
        <span class="hero-adjustments-horizontal size-5" aria-hidden="true"></span>
      </button>
    </div>
    """
  end

  attr :open, :boolean, default: false
  attr :voices, :list, required: true
  attr :voice, :string, default: nil
  attr :speaking, :string, default: nil
  attr :speaking_for, :string, default: nil
  attr :fallback, :string, default: nil

  # The reply voice (on the device only), in the sheet the voice settings
  # button opens: a radio list of the phone's installed voices for its
  # language, best first, and Pocket TTS's voices where the phone offers
  # them. Task 01a22e7c stage 3 (canvas 01a22e7e): the chosen row carries an
  # inset edge and a check, "Speaking now" marks the one voice really
  # producing sound, and each row reads its state. The model credit is the
  # last line.
  def voice_settings_sheet(assigns) do
    current = Enum.find(assigns.voices, &(&1.id == assigns.voice))

    speaking =
      speaking_voice(
        assigns.voices,
        current,
        assigns.speaking,
        assigns.speaking_for,
        assigns.fallback
      )

    rows =
      Enum.map(assigns.voices, fn v ->
        chosen? = v.id == assigns.voice
        # The plugin's reason is about the voice it was asked for, which a
        # newer pick need not be (task 01a22e7c stage 5).
        state = voice_state(v, v.id == assigns.speaking_for, assigns.fallback)

        %{
          voice: v,
          chosen?: chosen?,
          speaking?: v.id == speaking,
          state: state,
          label: voice_option_label(v, chosen?, v.id == speaking, state)
        }
      end)

    assigns =
      assigns
      |> assign(:rows, rows)
      |> assign(:credit, current && current.quality == "neural" && pocket_credit(current.id))

    ~H"""
    <.sheet
      id="voice-settings-sheet"
      open={@open}
      on_close="close_sheet"
      handle_close
      swipe_dismiss
      class={sheet_class(:sheet)}
      data-variant={:sheet}
      data-return-focus="#voice-settings"
    >
      <:title>Reply voice</:title>
      <h2 class="px-2.5 pt-1 pb-2.5 text-base font-semibold text-base-content" aria-hidden="true">
        Reply voice
      </h2>
      <div
        id="voice-native-voice"
        role="radiogroup"
        aria-label="Reply voice"
        class="flex max-h-[55vh] flex-col gap-1 overflow-y-auto"
      >
        <div
          :for={{row, i} <- Enum.with_index(@rows)}
          id={"voice-row-#{i}"}
          class={[
            "flex items-center gap-2 rounded-lg pr-1",
            row.chosen? && "ring-2 ring-inset ring-base-content"
          ]}
        >
          <button
            type="button"
            id={"voice-opt-#{i}"}
            role="radio"
            aria-checked={to_string(row.chosen?)}
            aria-label={row.label}
            class="opt flex min-h-11 min-w-0 flex-1 items-center gap-3 rounded-lg px-2.5 py-3 text-left active:bg-base-200"
            data-voice={row.voice.id}
            data-current={row.chosen? && "true"}
            data-speaking={row.speaking? && "true"}
            phx-click="voice_native_pick_voice"
            phx-value-voice={row.voice.id}
          >
            <span class="flex size-5 flex-none items-center justify-center" aria-hidden="true">
              <span
                :if={row.chosen?}
                data-role="voice-chosen"
                class="hero-check size-5 text-base-content"
              >
              </span>
            </span>
            <span class="min-w-0 flex-1">
              <b class="block text-[15px] font-medium text-base-content">{row.voice.name}</b>
              <small class="block text-xs text-subtle">{voice_quality(row.voice.quality)}</small>
              <span
                :if={row.speaking?}
                data-role="voice-speaking-now"
                class="mt-0.5 flex items-center gap-1.5 text-xs font-medium text-base-content"
              >
                <span class="inline-block size-2 rounded-full bg-base-content" aria-hidden="true">
                </span>
                Speaking now
              </span>
            </span>
            <small
              :if={row.state.text}
              data-role="voice-state"
              class="flex-none text-right text-xs font-normal text-secondary tabular-nums"
            >
              {row.state.text}
            </small>
          </button>
          <button
            :if={row.state.action}
            type="button"
            data-role={"voice-#{row.state.action}"}
            class="min-h-11 min-w-11 flex-none rounded-lg px-2 text-sm font-medium text-base-content underline underline-offset-2 active:bg-base-200"
            phx-click="voice_native_pick_voice"
            phx-value-voice={row.voice.id}
            aria-label={"#{action_label(row.state.action)} #{row.voice.name}"}
          >
            {action_label(row.state.action)}
          </button>
        </div>
      </div>
      <div class="flex flex-col gap-1 px-2.5 pt-2 pb-1">
        <p :if={@credit} id="voice-native-pocket-credit" class="text-xs text-secondary">
          {@credit}
        </p>
      </div>
    </.sheet>
    """
  end

  @doc """
  The voice really producing sound (task 01a22e7c): the plugin's `speaking`
  while it reports a fallback, for the voice chosen now or for an earlier
  pick it has not read a reply in since (stage 5: a new pick moves "Speaking
  now" only once the plugin speaks in it); else the chosen voice when it can
  read (a system voice, or a Pocket voice that is ready and not refused);
  else the best system voice, which reads in its place. nil when the plugin
  says none can.
  """
  def speaking_voice(voices, current, speaking, speaking_for, fallback)

  def speaking_voice(_voices, nil, _speaking, _for, _fallback), do: nil

  def speaking_voice(_voices, _current, speaking, speaking_for, fallback)
      when is_binary(speaking_for) and is_binary(fallback),
      do: speaking

  def speaking_voice(voices, %{quality: "neural"} = current, _speaking, _for, _fallback) do
    ready? = match?(%{model: %{state: "ready"}}, current) and Map.get(current, :refused) != true

    if ready? do
      current.id
    else
      case Enum.find(voices, &(&1.quality != "neural")) do
        %{id: id} -> id
        nil -> nil
      end
    end
  end

  def speaking_voice(_voices, current, _speaking, _for, _fallback), do: current.id

  @doc """
  A row's state label and its text button (P4/P5, canvas 01a22e7e), as
  `%{text, action}`; `action` is nil, `:retry` or `:download`. `reported?`
  is whether the plugin's `fallback` reason is about this row's voice: the
  voice it was last asked to read in, not necessarily the one chosen now.

      iex> PlatformWeb.Components.Voice.voice_state(%{quality: "neural", model: %{state: "downloading", received: 40, total: 100}}, true, nil)
      %{text: "Downloading… 40%", action: nil}

      iex> PlatformWeb.Components.Voice.voice_state(%{quality: "premium"}, false, "no_tts")
      %{text: "Not available on this phone", action: nil}
  """
  def voice_state(voice, reported?, fallback)

  def voice_state(%{quality: "neural"} = v, reported?, fallback) do
    model = Map.get(v, :model) || %{state: "absent", received: 0, total: 0}

    cond do
      Map.get(v, :refused) == true or (reported? and fallback == "refused") ->
        %{text: "Can't play on this phone", action: nil}

      model.state == "ready" ->
        %{text: "Ready", action: nil}

      model.state in ~w(downloading compiling) ->
        %{text: "Downloading… #{percent(model)}%", action: nil}

      model.state == "failed" or (reported? and fallback == "download_failed") ->
        %{text: "Couldn't download.", action: :retry}

      true ->
        %{text: download_label(v), action: :download}
    end
  end

  def voice_state(_system, _reported?, "no_tts"),
    do: %{text: "Not available on this phone", action: nil}

  def voice_state(_system, _reported?, _fallback),
    do: %{text: "Built into this phone", action: nil}

  # "Download · 3.1 MB" (decimal megabytes, one decimal); "Download" without a size.
  defp download_label(%{size: size}) when is_integer(size) and size > 0,
    do: "Download · #{:erlang.float_to_binary(size / 1_000_000, decimals: 1)} MB"

  defp download_label(_voice), do: "Download"

  defp action_label(:retry), do: "Retry"
  defp action_label(:download), do: "Download"

  # The radio's accessible name reads its state (canvas Accessibility), e.g.
  # "Pocket TTS (Alba), chosen, downloading 40 percent".
  defp voice_option_label(v, chosen?, speaking?, state) do
    [
      v.name,
      chosen? && "chosen",
      speaking? && "speaking now",
      state.text &&
        state.text |> String.replace("%", " percent") |> String.replace("…", "") |> spoken_state()
    ]
    |> Enum.filter(&is_binary/1)
    |> Enum.join(", ")
  end

  defp spoken_state(text) do
    text = text |> String.trim_trailing(".") |> String.replace(~r/\s+/, " ")
    String.downcase(String.first(text)) <> String.slice(text, 1..-1//1)
  end

  # The Pocket TTS voices whose source clip is CC BY 4.0 and so must be
  # credited too (task 01a20fdd stage 4; clients/ios/.../PocketTTS/THIRD_PARTY.md).
  # The CC0 voices need only the model's credit.
  @vctk "VCTK corpus, CSTR, University of Edinburgh"
  @pocket_voice_credits %{
    "alba" => "Alba MacKenna",
    "anna" => @vctk,
    "vera" => @vctk,
    "fantine" => @vctk,
    "charles" => @vctk,
    "paul" => @vctk,
    "eponine" => @vctk,
    "azelma" => @vctk,
    "george" => @vctk,
    "mary" => @vctk,
    "jane" => @vctk,
    "michael" => @vctk,
    "eve" => @vctk
  }

  @doc """
  The attribution line for a chosen Pocket TTS voice: Kyutai's model, then
  the voice's source when that clip is CC BY 4.0.

      iex> PlatformWeb.Components.Voice.pocket_credit("pocket-tts:marius")
      "Pocket TTS by Kyutai · CC BY 4.0"

      iex> PlatformWeb.Components.Voice.pocket_credit("pocket-tts:alba")
      "Pocket TTS by Kyutai · CC BY 4.0 · voice: Alba MacKenna"
  """
  def pocket_credit("pocket-tts:" <> name) do
    case Map.fetch(@pocket_voice_credits, name) do
      {:ok, source} -> "Pocket TTS by Kyutai · CC BY 4.0 · voice: " <> source
      :error -> "Pocket TTS by Kyutai · CC BY 4.0"
    end
  end

  def pocket_credit(_id), do: "Pocket TTS by Kyutai · CC BY 4.0"

  defp percent(%{received: got, total: total}) when total > 0, do: min(div(got * 100, total), 100)
  defp percent(_model), do: 0

  defp voice_quality("neural"), do: "Neural"
  defp voice_quality("premium"), do: "Premium"
  defp voice_quality("enhanced"), do: "Enhanced"
  defp voice_quality(_quality), do: "Default"

  @doc """
  The on-device listen line. The partner needs no voice worker here (the
  turn is a text DM message); `reachable?` on this path is whether it can
  answer text at all (`OnDeviceVoice.answerable?/1`, task 01a2239d), and a
  partner that cannot reads "{name} can't talk right now.". `line` is the
  failure notice's line, shown in `:declined`.
  """
  def native_listen_text(partner, state, mic, line \\ nil)
  def native_listen_text(nil, _state, _mic, _line), do: "No voice partner"

  def native_listen_text(%{reachable?: false, agent: agent}, _state, _mic, _line),
    do: cant_talk(agent)

  def native_listen_text(_partner, _state, :in_use, _line), do: "Microphone in use by another app"
  def native_listen_text(_partner, _state, :preparing, _line), do: "Preparing speech"
  def native_listen_text(_partner, :listening, _mic, _line), do: "Release to send"
  def native_listen_text(_partner, :toggled, _mic, _line), do: "Tap to send"

  def native_listen_text(%{agent: agent}, :thinking, _mic, _line),
    do: "#{agent.name} is thinking…"

  def native_listen_text(_partner, :declined, _mic, line) when is_binary(line) and line != "",
    do: line

  def native_listen_text(_partner, _state, _mic, _line), do: @idle_line

  defp native_listen_class(mic) when mic in [:in_use, :preparing], do: "text-secondary"
  defp native_listen_class(_mic), do: nil

  defp listen_class(%{reachable?: false}, _state), do: "text-error"

  defp listen_class(_partner, state) when state in [:unavailable, :blocked, :mic_failed],
    do: "text-error"

  defp listen_class(_partner, _state), do: nil

  defp partner_subtitle(%{agent: %{slug: slug}}, slug), do: "Answers, or asks the right agent"
  defp partner_subtitle(p, _), do: p.description || "agent"

  defp initial(name) when is_binary(name) and name != "",
    do: name |> String.first() |> String.upcase()

  defp initial(_), do: "?"

  defp blank?(q), do: String.trim(q || "") == ""

  # The variant is classes only: the popover's lg geometry is CSS
  # (`.voice-popover` in app.css), and its rows hover only at lg.
  defp sheet_class(:popover), do: "voice-sheet voice-popover"
  defp sheet_class(_sheet), do: "voice-sheet"

  defp row_hover(:popover), do: "lg:hover:bg-base-200"
  defp row_hover(_sheet), do: nil
end
