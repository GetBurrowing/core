defmodule PlatformWeb.Components.Meetings.ServiceNotice do
  @moduledoc """
  The meeting fallback notices (task 01a223a2 stage 4; design direction canvas
  01a223a8, revision 1, node `md`). ONE module holds every line of copy, word
  for word from the canvas lines table; `service_notice_test.exs` asserts each.

  Three tiers share one strap, louder with severity:

    * switched: `base-100` strap, 4px leading bar and an information icon in
      `info`, text 500;
    * reduced: the bar and a triangle in `warning`, text 600;
    * down: the bar and an x-in-disc in `error`, text 600, plus a 1px
      `error` edge all round.

  Never `primary` on a notice; Retry, Rejoin and "Turn back on" are
  `base-content` text buttons. One strap at a time: the most severe notice
  (tier, then connection, audio, video, transcription, assistant) with
  "+N more", which opens Meeting status. Untimed: it clears on dismiss, on an
  action, or when the state clears. `aria-live` is polite for switched and
  reduced and assertive only for down.

  Room notices are about a shared service and everyone sees them; local
  notices are about the viewer's own device or connection.
  """
  use Phoenix.Component

  @tier_rank %{down: 0, reduced: 1, switched: 2}
  @area_rank %{connection: 0, audio: 1, video: 2, transcription: 3, assistant: 4}
  # Within one tier and area: who answers before how it sounds (review round 2).
  @tie_rank %{
    assistant_backup: 0,
    assistant_offline: 0,
    assistant_cant_speak: 1,
    spoken_system_voice: 2
  }

  # {tier, scope, area, text, action label or nil}
  @copy %{
    transcription_switched_clean:
      {:switched, :room, :transcription,
       "Transcription switched to a backup. Nothing was missed.", nil},
    transcription_switched_gap:
      {:switched, :room, :transcription,
       "Transcription switched to a backup. About 1 minute wasn't transcribed.", nil},
    spoken_system_voice:
      {:switched, :room, :assistant, "Spoken replies are using the system voice.", nil},
    assistant_backup:
      {:switched, :room, :assistant, "Meeting Assistant is answering from a backup.", nil},
    connection_relay:
      {:switched, :local, :connection,
       "Your connection is going through a relay. The call continues.", nil},
    transcription_device:
      {:reduced, :local, :transcription,
       "Transcription is running on your device. Accuracy may be lower.", nil},
    video_paused:
      {:reduced, :local, :video, "Your video is paused to keep audio clear.", "Turn back on"},
    connection_weak:
      {:reduced, :local, :connection, "Your connection is weak. Audio only for now.", nil},
    assistant_cant_speak:
      {:reduced, :room, :assistant,
       "Meeting Assistant can't speak right now. Replies appear in chat.", nil},
    transcription_back: {:switched, :room, :transcription, "Transcription is back.", nil},
    transcription_down:
      {:down, :room, :transcription, "Transcription stopped. Audio and video continue.", "Retry"},
    transcription_down_recording:
      {:down, :room, :transcription,
       "Transcription stopped. Audio, video and recording continue.", "Retry"},
    assistant_offline:
      {:down, :room, :assistant, "Meeting Assistant is offline. Ask it in chat instead.", nil},
    camera_unavailable:
      {:down, :local, :video, "Your camera isn't available. Others still hear you.", "Retry"},
    reconnect_failed: {:down, :local, :connection, "Can't reconnect.", "Rejoin"}
  }

  # Transcription first: a transcription degradation is always stated (task
  # 01a223a2 stage 6, review finding F4); the row names up to two pieces.
  @admin_order ~w(transcription_primary livekit transcription_device assistant_runtime assistant_backup media_reach transcription_backup spoken_replies intent_model)a

  @actions %{"Retry" => "retry", "Turn back on" => "turn_back_on", "Rejoin" => "rejoin"}

  @type notice :: %{
          id: atom(),
          key: String.t(),
          tier: :switched | :reduced | :down,
          scope: :room | :local,
          area: atom(),
          text: String.t(),
          action: String.t() | nil,
          action_value: String.t() | nil
        }

  @doc "Every notice id with its line, the action word appended (the canvas form)."
  @spec copy() :: %{atom() => String.t()}
  def copy do
    Map.new(@copy, fn {id, {_tier, _scope, _area, text, action}} ->
      {id, if(action, do: "#{text} #{action}", else: text)}
    end)
  end

  @doc "One notice by id. `since` makes the dismiss key, so a recurrence shows again."
  @spec notice(atom(), DateTime.t() | nil) :: notice()
  def notice(id, since \\ nil) do
    {tier, scope, area, text, action} = Map.fetch!(@copy, id)

    %{
      id: id,
      key: "#{id}:#{since && DateTime.to_unix(since, :millisecond)}",
      tier: tier,
      scope: scope,
      area: area,
      text: text,
      action: action,
      action_value: action && Map.fetch!(@actions, action)
    }
  end

  @doc """
  The notices a room's `Platform.Meetings.ServiceState` reads as, most
  severe first. `opts`: `recording: true` picks the recording wording of
  the transcription-down line.
  """
  @spec notices(map() | nil, keyword()) :: [notice()]
  def notices(state, opts \\ [])
  def notices(nil, _opts), do: []

  def notices(state, opts) when is_map(state) do
    recording? = Keyword.get(opts, :recording, false)

    [
      transcription_notice(Map.get(state, :transcription), recording?),
      spoken_notice(Map.get(state, :spoken_replies)),
      assistant_notice(Map.get(state, :assistant))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq_by(& &1.id)
    |> order()
  end

  defp transcription_notice(%{tier: :switched} = t, _rec) do
    id =
      if Map.get(t, :missed), do: :transcription_switched_gap, else: :transcription_switched_clean

    notice(id, t[:since])
  end

  defp transcription_notice(%{tier: :reduced} = t, _rec),
    do: notice(:transcription_device, t[:since])

  # The server transcriber is gone and every participant's device is about to
  # take over (MeetingServiceHooks starts the recognizers on this state): the
  # device line, not "stopped" (task 01a223a2 stage 6).
  defp transcription_notice(%{tier: :down, reason: :transcriber_absent} = t, _rec),
    do: notice(:transcription_device, t[:since])

  defp transcription_notice(%{tier: :down} = t, true),
    do: notice(:transcription_down_recording, t[:since])

  defp transcription_notice(%{tier: :down} = t, _rec), do: notice(:transcription_down, t[:since])

  defp transcription_notice(%{tier: :normal, recovered_at: %DateTime{} = at}, _rec),
    do: notice(:transcription_back, at)

  defp transcription_notice(_t, _rec), do: nil

  defp spoken_notice(%{tier: :switched} = s), do: notice(:spoken_system_voice, s[:since])

  defp spoken_notice(%{tier: tier} = s) when tier in [:reduced, :down],
    do: notice(:assistant_cant_speak, s[:since])

  defp spoken_notice(_), do: nil

  defp assistant_notice(%{tier: :switched} = a), do: notice(:assistant_backup, a[:since])
  defp assistant_notice(%{tier: :reduced} = a), do: notice(:assistant_cant_speak, a[:since])
  defp assistant_notice(%{tier: :down} = a), do: notice(:assistant_offline, a[:since])
  defp assistant_notice(_), do: nil

  @doc "Severity order: tier, then connection, audio, video, transcription, assistant."
  @spec order([notice()]) :: [notice()]
  def order(notices),
    do:
      Enum.sort_by(
        notices,
        &{Map.fetch!(@tier_rank, &1.tier), Map.fetch!(@area_rank, &1.area),
         Map.get(@tie_rank, &1.id, 9)}
      )

  @doc "The notices the viewer has not dismissed."
  @spec visible([notice()], MapSet.t() | list()) :: [notice()]
  def visible(notices, dismissed) do
    dismissed = MapSet.new(dismissed || [])
    Enum.reject(notices, &MapSet.member?(dismissed, &1.key))
  end

  @doc "The polite/assertive announcement for a tier."
  def aria_live(:down), do: "assertive"
  def aria_live(_tier), do: "polite"

  @doc """
  The tier mark a control carries while its state is reduced or down (a
  switched state leaves none): `:reduced`, `:down` or nil.
  """
  @spec mark_tier(map() | nil) :: :reduced | :down | nil
  def mark_tier(%{tier: :down, reason: :transcriber_absent}), do: :reduced
  def mark_tier(%{tier: tier}) when tier in [:reduced, :down], do: tier
  def mark_tier(_), do: nil

  @doc "The Transcription control's accessible label, stating the condition."
  @spec transcription_label(map() | nil) :: String.t() | nil
  def transcription_label(%{tier: :down, reason: :transcriber_absent}),
    do: "Transcription, running on your device, accuracy may be lower"

  def transcription_label(%{tier: :reduced}),
    do: "Transcription, running on your device, accuracy may be lower"

  def transcription_label(%{tier: :down}), do: "Transcription, stopped"
  def transcription_label(_), do: nil

  @doc "The Meeting Assistant tile's accessible label for a reduced or down state."
  @spec assistant_label(map() | nil) :: String.t() | nil
  def assistant_label(%{tier: :reduced}), do: "Meeting Assistant, can't speak right now"
  def assistant_label(%{tier: :down}), do: "Meeting Assistant, offline"
  def assistant_label(_), do: nil

  @doc "The camera's label while the call is audio-only."
  def camera_audio_only_label, do: "Camera, audio only for now"

  @doc """
  The Install settings row: "Meetings: all working", or the first degraded
  piece of `Platform.Meetings.Readiness.summary/0` in words.
  """
  @spec admin_line(map() | nil) :: String.t()
  def admin_line(%{status: :ok}), do: "Meetings: all working"

  def admin_line(%{pieces: pieces}) when is_map(pieces) do
    phrases =
      @admin_order
      |> Enum.flat_map(fn piece ->
        case Map.get(pieces, piece) do
          %{state: state} when state != :ok -> [admin_phrase(piece, state, pieces)]
          _ -> []
        end
      end)
      |> Enum.uniq()
      |> Enum.take(2)

    case phrases do
      [] -> "Meetings: all working"
      _ -> "Meetings: " <> Enum.join(phrases, "; ")
    end
  end

  def admin_line(_), do: "Meetings: status unknown"

  # The runtime is gone: a backup answers only if one exists (review round 2).
  defp admin_phrase(:assistant_runtime, _state, pieces) do
    case Map.get(pieces, :assistant_backup) do
      %{state: :ok} -> "Meeting Assistant answers from a backup"
      _ -> "Meeting Assistant is offline"
    end
  end

  defp admin_phrase(piece, state, _pieces), do: admin_phrase(piece, state)

  defp admin_phrase(:livekit, _), do: "calls are not set up"
  defp admin_phrase(:media_reach, _), do: "some networks cannot reach calls"
  defp admin_phrase(:transcription_primary, :switched), do: "transcription switched to a backup"

  defp admin_phrase(:transcription_primary, :reduced),
    do: "transcription runs on each person's device"

  defp admin_phrase(:transcription_primary, :missing),
    do: "transcription runs on each person's device"

  defp admin_phrase(:transcription_primary, _), do: "transcription stopped"
  defp admin_phrase(:transcription_backup, _), do: "transcription has no backup"
  defp admin_phrase(:transcription_device, _), do: "device transcription is unavailable"
  defp admin_phrase(:spoken_replies, _), do: "spoken replies use the system voice"
  defp admin_phrase(:assistant_backup, _), do: "Meeting Assistant has no backup"
  defp admin_phrase(:intent_model, _), do: "Meeting Assistant answers only when named"

  # ── Components ─────────────────────────────────────────────────────────

  attr(:id, :string, required: true)
  attr(:notices, :list, default: [], doc: "visible notices, most severe first")
  attr(:all, :list, default: [], doc: "every active notice (Meeting status)")
  attr(:open, :boolean, default: false)
  attr(:class, :string, default: nil)

  @doc """
  The strap and Meeting status together, IN FLOW above a call's control row
  (the tile grid shrinks to make room). Renders an empty wrapper with no
  notice and Meeting status closed.
  """
  def service_area(assigns) do
    ~H"""
    <div
      id={@id}
      data-role="meeting-service-area"
      class={["relative w-full shrink-0 empty:hidden", @class]}
    >
      <.strap :if={@notices != []} id={"#{@id}-strap"} notices={@notices} status_open={@open} />
      <.status_panel :if={@open} id={"#{@id}-status"} notices={@all} open={@open} />
    </div>
    """
  end

  attr(:id, :string, required: true)
  attr(:notices, :list, required: true, doc: "visible notices, most severe first")
  attr(:status_open, :boolean, default: false)

  @doc """
  The one strap: the most severe visible notice, "+N more" opening Meeting
  status, its action, and dismiss. Renders nothing with no notice. Sits IN
  FLOW above the control row and wraps, never truncates.
  """
  def strap(assigns) do
    assigns =
      assigns
      |> assign(:lead, List.first(assigns.notices))
      |> assign(:more, max(length(assigns.notices) - 1, 0))

    ~H"""
    <div
      :if={@lead}
      id={@id}
      data-role="meeting-service-notice"
      data-tier={@lead.tier}
      data-notice={@lead.id}
      data-scope={@lead.scope}
      data-more={@more}
      role="status"
      aria-live={aria_live(@lead.tier)}
      class={[
        "flex w-full shrink-0 flex-wrap items-center gap-x-2 gap-y-1 rounded-field bg-base-100 py-1.5 pr-1 pl-3 text-sm text-base-content",
        "border-l-4",
        strap_tier_class(@lead.tier)
      ]}
    >
      <.tier_icon tier={@lead.tier} />
      <span data-notice-text class="min-w-0 flex-1 break-words">{@lead.text}</span>
      <span class="flex shrink-0 items-center gap-1">
        <button
          :if={@lead.action}
          type="button"
          phx-click="meeting_service_action"
          phx-value-action={@lead.action_value}
          phx-value-key={@lead.key}
          data-role="meeting-service-notice-action"
          class="btn btn-ghost btn-sm min-h-11 px-2 font-semibold text-base-content underline"
        >
          {@lead.action}
        </button>
        <button
          :if={@more > 0}
          type="button"
          phx-click="meeting_status_toggle"
          aria-expanded={to_string(@status_open)}
          aria-controls={"#{@id}-status"}
          data-role="meeting-service-notice-more"
          class="btn btn-ghost btn-sm min-h-11 px-2 font-medium text-base-content"
        >
          +{@more} more
        </button>
        <button
          type="button"
          phx-click="meeting_service_dismiss"
          phx-value-key={@lead.key}
          aria-label="Dismiss"
          data-role="meeting-service-notice-dismiss"
          class="btn btn-ghost btn-sm btn-square min-h-11 min-w-11 text-base-content"
        >
          <span class="hero-x-mark size-4" aria-hidden="true"></span>
        </button>
      </span>
    </div>
    """
  end

  defp strap_tier_class(:switched), do: "border-l-info font-medium"
  defp strap_tier_class(:reduced), do: "border-l-warning font-semibold"
  defp strap_tier_class(:down), do: "border border-l-4 border-error font-semibold"

  attr(:tier, :atom, required: true)
  attr(:class, :string, default: "size-5 shrink-0")

  @doc "The tier icon: information (switched), triangle (reduced), x-in-disc (down)."
  def tier_icon(assigns) do
    ~H"""
    <span
      class={[icon_class(@tier), @class]}
      data-role="meeting-service-tier-icon"
      data-tier={@tier}
      aria-hidden="true"
    >
    </span>
    """
  end

  defp icon_class(:switched), do: "hero-information-circle text-info"
  defp icon_class(:reduced), do: "hero-exclamation-triangle text-warning"
  defp icon_class(:down), do: "hero-x-circle text-error"

  attr(:tier, :atom, default: nil)

  # No background utility on the mark: a hero icon is a mask painted with
  # currentColor through background-color, so a bg class repaints the glyph
  # itself (measured on the stage 4 rig).
  @doc "The small mark on an affected control; nothing for switched or normal."
  def tier_mark(assigns) do
    ~H"""
    <span
      :if={@tier in [:reduced, :down]}
      data-role="meeting-service-mark"
      data-tier={@tier}
      aria-hidden="true"
      class={["absolute -top-0.5 -right-0.5 size-3.5", icon_class(@tier)]}
    >
    </span>
    """
  end

  attr(:tier, :atom, default: nil)
  attr(:label, :string, default: nil)

  @doc """
  The mark inline on a row (the Meeting Assistant in the people list): the
  tier icon plus its condition for screen readers. Nothing for switched.
  """
  def inline_mark(assigns) do
    ~H"""
    <span
      :if={@tier in [:reduced, :down]}
      data-role="meeting-service-mark"
      data-tier={@tier}
      class="inline-flex shrink-0 items-center"
    >
      <span class={["size-3.5", icon_class(@tier)]} aria-hidden="true"></span>
      <span :if={@label} class="sr-only">{@label}</span>
    </span>
    """
  end

  attr(:id, :string, required: true)
  attr(:notices, :list, required: true, doc: "every active notice, most severe first")
  attr(:open, :boolean, default: false)

  @doc """
  Meeting status: every active notice in severity order, word for word. A
  `rounded-box` popover on desktop, a bottom sheet on a phone.
  """
  def status_panel(assigns) do
    ~H"""
    <div
      :if={@open}
      id={@id}
      data-role="meeting-status"
      role="dialog"
      aria-label="Meeting status"
      phx-click-away="meeting_status_toggle"
      phx-window-keydown="meeting_status_toggle"
      phx-key="Escape"
      class={[
        "z-40 border border-edge bg-base-100 p-3 text-sm text-base-content shadow-lg",
        "fixed inset-x-0 bottom-0 rounded-t-box pb-[max(0.75rem,env(safe-area-inset-bottom))]",
        "sm:absolute sm:inset-x-auto sm:right-0 sm:bottom-full sm:mb-2 sm:w-96 sm:rounded-box sm:pb-3"
      ]}
    >
      <div class="mb-2 flex items-center justify-between">
        <h2 class="text-sm font-semibold">Meeting status</h2>
        <button
          type="button"
          phx-click="meeting_status_toggle"
          aria-label="Close"
          class="btn btn-ghost btn-sm btn-square min-h-11 min-w-11"
        >
          <span class="hero-x-mark size-4" aria-hidden="true"></span>
        </button>
      </div>
      <p :if={@notices == []} data-role="meeting-status-empty" class="text-subtle">
        Everything is working.
      </p>
      <ul class="flex flex-col gap-2">
        <li
          :for={notice <- @notices}
          data-role="meeting-status-item"
          data-tier={notice.tier}
          data-notice={notice.id}
          class="flex items-start gap-2"
        >
          <.tier_icon tier={notice.tier} class="mt-0.5 size-4 shrink-0" />
          <span class={[
            "min-w-0 flex-1 break-words",
            notice.tier == :switched && "font-medium",
            notice.tier != :switched && "font-semibold"
          ]}>
            {notice.text}
          </span>
        </li>
      </ul>
    </div>
    """
  end
end
