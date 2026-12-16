defmodule PlatformWeb.Components.Meetings.InviteControl do
  @moduledoc """
  The invite surface shared by the meeting CREATE sheet and the meeting
  DETAIL panel (task 019fb955-1d7b stage 3, canvas `019fb914-0842`
  revision 20 — the create-sheet frame, the detail panel in frame 1, and
  mobile frames 2 and 3).

  Function components rather than a LiveComponent on purpose: both
  surfaces have to render byte-identical markup, and the two differ only
  in where the state lives. A LiveComponent would have to own that state
  and then be told which of two owners it was standing in for.

  ## The mode flag is not cosmetic

  At create time no `meetings` row exists, so `Meetings.invite_guest/2`
  and friends cannot be called at all — there is nothing to hang an
  invite row off. That is a hard structural difference, not a styling
  one, so it is an explicit `:mode` rather than an inferred nil-check:

  | | `:draft` (create sheet) | `:live` (detail panel) |
  |---|---|---|
  | backing row | none — entries live in a socket assign | a `meeting_invites` row per entry |
  | selecting an option | stages an entry in the list | calls `invite_guest/2` / `invite_user/3` / `invite_external_user/3` |
  | the row's `X` | UNSTAGES (drops from the assign list); nothing is written and nothing is revoked | absent |
  | copy control | absent — no token has been minted, so there is no link to copy | Copy link / New link on guest rows (task 01a19ea6) |
  | guest expiry | absent | the expiry line and its inline select under the name |
  | `Add people` row | absent — the search box is already open above the list | present |
  | event names | `meeting_create_invite_*` | `meeting_invite_*` |
  | Enter in the search box | `meeting_create_invite_commit` | `meeting_invite_commit` |

  ## Enter commits the highlighted option (task 01a192d6)

  The search input carries the `InviteSearchEnter` hook. On Enter it
  prevents the default (which, inside the create sheet's form, would submit
  the whole form) and pushes the mode's `:commit` event with the RAW typed
  value. The server re-resolves that value and stages the option the
  dropdown highlights: the default guest row, or the single candidate.
  With several candidates nothing is staged.

  ## No revoke control, deliberately

  The canvas draws no remove/revoke affordance on ANY invitee row in the
  detail panel (frame 1) or the mobile detail sheet (frame 2). The only
  `X` in any frame is the create sheet's, and that is an unstage.
  `Platform.Meetings.revoke_invite/1` therefore gets no caller here.

  That is also the safe answer to an unresolved product question rather
  than an aesthetic one. `Meetings.recipients_for_meeting/1` falls back
  to the backing space's CHAT PARTICIPANTS when `list_invites/2` returns
  empty, and `list_invites/2` excludes revoked rows — so revoking the
  last invitee WIDENS the notified audience to every human in the space.
  A revoke button shipped before the sponsor rules on that ships the
  widening. Surfaced, not resolved.

  ## The tag is NOT `Invite.kind/1`

  This is the one place the stored model and the rendered model
  genuinely disagree, so the table lives here rather than in a template
  `:if`. `Invite.kind/1` answers "does this row name an account", which
  is two-valued; the canvas draws four tags. Worse, stage 2's
  `invite_external_user/3` deliberately writes an interim row with a
  NULL `user_id` and an `email` for an address that has no account yet —
  `kind/1` calls that `:guest`, and the canvas calls it `external`.

  | `agent` | `user_id` | `external` | `expires_at` | `email` | tag |
  |---|---|---|---|---|---|
  | `true` | — | — | — | — | `:agent` |
  | `false` | set | `true` | — | — | `:external` |
  | `false` | set | `false` | — | — | `:internal` |
  | `false` | `nil` | — | set | — | `:guest` |
  | `false` | `nil` | — | `nil` | set | `:external` (pending grant) |

  Any other shape RAISES naming the shape. There is no catch-all
  defaulting to `:guest`: a mislabelled row is a lie about whether
  someone will need an org grant, and a fallback would file no bug
  report.

  ## Entry contract

  Entries are plain maps built by the calling LiveView (stages 4 and 5),
  not `%Invite{}` structs — the create sheet has no rows to build structs
  from, and `:external` is a property of the user's org membership
  (`org_memberships.external`), which is not on the invite row at all.

    * `:id` — stable identifier for `phx-value-id` and DOM ids. A
      `meeting_invites` id in `:live`, a client-side staging key in
      `:draft`.
    * `:name` — display name.
    * `:subtitle` — `nil`, or one line of STATE: the invitee's address
      for an external, `host` for the host, `meeting producer` for the
      agent row. Never explanation. A live guest row has none: its state
      is the expiry line below.
    * `:expiry` — guest rows only, read with `Map.get`: `nil`, or
      `%{expires_at: DateTime.t(), expired?: boolean, meeting_end?: boolean}`
      (`meeting_end?` is `Meetings.meeting_end_expiry?/2`, which decides
      whether the "Until the meeting ends" choice is offered). Drives the
      expiry line, the select and the Copy link / New link swap.
    * `:user_id`, `:email`, `:expires_at`, `:external`, `:agent` — the
      tag derivation inputs above.
    * `:avatar_url` — passed through to `human_avatar/1`.
    * `:removable` / `:copy_url` — read by `invite_list/1` only, which
      accesses them with `.` so a caller that omits one gets a
      `KeyError` rather than a silently missing control. An expired
      guest row's `:copy_url` is `nil`: it has no live link to copy.

  ## Tag tones — a documented deviation

  The stage text asks for "secondary tint for external, neutral for
  agent". In this theme `--color-secondary` is `oklch(30% 0.01 0)`, a
  grey chromatically indistinguishable from `--chip-neutral`, so the two
  tags would render the same and colour would stop carrying the
  distinction. External is rendered `info` instead — the nearest
  approved slot that stays distinct — and the same slot is used for the
  external OPTION's icon square so the option and the tag it produces
  agree. All four go through `CoreComponents.chip/1` so they stay on the
  approved soft-tint re-skin formula; no raw hex, no daisyUI `badge-*`.

  ## DOM contract

  Every assertable element carries a `data-role` in the
  `meeting-invite-*` namespace, owned by this module. Tests key on those,
  never on a Tailwind class — a class reshuffle must not be able to break
  a test. Where the canvas draws two copies of one string (a long desktop
  form and a short 375px form) BOTH are rendered, split by
  `sm:hidden` / `hidden sm:inline` and distinguished by
  `data-viewport="narrow" | "wide"`, so the row cannot wrap at 375px and
  neither string is quietly dropped.

  Hero icons only, no emoji. Every interactive element is at least a
  44px tap target (`min-h-11`); the two dropdown options are `52px` rows
  below `sm`, per the canvas, where they are a static tappable list
  rather than a floating menu.
  """

  use PlatformWeb, :html

  @tag_keys ~w(agent user_id external expires_at email)a

  # ── Event names are DERIVED FROM `:mode`, not hard-coded ───────────────
  #
  # Both surfaces live in the same LiveView (`PlatformWeb.MeetingLive`), so
  # one shared event name would arrive at one `handle_event/3` clause that
  # could not tell a create-sheet click from a detail-panel click. Rather
  # than have that clause re-derive the mode from socket state — which is
  # the same guess by another name — the mode picks the event, and the two
  # sets of handlers are structurally separate.
  #
  # There is ONE stage event per mode carrying `phx-value-kind`, not three
  # per-option events. The three options differ in what they stage, not in
  # whether they stage, and a caller that handled two of the three would
  # otherwise fail silently on the third.
  @events %{
    draft: %{
      search: "meeting_create_invite_search",
      stage: "meeting_create_invite_stage",
      unstage: "meeting_create_invite_unstage",
      commit: "meeting_create_invite_commit"
    },
    live: %{
      search: "meeting_invite_search",
      stage: "meeting_invite_stage",
      add_people: "meeting_invite_add_people",
      commit: "meeting_invite_commit",
      # Per guest row (task 01a19ea6): move that row's link expiry, or mint
      # a lapsed row a new link. Live only: a draft row has no link yet.
      expiry: "meeting_invite_expiry",
      renew: "meeting_invite_renew"
    },
    # The Edit meeting form (task 01a1b281 stage 3): additions are STAGED
    # like the create sheet's and written only on Save, through
    # `Meetings.update_meeting_for_user/3`, so they get their own events.
    edit: %{
      search: "meeting_edit_invite_search",
      stage: "meeting_edit_invite_stage",
      commit: "meeting_edit_invite_commit"
    }
  }

  @doc """
  The `phx-` event name a control emits in `mode`.

  Raises on a pair no mode owns — `:draft` has no `Add people` row and
  `:live` has no unstage, so asking for one is a template bug, and a
  fallback would wire a live control to an event nothing handles.
  """
  @spec event(atom(), atom()) :: binary()
  def event(mode, name) do
    case @events do
      %{^mode => %{^name => event}} ->
        event

      _ ->
        raise ArgumentError,
              "no #{inspect(name)} event exists in invite mode #{inspect(mode)}"
    end
  end

  @tag_tones %{
    internal: "primary",
    external: "info",
    guest: "warning",
    agent: "neutral"
  }

  @doc """
  The four tag values this surface can render, in the canvas's order.
  """
  @spec tags() :: [atom()]
  def tags, do: [:internal, :external, :guest, :agent]

  @doc """
  Derives an entry's tag. See the moduledoc's table — this is that table.

  Raises `ArgumentError` on an entry missing a derivation input or on a
  row shape no clause covers. Both are bugs in the caller, and a default
  would render one of them as a plausible-looking wrong tag.
  """
  @spec tag(map()) :: :internal | :external | :guest | :agent
  def tag(entry) when is_map(entry) do
    case Enum.reject(@tag_keys, &Map.has_key?(entry, &1)) do
      [] ->
        derive_tag(entry)

      missing ->
        raise ArgumentError,
              "invite entry is missing tag derivation key(s) #{inspect(missing)}; " <>
                "got keys #{inspect(entry |> Map.keys() |> Enum.sort())}"
    end
  end

  defp derive_tag(%{agent: true}), do: :agent

  defp derive_tag(%{agent: false, user_id: user_id, external: true}) when is_binary(user_id),
    do: :external

  defp derive_tag(%{agent: false, user_id: user_id, external: false}) when is_binary(user_id),
    do: :internal

  defp derive_tag(%{agent: false, user_id: nil, expires_at: %DateTime{}}), do: :guest

  defp derive_tag(%{agent: false, user_id: nil, expires_at: nil, email: email})
       when is_binary(email),
       do: :external

  defp derive_tag(entry) do
    raise ArgumentError,
          "no tag derivation covers this invite entry shape: " <>
            "agent=#{inspect(entry.agent)} user_id=#{inspect(entry.user_id)} " <>
            "external=#{inspect(entry.external)} expires_at=#{inspect(entry.expires_at)} " <>
            "email=#{inspect(entry.email)}"
  end

  @doc """
  The label of an invite row's RSVP chip (`meeting_invites.rsvp_status`),
  or nil for a row with no RSVP (a staged draft, the producer row).
  """
  @spec rsvp_label(binary() | nil) :: binary() | nil
  def rsvp_label("invited"), do: "Invited"
  def rsvp_label("accepted"), do: "Accepted"
  def rsvp_label("tentative"), do: "Maybe"
  def rsvp_label("declined"), do: "Declined"
  def rsvp_label(_rsvp), do: nil

  @doc "The chip tone for `rsvp_label/1`."
  @spec rsvp_tone(binary() | nil) :: binary()
  def rsvp_tone("accepted"), do: "success"
  def rsvp_tone("tentative"), do: "warning"
  def rsvp_tone("declined"), do: "error"
  def rsvp_tone(_rsvp), do: "neutral"

  @doc """
  The `CoreComponents.chip/1` tone for a tag. See the moduledoc on why
  `external` is `info` rather than `secondary`.
  """
  @spec tag_tone(atom()) :: binary()
  def tag_tone(tag) when is_map_key(@tag_tones, tag), do: Map.fetch!(@tag_tones, tag)

  # ── invite_control/1 ───────────────────────────────────────────────────

  attr(:mode, :atom, required: true, values: [:draft, :live, :edit])
  attr(:query, :string, default: "")
  attr(:candidates, :list, required: true)
  attr(:email_option, :string, default: nil)
  attr(:target, :any, default: nil)
  attr(:id, :string, default: "meeting-invite-control")
  attr(:dropdown, :atom, default: :floating, values: [:floating, :inline])

  attr(:name, :string,
    default: nil,
    doc: "the search input's form name; the create sheet names it so submit sees the query"
  )

  attr(:placeholder, :string, default: "Name or email")
  attr(:aria_label, :string, default: "Invite someone")

  @doc """
  The search box plus its dropdown.

  `@candidates` and `@email_option` are the two halves of
  `Meetings.resolve_invite_candidates/2`'s return, which that function
  makes mutually exclusive by construction — a query matching a member
  never also offers "invite as external". This template does not re-check
  that: `dropdown/1` dispatches on the candidate list, so there is no
  path that renders both.

  ## `@dropdown` is a geometry decision, and it was measured

  `:floating` is the create sheet's: at `sm` and up the list is absolutely
  positioned over the content below it, which is what a dropdown should do
  inside a roomy modal.

  `:inline` is the DETAIL surface's, and it is not a preference. That
  surface is a capped `overflow-hidden` column whose body is the single
  scroll region, and the control sits at the END of that body. Measured in
  a headless browser at 1440x900 with the body scrolled fully down, a
  FLOATING dropdown was clipped by the panel's cap with its second option —
  `Invite as an external member` — cut off and unreachable at any scroll
  position, because absolute positioning takes it out of the flow the
  scroll height is computed from. Rendered in flow it lengthens the body
  instead, and the body scrolls to it.

  A dropdown whose second option cannot be reached is a fork with one
  prong, which is the whole decision this control exists to present.
  """
  def invite_control(assigns) do
    ~H"""
    <div class="relative" data-role="meeting-invite-control" data-mode={@mode}>
      <%!-- The search is pushed by the InviteSearchEnter hook on every
         `input` event, never by `phx-keyup` (task 01a27b4f): an iOS
         QuickType tap, autocorrect, dictation, paste and autofill change the
         text with no key event, and a keyup-only box read the text with no
         dropdown. `phx-debounce` stays for the enclosing form's own
         `phx-change`, which this box's `input` events still reach. --%>
      <label class="flex items-center gap-2 rounded-lg border border-edge bg-base-100 px-3 min-h-11 focus-within:border-primary focus-within:ring-2 focus-within:ring-primary/20">
        <span class="hero-magnifying-glass size-4 shrink-0 text-subtle" aria-hidden="true"></span>
        <input
          type="text"
          id={"#{@id}-search"}
          data-role="meeting-invite-search"
          class="w-full min-w-0 border-0 bg-transparent p-0 text-sm focus:outline-none focus:ring-0"
          placeholder={@placeholder}
          aria-label={@aria_label}
          autocomplete="off"
          name={@name}
          phx-hook="InviteSearchEnter"
          data-commit-event={event(@mode, :commit)}
          data-search-event={event(@mode, :search)}
          phx-debounce="120"
          phx-target={@target}
          value={@query}
        />
      </label>

      <.dropdown
        candidates={@candidates}
        email_option={@email_option}
        query={@query}
        mode={@mode}
        target={@target}
        dropdown={@dropdown}
      />
    </div>
    """
  end

  # Members present: the two options are structurally ABSENT, not hidden
  # behind an `:if` one edit away from regressing. Offering "invite as
  # external" for someone who already has an account stages a grant
  # instead of the membership they hold.
  defp dropdown(%{candidates: [_ | _]} = assigns) do
    ~H"""
    <div
      class={dropdown_class(@dropdown)}
      data-role="meeting-invite-dropdown"
      data-dropdown-position={@dropdown}
      data-dropdown-kind="candidates"
    >
      <button
        :for={user <- @candidates}
        type="button"
        data-role="meeting-invite-candidate"
        data-user-id={user.id}
        class="flex w-full items-center gap-2.5 border-b border-edge px-3 py-2 text-left last:border-b-0 min-h-[52px] sm:min-h-11 hover:bg-base-200"
        phx-click={event(@mode, :stage)}
        phx-value-kind="user"
        phx-value-id={user.id}
        phx-target={@target}
      >
        <.human_avatar name={user.name || user.email} seed={user.id} size="sm" />
        <span class="min-w-0 flex-1">
          <span
            class="block truncate text-sm font-medium"
            data-role="meeting-invite-candidate-name"
          >
            {user.name || user.email}
          </span>
          <span
            :if={user.name}
            class="block truncate text-xs text-subtle"
            data-role="meeting-invite-candidate-email"
          >
            {user.email}
          </span>
        </span>
      </button>
    </div>
    """
  end

  # Nothing matched and the query is not an address the account schema
  # would accept. A blank query gets no dropdown at all, rather than an
  # empty panel. A typed NAME gets one option: invite that name as a guest
  # with no email (task 01a18d0a-ec37 stage 2), so a guest no longer needs
  # an address to be invited. There is no external option here: an external
  # member is an account-holder, and an account needs an address.
  defp dropdown(%{candidates: [], email_option: nil} = assigns) do
    assigns = assign(assigns, :name, String.trim(assigns.query || ""))

    ~H"""
    <div
      :if={@name != ""}
      class={dropdown_class(@dropdown)}
      data-role="meeting-invite-dropdown"
      data-dropdown-position={@dropdown}
      data-dropdown-kind="guest-name"
    >
      <button
        type="button"
        data-role="meeting-invite-option"
        data-option="guest-name"
        data-default="true"
        class="flex w-full items-center gap-2.5 bg-primary/10 px-3 py-2 text-left min-h-[52px] sm:min-h-11 lg:hover:bg-primary/15"
        phx-click={event(@mode, :stage)}
        phx-value-kind="guest"
        phx-value-name={@name}
        phx-target={@target}
      >
        <span class="flex size-[30px] shrink-0 items-center justify-center rounded-lg bg-warning/15">
          <span class="hero-link size-4 text-warning" aria-hidden="true"></span>
        </span>
        <span class="min-w-0 flex-1">
          <%!-- Copy from design canvas 01a19ea7 r1 (task 01a19ea6 stage 2),
               replacing 01a18d0a's 'Invite "<name>" as a guest'. The host
               hands this link over themselves, so the sub-line says so. --%>
          <span class="block truncate text-sm font-semibold" data-role="meeting-invite-option-title">
            Add guest “{@name}”
          </span>
          <span class="block text-xs text-subtle" data-role="meeting-invite-option-detail">
            you'll share the link
          </span>
        </span>
      </button>
    </div>
    """
  end

  defp dropdown(%{candidates: []} = assigns) do
    ~H"""
    <div
      class={dropdown_class(@dropdown)}
      data-role="meeting-invite-dropdown"
      data-dropdown-position={@dropdown}
      data-dropdown-kind="options"
    >
      <%!-- Row 1 — the highlighted default. The canvas draws this one
           `.hi` with a return-key hint, so the fast path for an address
           that matched nobody is "give them a link". --%>
      <button
        type="button"
        data-role="meeting-invite-option"
        data-option="guest"
        data-default="true"
        class="flex w-full items-center gap-2.5 border-b border-edge bg-primary/10 px-3 py-2 text-left min-h-[52px] sm:min-h-11 hover:bg-primary/15"
        phx-click={event(@mode, :stage)}
        phx-value-kind="guest"
        phx-value-email={@email_option}
        phx-target={@target}
      >
        <span class="flex size-[30px] shrink-0 items-center justify-center rounded-lg bg-warning/15">
          <span class="hero-link size-4 text-warning" aria-hidden="true"></span>
        </span>
        <span class="min-w-0 flex-1">
          <span
            class="block text-sm font-semibold"
            data-role="meeting-invite-option-title"
          >
            Invite as a guest
          </span>
          <span
            class="block text-xs text-subtle"
            data-role="meeting-invite-option-detail"
          >
            <span class="sm:hidden" data-viewport="narrow">Personal link · 24h · no account</span>
            <span class="hidden sm:inline" data-viewport="wide">
              Personal link · expires in 24h · no account
            </span>
          </span>
        </span>
        <kbd class="hidden shrink-0 rounded border border-edge px-1.5 py-0.5 font-mono text-[10px] text-subtle sm:inline-block">
          ⏎
        </kbd>
      </button>

      <%!-- Row 2 — the account-holding path. Costs an org grant, which
           is why it is second and why the detail line says so. --%>
      <button
        type="button"
        data-role="meeting-invite-option"
        data-option="external"
        class="flex w-full items-center gap-2.5 px-3 py-2 text-left min-h-[52px] sm:min-h-11 hover:bg-base-200"
        phx-click={event(@mode, :stage)}
        phx-value-kind="external"
        phx-value-email={@email_option}
        phx-target={@target}
      >
        <span class="flex size-[30px] shrink-0 items-center justify-center rounded-lg bg-info/15">
          <span class="hero-sparkles size-4 text-info" aria-hidden="true"></span>
        </span>
        <span class="min-w-0 flex-1">
          <span
            class="block text-sm font-semibold"
            data-role="meeting-invite-option-title"
          >
            <span class="sm:hidden" data-viewport="narrow">Invite as external member</span>
            <span class="hidden sm:inline" data-viewport="wide">Invite as an external member</span>
          </span>
          <span
            class="block text-xs text-subtle"
            data-role="meeting-invite-option-detail"
          >
            <span class="sm:hidden" data-viewport="narrow">Signs in · needs an org grant</span>
            <span class="hidden sm:inline" data-viewport="wide">
              Signs in as themselves · needs an org grant
            </span>
          </span>
        </span>
      </button>
    </div>
    """
  end

  # `sm:absolute` is the ONLY difference, and it is the one that decides
  # whether the list is clipped by an ancestor's cap. Everything else is
  # shared so the two positions cannot drift in any other respect.
  defp dropdown_class(:inline),
    do: "mt-1 overflow-hidden rounded-lg border border-edge bg-base-100"

  defp dropdown_class(:floating),
    do:
      "mt-1 overflow-hidden rounded-lg border border-edge bg-base-100 " <>
        "sm:absolute sm:z-20 sm:w-full sm:shadow-lg"

  # ── invite_row/1 ───────────────────────────────────────────────────────

  attr(:entry, :map, required: true)
  attr(:mode, :atom, required: true, values: [:draft, :live])
  attr(:removable, :boolean, default: false)
  attr(:copy_url, :string, default: nil)
  attr(:target, :any, default: nil)
  attr(:id_prefix, :string, default: "meeting-invite")
  attr(:time_zone, :string, default: nil)

  @doc """
  One invitee row: avatar, name, optional state sub-line, tag, optional
  trailing control.

  The trailing control is gated on `@mode` as well as on its own attr.
  `:draft` can only unstage and `:live` can only copy, so a caller that
  passes a `copy_url` into a draft row gets no control rather than a
  button that would copy a token nobody minted.

  `@id_prefix` namespaces the copy button's DOM id. It exists because the
  detail surface renders this row TWICE — once in the desktop panel, once
  in the mobile sheet — and the copy button carries `phx-hook`, which
  LiveView keys by id. Two elements sharing one id means one of the two
  hooks never mounts and that button silently copies nothing. The default
  keeps the single-instance create sheet unchanged.

  ## Guest rows in `:live` (task 01a19ea6 stage 2)

  A guest row's entry carries `:expiry` (`%{expires_at, expired?,
  meeting_end?}`, read with `Map.get` because only guest rows have it).
  With it the row gets, under the name, the expiry line ("Link works until
  Wed 4 Nov, 21:00" in `@time_zone`, or UTC suffixed "UTC" when the
  surface has no zone) and an inline select of the three choices, and the
  primary slot holds Copy link. An EXPIRED row reads "Link expired", has
  no select and no copy URL, and its primary slot is New link instead.
  """
  def invite_row(assigns) do
    expiry = if assigns.mode == :live, do: Map.get(assigns.entry, :expiry)

    email_failed = assigns.mode == :live and Map.get(assigns.entry, :email_failed) == true

    assigns =
      assigns
      |> assign(:tag, tag(assigns.entry))
      |> assign(:expiry, expiry)
      |> assign(:email_failed, email_failed)
      |> assign(
        :email_failed_url,
        email_failed && (assigns.copy_url || Map.get(assigns.entry, :share_url))
      )

    ~H"""
    <div
      class="mb-1.5 flex flex-wrap items-center gap-x-2 gap-y-0.5 rounded-lg border border-edge bg-base-200/40 px-2 py-1.5 min-h-11"
      data-role="meeting-invite-row"
      data-entry-id={@entry.id}
      data-tag={@tag}
    >
      <%!-- Every entry builder sets `:agent`, and exactly one row is ever true:
           the meeting producer from `MeetingLive.producer_rows/0`. It was going
           through `human_avatar/1` like everyone else, which gave the producer
           two initials over the seeded human palette — the agent branch was the
           last place in the roster where an agent still wore a human's face. --%>
      <.agent_avatar
        :if={@entry.agent}
        name={@entry.name}
        avatar_url={@entry.avatar_url}
        size="sm"
        class="shrink-0"
      />
      <.human_avatar
        :if={!@entry.agent}
        name={@entry.name}
        avatar_url={@entry.avatar_url}
        seed={@entry.id}
        size="sm"
        class="shrink-0"
      />

      <span class="min-w-0 flex-1">
        <span class="block truncate text-sm font-medium" data-role="meeting-invite-row-name">
          {@entry.name}
        </span>
        <span
          :if={@entry.subtitle}
          class="block truncate text-[11px] text-subtle"
          data-role="meeting-invite-row-subtitle"
        >
          {@entry.subtitle}
        </span>
      </span>

      <.chip
        :if={Map.get(@entry, :ring_state)}
        tone="warning"
        class="shrink-0 text-[10px]"
        data-role="invite-ring-state"
      >
        {Map.get(@entry, :ring_state)}
      </.chip>

      <.chip
        :if={rsvp_label(Map.get(@entry, :rsvp))}
        tone={rsvp_tone(Map.get(@entry, :rsvp))}
        class="shrink-0 text-[10px]"
        data-role="meeting-invite-rsvp"
        data-rsvp={Map.get(@entry, :rsvp)}
      >
        {rsvp_label(Map.get(@entry, :rsvp))}
      </.chip>

      <.chip
        tone={tag_tone(@tag)}
        class="shrink-0 font-mono text-[10px]"
        data-role="meeting-invite-tag"
      >
        {@tag}
      </.chip>

      <button
        :if={@mode == :draft and @removable}
        type="button"
        data-role="meeting-invite-unstage"
        data-entry-id={@entry.id}
        class="flex shrink-0 items-center justify-center rounded-lg text-subtle min-h-11 min-w-11 hover:bg-base-300 hover:text-base-content"
        aria-label={"Remove #{@entry.name}"}
        title="Remove"
        phx-click={event(@mode, :unstage)}
        phx-value-id={@entry.id}
        phx-target={@target}
      >
        <span class="hero-x-mark size-4" aria-hidden="true"></span>
      </button>

      <%!-- A live row with a link but no expiry map (no caller builds one
           today) keeps a plain Copy link here. Guest rows carry `:expiry`,
           and their action sits under the expiry line instead. --%>
      <.copy_link
        :if={@mode == :live && @copy_url && is_nil(@expiry)}
        entry={@entry}
        copy_url={@copy_url}
        id_prefix={@id_prefix}
      />

      <%!-- The invite email did not go (task 01a1a933 stage 4): a persistent
           line marked with the warning slot's icon, never a toast, on its own line under the
           name (`basis-full`), with a Copy link so the host can send the link
           themselves. Its copy button carries its own id prefix, so it never
           shares a DOM id with a guest row's Copy link. --%>
      <div
        :if={@email_failed}
        class="flex basis-full min-w-0 flex-wrap items-center gap-x-2 gap-y-1 pl-8"
        data-role="meeting-invite-email-failed"
        data-entry-id={@entry.id}
      >
        <span class="flex min-w-0 items-start gap-1 text-xs">
          <%!-- The warning slot carries the icon; the sentence stays body text
               (the room palette guard keeps status hues off text). --%>
          <span
            class="hero-exclamation-triangle mt-px size-4 shrink-0 text-warning"
            aria-hidden="true"
          >
          </span>
          <span class="min-w-0" data-role="meeting-invite-email-failed-text">
            Email not sent. Share the link instead.
          </span>
        </span>
        <.copy_link
          :if={@email_failed_url}
          entry={@entry}
          copy_url={@email_failed_url}
          id_prefix={"#{@id_prefix}-mail"}
        />
      </div>

      <.guest_expiry
        :if={@expiry}
        entry={@entry}
        expiry={@expiry}
        copy_url={@copy_url}
        time_zone={@time_zone}
        target={@target}
        id_prefix={@id_prefix}
      />
    </div>
    """
  end

  # The row's primary action (canvas 01a19ea7: the signature element).
  # `phx-update="ignore"` so a re-render cannot patch the server's "Copy
  # link" back over the hook's "Copied" (the same reason as
  # `human_invite_result/1`); the success colour keys on the hook's
  # `copy-copied` CLASS, which LiveView leaves alone on an ignored element.
  # The id carries the entry id, so a renewed row is a new element and never
  # copies a stale link. The hidden `aria-live` region beside it is what the
  # hook writes "Link copied" into.
  attr(:entry, :map, required: true)
  attr(:copy_url, :string, required: true)
  attr(:id_prefix, :string, required: true)

  defp copy_link(assigns) do
    ~H"""
    <button
      type="button"
      id={"#{@id_prefix}-copy-#{@entry.id}"}
      phx-hook="CopyToClipboard"
      phx-update="ignore"
      data-clipboard-text={@copy_url}
      data-copied-label="Copied"
      data-copy-status-target={"#{@id_prefix}-copy-status-#{@entry.id}"}
      data-role="meeting-invite-copy"
      data-entry-id={@entry.id}
      class="flex shrink-0 items-center justify-center rounded-lg bg-primary px-3 text-sm font-medium text-primary-content min-h-11 min-w-11 lg:hover:bg-primary/90 phx-click-loading:opacity-60 [&.copy-copied]:bg-success [&.copy-copied]:text-success-content"
      aria-label={"Copy link for #{@entry.name}"}
    >
      Copy link
    </button>
    <span
      id={"#{@id_prefix}-copy-status-#{@entry.id}"}
      class="sr-only"
      aria-live="polite"
      phx-update="ignore"
      data-role="meeting-invite-copy-status"
    >
    </span>
    """
  end

  # The block under a guest's name: the expiry sentence with its inline
  # select, then the row's primary action (Copy link, or New link once
  # expired) beneath it. It spans the wrapping row, indented past the
  # avatar, so the NAME line above holds only the name and its chip: the
  # action never takes width from the name (the brand rule 01a18d0a's rail
  # review enforced), and at 375px the sentence wraps rather than truncating.
  # Neutral `text-subtle`, never the action colour (canvas palette rule 1).
  #
  # The select has no stored choice: a disabled, selected prompt comes
  # first so picking ANY option fires `change`, and the form's id carries
  # the row's `expires_at`, so after a change the form is a new element and
  # the select is back on its prompt.
  attr(:entry, :map, required: true)
  attr(:expiry, :map, required: true)
  attr(:copy_url, :string, default: nil)
  attr(:time_zone, :string, default: nil)
  attr(:target, :any, default: nil)
  attr(:id_prefix, :string, required: true)

  defp guest_expiry(assigns) do
    assigns =
      assign(
        assigns,
        :form_id,
        "#{assigns.id_prefix}-expiry-form-#{assigns.entry.id}-" <>
          Integer.to_string(DateTime.to_unix(assigns.expiry.expires_at))
      )

    ~H"""
    <div
      class="flex w-full min-w-0 flex-col items-start gap-1 pl-8"
      data-role="meeting-invite-expiry"
      data-entry-id={@entry.id}
      data-expired={to_string(@expiry.expired?)}
    >
      <div class="flex w-full min-w-0 items-center gap-1 text-xs text-subtle">
        <span :if={@expiry.expired?} class="min-w-0" data-role="meeting-invite-expiry-text">
          Link expired
        </span>
        <span :if={!@expiry.expired?} class="min-w-0" data-role="meeting-invite-expiry-text">
          {expiry_sentence(@expiry, @time_zone)}
        </span>
        <form
          :if={!@expiry.expired?}
          id={@form_id}
          class="shrink-0"
          phx-change={event(:live, :expiry)}
          phx-target={@target}
          data-role="meeting-invite-expiry-form"
        >
          <%!-- `invite_id`, not `id`: an input NAMED `id` shadows the form
             element's own id (LiveView warns at compile time). --%>
          <input type="hidden" name="invite_id" value={@entry.id} />
          <select
            id={"#{@form_id}-select"}
            name="choice"
            data-role="meeting-invite-expiry-select"
            aria-label={"Change link expiry for #{@entry.name}"}
            class="w-[5.75rem] min-h-11 cursor-pointer rounded-md border-0 bg-transparent py-0 pl-1 pr-6 text-xs font-medium text-base-content focus:ring-2 focus:ring-primary/20 phx-change-loading:opacity-60"
          >
            <option value="" disabled selected>Change</option>
            <option :if={@expiry.meeting_end?} value="meeting_end">Until the meeting ends</option>
            <option value="hours_24">24 hours</option>
            <option value="days_7">7 days</option>
          </select>
        </form>
      </div>

      <.copy_link
        :if={@copy_url && !@expiry.expired?}
        entry={@entry}
        copy_url={@copy_url}
        id_prefix={@id_prefix}
      />

      <button
        :if={@expiry.expired?}
        type="button"
        data-role="meeting-invite-renew"
        data-entry-id={@entry.id}
        class="flex shrink-0 items-center justify-center rounded-lg bg-primary px-3 text-sm font-medium text-primary-content min-h-11 min-w-11 lg:hover:bg-primary/90 phx-click-loading:opacity-60"
        aria-label={"New link for #{@entry.name}"}
        phx-click={event(:live, :renew)}
        phx-value-id={@entry.id}
        phx-value-choice="meeting_end"
        phx-target={@target}
      >
        New link
      </button>
    </div>
    """
  end

  @doc """
  The sentence on a live guest row's expiry line (task 01a19ea6 stage 2):
  `Link works until Wed 4 Nov, 21:00` in `time_zone`. With no zone, or
  `Etc/UTC`, the time is UTC and says so. When the meeting has no future
  scheduled end and the link lasts no more than the 24-hour fallback, the
  line adds why: `· no scheduled end, 24 hours`. A host who then picks
  7 days gets a plain line, since the fallback no longer explains it.
  """
  @spec expiry_sentence(map(), String.t() | nil) :: String.t()
  def expiry_sentence(%{expires_at: %DateTime{} = at} = expiry, time_zone) do
    {local, suffix} =
      case time_zone do
        zone when zone in [nil, "", "Etc/UTC", "UTC"] ->
          {DateTime.shift_zone!(at, "Etc/UTC"), " UTC"}

        zone ->
          {DateTime.shift_zone!(at, zone), ""}
      end

    base = "Link works until " <> Calendar.strftime(local, "%a %-d %b, %H:%M") <> suffix

    if fallback_expiry?(expiry), do: base <> " · no scheduled end, 24 hours", else: base
  end

  # The fallback note applies only while the link is inside the 24h window
  # the fallback grants (plus a minute of render slack).
  defp fallback_expiry?(%{meeting_end?: false, expires_at: at}),
    do: DateTime.diff(at, DateTime.utc_now(), :second) <= 24 * 3600 + 60

  defp fallback_expiry?(_expiry), do: false

  # ── invite_list/1 ──────────────────────────────────────────────────────

  attr(:entries, :list, required: true)
  attr(:mode, :atom, required: true, values: [:draft, :live])
  attr(:target, :any, default: nil)
  attr(:id_prefix, :string, default: "meeting-invite")
  attr(:time_zone, :string, default: nil)

  @doc """
  The `Invited · N` header, the rows, and — in `:live` only — the
  `Add people` row.

  The `Add people` row replaced a meeting-level toolbar button in the
  canvas precisely so there is no meeting-wide invite affordance
  anywhere; every invite is minted per person.

  Each entry supplies its own `:removable` and `:copy_url`, read with
  `.` so an entry built without them raises rather than rendering a row
  that silently lost its control.
  """
  def invite_list(assigns) do
    ~H"""
    <div data-role="meeting-invite-list" data-mode={@mode}>
      <h4
        class="mb-1.5 text-[10px] font-semibold uppercase tracking-widest text-base-content"
        data-role="meeting-invite-list-header"
      >
        Invited · {length(@entries)}
      </h4>

      <.invite_row
        :for={entry <- @entries}
        entry={entry}
        mode={@mode}
        removable={entry.removable}
        copy_url={entry.copy_url}
        target={@target}
        id_prefix={@id_prefix}
        time_zone={@time_zone}
      />

      <button
        :if={@mode == :live}
        type="button"
        data-role="meeting-invite-add-people"
        class="flex w-full items-center gap-2 rounded-lg border border-dashed border-edge px-2 py-1.5 text-left text-sm font-medium text-base-content min-h-11 lg:hover:bg-primary/5"
        phx-click={event(@mode, :add_people)}
        phx-target={@target}
      >
        <span class="hero-plus size-4 shrink-0 text-primary" aria-hidden="true"></span>
        <span>Add people</span>
      </button>
    </div>
    """
  end

  # ── human_invite/1 (task 01a18d0a-ec37 stage 2) ────────────────────────

  attr(:state, :map,
    required: true,
    doc: """
    `PlatformWeb.ChatLive.MeetingHumanInvite.rail_state/2`'s map: `:id`
    (DOM id prefix), `:query`, `:users` (the resolver's `users`),
    `:guest_host?`, `:result` (`nil` or the created guest invite with its
    `:url`, `:name`, `:email_open?`, `:email_error`), `:error` and `:gen`
    (bumped when the field is cleared, so the input is re-keyed and a focused
    field does not keep the invited name).
    """
  )

  @doc """
  The name-first Invite field at the foot of a live call's HUMANS section
  (design canvas `01a18d0b-4f5a`, node md).

  Typing a name opens a list in flow directly under the field: the matching
  members from `Meetings.resolve_invite_candidates/2`, then, ALWAYS LAST and
  set off by a divider, `Invite "<name>" as guest`. The canvas names
  `base-300` for borders; this repo draws borders with `border-edge`
  (`BorderTokenDirectionTest`: base-300 is a fill token here). The guest row
  is rendered from the typed string, not from any query, whenever the
  trimmed query is non-blank and a guest host is configured. So a name that
  matches a member offers both, and an already-invited member (excluded by
  the resolver) or a name matching nobody still offers the guest row.

  The list is IN FLOW at every width, not absolutely positioned. On a phone
  the participant list is already a bottom sheet, and the canvas wants the
  options inline inside it; on desktop the People pane is a scrolling
  column, where an absolutely positioned list is clipped by the pane (see
  `invite_control/1`'s `@dropdown` note, which measured exactly that).

  Choosing the guest row replaces it with a persistent result: the name, an
  info Guest badge, "invited", the full short link in mono with no
  ellipsis, a primary Copy link button and "+ Add email (optional)". It
  stays until dismissed.

  Event names are fixed (`meeting_human_invite_*`) and handled by
  `MeetingHumanInvite` via `MeetingHooks`, on both call surfaces.
  """
  def human_invite(assigns) do
    assigns =
      assigns
      |> assign(:name, String.trim(assigns.state.query || ""))
      |> assign(:prefix, "#{assigns.state.id}-human-invite")

    ~H"""
    <div class="mt-1.5 px-2" data-role="meeting-human-invite" id={@prefix}>
      <form
        id={"#{@prefix}-form"}
        phx-change="meeting_human_invite_search"
        phx-submit="meeting_human_invite_search"
        autocomplete="off"
      >
        <label class="flex min-h-11 items-center gap-2 rounded-lg border border-edge bg-base-100 px-2.5 focus-within:border-primary focus-within:ring-2 focus-within:ring-primary/20">
          <span class="hero-plus size-4 shrink-0 text-subtle" aria-hidden="true"></span>
          <span class="shrink-0 text-sm font-medium text-base-content">Invite</span>
          <input
            type="text"
            name="query"
            id={"#{@prefix}-search-#{Map.get(@state, :gen, 0)}"}
            data-role="meeting-human-invite-search"
            value={@state.query}
            placeholder="Type a name…"
            aria-label="Invite someone by name"
            autocomplete="off"
            phx-debounce="120"
            class="w-full min-w-0 border-0 bg-transparent p-0 text-sm text-base-content focus:outline-none focus:ring-0"
          />
        </label>
      </form>

      <p
        :if={@state.error}
        class="mt-1 flex items-center gap-1.5 text-xs text-base-content"
        data-role="meeting-human-invite-error"
        role="alert"
      >
        <span class="hero-exclamation-circle size-4 shrink-0 text-error" aria-hidden="true"></span>
        <span>{@state.error}</span>
      </p>

      <.human_invite_result :if={@state.result} result={@state.result} prefix={@prefix} />

      <div
        :if={@name != "" and (@state.users != [] or @state.guest_host?)}
        class="mt-1 overflow-hidden rounded-lg border border-edge bg-base-100"
        data-role="meeting-human-invite-dropdown"
      >
        <button
          :for={user <- @state.users}
          type="button"
          data-role="meeting-human-invite-user"
          data-user-id={user.id}
          phx-click="meeting_human_invite_user"
          phx-value-id={user.id}
          class="flex min-h-11 w-full min-w-0 items-center gap-2.5 overflow-hidden px-2.5 py-2 text-left lg:hover:bg-base-200 phx-click-loading:opacity-60"
        >
          <.human_avatar name={user.name || user.email} seed={user.id} size="sm" class="shrink-0" />
          <span class="flex min-w-0 flex-1 items-baseline gap-2">
            <%!-- `shrink-0` so the email truncates FIRST; `max-w-full` plus
                 the ellipsis only for a name too wide for the row on its
                 own, which would otherwise be clipped mid-glyph by the
                 row's `overflow-hidden` with no sign that it was cut. --%>
            <span
              class="max-w-full shrink-0 overflow-hidden text-ellipsis whitespace-nowrap text-sm font-medium text-base-content"
              data-role="meeting-human-invite-user-name"
            >
              {user.name || user.email}
            </span>
            <span
              :if={user.name}
              class="min-w-0 truncate text-xs text-subtle"
              data-role="meeting-human-invite-user-email"
            >
              {user.email}
            </span>
          </span>
        </button>

        <button
          :if={@state.guest_host?}
          type="button"
          data-role="meeting-human-invite-guest"
          phx-click="meeting_human_invite_guest"
          class={[
            "flex min-h-11 w-full min-w-0 items-center gap-2.5 px-2.5 py-2 text-left lg:hover:bg-base-200 phx-click-loading:opacity-60",
            @state.users != [] && "border-t border-edge"
          ]}
        >
          <span class="flex size-8 shrink-0 items-center justify-center rounded-full border border-edge">
            <span class="hero-plus size-4 text-subtle" aria-hidden="true"></span>
          </span>
          <span class="min-w-0 flex-1">
            <span
              class="block truncate text-sm font-medium text-base-content"
              data-role="meeting-human-invite-guest-label"
            >
              Invite "{@name}" as guest
            </span>
            <span class="mt-0.5 flex items-center gap-1.5">
              <.chip
                tone="info"
                class="shrink-0 text-[10px]"
                data-role="meeting-human-invite-guest-badge"
              >
                Guest
              </.chip>
              <span class="text-xs text-subtle">email optional</span>
            </span>
          </span>
        </button>
      </div>
    </div>
    """
  end

  attr(:result, :map, required: true)
  attr(:prefix, :string, required: true)

  defp human_invite_result(assigns) do
    ~H"""
    <div
      class="mt-1 rounded-lg border border-edge bg-base-100 px-2.5 py-2"
      data-role="meeting-human-invite-result"
      data-invite-id={@result.invite.id}
    >
      <div class="flex min-w-0 items-center gap-1.5">
        <span
          class="shrink-0 whitespace-nowrap text-sm font-medium text-base-content"
          data-role="meeting-human-invite-result-name"
        >
          {@result.name}
        </span>
        <.chip tone="info" class="shrink-0 text-[10px]" data-role="meeting-human-invite-result-badge">
          Guest
        </.chip>
        <span class="min-w-0 flex-1 truncate text-xs text-subtle">invited</span>
        <button
          type="button"
          phx-click="meeting_human_invite_dismiss"
          data-role="meeting-human-invite-dismiss"
          aria-label="Dismiss"
          title="Dismiss"
          class="flex min-h-11 min-w-11 shrink-0 items-center justify-center rounded-lg text-subtle lg:hover:bg-base-200"
        >
          <span class="hero-x-mark size-4" aria-hidden="true"></span>
        </button>
      </div>

      <div class="flex flex-wrap items-center gap-2">
        <code
          class="min-w-0 break-all font-mono text-xs text-base-content"
          data-role="meeting-human-invite-link"
        >
          {@result.url}
        </code>
        <%!-- `phx-update="ignore"`: the hook writes "Copied" / "Couldn't
             copy" and `data-copy-state` into this button, and the call rail
             re-renders every second (the agent-activity tick), which patched
             the server's literal "Copy link" straight back over it. Measured
             in a browser: the confirmation was gone before a person could
             read it. The success colour keys on the hook's `copy-copied`
             CLASS, not a `data-` attribute: LiveView still re-syncs and
             strips `data-*` on an ignored element (see
             `assets/js/hooks/copy_to_clipboard.js`). The id carries the
             invite id, so a new invite is a new element and its link is never
             stale. --%>
        <button
          type="button"
          id={"#{@prefix}-copy-#{@result.invite.id}"}
          phx-hook="CopyToClipboard"
          phx-update="ignore"
          data-clipboard-text={@result.url}
          data-copied-label="Copied"
          data-role="meeting-human-invite-copy"
          class="min-h-11 shrink-0 rounded-lg bg-primary px-3 text-sm font-semibold text-primary-content [&.copy-copied]:bg-success [&.copy-copied]:text-success-content"
        >
          Copy link
        </button>
      </div>

      <p
        :if={@result.invite.email}
        class="mt-1 truncate text-xs text-subtle"
        data-role="meeting-human-invite-email-saved"
      >
        {@result.invite.email}
      </p>

      <button
        :if={is_nil(@result.invite.email) and not @result.email_open?}
        type="button"
        phx-click="meeting_human_invite_email_open"
        data-role="meeting-human-invite-add-email"
        class="mt-1 min-h-11 text-left text-sm font-medium text-base-content lg:hover:underline"
      >
        + Add email (optional)
      </button>

      <form
        :if={@result.email_open?}
        id={"#{@prefix}-email-form"}
        phx-submit="meeting_human_invite_email"
        data-role="meeting-human-invite-email-form"
        class="mt-1 flex items-center gap-2"
      >
        <input
          type="text"
          inputmode="email"
          name="email"
          id={"#{@prefix}-email"}
          data-role="meeting-human-invite-email"
          placeholder="name@example.com"
          aria-label="Guest email (optional)"
          autocomplete="off"
          class="min-h-11 w-full min-w-0 rounded-lg border border-edge bg-base-100 px-2.5 text-sm text-base-content focus:border-primary focus:outline-none focus:ring-2 focus:ring-primary/20"
        />
        <button
          type="submit"
          data-role="meeting-human-invite-email-save"
          class="min-h-11 shrink-0 rounded-lg border border-edge px-3 text-sm font-medium text-base-content lg:hover:bg-base-200 phx-submit-loading:opacity-60"
        >
          Save
        </button>
      </form>

      <p
        :if={@result.email_error}
        class="mt-1 flex items-center gap-1.5 text-xs text-base-content"
        data-role="meeting-human-invite-email-error"
        role="alert"
      >
        <span class="hero-exclamation-circle size-4 shrink-0 text-error" aria-hidden="true"></span>
        <span>{@result.email_error}</span>
      </p>
    </div>
    """
  end
end
