defmodule PlatformWeb.ChatLive.Partials.SharedChannelSheet do
  @moduledoc """
  The "Shared with <install>" row in a shared channel's details and the sheet
  it opens (task 01a2b37e stage 3): whom mentions that arrive from the other
  install may notify here.

  `shared_channel_sheet/1` renders one of two surfaces from the same assigns,
  like `Partials.AgentsSheet`: `surface={:sheet}`, the phone bottom sheet
  (`lg:hidden`), and `surface={:popover}`, the desktop popover in the details
  panel right under the row.

  EVERY string is in `text/2` and `options/1`, so a wording change is one line.
  None of them says a mention WILL notify: names must match and limits apply.
  The install's name is external text. It comes from `SharedSpaces.peer_label/1`
  and is only ever rendered escaped.

  A choice applies at once, through `PlatformWeb.ChatLive.SharedChannelHooks`.
  The marked choice is always the stored one: while a write is under way the
  chosen row says so, and the mark moves only once it succeeded. The radios are
  `role="radio"` buttons, as on the Notifications page, because a native radio
  would show the click before the server has answered.

  A choice travels as `phx-value-setting`, never `phx-value-value`: the LiveView
  client overwrites the key `value` with the element's own `.value`, which is
  `""` for a button without that attribute. LiveViewTest does not run that code
  (`test/platform_web/phx_value_value_guard_test.exs`).

  A failed save says so right above the attempted choice, where the viewer just
  pressed, with a Retry.

  Palette: `bg-base-100` surface, `active:bg-base-200` pressed rows
  (`lg:hover:` only on the popover), `border-edge` hairlines, text
  `text-base-content` / `text-subtle`. The radio is neutral base-content, never
  primary, with a `border-subtle` ring when unselected.
  """

  use Phoenix.Component

  import PlatformWeb.Components.Sheet, only: [sheet: 1]

  alias PlatformWeb.ChatLive.Partials.DetailsPanel

  # ── the words ─────────────────────────────────────────────────────────

  @doc "Every line but the choices. `install` is the other install's name."
  @spec text(atom(), String.t()) :: String.t()
  def text(:row, install), do: "Shared with #{install}"
  def text(:title, install), do: "Mentions from #{install}"

  def text(:scope, install),
    do:
      "Controls mentions from #{install} to members of this channel. " <>
        "#{install} controls mentions in the other direction."

  def text(:undecided, _install), do: "Nobody has chosen yet, so mentions are off."
  def text(:view_only, _install), do: "Only channel admins can change this."
  def text(:saving, _install), do: "Saving…"
  def text(:current, _install), do: "Current"
  def text(:failed, _install), do: "Couldn't save. The setting hasn't changed."
  def text(:retry, _install), do: "Retry"

  @doc "The choices: `{stored value, label, meaning}`."
  @spec options(String.t()) :: [{String.t(), String.t(), String.t()}]
  def options(install) do
    [
      {"off", "Off", "Mentions from #{install} notify no members of this channel."},
      {"people", "People only",
       "People in this channel can be notified. Their names are shared with #{install}. " <>
         "Agents don't respond."},
      {"people_and_agents", "People and agents",
       "People can be notified, and agents already in this channel can respond. " <>
         "People's and agents' names are shared with #{install}, " <>
         "which can read the agents' answers."}
    ]
  end

  @doc "The row's second line."
  @spec preview(map()) :: String.t()
  def preview(%{chosen?: false}), do: "Mentions: off (not chosen)"
  def preview(%{inbound_mentions: "off"}), do: "Mentions: off"
  def preview(%{inbound_mentions: "people"}), do: "Mentions: people"
  def preview(%{inbound_mentions: "people_and_agents"}), do: "Mentions: people and agents"

  # ── the row ───────────────────────────────────────────────────────────

  attr(:surface, :atom, values: [:sheet, :panel], required: true)
  attr(:role, :string, required: true)
  attr(:state, :map, required: true, doc: "`Peers.shared_channel/2`")
  attr(:click, :any, required: true)

  @doc """
  The details row. Two lines, unlike its neighbours: the install's name can be
  long and the setting must stay readable beside it, at 280px too.
  """
  def shared_channel_row(assigns) do
    ~H"""
    <button type="button" phx-click={@click} data-role={@role} class={row_class(@surface)}>
      <span
        class={["hero-globe-alt shrink-0", if(@surface == :sheet, do: "size-5", else: "size-4")]}
        aria-hidden="true"
      >
      </span>
      <span class="flex min-w-0 flex-1 flex-col">
        <span class="truncate">{text(:row, @state.install)}</span>
        <span class={["truncate text-subtle", if(@surface == :sheet, do: "text-sm", else: "text-xs")]}>
          {preview(@state)}
        </span>
      </span>
    </button>
    """
  end

  defp row_class(:sheet),
    do:
      "flex min-h-11 w-full items-center gap-3 px-4 py-2 text-left text-base text-base-content active:bg-base-200 focus-visible-ring"

  defp row_class(:panel), do: DetailsPanel.paint(:opt)

  # ── the sheet ─────────────────────────────────────────────────────────

  attr(:surface, :atom, values: [:sheet, :popover], required: true)
  attr(:open, :boolean, required: true)
  attr(:state, :any, required: true, doc: "`Peers.shared_channel/2`, or nil")
  attr(:save, :any, required: true, doc: "nil, `{:saving, value}` or `{:failed, value}`")

  def shared_channel_sheet(%{surface: :sheet} = assigns) do
    ~H"""
    <.sheet
      id="shared-channel-sheet"
      open={@open && @state != nil}
      placement={:bottom}
      on_close="shared_channel_close"
      class="shared-channel-sheet lg:hidden"
      handle_close
      swipe_dismiss
    >
      <:title>{if @state, do: text(:title, @state.install)}</:title>
      <div :if={@state} class="flex flex-col pb-2" data-role="shared-channel-body">
        <p class="truncate px-4 pb-1 text-base font-semibold text-base-content" aria-hidden="true">
          {text(:title, @state.install)}
        </p>
        <.body surface={:sheet} state={@state} save={@save} />
      </div>
    </.sheet>
    """
  end

  def shared_channel_sheet(%{surface: :popover} = assigns) do
    ~H"""
    <div
      :if={@open && @state}
      id="shared-channel-popover"
      role="dialog"
      aria-labelledby="shared-channel-popover-title"
      phx-click-away="shared_channel_close"
      phx-window-keydown="shared_channel_close"
      phx-key="Escape"
      class="relative z-10 mx-1 my-1 hidden flex-col rounded-box border border-edge bg-base-100 py-2 shadow lg:flex"
    >
      <p
        id="shared-channel-popover-title"
        class="truncate px-4 pb-1 text-base font-semibold text-base-content"
      >
        {text(:title, @state.install)}
      </p>
      <.body surface={:popover} state={@state} save={@save} />
    </div>
    """
  end

  attr(:surface, :atom, required: true)
  attr(:state, :map, required: true)
  attr(:save, :any, required: true)

  defp body(assigns) do
    assigns =
      assigns
      |> assign(:install, assigns.state.install)
      |> assign(:options, options(assigns.state.install))
      |> assign(:saving, saving(assigns.save))
      |> assign(:failed, failed(assigns.save))

    ~H"""
    <p class="wrap-anywhere px-4 pb-2 text-[13px] text-subtle" data-role="shared-channel-scope">
      {text(:scope, @install)}
    </p>
    <p
      :if={!@state.chosen?}
      class="px-4 pb-2 text-[13px] text-base-content"
      data-role="shared-channel-undecided"
    >
      {text(:undecided, @install)}
    </p>
    <.failure
      :if={@failed && !Enum.any?(@options, &(elem(&1, 0) == @failed))}
      surface={@surface}
      install={@install}
      value={@failed}
      can_change?={@state.can_change?}
    />
    <div
      role="radiogroup"
      aria-label={text(:title, @install)}
      aria-busy={to_string(@saving != nil)}
      class="border-t border-edge pt-2"
      data-role="inbound-mentions-group"
    >
      <%= for {value, label, meaning} <- @options do %>
        <.failure
          :if={@failed == value}
          surface={@surface}
          install={@install}
          value={value}
          can_change?={@state.can_change?}
        />
        <button
          id={"inbound-mentions-option-#{@surface}-#{value}"}
          type="button"
          role="radio"
          aria-checked={to_string(@state.inbound_mentions == value)}
          aria-describedby={"inbound-mentions-#{@surface}-#{value}"}
          disabled={!@state.can_change?}
          phx-click="inbound_mentions_set"
          phx-value-setting={value}
          data-role="inbound-mentions-option"
          data-value={value}
          class={[
            "flex min-h-11 w-full items-start gap-3 px-4 py-2 text-left focus-visible-ring",
            @state.can_change? && press(@surface)
          ]}
        >
          <span
            class={[
              "mt-0.5 flex size-5 shrink-0 items-center justify-center rounded-full border-2",
              ring(@state.inbound_mentions == value)
            ]}
            aria-hidden="true"
          >
            <span
              :if={@state.inbound_mentions == value}
              class="size-2.5 rounded-full bg-base-content"
            >
            </span>
          </span>
          <span class="flex min-w-0 flex-1 flex-col">
            <span class="flex items-baseline gap-2">
              <span class="min-w-0 flex-1 text-[15px] text-base-content">{label}</span>
              <span
                :if={@saving == value}
                class="shrink-0 text-[13px] text-subtle"
                data-role="inbound-mentions-saving"
              >
                {text(:saving, @install)}
              </span>
              <span
                :if={@state.inbound_mentions == value and @saving != value}
                class="shrink-0 text-[13px] text-subtle"
                data-role="inbound-mentions-current"
              >
                {text(:current, @install)}
              </span>
            </span>
            <span
              id={"inbound-mentions-#{@surface}-#{value}"}
              class="wrap-anywhere text-[13px] text-subtle"
            >
              {meaning}
            </span>
          </span>
        </button>
      <% end %>
    </div>
    <p
      :if={!@state.can_change?}
      class="mt-2 border-t border-edge px-4 pt-2 text-[13px] text-subtle"
      data-role="shared-channel-view-only"
    >
      {text(:view_only, @install)}
    </p>
    """
  end

  attr(:surface, :atom, required: true)
  attr(:install, :string, required: true)
  attr(:value, :string, required: true, doc: "the attempted choice, which Retry sends again")
  attr(:can_change?, :boolean, required: true)

  # Right above the choice that failed, so it is where the viewer just pressed.
  defp failure(assigns) do
    ~H"""
    <div
      id={"inbound-mentions-failed-#{@surface}"}
      role="alert"
      class="flex items-center gap-3 px-4"
      data-role="inbound-mentions-failed"
    >
      <span class="hero-exclamation-triangle size-5 shrink-0 text-base-content" aria-hidden="true">
      </span>
      <span class="min-w-0 flex-1 text-[13px] text-base-content">{text(:failed, @install)}</span>
      <button
        :if={@can_change?}
        type="button"
        phx-click="inbound_mentions_set"
        phx-value-setting={@value}
        data-role="inbound-mentions-retry"
        class={[
          "flex min-h-11 shrink-0 items-center rounded-field px-3 text-[15px] font-semibold text-base-content focus-visible-ring",
          press(@surface)
        ]}
      >
        {text(:retry, @install)}
      </button>
    </div>
    """
  end

  defp failed({:failed, value}), do: value
  defp failed(_save), do: nil

  defp saving({:saving, value}), do: value
  defp saving(_save), do: nil

  defp ring(chosen?), do: if(chosen?, do: "border-base-content", else: "border-subtle")

  # Phone rows press; only the desktop popover gets a hover fill.
  defp press(:sheet), do: "active:bg-base-200"
  defp press(:popover), do: "active:bg-base-200 lg:hover:bg-base-200"
end
