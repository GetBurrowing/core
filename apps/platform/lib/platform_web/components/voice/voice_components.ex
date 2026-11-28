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

  No `hover:` classes: these are phone surfaces. The one exception is
  `lg:hover:bg-base-200` on the popover variant's rows, which only exist as
  popovers at lg. The pills' focus-visible ring is a primary outline.
  """
  use Phoenix.Component

  import PlatformWeb.CoreComponents, only: [icon: 1, input: 1]
  import PlatformWeb.Components.Sheet, only: [sheet: 1]

  alias Phoenix.LiveView.JS
  alias PlatformWeb.Components.Meetings.DevicePanel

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

  @doc """
  What sits under the transcript while a turn is in flight: your live bubble
  (dashed primary edge and a caret) while listening, the partner's thinking
  dots after release, or "Didn't get an answer." with "Try again".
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
  attr :voice_missing?, :boolean, default: false

  attr :pocket_missing?, :boolean,
    default: false,
    doc: "on-device: Pocket TTS was chosen but is not offered"

  attr :voice_sheet?, :boolean, default: false, doc: "on-device: the reply-voice sheet is open"
  attr :sample?, :boolean, default: false, doc: "on-device: the app plays voice samples"
  attr :sampling, :string, default: nil, doc: "on-device: the voice whose sample is playing"

  attr :engine, :map,
    default: nil,
    doc: "on-device: the natural voice's engine, %{size, downloaded}"

  attr :offer_done?, :boolean, default: false, doc: "on-device: the one-time offer was answered"
  attr :pocket_ready, :string, default: nil, doc: "on-device: the voice that just became ready"
  attr :pocket_stalled?, :boolean, default: false, doc: "on-device: its download stopped"

  def voice_area(assigns) do
    assigns =
      assigns
      |> assign(:card?, assigns.on_device? and assigns.mic_permission == :denied)
      |> assign_pocket()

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
      <div
        :if={not @card?}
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
          {native_listen_text(@partner, @state, @native_mic)}
        </span>
      </div>
      <div
        :if={@card?}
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
        :if={@card? and not @typing?}
        type="button"
        id="voice-type-instead"
        class="rounded-full border border-edge bg-base-100 px-2.5 py-0.5 text-sm font-semibold text-base-content active:bg-base-200"
        phx-click="voice_type_open"
      >
        Type instead
      </button>
      <.type_form :if={@typing? and @type_form} form={@type_form} />
      <div
        id="meter"
        class="voice-meter flex h-[30px] items-center gap-[3px]"
        phx-update="ignore"
        aria-hidden="true"
      >
        <i :for={_ <- 1..14} data-meter-bar></i>
      </div>
      <div :if={not @card?} class="relative flex items-center justify-center">
        <button
          type="button"
          id="mic"
          class={[
            "voice-mic flex size-24 items-center justify-center rounded-full disabled:opacity-60",
            cond do
              live?(@state) -> "on scale-[1.06] bg-primary text-primary-content"
              @native_mic == :in_use -> "bg-base-100 text-secondary"
              @native_mic == :preparing -> "preparing bg-base-100 text-secondary"
              true -> "bg-base-100 text-base-content"
            end
          ]}
          aria-pressed={if live?(@state), do: "true", else: "false"}
          aria-label={mic_aria(@partner)}
          disabled={is_nil(@partner) or @native_mic in [:in_use, :preparing]}
        >
          <.icon name="hero-microphone" class="size-10" />
        </button>
        <.voice_settings_trigger :if={@voices != []} />
      </div>
      <p
        :if={@caption}
        id="voice-native-caption"
        class="text-xs text-secondary"
      >
        {@caption}
      </p>
      <.pocket_offer
        :if={@offer}
        voice={@offer}
        engine={@engine}
        sample?={@sample?}
      />
      <.pocket_download
        :if={
          not @voice_sheet? and
            pocket_download_shown?(@pocket_current, @pocket_ready, @pocket_stalled?)
        }
        id="voice-pocket-download-page"
        voice={@pocket_current}
        ready?={@pocket_ready == @voice}
        stalled?={@pocket_stalled?}
      />
      <.voice_settings_sheet
        :if={@voices != []}
        open={@voice_sheet?}
        voices={@voices}
        voice={@voice}
        missing?={@voice_missing?}
        pocket_missing?={@pocket_missing?}
        sample?={@sample?}
        sampling={@sampling}
        engine={@engine}
        pocket_ready={@pocket_ready}
        pocket_stalled?={@pocket_stalled?}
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
      <div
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
          {listen_text(@partner, @state)}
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
      <div class="relative flex items-center justify-center">
        <button
          type="button"
          id="mic"
          class={[
            "voice-mic flex size-24 items-center justify-center rounded-full disabled:opacity-60",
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
        <.voice_devices_triggers />
      </div>
      <.voice_devices />
      <div id="voice-audio" class="hidden" phx-update="ignore"></div>
    </div>
    """
  end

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
        <button
          :for={p <- @partners}
          type="button"
          id={"partner-opt-#{p.agent.id}"}
          class={[
            "opt flex w-full items-center gap-3 rounded-lg px-2.5 py-3 text-left active:bg-base-200",
            row_hover(@variant)
          ]}
          data-current={p.agent.id == @current_id && "true"}
          phx-click="pick_partner"
          phx-value-id={p.agent.id}
        >
          <.avatar name={p.agent.name} slot={p.slot} class="size-9 text-sm" />
          <span class="min-w-0 flex-1">
            <b class="block text-[15px] font-semibold text-base-content">{p.agent.name}</b>
            <small class="block text-xs text-subtle">
              {partner_subtitle(p, @default_slug)}
            </small>
          </span>
          <small :if={p.agent.id == @current_id} class="text-sm text-subtle">current</small>
        </button>
      </div>
    </.sheet>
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

  @doc "The listen line's copy for a partner in a talk state."
  def listen_text(nil, _state), do: "No voice partner"
  def listen_text(%{reachable?: false, agent: agent}, _state), do: cant_talk(agent)
  def listen_text(%{agent: agent}, :unavailable), do: cant_talk(agent)
  def listen_text(_partner, :blocked), do: @blocked_line
  def listen_text(_partner, :mic_failed), do: @mic_failed_line
  def listen_text(_partner, :listening), do: "listening…"
  def listen_text(_partner, :toggled), do: "listening… tap again to stop"
  def listen_text(%{agent: agent}, :thinking), do: "#{agent.name} is thinking…"
  def listen_text(_partner, _state), do: @idle_line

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
  attr :missing?, :boolean, default: false
  attr :pocket_missing?, :boolean, default: false
  attr :sample?, :boolean, default: false
  attr :sampling, :string, default: nil
  attr :engine, :map, default: nil
  attr :pocket_ready, :string, default: nil
  attr :pocket_stalled?, :boolean, default: false

  # The reply voice (on the device only), in the sheet the voice settings
  # button opens, with rows like the partner sheet's: the phone's installed
  # voices for its language, best first, and Pocket TTS's voices where the
  # phone offers them. The choice is remembered on the device. While a Pocket
  # voice is not ready the best system voice reads the reply, and the lines
  # under the list say so; the model credit is the last line.
  def voice_settings_sheet(assigns) do
    current = Enum.find(assigns.voices, &(&1.id == assigns.voice))
    system = Enum.find(assigns.voices, &(&1.quality != "neural"))

    assigns =
      assigns
      |> assign(:current, current)
      |> assign(:pocket, pocket_status(current, system, assigns.pocket_missing?))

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
        :if={@engine && Enum.any?(@voices, &(&1.quality == "neural"))}
        id="voice-pocket-engine"
        data-role="pocket-engine"
        class="flex items-center gap-2 px-2.5 pb-2 text-xs text-subtle"
      >
        <span class="flex-1">
          Voice engine · {mb(@engine.size)}{if @engine.downloaded, do: " · Downloaded"}
        </span>
        <button
          :if={@engine.downloaded}
          type="button"
          id="voice-pocket-remove-engine"
          data-role="pocket-remove-engine"
          phx-click="voice_native_remove_engine"
          aria-label="Remove the voice engine"
          class="btn btn-xs btn-ghost min-h-11 font-normal text-subtle"
        >
          <span class="hero-trash size-4" aria-hidden="true"></span> Remove
        </button>
      </div>
      <div id="voice-native-voice" class="flex max-h-[55vh] flex-col overflow-y-auto">
        <div :for={{v, i} <- Enum.with_index(@voices)} class="flex flex-wrap items-center gap-1">
          <button
            type="button"
            id={"voice-opt-#{i}"}
            class="opt flex min-w-0 flex-1 items-center gap-3 rounded-lg px-2.5 py-3 text-left active:bg-base-200"
            data-voice={v.id}
            data-current={v.id == @voice && "true"}
            phx-click="voice_native_pick_voice"
            phx-value-voice={v.id}
          >
            <span class="min-w-0 flex-1">
              <b class="block text-[15px] font-semibold text-base-content">{v.name}</b>
              <small class="block text-xs text-subtle">{voice_quality(v.quality)}</small>
              <small :if={v[:size]} data-role="voice-size" class="block text-xs text-subtle">
                {mb(v.size)}{if v[:downloaded], do: " · Downloaded"}
              </small>
            </span>
            <small :if={v.id == @voice} class="text-sm text-subtle">current</small>
          </button>
          <.voice_sample_button :if={@sample?} index={i} voice={v} playing?={v.id == @sampling} />
          <button
            :if={v[:removable]}
            type="button"
            id={"voice-remove-#{i}"}
            data-role="pocket-remove-voice"
            data-remove-voice={v.id}
            phx-click="voice_native_remove_voice"
            phx-value-voice={v.id}
            aria-label={"Remove #{v.name}"}
            class="btn btn-sm btn-square btn-ghost min-h-11 min-w-11 shrink-0 rounded-field font-normal text-subtle"
          >
            <span class="hero-trash size-5" aria-hidden="true"></span>
          </button>
          <.pocket_download
            :if={v.id == @voice and pocket_download_shown?(v, @pocket_ready, @pocket_stalled?)}
            id={"voice-pocket-download-#{i}"}
            voice={v}
            ready?={@pocket_ready == v.id}
            stalled?={@pocket_stalled?}
            class="basis-full px-2.5 pb-2"
          />
        </div>
      </div>
      <div class="flex flex-col gap-1 px-2.5 pt-2 pb-1">
        <p
          :if={@missing? and not is_nil(@current) and not @pocket_missing?}
          id="voice-native-voice-missing"
          class="text-xs text-secondary"
        >
          Your chosen voice isn't available. Using {@current.name} instead.
        </p>
        <p :if={@pocket.meanwhile} id="voice-native-pocket-meanwhile" class="text-xs text-secondary">
          {@pocket.meanwhile}
        </p>
        <p
          :if={@pocket.unavailable}
          id="voice-native-pocket-unavailable"
          class="text-xs text-secondary"
        >
          Pocket TTS unavailable
        </p>
        <p :if={@pocket.credit} id="voice-native-pocket-credit" class="text-xs text-secondary">
          {@pocket.credit}
        </p>
      </div>
    </.sheet>
    """
  end

  # The natural voice beyond picking it (task 01a22398 stage 4): which
  # Pocket voice the offer shows, and the chosen one when it is Pocket.
  defp assign_pocket(assigns) do
    voices = assigns[:voices] || []
    current = Enum.find(voices, &(&1.id == assigns[:voice] and &1.quality == "neural"))
    system_chosen? = Enum.any?(voices, &(&1.id == assigns[:voice] and &1.quality != "neural"))

    offer =
      if assigns.on_device? and not assigns.offer_done? and system_chosen?,
        do: Enum.find(voices, &(&1.quality == "neural"))

    assigns |> assign(:offer, offer) |> assign(:pocket_current, current)
  end

  @doc """
  Whether the chosen Pocket voice has a download state to show: downloading,
  getting ready, failed or stopped, or the moment it became ready.
  """
  def pocket_download_shown?(nil, _ready, _stalled?), do: false

  def pocket_download_shown?(%{id: id} = voice, ready, stalled?) do
    state = get_in(voice, [:model, :state])
    ready == id or stalled? or state in ~w(downloading compiling failed)
  end

  attr :voice, :map, required: true
  attr :engine, :map, default: nil
  attr :sample?, :boolean, default: false

  # The one-time offer: a line, a sample of the default natural voice (the
  # hosted clip; nothing downloads), the download, and not now.
  defp pocket_offer(assigns) do
    ~H"""
    <div
      id="voice-pocket-offer"
      data-role="pocket-offer"
      class="flex w-full max-w-md flex-col gap-2 rounded-box border border-edge bg-base-100 p-3"
    >
      <p class="text-sm text-base-content">A more natural voice is available for replies.</p>
      <div class="flex flex-wrap gap-2">
        <button
          :if={@sample?}
          type="button"
          id="voice-pocket-offer-sample"
          data-role="pocket-offer-sample"
          phx-click="voice_native_sample_voice"
          phx-value-voice={@voice.id}
          aria-label={"Play sample of #{short_name(@voice)}"}
          class="btn btn-sm min-h-11 rounded-field border-edge bg-base-100 font-normal"
        >
          <span class="hero-play-solid size-4" aria-hidden="true"></span> Hear it
        </button>
        <button
          type="button"
          id="voice-pocket-offer-download"
          data-role="pocket-offer-download"
          phx-click="voice_native_offer"
          phx-value-choice="download"
          class="btn btn-sm btn-primary min-h-11 rounded-field font-normal"
        >
          Download ({mb(@engine && @engine.size)}, Wi-Fi recommended)
        </button>
        <button
          type="button"
          id="voice-pocket-offer-dismiss"
          data-role="pocket-offer-dismiss"
          phx-click="voice_native_offer"
          phx-value-choice="dismiss"
          class="btn btn-sm btn-ghost min-h-11 rounded-field font-normal"
        >
          Not now
        </button>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :voice, :map, required: true
  attr :ready?, :boolean, default: false
  attr :stalled?, :boolean, default: false
  attr :class, :string, default: "w-full max-w-md"

  # The chosen Pocket voice's download, on its row and (sheet closed) on the
  # page: a bar with a whole percent, "getting ready" while it loads, a
  # ready moment, or "download stopped" with a retry.
  defp pocket_download(assigns) do
    model = assigns.voice[:model] || %{state: "absent", received: 0, total: 0}
    state = if assigns.ready?, do: "ready", else: model.state

    state =
      if assigns.stalled? and state == "downloading", do: "stopped", else: state

    assigns = assigns |> assign(:state, state) |> assign(:pct, percent(model))

    ~H"""
    <div id={@id} data-role="pocket-download" data-state={@state} class={["text-xs", @class]}>
      <div :if={@state == "downloading"} data-role="pocket-progress" class="flex items-center gap-2">
        <div
          class="h-1.5 flex-1 overflow-hidden rounded-full bg-base-200"
          role="progressbar"
          aria-label={"Downloading #{short_name(@voice)}"}
          aria-valuemin="0"
          aria-valuemax="100"
          aria-valuenow={@pct}
        >
          <div class="h-full rounded-full bg-primary" style={"width: #{@pct}%"}></div>
        </div>
        <span data-role="pocket-percent" class="tabular-nums text-secondary">{@pct}%</span>
      </div>
      <p :if={@state == "compiling"} class="text-secondary">
        Getting {short_name(@voice)} ready…
      </p>
      <p :if={@state == "ready"} data-role="pocket-ready" class="flex items-center gap-1 text-success">
        <span class="hero-check-circle size-4" aria-hidden="true"></span>
        {short_name(@voice)} is ready
      </p>
      <button
        :if={@state in ~w(failed stopped)}
        type="button"
        data-role="pocket-retry"
        phx-click="voice_native_retry_download"
        class="btn btn-xs btn-ghost min-h-11 px-0 font-normal text-secondary"
      >
        Download stopped. Tap to retry.
      </button>
    </div>
    """
  end

  # "Pocket TTS (Marius)" -> "Marius".
  defp short_name(%{name: name}) do
    case Regex.run(~r/\(([^)]+)\)\s*$/, name) do
      [_, short] -> short
      _ -> name
    end
  end

  # Bytes as whole decimal megabytes ("437 MB", "6 MB").
  defp mb(bytes) when is_integer(bytes) and bytes > 0,
    do: "#{max(round(bytes / 1_000_000), 1)} MB"

  defp mb(_bytes), do: "437 MB"

  attr :index, :integer, required: true
  attr :voice, :map, required: true
  attr :playing?, :boolean, default: false

  # A row's play button (task 01a22398 stage 3): a SIBLING of the pick
  # button, never inside it, so hearing a voice never picks it. Stop while
  # that row's sample plays.
  defp voice_sample_button(assigns) do
    ~H"""
    <button
      type="button"
      id={"voice-sample-#{@index}"}
      data-role="voice-sample"
      data-sample-voice={@voice.id}
      data-playing={@playing? && "true"}
      phx-click="voice_native_sample_voice"
      phx-value-voice={@voice.id}
      aria-label={
        if @playing?, do: "Stop sample of #{@voice.name}", else: "Play sample of #{@voice.name}"
      }
      aria-pressed={if @playing?, do: "true", else: "false"}
      class={[
        "btn btn-sm btn-square btn-ghost min-h-11 min-w-11 shrink-0 rounded-field font-normal",
        if(@playing?, do: "text-primary", else: "text-subtle")
      ]}
    >
      <span
        class={[if(@playing?, do: "hero-stop-solid", else: "hero-play-solid"), "size-5"]}
        aria-hidden="true"
      >
      </span>
    </button>
    """
  end

  @doc """
  The lines under the reply-voice list for Pocket TTS: `meanwhile`
  ("Speaking with <system voice> until it finishes"), `unavailable` and
  `credit` (the CC BY attribution, whenever Pocket TTS is the chosen voice).
  All nil/false for a system voice. Download progress is a bar on the
  chosen row (`pocket_download`, task 01a22398 stage 4).
  """
  def pocket_status(current, system, pocket_missing?)

  def pocket_status(%{quality: "neural"} = pocket, system, _missing?) do
    model = Map.get(pocket, :model) || %{state: "absent", received: 0, total: 0}
    waiting? = model.state in ~w(absent downloading compiling)

    %{
      meanwhile: if(waiting? and system, do: "Speaking with #{system.name} until it finishes"),
      unavailable: model.state == "failed",
      credit: pocket_credit(pocket.id)
    }
  end

  def pocket_status(_current, _system, true),
    do: %{meanwhile: nil, unavailable: true, credit: nil}

  def pocket_status(_current, _system, _missing?),
    do: %{meanwhile: nil, unavailable: false, credit: nil}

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
  turn is a text DM message), so an unreachable partner reads as idle.
  """
  def native_listen_text(nil, _state, _mic), do: "No voice partner"
  def native_listen_text(_partner, _state, :in_use), do: "Microphone in use by another app"
  def native_listen_text(_partner, _state, :preparing), do: "Preparing speech"
  def native_listen_text(_partner, :listening, _mic), do: "Release to send"
  def native_listen_text(_partner, :toggled, _mic), do: "Tap to send"
  def native_listen_text(%{agent: agent}, :thinking, _mic), do: "#{agent.name} is thinking…"
  def native_listen_text(_partner, _state, _mic), do: @idle_line

  defp native_listen_class(mic) when mic in [:in_use, :preparing], do: "text-secondary"
  defp native_listen_class(_mic), do: nil

  defp listen_class(%{reachable?: false}, _state), do: "text-error"

  defp listen_class(_partner, state) when state in [:unavailable, :blocked, :mic_failed],
    do: "text-error"

  defp listen_class(_partner, _state), do: nil

  defp partner_subtitle(%{agent: %{slug: slug}}, slug), do: "your default · knows every space"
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
