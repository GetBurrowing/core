defmodule PlatformWeb.Components.UpdateHeldRow do
  @moduledoc """
  The pieces an `update_held` Inbox row adds to the shared row (task 01a24683
  stage 2, held-update notice), used by both `PlatformWeb.Components.InboxItem`
  (desktop) and `PlatformWeb.Inbox.InboxList` (phone).

  The row's hold state comes from `Platform.Inbox.update_hold_states/1`
  (`%{state: :open | :replaced | :applied, last_try}`):

    * the clock glyph is in the `warning` slot while the hold is open, and
      quiet once it is replaced or applied. It is `aria-hidden` and always
      sits beside words;
    * a failed try's sentence (`Platform.Updates.HoldCopy.notice_fault/1`)
      leads the stored body; it is split off and rendered in the `error` slot;
    * the "Open Updates" action shows only while the hold is open. It is a
      sibling of the row's open control, never inside it.
  """

  use Phoenix.Component

  alias Platform.Inbox.Item
  alias Platform.Updates.HoldCopy

  @doc "Whether `hold` is an open hold's state."
  def open?(%{state: :open}), do: true
  def open?(_hold), do: false

  @doc """
  How the row's title fits its slot. An `update_held` title wraps: its N4
  sentence (`Updated on 22 Nov. Nothing more to do.`) is wider than the
  desktop list column (212px) and the phone author slot, and it is the whole
  notice, so a single-line `truncate` cut it mid-sentence (stage 5, e2e case
  7003). Every other kind keeps its single-line `truncate`.
  """
  @spec title_fit(Item.t()) :: String.t()
  def title_fit(%Item{kind: "update_held"}), do: "whitespace-normal break-words"
  def title_fit(_item), do: "truncate"

  @doc "The kind glyph's colour class for an `update_held` row."
  def icon_tone(%Item{kind: "update_held"}, hold), do: if(open?(hold), do: "text-warning")
  def icon_tone(_item, _hold), do: nil

  @doc """
  `{fault, rest}` for a row's body: the failed try's sentence when the stored
  body leads with it, and the rest of the body (nil when empty). Any other row
  is `{nil, body}`.
  """
  @spec split_body(Item.t(), map() | nil) :: {String.t() | nil, String.t() | nil}
  def split_body(%Item{kind: "update_held", body: body}, %{last_try: last_try})
      when is_binary(body) do
    with fault when is_binary(fault) <- HoldCopy.notice_fault(last_try),
         true <- String.starts_with?(body, fault) do
      rest = body |> String.replace_prefix(fault, "") |> String.trim()
      {fault, if(rest == "", do: nil, else: rest)}
    else
      _ -> {nil, body}
    end
  end

  def split_body(%Item{body: body}, _hold), do: {nil, body}

  attr :class, :string, default: nil

  @doc "The Open Updates action (filled `primary`)."
  def open_action(assigns) do
    assigns =
      assign(assigns,
        url: HoldCopy.notice_url(),
        label: HoldCopy.open_label(),
        name: HoldCopy.open_accessible_name()
      )

    ~H"""
    <.link
      navigate={@url}
      aria-label={@name}
      data-role="update-held-open"
      class={[
        "inline-flex min-h-11 items-center rounded-field bg-primary px-4 text-sm font-medium text-primary-content focus-visible-ring",
        @class
      ]}
    >
      {@label}
    </.link>
    """
  end
end
