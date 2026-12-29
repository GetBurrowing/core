defmodule Platform.Meetings do
  @moduledoc """
  Context for the Meetings domain.

  Manages meeting rooms, participant presence, recordings, and transcription
  backed by LiveKit. Broadcasts presence and recording changes via
  `Platform.Meetings.PubSub`.

  All room/participant/recording functions guard on `enabled?/0` — when
  LiveKit env vars are not set, those functions return
  `{:error, :meetings_disabled}`.

  Transcription functions (transcripts, segments, summaries) do NOT
  require LiveKit to be enabled — they work standalone.
  """

  import Ecto.Query

  alias Platform.Accounts
  alias Platform.Accounts.User
  alias Platform.Access
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Agents.Voice
  alias Platform.Federation
  alias Platform.Federation.RuntimePresence
  alias Platform.Chat
  alias Platform.Chat.ExternalScope
  alias Platform.Chat.SpaceAccess
  alias Platform.Meetings.{Meeting, Participant, Recording, Room, Transcript, Whiteboard}
  alias Platform.Meetings.AgentActivity
  alias Platform.Meetings.CalendarLink
  alias Platform.Meetings.GuestInvite
  alias Platform.Meetings.GuestShortCode
  alias Platform.Meetings.IntentRuntimeAdapter
  alias Platform.Meetings.Invite
  alias Platform.Meetings.Membership
  alias Platform.Meetings.InviteDelivery
  alias Platform.Meetings.InviteMailer
  alias Platform.Meetings.PubSub, as: MeetingsPubSub
  alias Platform.Meetings.SayRegistry
  alias Platform.Meetings.SayTelemetry
  alias Platform.Meetings.SpeakingWindow
  alias Platform.Meetings.TranscriptTelemetry
  alias Platform.Repo
  alias Platform.Tenancy.ExternalGrants
  alias Platform.Tenancy.PendingExternalGrant

  require Logger

  # ── Meeting records (ADR 0042) ────────────────────────────────────────────
  #
  # SLUG READS: there is deliberately NO unscoped slug lookup on this
  # module. `meetings` carries `unique_index(:meetings, [:project_id,
  # :slug])` — a slug is unique per project, NOT globally — so any
  # `Repo.get_by(Meeting, slug: slug)` is both an authorization hole
  # (it crosses org boundaries) and a latent 500 (`get_by/3` raises
  # `Ecto.MultipleResultsError` on more than one match). The public
  # arity-1 `get_meeting_by_slug/1` that used to live here was removed
  # in task 019f9b14 stage 3 for exactly that reason; `meeting_authz_test`
  # and `meetings_test` both assert it cannot come back.
  #
  # Reach for one of these instead:
  #
  #   * `fetch_meeting_for_user/2` — user-facing reads. Scopes the query
  #     to the viewer's orgs in SQL and returns `{:error, :ambiguous}`
  #     rather than guessing when a slug matches in two of them. When the
  #     slug matches nothing and the segment is a UUID it falls back to the
  #     meeting id under the same rule, so `/meetings/<id>` addresses every
  #     meeting, including legacy name-slug ones.
  #   * `get_meeting_by_slug/2` — internal reads with an explicit
  #     `project_id` in hand (e.g. a project-scoped collision check
  #     before moving a meeting). Not an authorization surface; the
  #     caller has already chosen the project. `create_meeting/1` does
  #     NOT read it: a new meeting's slug is its own id, so there is no
  #     check-then-insert step to race.
  #   * `resolve_guest_invite/2` — the guest ingress. Authority is the
  #     signed token, whose payload now carries `meeting_id`; the
  #     slug-only fallback for legacy tokens refuses ambiguous matches
  #     instead of picking one.

  @doc """
  Fetch a meeting by URL segment **as a specific viewer**, scoped to the
  orgs that viewer belongs to. Preloads `:chat_space` on success.

  The segment is looked up as a slug first, exactly as before. Only when the
  slug matches nothing AND the segment is a canonical UUID does it fall back
  to the meeting id, under the same viewer scoping, `deleted_at` filter and
  external check. A new meeting's slug is its id, so the slug path already
  finds it; the fallback is what lets `/meetings/<id>` open a legacy meeting
  whose slug was derived from its name. Slug-first (never id-first) keeps
  every slug result unchanged, `:ambiguous` included, and lets a legacy row
  whose slug happens to be UUID-shaped keep its own link. Every miss on
  either path is `{:error, :not_found}`.

  Returns `{:ok, meeting}`, `{:error, :not_found}`, or `{:error, :ambiguous}`.

  ## Why the context and not an `on_mount` hook

  The check lives here, in `Platform.Meetings`, rather than in a
  `PlatformWeb.LiveAuth` hook. Three reasons:

    1. The predicate needs the meeting row itself — it is the meeting's
       `project_id -> projects.org_id` that gets compared against membership.
       An `on_mount` gate would have to load the meeting to decide and then
       `handle_params/3` would load it again: two queries, two chances to
       drift apart.
    2. An `on_mount` protects exactly one route. This context is what every
       future caller (MCP tool, controller, agent path, LiveComponent)
       reaches for, so the gate is inherited rather than re-derived.
    3. The hook is silently bypassable. `/meetings` and `/meetings/:slug` are
       the same LiveView in the same `live_session :authenticated`. Today the
       index links out with `navigate=`, so a mount hook would re-run — but
       switching that one word to `patch=` stops `on_mount` firing and leaves
       only `handle_params/3`. A gate a one-word template edit disables is
       not a gate.

  ## Semantics

    * A `nil` user — or anything without a binary `:id` — is
      `{:error, :not_found}`. An anonymous mount is never authorized.
    * The org filter is applied **in the query**, not after the fetch, so the
      database is the enforcement point and there is no window in which an
      unauthorized row exists in memory.
    * The read uses `limit: 2` + `Repo.all/1` rather than `Repo.get_by/2`.
      `meetings` carries `unique_index(:meetings, [:project_id, :slug])` —
      slug is unique **per project**, not globally — so `Repo.get_by/2` raises
      `Ecto.MultipleResultsError` as soon as two projects pick the same slug.
      Two rows returns `{:error, :ambiguous}`; a slug-only URL genuinely
      cannot disambiguate and this function will not pick one for you.
    * Root-org **admins** bypass the org-membership filter — see
      `Platform.Chat` and `Platform.Chat.Sidebar` for the same precedent.
      Without it a root operator who is not an explicit member of a tenant org
      would lose access to that tenant's meetings. The ambiguity handling
      still applies to them.

  ## Why this is still hand-rolled, and not `Tenancy.scope/3`

  This is the one viewer-scoping site the tenancy consolidation left on its
  own query, on purpose. The two predicates are NOT the same:

    * here, the bypass is `Tenancy.root_admin?/1` — root membership at
      **admin** role;
    * `Tenancy.visibility/1` bypasses on `Tenancy.root_member?/1` — root
      membership at **any** role, which is strictly wider.

  Every new OIDC signup gets a plain `role: "member"` row in the root org, so
  routing this through the choke point would grant every signed-up user read
  access to every tenant's meetings. Four tests here and in
  `PlatformWeb.MeetingLiveTest` currently assert the opposite, including that
  a denial is indistinguishable from an absent slug.

  The project surface (`Platform.Tasks.list_projects_for_user/2`) already took
  the wider rule. The two surfaces therefore disagree today, and that
  disagreement is a decision someone has to make out loud — reconciling it
  changes who can read what. Do not "finish the consolidation" here by
  swapping the predicate silently.
    * External users are additionally narrowed by
      `Platform.Chat.ExternalScope.visible_space_id?/2` against the meeting's
      bound chat space. That helper is pass-through for non-external scopes,
      so internal users pay nothing. A failing external check returns
      `{:error, :not_found}`, not a distinct error — an external user must not
      learn that the meeting exists.

  ## Honest limit — this is org isolation, not project isolation

  There is no `project_members` table in this codebase. The finest membership
  grain that exists is `org_memberships`. Worse,
  `Platform.Accounts.find_or_create_from_oidc/1` gives **every** new user an
  `org_memberships` row in the root org. So this function does **not**
  create per-project isolation within a single org: every root-org user can
  still read every root-org meeting, by design.

  What it closes is the cross-**org** read — an Initech user reading a
  Vandelay-Ind meeting, an external user reading an internal one, an
  unauthenticated mount reading anything. Per-project ACLs are a separate ADR
  and are deliberately not invented here.
  """
  @spec fetch_meeting_for_user(map() | nil, String.t()) ::
          {:ok, Meeting.t()} | {:error, :not_found} | {:error, :ambiguous}
  def fetch_meeting_for_user(%{id: user_id} = user, segment)
      when is_binary(user_id) and is_binary(segment) do
    root_admin? = Platform.Tenancy.root_admin?(user)

    segment
    |> viewer_meeting_query(user_id, root_admin?)
    |> Repo.all()
    |> case do
      [] -> fetch_meeting_by_id_fallback(user, segment, root_admin?)
      rows -> resolve_viewer_rows(user, rows)
    end
  end

  def fetch_meeting_for_user(_user, _slug), do: {:error, :not_found}

  @doc """
  Fetch a meeting BY ID that `user` may see, under the same viewer rule as
  `list_meetings_for_user/1` (`viewer_listing_query/1`): root-org admins see
  everything, an external user sees the meetings they hold a live invite for,
  and an internal user sees the meetings of their orgs' projects.

  The native app addresses meetings by id (the ids `GET /api/app/meetings`
  lists), so its reads use the listing rule, and a meeting it was shown is a
  meeting it can open. A malformed id, a meeting in another org and a missing
  row all answer `{:error, :not_found}`, so ids are not probeable.
  """
  @spec get_meeting_for_user(map() | nil, term()) :: {:ok, Meeting.t()} | {:error, :not_found}
  def get_meeting_for_user(%{id: user_id} = user, meeting_id) when is_binary(user_id) do
    if Platform.UUID.valid?(meeting_id) do
      user
      |> viewer_listing_query()
      |> where([m], m.id == ^meeting_id)
      |> Repo.one()
      |> case do
        %Meeting{} = meeting -> {:ok, meeting}
        nil -> dm_call_for_member(user_id, meeting_id)
      end
    else
      {:error, :not_found}
    end
  end

  def get_meeting_for_user(_user, _meeting_id), do: {:error, :not_found}

  # The ONE extra clause (task 01a2391c, ADR 0067). The listing rule above
  # leaves every `dm_call` out, root admins included. A DM call is visible
  # to a user iff they are a user participant of its DM space AND
  # `join_permitted?/2` lets them join that space, which is what lets the
  # callee's native join (`Platform.Mobile.NativeCall.join/2`) resolve the
  # id the ring carried. Anyone else, an admin of the same org included, gets
  # the same not_found as a missing id.
  defp dm_call_for_member(user_id, meeting_id) do
    case Repo.one(
           from(m in Meeting,
             where: m.id == ^meeting_id and m.kind == "dm_call" and is_nil(m.deleted_at)
           )
         ) do
      %Meeting{chat_space_id: space_id} = meeting when is_binary(space_id) ->
        if Chat.participant?(space_id, user_id) and join_permitted?(space_id, user_id),
          do: {:ok, meeting},
          else: {:error, :not_found}

      _ ->
        {:error, :not_found}
    end
  end

  # NOT YET on `Tenancy.scope/3`, and deliberately so — see the "Why this is
  # still hand-rolled" section of the moduledoc. The bypass predicate here is
  # `root_admin?/1`; `visibility/1`'s is `root_member?/1`, which is strictly
  # wider. Swapping them is an access change, not a refactor.
  defp viewer_meeting_query(slug, user_id, root_admin?) do
    user_id
    |> viewer_meeting_base_query(root_admin?)
    |> where([m], m.slug == ^slug)
  end

  # The id fallback (task 01a23daf stage 3). Reached ONLY when the slug query
  # matched nothing, so every slug result (including `:ambiguous`) is
  # unchanged, and a legacy row whose slug happens to be UUID-shaped still
  # wins over an id match. The segment must be a canonical UUID first:
  # `m.id` is a UUID column and a malformed value would raise in the cast.
  # Same base query as the slug path, so the viewer rule, `deleted_at` and
  # the external check below cannot drift apart.
  defp fetch_meeting_by_id_fallback(user, segment, root_admin?) do
    if Platform.UUID.valid?(segment) do
      rows =
        user.id
        |> viewer_meeting_base_query(root_admin?)
        |> where([m], m.id == ^segment)
        |> Repo.all()

      resolve_viewer_rows(user, rows)
    else
      {:error, :not_found}
    end
  end

  defp resolve_viewer_rows(_user, []), do: {:error, :not_found}

  defp resolve_viewer_rows(user, [meeting]) do
    if ExternalScope.visible_space_id?(meeting.chat_space_id, Access.Scope.for_user(user)) do
      {:ok, Repo.preload(meeting, :chat_space)}
    else
      {:error, :not_found}
    end
  end

  defp resolve_viewer_rows(_user, [_ | _]), do: {:error, :ambiguous}

  # Both branches leave out `dm_call` rows (ADR 0067): a DM call has no
  # meeting page, so its id or slug must answer not_found here.
  defp viewer_meeting_base_query(_user_id, true = _root_admin?) do
    from(m in Meeting, where: is_nil(m.deleted_at), limit: 2)
    |> Meeting.only_meetings()
  end

  defp viewer_meeting_base_query(user_id, false = _root_admin?) do
    viewer_org_ids = Platform.Tenancy.viewer_org_ids_query(user_id)

    from(m in Meeting,
      join: p in Platform.Tasks.Project,
      on: p.id == m.project_id,
      where: p.org_id in subquery(viewer_org_ids) and is_nil(m.deleted_at),
      limit: 2
    )
    |> Meeting.only_meetings()
  end

  # ── Configuration ─────────────────────────────────────────────────────────

  @doc """
  Returns true when all required LiveKit env vars are set:
  LIVEKIT_URL, LIVEKIT_API_KEY, LIVEKIT_API_SECRET.

  Used to gate the "Join Meeting" button in the UI.
  """
  @spec enabled?() :: boolean()
  def enabled? do
    config = livekit_config()

    is_binary(config[:url]) and config[:url] != "" and
      is_binary(config[:api_key]) and config[:api_key] != "" and
      is_binary(config[:api_secret]) and config[:api_secret] != ""
  end

  @doc """
  Returns the LiveKit connection config, or `nil` when disabled.
  """
  @spec config() :: map() | nil
  def config do
    if enabled?() do
      config = livekit_config()

      %{
        url: config[:url],
        api_key: config[:api_key],
        api_secret: config[:api_secret]
      }
    end
  end

  @doc "Returns the configured LiveKit server URL."
  @spec livekit_url() :: String.t() | nil
  def livekit_url, do: livekit_config()[:url]

  # ── PubSub Topic Helpers ─────────────────────────────────────────────────

  @doc "Returns the PubSub topic for a meeting room: `\"meetings:room:{room_id}\"`."
  @spec meeting_presence_topic(binary()) :: String.t()
  defdelegate meeting_presence_topic(room_id), to: MeetingsPubSub, as: :room_topic

  @doc "Returns the global presence summary topic: `\"meetings:presence_summary\"`."
  @spec meeting_presence_summary_topic() :: String.t()
  defdelegate meeting_presence_summary_topic(), to: MeetingsPubSub, as: :presence_summary_topic

  @doc "Subscribe to presence events for a specific meeting room."
  @spec subscribe_to_room_presence(binary()) :: :ok | {:error, term()}
  defdelegate subscribe_to_room_presence(room_id), to: MeetingsPubSub, as: :subscribe_room

  @doc "Subscribe to the global presence summary topic for sidebar indicators."
  @spec subscribe_to_presence_summary() :: :ok | {:error, term()}
  defdelegate subscribe_to_presence_summary(), to: MeetingsPubSub, as: :subscribe_presence_summary

  # ── Meetings (durable entity, ADR 0042) ──────────────────────────────────
  #
  # The `meetings` table is the persistent meeting record the Meeting
  # LiveView reads from. It is distinct from `meeting_rooms` (ephemeral
  # LiveKit call state, keyed 1:1 to a chat space): a `Meeting` is
  # project-scoped, has a slug + status lifecycle (scheduled → live →
  # ended), and embeds a backing chat space.

  @doc """
  Returns the PubSub topic for a project's meeting lifecycle events:
  `"projects:{project_id}:meetings"`.
  """
  @spec project_meetings_topic(binary()) :: String.t()
  def project_meetings_topic(project_id), do: "projects:#{project_id}:meetings"

  @doc """
  Returns the meta-topic broadcast on whenever a new
  `project_meetings_topic/1` topic gets a first meeting — the cue for
  long-lived subscribers (e.g. `Platform.Agents.MeetingHistorianHandler`)
  to dynamically subscribe to the new project's lifecycle stream so
  meetings created after the subscriber booted don't get missed.
  """
  @spec project_meetings_meta_topic() :: String.t()
  def project_meetings_meta_topic, do: "meetings:projects"

  @doc "Subscribe the calling process to a project's meeting lifecycle events."
  @spec subscribe_to_project_meetings(binary()) :: :ok | {:error, term()}
  def subscribe_to_project_meetings(project_id) do
    Phoenix.PubSub.subscribe(Platform.PubSub, project_meetings_topic(project_id))
  end

  @doc "Subscribe to the meta-topic for new project meetings topics."
  @spec subscribe_to_project_meetings_meta() :: :ok | {:error, term()}
  def subscribe_to_project_meetings_meta do
    Phoenix.PubSub.subscribe(Platform.PubSub, project_meetings_meta_topic())
  end

  @doc """
  Create a durable meeting.

  Required attrs: `:project_id`, `:name`.
  Optional: `:host_participant_id`, `:scheduled_start_at`,
  `:scheduled_end_at`.

  The meeting's `slug` (its `/meetings/<slug>` URL segment) is the
  meeting's own id, minted inside the transaction. It is never derived
  from `:name`, so it is unique across projects by construction, a rename
  never changes it, and creation does no pre-insert slug lookup.

  `:slug` is accepted ONLY to build legacy-shape fixtures in tests (name
  slugs, or one slug held by two projects). Production callers must not
  pass it. An explicit slug is still checked by `Meeting.changeset/2`
  (reserved slugs, per-project uniqueness).

  `:scheduled_start_at` / `:scheduled_end_at` are the meeting's INTENDED
  time, as opposed to the `started_at` / `ended_at` actuals that
  `start_meeting/1` and `end_meeting/1` stamp. They are validated as a pair
  by `Meeting.changeset/2` — both nil or both present with the end strictly
  after the start — and a violation comes back as `{:error, changeset}`,
  rolling back the backing chat space with it.

  Omitting them is a supported state, not a defect: an ad-hoc meeting is one
  that was started but never scheduled, so both columns stay nil for its
  whole life. Nothing here synthesises a missing endpoint from the other —
  a caller that has only a start must choose an explicit end itself.

  Wraps the backing chat-space creation and the meeting insert in a single
  `Repo.transaction/1` — if either fails, neither is persisted. The
  `livekit_room_name` is derived from the meeting id per ADR 0030 room
  naming conventions (`"meeting-{uuid}"`).

  On success, broadcasts `{:meeting_created, meeting}` on the project's
  PubSub topic and returns `{:ok, meeting}`.
  """
  @spec create_meeting(map()) :: {:ok, Meeting.t()} | {:error, Ecto.Changeset.t() | term()}
  def create_meeting(attrs) when is_map(attrs) do
    attrs = normalize_attrs(attrs)
    project_id = attrs[:project_id]
    name = attrs[:name]

    with :ok <- require_present(project_id, :project_id),
         :ok <- require_present(name, :name),
         :ok <- Platform.Tenancy.Lifecycle.ensure_project_writable(project_id) do
      result =
        Repo.transaction(fn ->
          # Generate the meeting id up front so the backing chat space can be
          # given a unique slug. The meeting's own `slug` is only unique within
          # its project; `chat_spaces.slug` is uniqueness-enforced for meeting
          # rows ONLY via the partial unique index `chat_spaces_meeting_slug`
          # (added 2026-06-29 — the older `chat_spaces_unique_slug` is on
          # `(workspace_id, slug)` and does NOT protect NULL-workspace meeting
          # rows). We derive the slug from the freshly-minted UUIDv7 — matching
          # the LiveKit room name convention (`"meeting-{uuid}"`). Without a slug
          # the discussion panel (gated on `@meeting.chat_space.slug`) cannot
          # mount the embedded chat and renders "No discussion bound to this
          # meeting."
          meeting_id = Platform.Types.UUIDv7.generate()
          chat_space_slug = "meeting-#{meeting_id}"

          # The meeting's URL slug is its own id: globally unique by
          # construction, so no dedupe loop and no pre-insert read. An
          # explicit `:slug` exists only for legacy-shape test fixtures.
          slug = explicit_slug(attrs[:slug]) || meeting_id

          # Scope the backing chat space to the project's org, through the same
          # two helpers `create_guest_chat_space/2` uses at `:1232`/`:1245` —
          # not a second derivation of meeting -> project -> org. The meeting
          # row does not exist yet, so `resolve_meeting_org_id/1` is handed the
          # struct it is about to be built from; it reads only `project_id`,
          # and `require_present/2` above has already established that this one
          # is a non-empty binary, so the nil clause is unreachable from here.
          #
          # `maybe_put_org_id/2` DROPS the key when the org does not resolve
          # rather than writing an explicit nil. That is deliberate and must
          # stay: a project with no org still gets its meeting a space. A
          # nil-org space is degraded; a meeting that cannot be created is
          # broken. `ExternalUserScope.system_prefix_fallback/1` keeps carrying
          # those rows, as it does for the `dm-` / `group-` kinds that are
          # cross-org by design and stay nil forever.
          space_attrs =
            %{
              name: name,
              slug: chat_space_slug,
              kind: "meeting",
              metadata: %{"project_id" => project_id}
            }
            |> maybe_put_org_id(resolve_meeting_org_id(%Meeting{project_id: project_id}))

          space =
            case Chat.create_space(space_attrs) do
              {:ok, space} -> space
              {:error, changeset} -> Repo.rollback(changeset)
            end

          meeting_attrs = %{
            project_id: project_id,
            host_participant_id: attrs[:host_participant_id],
            chat_space_id: space.id,
            slug: slug,
            name: name,
            status: "scheduled",
            livekit_room_name: "meeting-#{meeting_id}",
            # The intended-time pair has to be listed here explicitly: this map
            # is a whitelist, not `attrs`, so any key missing from it is
            # silently dropped before the changeset ever sees it. Passing nil
            # for both leaves the ad-hoc path byte-for-byte unchanged, since
            # `cast/3` treats nil for an already-nil field as no change.
            scheduled_start_at: attrs[:scheduled_start_at],
            scheduled_end_at: attrs[:scheduled_end_at],
            # The organizer (task 01a19e7f). Same whitelist rule as above:
            # unlisted, it would be dropped and nobody could ever be the
            # creator of a meeting.
            created_by_user_id: attrs[:created_by_user_id]
          }

          # Notes and the call toggle (task 01a1b8a5 stage 1) are cast by
          # `Meeting.put_event_fields/2`, not the whitelist above, so the
          # ad-hoc and sheet paths that send neither are unchanged.
          changeset =
            %Meeting{}
            |> Meeting.changeset(meeting_attrs)
            |> Meeting.put_event_fields(Map.take(attrs, [:description, :call_enabled]))
            |> Ecto.Changeset.put_change(:id, meeting_id)

          case Repo.insert(changeset) do
            {:ok, meeting} -> meeting
            {:error, changeset} -> Repo.rollback(changeset)
          end
        end)

      case result do
        {:ok, meeting} ->
          Phoenix.PubSub.broadcast(
            Platform.PubSub,
            project_meetings_topic(project_id),
            {:meeting_created, meeting}
          )

          # Announce on the meta-topic so long-lived subscribers can
          # subscribe to the project's lifecycle stream dynamically (the
          # MeetingHistorianHandler subscribes to existing-at-boot topics
          # via `Platform.Tasks.list_projects_unscoped/1` and uses this signal to
          # cover projects whose first meeting is created post-boot).
          Phoenix.PubSub.broadcast(
            Platform.PubSub,
            project_meetings_meta_topic(),
            {:project_meetings_topic_added, project_id}
          )

          {:ok, meeting}

        {:error, _} = error ->
          error
      end
    end
  end

  @doc """
  Get a meeting by ID. Returns `nil` if not found — and also `nil` for a
  malformed id, which reaches here as `trigger_meta[:meeting_id]` off a
  responsibility payload. Platform.UUID.valid?/1, not a bare
  `Ecto.UUID.cast/1`: a bare cast accepts any 16-byte binary and the raise
  lands inside `Repo` regardless.
  """
  @spec get_meeting(term()) :: Meeting.t() | nil
  def get_meeting(id) do
    if Platform.UUID.valid?(id), do: Repo.get(Meeting, id), else: nil
  end

  @doc """
  Return the most-recently-started `live` meeting bound to a chat space,
  or `nil` when the space has no live meeting.

  Meetings link to their backing chat space via `chat_space_id` (see
  `create_meeting/1`). The LiveKit join path (`MeetingHooks.do_join/1`)
  joins the `"space-<chat_space_id>"` room, so the `room_finished` webhook
  resolves the empty room's space id and uses this to find the live meeting
  to end. Returns the newest live meeting (by `started_at`) defensively in
  case more than one is live for the space.
  """
  @spec get_live_meeting_for_space(binary() | nil) :: Meeting.t() | nil
  def get_live_meeting_for_space(space_id) when is_binary(space_id) do
    Meeting
    |> Meeting.only_meetings()
    |> live_in_space(space_id)
  end

  def get_live_meeting_for_space(_space_id), do: nil

  @doc """
  The live `dm_call` (ADR 0067) bound to a DM or group-DM chat space, or nil.

  The same query as `get_live_meeting_for_space/1`, for the other kind.
  `get_live_meeting_for_space/1` never returns a DM call, so every caller of
  it (the call shell, the canvas meeting scope, the inbox dismissal, the
  LiveKit webhook) behaves in a DM exactly as it did before DM calls had a
  row; a caller that wants the DM call asks for it by name.
  """
  @spec get_live_dm_call_for_space(binary() | nil) :: Meeting.t() | nil
  def get_live_dm_call_for_space(space_id) when is_binary(space_id) do
    Meeting
    |> where([m], m.kind == "dm_call")
    |> live_in_space(space_id)
  end

  def get_live_dm_call_for_space(_space_id), do: nil

  @doc """
  Create or reuse the live `dm_call` (ADR 0067) of a DM or group-DM space
  for `caller_user_id` (task 01a2391c stage 2). `{:ok, nil}` for any other
  space kind or with meetings disabled. See `Platform.Meetings.DmCall`.
  """
  @spec ensure_dm_call(binary(), binary(), keyword()) ::
          {:ok, nil} | {:ok, Meeting.t(), :created | :reused} | {:error, term()}
  defdelegate ensure_dm_call(space_id, caller_user_id, opts \\ []),
    to: Platform.Meetings.DmCall,
    as: :ensure

  @doc """
  End every live `dm_call` whose room has been empty for longer than
  `Platform.Meetings.DmCall.stale_grace_seconds/0`; run by the meeting sweep
  tick (`Platform.Meetings.MeetingSweeper`). Returns how many were ended.
  """
  @spec end_stale_dm_calls(DateTime.t()) :: non_neg_integer()
  def end_stale_dm_calls(now \\ DateTime.utc_now()), do: Platform.Meetings.DmCall.end_stale(now)

  defp live_in_space(query, space_id) do
    query
    |> where([m], m.chat_space_id == ^space_id and m.status == "live")
    |> order_by([m], desc: m.started_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  Whether the meeting `id` is still `live`.

  The staleness predicate behind meeting inbox rows: live means the row is
  still actionable. One indexed EXISTS over the same `status == "live"` filter
  `get_live_meeting_for_space/1` uses — no row materialisation.

  A genuinely absent meeting is `false` (nothing left to join). An id we cannot
  resolve at all — a non-binary, or a binary that is not a UUID and so can
  never name a row — is `true`: ambiguity must never dismiss a row, so the
  caller errs toward leaving it in place.
  """
  @spec meeting_live?(binary()) :: boolean()
  def meeting_live?(id) when is_binary(id) do
    case Platform.UUID.cast(id) do
      {:ok, uuid} -> Repo.exists?(from(m in Meeting, where: m.id == ^uuid and m.status == "live"))
      :error -> true
    end
  end

  def meeting_live?(_id), do: true

  @doc """
  Whether a meeting row with `id` exists at all, whatever its status.

  Separates ABSENT from ENDED for `Platform.Inbox.reconcile_for_user/1`.
  `meeting_live?/1` answers `false` for both, and only the second is a positive
  confirmation that an inbox row's subject is dead; a meeting the reconciler
  cannot find at all leaves the row in place.

  One indexed EXISTS on the primary key. Deliberately uncast, matching the
  binary clause of `Platform.Tasks.plan_pending_review?/1`: the only caller
  passes an `inbox_items.source_id`, an `Ecto.UUID` column value.
  """
  @spec meeting_exists?(binary() | term()) :: boolean()
  def meeting_exists?(id) when is_binary(id) do
    Repo.exists?(from(m in Meeting, where: m.id == ^id))
  end

  def meeting_exists?(_id), do: false

  @doc "Get a meeting by its per-project slug. Returns `nil` if not found."
  @spec get_meeting_by_slug(binary(), String.t()) :: Meeting.t() | nil
  def get_meeting_by_slug(project_id, slug) do
    Repo.get_by(Meeting, project_id: project_id, slug: slug)
  end

  @doc "List all meetings for a project, newest first. Soft-deleted meetings are left out."
  @spec list_meetings_for_project(binary()) :: [Meeting.t()]
  def list_meetings_for_project(project_id) do
    Meeting
    |> where([m], m.project_id == ^project_id)
    |> where([m], is_nil(m.deleted_at))
    |> order_by([m], desc: m.inserted_at)
    |> Repo.all()
  end

  @doc """
  List every meeting across all projects, newest first. **Unscoped.**

  The `_unscoped` suffix is the point: this function takes no viewer and
  applies no org filter, so it returns meetings belonging to every org.
  Any surface that renders these rows to a human must resolve
  `Platform.Tenancy.visibility/1` and narrow with
  `Platform.Tenancy.scope/2` (or read through a scoped function such as
  `fetch_meeting_for_user/2`) before rendering. Calling this directly
  from a LiveView leaks foreign-org meeting titles.

  Legitimate unscoped callers exist and are why this is not simply
  deleted: the boot-time PubSub subscribers have no viewer at all.

  Used by the global `/meetings` index LV (no project context in the
  route). That caller is a KNOWN, still-open leak — see the
  `TODO(scope):` marker at its call site. When project-scoped routing
  arrives the index will narrow to `list_meetings_for_project/1`.
  """
  @spec list_all_meetings_unscoped() :: [Meeting.t()]
  def list_all_meetings_unscoped do
    Meeting
    |> Meeting.only_meetings()
    |> where([m], is_nil(m.deleted_at))
    |> order_by([m], desc: m.inserted_at)
    |> Repo.all()
  end

  @doc """
  List the meetings *intended* to happen inside a time window, in intended
  order. This is the query a calendar grid places rows with, so its edges are
  part of its contract:

    * The window is HALF-OPEN — `[from, to)`. A meeting is returned when
      `scheduled_start_at >= from` and `scheduled_start_at < to`. Closed on
      both ends, a meeting sitting exactly on a day boundary would come back
      in BOTH adjacent day columns of a grid rendered by calling this once
      per day.

    * Only `scheduled_start_at` is compared. A meeting is placed by when it
      is meant to START; a long meeting overlapping the window but starting
      before `from` is NOT returned.

    * Rows with `scheduled_start_at IS NULL` — the ad-hoc "started, never
      scheduled" meetings — are excluded by construction, because a `>=`
      comparison against NULL is never true in SQL. That exclusion is
      INTENDED, not an oversight: a meeting with no intended time has no
      cell to sit in. Do not "fix" it with an `or is_nil(m.scheduled_start_at)`;
      `list_all_meetings_unscoped/0` is the query that still sees those rows.

    * Ordering is `asc: scheduled_start_at` — intended time first — with
      `asc: inserted_at` only as a deterministic tiebreak between two
      meetings intended at the same instant. `inserted_at` is never the
      primary sort here; it answers "when was this created", not "when is
      this".

  Options:

    * `:project_id` — when given, narrows to that project. When absent the
      query deliberately spans projects, matching the unscoped
      `meetings(scheduled_start_at)` index.

  ## No viewer scoping

  This function takes no viewer. With no `:project_id` it spans every org,
  so it carries the same hazard as `list_all_meetings_unscoped/0` and its
  calendar caller shares that function's open `TODO(scope):`. It is not
  named `*_unscoped` because `:project_id` makes the narrowed call a
  genuinely bounded read and the suffix would misdescribe it. Any surface
  rendering these rows to a human must resolve `Platform.Tenancy.visibility/1`
  and narrow with `Platform.Tenancy.scope/2` (or pass a `:project_id` the
  viewer is already known to be able to see).
  """
  @spec list_meetings_in_range(DateTime.t(), DateTime.t(), keyword()) :: [Meeting.t()]
  def list_meetings_in_range(%DateTime{} = from, %DateTime{} = to, opts \\ []) do
    Meeting
    |> Meeting.only_meetings()
    |> where([m], m.scheduled_start_at >= ^from and m.scheduled_start_at < ^to)
    |> where([m], is_nil(m.deleted_at))
    |> scope_range_to_project(Keyword.get(opts, :project_id))
    |> order_by([m], asc: m.scheduled_start_at, asc: m.inserted_at)
    |> Repo.all()
  end

  defp scope_range_to_project(query, nil), do: query

  defp scope_range_to_project(query, project_id),
    do: where(query, [m], m.project_id == ^project_id)

  @doc """
  List every meeting `user` may see, newest-created first.

  The viewer-scoped replacement for `list_all_meetings_unscoped/0`: same shape,
  same `desc: inserted_at` ordering, narrowed to the rows this viewer is
  allowed to read. The scoping rule is `viewer_listing_query/1` — one
  definition shared with `list_meetings_in_range_for_user/4` so the index and
  the calendar can never disagree about who sees what.

  A nil, non-map, or id-less viewer answers `[]` — the empty answer, never the
  unscoped one. That is an explicit clause rather than a fallthrough so a
  future edit cannot widen it by accident.
  """
  @spec list_meetings_for_user(term()) :: [Meeting.t()]
  def list_meetings_for_user(%{id: user_id} = user) when is_binary(user_id) do
    user
    |> viewer_listing_query()
    |> order_by([m], desc: m.inserted_at)
    |> Repo.all()
  end

  def list_meetings_for_user(_user), do: []

  @doc """
  List the meetings `user` may see that are *intended* to happen inside a time
  window, in intended order.

  The viewer-scoped replacement for `list_meetings_in_range/3`. Every edge of
  that function's contract is preserved exactly, because a calendar grid places
  rows with it and those edges are pinned by tests:

    * half-open `[from, to)` on `scheduled_start_at`;
    * `scheduled_start_at IS NULL` rows excluded by construction;
    * `asc: scheduled_start_at` with `asc: inserted_at` as the tiebreak;
    * optional `:project_id` narrowing, via the same `scope_range_to_project/2`.

  The only difference is the viewer narrowing in front of them, which is the
  shared `viewer_listing_query/1`. A nil, non-map, or id-less viewer answers
  `[]`, as an explicit clause.
  """
  @spec list_meetings_in_range_for_user(term(), DateTime.t(), DateTime.t(), keyword()) ::
          [Meeting.t()]
  def list_meetings_in_range_for_user(user, from, to, opts \\ [])

  def list_meetings_in_range_for_user(
        %{id: user_id} = user,
        %DateTime{} = from,
        %DateTime{} = to,
        opts
      )
      when is_binary(user_id) do
    query = viewer_listing_query(user)

    query =
      if Keyword.get(opts, :overlap, false) do
        where(
          query,
          [m],
          m.scheduled_start_at < ^to and
            fragment(
              "COALESCE(?, ? + interval '30 minutes')",
              m.scheduled_end_at,
              m.scheduled_start_at
            ) > ^from
        )
      else
        where(query, [m], m.scheduled_start_at >= ^from and m.scheduled_start_at < ^to)
      end

    query
    |> scope_range_to_project(Keyword.get(opts, :project_id))
    |> order_by([m], asc: m.scheduled_start_at, asc: m.inserted_at)
    |> Repo.all()
  end

  def list_meetings_in_range_for_user(_user, _from, _to, _opts), do: []

  # The ONE viewer-scoping rule for meeting LISTINGS, rooted on `Meeting` so
  # every caller composes further `where`/`order_by` against binding `[m]`.
  #
  # Three branches, matching the detail route (`fetch_meeting_for_user/2`)
  # wherever a listing can:
  #
  #   * Root-org ADMIN — everything. The bypass predicate is
  #     `Tenancy.root_admin?/1`, the same one `viewer_meeting_query/3` uses.
  #     NOT `root_member?/1`, which is strictly wider: every OIDC signup gets a
  #     plain `role: "member"` row in the root org, so swapping the predicate
  #     would hand every signed-up user every tenant's meetings. See the
  #     moduledoc's "Why this is still hand-rolled" section.
  #
  #   * External user — the meetings they hold a LIVE INVITE for. Invitation,
  #     not participation, and the distinction is load-bearing in both
  #     directions. Revoking an invite stamps `revoked_at`; it does NOT delete
  #     the meeting's chat participant row, so a participation-keyed listing
  #     would keep showing a revoked invitee their old meetings forever. In the
  #     other direction, an invite that was sent but never used is exactly the
  #     row the invitee needs to see in order to join. Where the two sets
  #     diverge, the invite decides. `invited_to_slug?/2` makes the same
  #     argument for the single-meeting case.
  #
  #   * Internal user — org membership, mirroring `viewer_meeting_query/3`:
  #     join the project and require its `org_id` among the viewer's orgs.
  #
  # Every branch leaves out a soft-deleted meeting (task 01a1b281 stage 2),
  # root admins included: a deleted meeting is gone from every listing and
  # every by-id read that goes through here.
  defp viewer_listing_query(user) do
    user
    |> viewer_listing_base()
    |> where([m], is_nil(m.deleted_at))
  end

  #
  # Every branch also leaves out a `dm_call` (ADR 0067), through
  # `Meeting.only_meetings/1`. The root-admin branch has no join to drop a
  # NULL-project row, and the external branch is keyed on invites, which a
  # DM call's callees hold; the predicate is what keeps a DM call out of
  # /meetings, the calendar and GET /api/app/meetings for both.
  defp viewer_listing_base(user) do
    cond do
      Platform.Tenancy.root_admin?(user) ->
        Meeting.only_meetings(from(m in Meeting))

      Platform.Tenancy.external_user?(user) ->
        from(m in Meeting, where: m.id in subquery(invited_meeting_ids_query(user)))
        |> Meeting.only_meetings()

      true ->
        from(m in Meeting,
          join: p in Platform.Tasks.Project,
          on: p.id == m.project_id,
          where: p.org_id in subquery(Platform.Tenancy.viewer_org_ids_query(user.id))
        )
        |> Meeting.only_meetings()
    end
  end

  @doc """
  The meeting ids this user holds a LIVE invite for, as a subquery-able query
  selecting `meeting_invites.meeting_id`.

  Composed from `active_invite_query/1` — the one place the liveness
  conditions (not expired, not revoked) and the identity clause (`user_id`,
  OR a case-insensitive `email` match when the invite carries no `user_id`)
  are written — so `viewer_listing_query/1`, `Platform.Meetings.Archive`,
  `invited_to_slug?/2` and `invited_to_space?/2` can never drift apart.

  The email disjunct inside it is what makes the invite-an-address-then-they
  -sign-in flow work at all: `Platform.Accounts.ExternalAdmission` never
  backfills `meeting_invites.user_id`, so a listing keyed on `user_id` alone
  would show a freshly admitted external user nothing.

  Public only so the archive can compose the SAME rule rather than clone it.
  Intended for `where: m.id in subquery(...)`, never as a standalone read:
  `IN (subquery)` rather than a join, because an invitee holding two live
  invites to one meeting must produce one row, not two.
  """
  @spec invited_meeting_ids_query(map()) :: Ecto.Query.t()
  def invited_meeting_ids_query(user) do
    user
    |> active_invite_query()
    |> select([i, _m], i.meeting_id)
  end

  @doc """
  "Which tasks did this meeting file?" — the ONE place that rule is written
  (task 01a1694a stage 1). A `dynamic` over the NAMED bindings `:task`
  (`Platform.Tasks.Task`) and `:meeting` (`Platform.Meetings.Meeting`), so
  every reader composes it instead of restating it:

    * `meeting_tasks_query/1` — the meeting briefing builder and its revert
      check;
    * `Platform.Meetings.Archive` — the action-item chip count AND the
      action-item search vector.

  A meeting reaches its tasks by two routes, because the two filers stamp
  different metadata keys (task 01a04e16):

    * **the live arm** — `Platform.Meetings.Candidates.graduate/2` stamps
      `metadata["meeting_id"]`. That stamp names exactly one meeting, so the
      arm is unbounded in time.
    * **the canvas arm** — `Platform.Meetings.Triage.file_tasks_from_canvas/2`
      stamps `metadata["source_canvas_id"]` and no meeting id. The task
      belongs to a meeting when that canvas is a live `chat_canvases` row in
      the meeting's chat space AND the task was inserted at or after the
      meeting's `started_at`. A meeting that never started (nil `started_at`)
      matches no canvas-arm task: `inserted_at >= NULL` is never true.

  There is deliberately no `<= ended_at` cap on the canvas arm: triage is
  the post-meeting reconciliation pass and files AFTER the meeting ends by
  design. The canvas arm is an `EXISTS` rather than a join, so a task
  reachable through several of the meeting's canvases still yields one row.

  Soft-deleted tasks (`deleted_at` set) never match.
  """
  @spec meeting_task_scope() :: Ecto.Query.dynamic_expr()
  def meeting_task_scope do
    dynamic(
      [task: t, meeting: m],
      is_nil(t.deleted_at) and
        (fragment("(? ->> 'meeting_id')", t.metadata) == fragment("?::text", m.id) or
           (t.inserted_at >= m.started_at and
              fragment(
                """
                EXISTS (
                  SELECT 1
                  FROM chat_canvases AS cv
                  WHERE cv.space_id = ? AND cv.deleted_at IS NULL
                    AND (? ->> 'source_canvas_id') = cv.id::text
                )\
                """,
                m.chat_space_id,
                t.metadata
              )))
    )
  end

  @doc """
  The tasks `meeting` filed, as a query over `Platform.Tasks.Task` with the
  named bindings `:task` and `:meeting`. The rule is `meeting_task_scope/0`;
  this only binds it to one meeting.
  """
  @spec meeting_tasks_query(Meeting.t()) :: Ecto.Query.t()
  def meeting_tasks_query(%Meeting{id: id}) do
    from(t in Platform.Tasks.Task,
      as: :task,
      join: m in Meeting,
      as: :meeting,
      on: m.id == ^id,
      where: ^meeting_task_scope()
    )
  end

  @doc """
  The users who attended `meeting`: distinct `meeting_participants.user_id`s
  in the room of the meeting's chat space whose presence overlapped the
  meeting's actual window `[started_at, coalesce(ended_at, now)]`.

  Time-windowed because the room is per chat space and outlives the meeting:
  people can rejoin after it ends, and a rejoin is not attendance.

  Agents (`agent_id` set) and anonymous guests (no `user_id`) are excluded,
  and so is any user who is an EXTERNAL member (role `guest`) of the
  meeting's own org — the org of the meeting's chat space. That last rule is
  a declared deviation from "every human attendee"; it mirrors the insight
  disseminator's `:guest_addressee` refusal, since the Inbox lists only
  mentions to an external viewer.

  Guest status is decided against the meeting's org ONLY, by the
  orchestrator's ruling on task 01a1694a: a member of this org who is a
  guest somewhere else is still an attendee here. A chat space with no org
  (a project with no org) has no org to be a guest of, so nobody is dropped
  on that ground.

  A meeting with a nil `started_at` never ran and has no attendees: `[]`.
  """
  @spec human_attendee_ids(Meeting.t()) :: [binary()]
  def human_attendee_ids(%Meeting{started_at: nil}), do: []

  def human_attendee_ids(%Meeting{chat_space_id: space_id, started_at: started_at} = meeting)
      when is_binary(space_id) do
    until = meeting.ended_at || DateTime.utc_now()

    from(p in Participant,
      join: r in Room,
      on: r.id == p.room_id,
      where: r.space_id == ^space_id,
      where: not is_nil(p.user_id) and is_nil(p.agent_id),
      where: p.joined_at <= ^until,
      where: is_nil(p.left_at) or p.left_at >= ^started_at,
      distinct: true,
      select: p.user_id
    )
    |> Repo.all()
    |> drop_org_guests(space_org_id(space_id))
    |> Enum.sort()
  end

  def human_attendee_ids(%Meeting{}), do: []

  @doc """
  Whether `user_id` is an EXTERNAL member (role `guest`) of `meeting`'s own
  org — the org of its chat space. The same check `human_attendee_ids/1`
  drops attendees by, exposed so the briefing's action path refuses exactly
  the people delivery left out (task 01a1694a stage 3). `false` when the
  space has no org.
  """
  @spec meeting_org_guest?(Meeting.t(), binary()) :: boolean()
  def meeting_org_guest?(%Meeting{chat_space_id: space_id}, user_id)
      when is_binary(space_id) and is_binary(user_id) do
    drop_org_guests([user_id], space_org_id(space_id)) == []
  end

  def meeting_org_guest?(%Meeting{}, _user_id), do: false

  defp space_org_id(space_id) do
    Repo.one(from(s in Platform.Chat.Space, where: s.id == ^space_id, select: s.org_id))
  end

  defp drop_org_guests(user_ids, nil), do: user_ids
  defp drop_org_guests([], _org_id), do: []

  defp drop_org_guests(user_ids, org_id) do
    guests = Platform.Tenancy.external_member_ids(org_id, user_ids)
    Enum.reject(user_ids, &MapSet.member?(guests, &1))
  end

  @doc """
  Was this meeting *meant* to have happened by `now`, and never started?

  This is a REPORT over the `(status, scheduled_start_at, started_at)`
  triple — NOT a state. Nothing writes a `"missed"` status; `@statuses` in
  `Platform.Meetings.Meeting` stays `~w(scheduled live ended)` and
  `Meeting.status_changeset/3` remains its sole writer. "Missed" is a
  question you ask a row, not a thing that happens to it.

  Deriving `status` from the clock instead was considered and rejected: a
  meeting would flip to `"live"` at its scheduled minute with nobody in the
  room, and `MeetingLive.maybe_start_meeting/1` — which pattern-matches
  `%{status: "scheduled"}` to decide whether to start — would never fire
  again. A fourth `"missed"` status was rejected for the same family of
  reasons: it would need a transition rule, a writer and a sweeper, and
  every existing three-way `status_bucket/1` clause would silently funnel it
  into `:upcoming`.

  All four clauses are load-bearing and each excludes a different row:

    * `status == "scheduled"` — a live or ended meeting is never missed.
    * `scheduled_start_at` non-nil — an ad-hoc meeting (no intended time)
      can't be missed, because nothing was ever intended.
    * `scheduled_start_at < now` — a meeting intended for the future is not
      missed yet, it is merely upcoming.
    * `started_at` is nil — a meeting that started is not missed, whatever
      its status column says.

  Clauses 1 and 4 overlap in practice: `start_meeting/1` flips the status
  and stamps `started_at` in a single update, so no row the application
  writes distinguishes them. They are kept separate deliberately, so the
  predicate stays correct against a row that acquired a `started_at` by any
  other path.

  `now` is injectable so callers (and tests) never have to sleep.
  """
  @spec missed?(Meeting.t(), DateTime.t()) :: boolean()
  def missed?(meeting, now \\ DateTime.utc_now())

  def missed?(%Meeting{} = meeting, %DateTime{} = now) do
    meeting.status == "scheduled" and
      not is_nil(meeting.scheduled_start_at) and
      DateTime.compare(meeting.scheduled_start_at, now) == :lt and
      is_nil(meeting.started_at)
  end

  @doc """
  The query counterpart of `missed?/2`: every meeting intended before `now`
  that never started, in intended order.

  Same caveat as `missed?/2` — this is a report, not a state transition. It
  reads rows; it writes nothing, and no row is marked as having been
  reported.

  The `where` clauses mirror `missed?/2` one-for-one so the two cannot drift.
  Note that `not is_nil(m.scheduled_start_at)` is *redundant in SQL*: under
  three-valued logic `NULL < now` is NULL, never true, so the ad-hoc rows are
  already excluded by the comparison alone. It is kept because deleting it
  from the Elixir predicate is a real bug (`DateTime.compare(nil, now)`
  raises), and a reader comparing the two implementations should see the same
  four clauses in the same order rather than having to re-derive the NULL
  semantics.

  Ordering is `asc: scheduled_start_at` — oldest missed intent first, which
  is the order a "you missed these" report wants to read in. Unlike
  `list_meetings_in_range/3` there is no `inserted_at` tiebreak, so two
  meetings intended at the same instant come back in an unspecified order.

  Options:

    * `:project_id` — when given, narrows to that project. When absent the
      query spans projects.
    * `:now` — the instant to compare against, defaulting to
      `DateTime.utc_now/0`. Injectable so tests never sleep.
  """
  @spec list_missed_meetings(keyword()) :: [Meeting.t()]
  def list_missed_meetings(opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)

    Meeting
    |> Meeting.only_meetings()
    |> where([m], m.status == "scheduled")
    |> where([m], not is_nil(m.scheduled_start_at))
    |> where([m], m.scheduled_start_at < ^now)
    |> where([m], is_nil(m.started_at))
    |> where([m], is_nil(m.deleted_at))
    |> scope_range_to_project(Keyword.get(opts, :project_id))
    |> order_by([m], asc: m.scheduled_start_at)
    |> Repo.all()
  end

  @doc """
  Transition a meeting from `scheduled` to `live`, stamping `started_at`.

  `opts[:started_by_user_id]`, when given, is stamped on
  `meetings.started_by_user_id` (task 01a10db7): the user whose join started
  the meeting. Omitted, the column is left as it is.

  Returns `{:error, changeset}` (with an `:status` error) on any illegal
  transition — e.g. starting an already-ended meeting. On success broadcasts
  `{:meeting_started, meeting}` on the project's PubSub topic so the
  meetings index can re-group without a poll.
  """
  @spec start_meeting(Meeting.t(), keyword()) ::
          {:ok, Meeting.t()} | {:error, Ecto.Changeset.t()}
  def start_meeting(%Meeting{} = meeting, opts \\ []) do
    attrs =
      case Keyword.get(opts, :started_by_user_id) do
        user_id when is_binary(user_id) ->
          %{started_at: DateTime.utc_now(), started_by_user_id: user_id}

        _ ->
          %{started_at: DateTime.utc_now()}
      end

    case meeting
         |> Meeting.status_changeset("live", attrs)
         |> Repo.update() do
      {:ok, updated} = ok ->
        broadcast_project_meeting(updated, {:meeting_started, updated})

        # The one user-choice interaction family (`[:burrow, :interaction, ...]`)
        # that usage counts and learned defaults both consume (task 01a1b678
        # stage 2). Usage counts read only the event name.
        :telemetry.execute(
          [:burrow, :interaction, :meeting_started],
          %{count: 1},
          %{meeting_id: updated.id, user_id: Keyword.get(opts, :started_by_user_id)}
        )

        ok

      error ->
        error
    end
  end

  @doc """
  Resume an `ended` meeting: back to `live`, `ended_at` cleared, `started_at`
  kept (task 01a1265f stage 2). See `Meeting.resume_changeset/1`.

  ## The one caller

  `PlatformWeb.MeetingLive`'s `maybe_start_meeting/1`, when somebody joins
  the call from the meeting's own page (auto-join or the lobby's Join). That
  is the only place that knows a join is a rejoin of THIS meeting. Every
  other way into the room (the chat page's Meet button, `join_for_user/3`,
  LiveKit webhooks, the transcriber, the native app) leaves an ended meeting
  ended, so #902's bound in `meeting_id_for_space/2` still keeps an unrelated
  later call from inheriting it.

  Without this, a rejoined meeting stayed ended, `meeting_id_for_space/2`
  resolved its new transcript to nil, and every Ask press in the rejoined
  call closed as nothing heard.

  `opts[:started_by_user_id]` is stamped only when the row has no starter
  yet. A resume does not change who started the meeting.

  ## Why `{:meeting_resumed, meeting}` and not `{:meeting_started, meeting}`

  Measured against every subscriber of `project_meetings_topic/1`:

    * `Platform.Meetings.MeetingNotifier` handles `:meeting_started` by
      pushing "X started a meeting" to the attendees and RINGING invitees.
      Its only guard against a repeat is `mark_notified/1`'s CAS on
      `notified_at`. That stamp is set only if the notifier was running when
      the meeting first started; a row whose `notified_at` is nil (notifier
      down at the time, or a row older than the column) would be announced
      and rung for again just because someone opened its page. A distinct
      tag reaches the notifier's catch-all clause and is ignored whatever
      `notified_at` holds.
    * `Platform.Agents.MeetingHistorianHandler` acts only on `:meeting_ended`
      and ignores both tags. The resumed meeting's SECOND end does fire it
      again; that is a curation of a meeting that now has more in it, under
      the handler's own 15-minute debounce and its default-withheld config.
    * The meetings index (`MeetingLive`'s lifecycle `handle_info/2`) re-queries
      and re-buckets. It is the only subscriber that needs to hear a resume,
      and it lists `:meeting_resumed` beside `:meeting_started`.

  The summarizer is keyed on transcripts and triggered by the LiveKit
  webhook, not by this topic, so it is unaffected by either tag.

  Returns `{:error, changeset}` for anything not `ended`.
  """
  @spec resume_meeting(Meeting.t(), keyword()) ::
          {:ok, Meeting.t()} | {:error, Ecto.Changeset.t()}
  def resume_meeting(%Meeting{} = meeting, opts \\ []) do
    changeset =
      case {meeting.started_by_user_id, Keyword.get(opts, :started_by_user_id)} do
        {nil, user_id} when is_binary(user_id) ->
          meeting
          |> Meeting.resume_changeset()
          |> Ecto.Changeset.put_change(:started_by_user_id, user_id)
          |> Ecto.Changeset.foreign_key_constraint(:started_by_user_id)

        _ ->
          Meeting.resume_changeset(meeting)
      end

    case Repo.update(changeset) do
      {:ok, updated} = ok ->
        broadcast_project_meeting(updated, {:meeting_resumed, updated})

        ok

      error ->
        error
    end
  end

  @doc """
  Atomically claim the right to notify subscribers about this meeting.

  Performs a compare-and-swap on `meetings.notified_at` via
  `UPDATE ... WHERE id = ? AND notified_at IS NULL`. The database
  guarantees at most one caller's update affects a row, so concurrent
  callers race the SQL — exactly one sees `{1, _}` (the winner) and the
  rest see `{0, _}` (already notified). No transaction or advisory lock
  needed.

  Returns:

    * `{:ok, meeting}` — caller WON the race; `meeting.notified_at` is
      stamped to `now`. The caller must fan out the notification.
    * `{:already_notified, meeting}` — somebody else already won; the
      caller must NOT fan out.

  See `Platform.Meetings.MeetingNotifier.handle_info({:meeting_started, _}, _)`
  for the production wire-in. Closes the `:auto_join` race where two
  clients hit the auto-join path for the same scheduled meeting within
  milliseconds and both broadcasts would otherwise pass
  `Meeting.status_changeset/3`'s `scheduled → live` validation.
  """
  @spec mark_notified(Meeting.t()) ::
          {:ok, Meeting.t()} | {:already_notified, Meeting.t()}
  def mark_notified(%Meeting{notified_at: nil} = meeting) do
    now = DateTime.utc_now()

    {count, _} =
      from(m in Meeting,
        where: m.id == ^meeting.id and is_nil(m.notified_at),
        update: [set: [notified_at: ^now]]
      )
      |> Repo.update_all([])

    case count do
      1 -> {:ok, %{meeting | notified_at: now}}
      0 -> {:already_notified, meeting}
    end
  end

  def mark_notified(%Meeting{} = meeting), do: {:already_notified, meeting}

  # ── Per-meeting intent mute (task 019fbaac stage 1) ───────────────────────
  #
  # A hold on the intent classifier for THIS meeting, so a human in a live
  # meeting can stop agents diving in on classified intent without
  # unassigning the org-wide classifier (formerly the `meeting_producer` role) — the only
  # switch that existed before, and which silences every meeting on the
  # platform.
  #
  # The state is a nullable timestamp on `meetings`, not a key in
  # `meeting_rooms.config`: that map is keyed per chat SPACE, so a mute
  # placed in Monday's standup would still be in force next Monday. It is
  # also not ETS on the intent queue, which fails OPEN — `IntentQueue.list/1`
  # returns `[]` when no owner is running, so a queue-owner crash would
  # silently resume the agents. A hold switch must fail closed.

  @doc """
  Place or lift the per-meeting intent mute.

  Accepts a `%Meeting{}` or a meeting id. `muted? == true` stamps
  `intent_muted_at` with `DateTime.utc_now()`; `false` clears it to
  `nil`. Returns `{:ok, meeting}` with the updated row, or
  `{:error, :not_found}` for an unknown or malformed id.

  Re-muting an already-muted meeting does NOT move the timestamp — the
  hold was placed once and the record of when should not drift every
  time somebody clicks a toggle that is already on. It DOES still
  broadcast: a second client that missed the first event needs it, and
  suppressing the duplicate trades a cheap message for a permanently
  wrong badge on somebody else's screen.

  A `%Meeting{}` argument is re-read before the write rather than
  trusted (task 019fbaac stage 2). Callers hold this struct for a long
  time — `PlatformWeb.MeetingLive` loads it once at `handle_params` and
  keeps it in socket assigns for the life of the meeting — so by the
  time somebody clicks the toggle, `meeting.intent_muted_at` is
  whatever it was at mount. Acting on that stale field produced two
  wrong outcomes: unmuting from a struct that already read `nil` built
  an EMPTY changeset, which `Repo.update/1` answers `{:ok, stale}`
  without touching the row — a broadcast saying "unmuted", a badge that
  cleared, and a classifier that stayed muted forever. And re-muting
  from a stale `nil` re-clocked a timestamp the docs above promise not
  to move. One indexed primary-key read on a human-initiated toggle
  buys both invariants back.
  """
  @spec set_intent_muted(Meeting.t() | binary(), boolean()) ::
          {:ok, Meeting.t()} | {:error, term()}
  def set_intent_muted(%Meeting{id: id}, muted?) when is_boolean(muted?) do
    set_intent_muted(id, muted?)
  end

  def set_intent_muted(meeting_id, muted?) when is_boolean(muted?) do
    case get_meeting(meeting_id) do
      %Meeting{} = meeting -> write_intent_mute(meeting, muted?)
      nil -> {:error, :not_found}
    end
  end

  defp write_intent_mute(%Meeting{} = meeting, muted?) do
    muted_at =
      cond do
        not muted? -> nil
        # Already muted: keep the original stamp, don't re-clock it.
        not is_nil(meeting.intent_muted_at) -> meeting.intent_muted_at
        true -> DateTime.utc_now()
      end

    case meeting |> Meeting.intent_mute_changeset(muted_at) |> Repo.update() do
      {:ok, updated} ->
        MeetingsPubSub.broadcast_intent_mute_changed(updated.id, updated.intent_muted_at)
        {:ok, updated}

      {:error, _changeset} = error ->
        error
    end
  end

  # ── Automation mode (task 01a03fba stage 1) ───────────────────────────────

  @automation_modes [:off, :automated]

  @doc """
  The per-meeting automation modes: `:off` and `:automated`.
  """
  @spec automation_modes() :: [atom()]
  def automation_modes, do: @automation_modes

  @doc """
  The meeting's automation mode.

  **This is a reader over `intent_muted_at`, deliberately not a second
  column.** The ticket asks for an off/automated master toggle, and
  `intent_muted_at` already IS one: it is persisted, PubSub-broadcast,
  fail-closed, checked by `IntentDispatcher.do_drain/2` before
  `claim_next/1`, and wired to a toggle in the meeting's intents bar. A
  second column beside it would be a second master switch on the same
  rail, and the interesting question would immediately become which one
  wins when they disagree — a question with no good answer and one that
  a reader of either column alone cannot even see.

  So there is one switch and two vocabularies over it. `:off` is
  "muted": no agent dispatch, and no candidate countdown either.
  `:automated` is the ordinary state.

  Returns `:automated` for an unknown or malformed meeting id, matching
  `intent_muted?/1`'s posture — this is read on hot paths from a
  transcript pump and must not raise there. The countdown's fail-closed
  guarantee is not weakened by that: an unknown meeting has no
  candidates to fire.
  """
  @spec automation_mode(term()) :: :off | :automated
  def automation_mode(meeting_id) do
    if intent_muted?(meeting_id), do: :off, else: :automated
  end

  @doc """
  Set the meeting's automation mode.

  Delegates to `set_intent_muted/2` — see `automation_mode/1` for why
  these are one switch and not two — so it inherits every property that
  toggle already has: the row is re-read before the write, an
  already-`:off` meeting keeps its original stamp rather than re-clocking
  it, and both directions broadcast `intent_mute_changed` so a second
  participant's badge follows.

  Returns `{:ok, meeting}` or `{:error, :not_found}` /
  `{:error, :invalid_mode}`.
  """
  @spec set_automation_mode(Meeting.t() | binary(), :off | :automated) ::
          {:ok, Meeting.t()} | {:error, term()}
  def set_automation_mode(meeting_or_id, mode) when mode in @automation_modes do
    set_intent_muted(meeting_or_id, mode == :off)
  end

  def set_automation_mode(_meeting_or_id, _mode), do: {:error, :invalid_mode}

  # ── Whiteboard (task 019fcfcf stage 1) ────────────────────────────────────

  @doc """
  Returns the meeting's whiteboard row, or `nil` when it has never been
  saved. A meeting with no board is the ordinary starting state, not an
  error — the editor opens on an empty scene.
  """
  @spec get_whiteboard(term()) :: Whiteboard.t() | nil
  def get_whiteboard(meeting_id) do
    if Platform.UUID.valid?(meeting_id) do
      Repo.get_by(Whiteboard, meeting_id: meeting_id)
    else
      nil
    end
  end

  @doc """
  Save a whiteboard scene under optimistic concurrency.

  Returns `{:ok, whiteboard}` with `scene_version` incremented by one,
  `{:error, :stale_version, current}` when `expected_version` is behind
  the stored version, or `{:error, changeset}`.

  ## Why a transaction with a row lock

  v1 is SINGLE-EDITOR — there is no operational transform, no CRDT and
  no element-level merge — so the counter is the whole of the safety
  story and it must not be checkable-then-wrong. Reading the version
  and writing `version + 1` in two statements lets two savers both read
  N and both write N+1, which is exactly the lost update the counter
  exists to catch. The compare and the write therefore happen inside
  one `Repo.transaction/1` with `SELECT ... FOR UPDATE` on the board
  row, so the second saver blocks until the first commits and then
  reads N+1 and is correctly rejected.

  The first-ever save has no row to lock. That race is caught instead
  by `unique_index(:meeting_whiteboards, [:meeting_id])`: the loser
  gets `{:error, changeset}` and retries against a row that now exists.

  A save whose `expected_version` is AHEAD of the stored one is also
  rejected as stale — it describes a state this server never produced,
  and accepting it would let a client dictate the counter.
  """
  @spec upsert_whiteboard_scene(binary(), binary() | nil, map(), integer()) ::
          {:ok, Whiteboard.t()}
          | {:error, :stale_version, Whiteboard.t()}
          | {:error, Ecto.Changeset.t() | :not_found}
  def upsert_whiteboard_scene(meeting_id, user_id, scene, expected_version)
      when is_binary(meeting_id) and is_map(scene) and is_integer(expected_version) do
    result =
      Repo.transaction(fn ->
        case lock_whiteboard(meeting_id) do
          nil ->
            insert_whiteboard(meeting_id, user_id, scene)

          %Whiteboard{scene_version: ^expected_version} = current ->
            update_whiteboard(current, user_id, scene)

          %Whiteboard{} = current ->
            Repo.rollback({:stale_version, current})
        end
      end)

    case result do
      {:ok, %Whiteboard{} = whiteboard} ->
        MeetingsPubSub.broadcast_whiteboard_scene_saved(
          whiteboard.meeting_id,
          whiteboard.scene_version,
          whiteboard.last_edited_by_user_id
        )

        {:ok, whiteboard}

      {:error, {:stale_version, current}} ->
        {:error, :stale_version, current}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp lock_whiteboard(meeting_id) do
    from(w in Whiteboard, where: w.meeting_id == ^meeting_id, lock: "FOR UPDATE")
    |> Repo.one()
  end

  defp insert_whiteboard(meeting_id, user_id, scene) do
    %Whiteboard{}
    |> Whiteboard.changeset(%{
      meeting_id: meeting_id,
      last_edited_by_user_id: user_id,
      scene: scene,
      scene_version: 1
    })
    |> Repo.insert()
    |> unwrap_whiteboard()
  end

  defp update_whiteboard(%Whiteboard{} = current, user_id, scene) do
    current
    |> Whiteboard.changeset(%{
      last_edited_by_user_id: user_id,
      scene: scene,
      scene_version: current.scene_version + 1
    })
    |> Repo.update()
    |> unwrap_whiteboard()
  end

  defp unwrap_whiteboard({:ok, %Whiteboard{} = whiteboard}), do: whiteboard
  defp unwrap_whiteboard({:error, changeset}), do: Repo.rollback(changeset)

  @doc """
  Is the intent classifier muted for this meeting?

  Returns a plain boolean, and returns `false` — never raises — for
  `nil`, a malformed id, and a well-formed id with no row. That
  totality is load-bearing rather than defensive: the caller is
  `Platform.Meetings.IntentClassifier`, a singleton GenServer handling
  transcript chunks for every room on the node. A raise inside `Repo`
  reached from there kills classification for every meeting at once, and
  a transcript chunk whose space has no meeting (`meeting_id: nil`) is
  an ordinary occurrence, not an error.

  Reads the column directly rather than loading the row so the
  per-chunk cost is one indexed primary-key lookup. Deliberately NOT
  cached: a stale cache is a mute that does not take effect
  mid-meeting, which is the one requirement here that cannot be traded
  away.
  """
  @spec intent_muted?(term()) :: boolean()
  def intent_muted?(meeting_id) do
    if Platform.UUID.valid?(meeting_id) do
      from(m in Meeting, where: m.id == ^meeting_id, select: not is_nil(m.intent_muted_at))
      |> Repo.one()
      |> Kernel.==(true)
    else
      false
    end
  end

  @doc """
  Transition a meeting from `live` to `ended`, stamping `ended_at`.

  Returns `{:error, changeset}` on any illegal transition. On success
  broadcasts `{:meeting_ended, meeting}` on the project's PubSub topic
  so the meetings index can re-group without a poll.
  """
  @spec end_meeting(Meeting.t()) :: {:ok, Meeting.t()} | {:error, Ecto.Changeset.t()}
  def end_meeting(%Meeting{} = meeting) do
    case meeting
         |> Meeting.status_changeset("ended", %{ended_at: DateTime.utc_now()})
         |> Repo.update() do
      {:ok, updated} = ok ->
        broadcast_project_meeting(updated, {:meeting_ended, updated})

        # A DM call has no scribe, triage, brief synthesis or briefing canvas
        # (ADR 0067), so it never opens a completion run.
        unless Meeting.dm_call?(updated), do: Platform.Meetings.Completion.resume(updated.id)
        cancel_dm_call_rings(updated)
        ok

      error ->
        error
    end
  end

  # A DM call that ends or is cancelled stops ringing its callees: their
  # open rings become missed and each gets a `ring_cancel` VoIP push
  # (task 01a28136 stage 2).
  defp cancel_dm_call_rings(%Meeting{} = meeting) do
    if Meeting.dm_call?(meeting), do: Platform.Meetings.Ringing.cancel_for_meeting(meeting)
    :ok
  end

  # The project lifecycle topic, for a row that has a project. A `dm_call`
  # (ADR 0067) has none: nothing is broadcast, so the meetings index, the
  # MeetingNotifier (no "started a meeting" push, no inbox row) and every
  # other project-topic subscriber never hear of it.
  defp broadcast_project_meeting(%Meeting{kind: "dm_call"}, _message), do: :ok

  defp broadcast_project_meeting(%Meeting{project_id: project_id}, message) do
    Phoenix.PubSub.broadcast(Platform.PubSub, project_meetings_topic(project_id), message)
  end

  @doc """
  Call a meeting off, stamping `cancelled_at` and who did it.

  Legal from `scheduled` and from `live`. `ended → cancelled` returns
  `{:error, changeset}` with an error on `:status` — a meeting that already
  happened cannot be un-happened; see `Meeting.status_changeset/3`.

  On success broadcasts `{:meeting_cancelled, meeting}` on the project's
  PubSub topic, same shape as `end_meeting/1`. That broadcast is the ONLY
  thing that reaches `Platform.Meetings.MeetingNotifier`, which is what
  turns a cancellation into a notice to the people who were expecting to
  attend — so it is load-bearing, not telemetry.

  `cancelled_by_participant_id` is a `chat_participants` row id.
  """
  @spec cancel_meeting(Meeting.t(), binary() | nil) ::
          {:ok, Meeting.t()} | {:error, Ecto.Changeset.t()}
  def cancel_meeting(%Meeting{} = meeting, cancelled_by_participant_id) do
    now = DateTime.utc_now()

    attrs = %{
      cancelled_at: now,
      cancelled_by_participant_id: cancelled_by_participant_id
    }

    # The linked native event (task 01a1b8a5 stage 4) is cancelled in the
    # same transaction: a call record cancelled from any surface must not
    # leave its owner's `calendar_events` row active, or the owner's Calendar
    # keeps a live-looking event for a call nobody can join.
    result =
      Repo.transaction(fn ->
        case meeting |> Meeting.status_changeset("cancelled", attrs) |> Repo.update() do
          {:ok, updated} -> {updated, Platform.Calendar.cancel_linked_events(updated.id, now)}
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end)

    case result do
      {:ok, {updated, events}} ->
        broadcast_project_meeting(updated, {:meeting_cancelled, updated})
        cancel_dm_call_rings(updated)

        Platform.Calendar.broadcast_changed(events)

        {:ok, updated}

      error ->
        error
    end
  end

  @doc """
  May `user` call `meeting` off? The ONE cancel permission rule (task
  01a19e7f), enforced by `cancel_meeting_for_user/2` and read by the UI to
  decide whether to render the control at all.

  True when ANY of these holds for a signed-in, non-external user:

    * (a) they are the meeting's host (`host_user_id/1`);
    * (b) they created it (`meetings.created_by_user_id`);
    * (c) they are an admin of the meeting's project org
      (`Platform.Tenancy.org_admin?/2`);
    * (d) they are a root admin (`Platform.Tenancy.root_admin?/1`), the same
      bypass `viewer_listing_query/1` uses.

  External users and guests are never allowed, whatever else holds. This is
  permission only: it says nothing about the meeting's status, see
  `cancellable_status?/1`. It does not check visibility either;
  `cancel_meeting_for_user/2` loads through the viewer scope first.
  """
  @spec can_cancel_meeting?(Meeting.t(), map() | nil) :: boolean()
  def can_cancel_meeting?(%Meeting{} = meeting, %{id: user_id} = user) when is_binary(user_id) do
    cond do
      Platform.Tenancy.external_user?(user) -> false
      not is_nil(meeting.created_by_user_id) and meeting.created_by_user_id == user_id -> true
      host_user_id(meeting) == user_id -> true
      Platform.Tenancy.root_admin?(user) -> true
      true -> Platform.Tenancy.org_admin?(user, resolve_meeting_org_id(meeting))
    end
  end

  def can_cancel_meeting?(_meeting, _user), do: false

  @doc """
  Is `meeting` in a status a cancel can move? `scheduled` and `live`, the
  two sources `Meeting.status_changeset/3` accepts for `"cancelled"`.
  """
  @spec cancellable_status?(Meeting.t()) :: boolean()
  def cancellable_status?(%Meeting{status: status}), do: status in ["scheduled", "live"]

  @doc """
  Cancel a meeting on behalf of a signed-in user: the entry point the
  Meetings and Calendar pages call (task 01a19e7f). In this order:

    1. Load the meeting through the viewer scope (`viewer_listing_query/1`).
       A meeting the user cannot see, a malformed id and a nil user are all
       `{:error, :not_found}`, never `:forbidden`, so the answer leaks
       nothing about meetings in other orgs.
    2. `{:error, :forbidden}` unless `can_cancel_meeting?/2`.
    3. Already `"cancelled"`: `{:ok, meeting}` with NO write and NO
       broadcast. Re-cancel is a no-op, so a second click or a second
       window cannot produce a second notice.
    4. `"ended"`: `{:error, :not_cancellable}`.
    5. Otherwise `cancel_meeting/2`, attributed to the user's EXISTING
       `chat_participants` row in the meeting's space, or nil. No row is
       created: `recipients_for_meeting/1` would then count the canceller
       as an attendee of the meeting they just called off.
  """
  @spec cancel_meeting_for_user(binary(), map() | nil) ::
          {:ok, Meeting.t()}
          | {:error, :not_found | :forbidden | :not_cancellable | Ecto.Changeset.t()}
  def cancel_meeting_for_user(meeting_id, %{id: user_id} = user)
      when is_binary(meeting_id) and is_binary(user_id) do
    with {:ok, meeting} <- load_meeting_for_viewer(meeting_id, user),
         true <- can_cancel_meeting?(meeting, user) || {:error, :forbidden} do
      case meeting.status do
        "cancelled" -> {:ok, meeting}
        "ended" -> {:error, :not_cancellable}
        _ -> cancel_meeting(meeting, existing_user_participant_id(meeting, user_id))
      end
    end
  end

  def cancel_meeting_for_user(_meeting_id, _user), do: {:error, :not_found}

  @doc """
  Move a scheduled meeting to a new time (task 01a1a933 stage 3).

  `attrs` carries `scheduled_start_at` and `scheduled_end_at`. In order:

    1. `{:error, :forbidden}` unless `can_cancel_meeting?/2`: the same
       people who may call a meeting off may move it.
    2. `{:error, :not_reschedulable}` unless the meeting is `scheduled`.
    3. The pair is validated by `Meeting.changeset/2` (both or neither, end
       after start); an invalid pair is `{:error, changeset}`.
    4. A pair equal to the current one is `{:ok, meeting}` with no write.
    5. ONE UPDATE writes the pair and increments `ical_sequence`, guarded on
       `status == "scheduled"`, so the SEQUENCE an update email carries is
       exactly the row's and two concurrent moves both advance it.
    6. `{:meeting_rescheduled, meeting}` is broadcast on the project's
       meetings topic. `Platform.Meetings.MeetingNotifier` emails the
       invitees the new time (`InviteMailer.send_updates/1`).

  There is no reschedule control in the UI yet.
  """
  @spec reschedule_meeting(Meeting.t(), map(), map() | nil) ::
          {:ok, Meeting.t()}
          | {:error, :forbidden | :not_reschedulable | Ecto.Changeset.t()}
  def reschedule_meeting(%Meeting{} = meeting, attrs, user) when is_map(attrs) do
    pair = %{
      scheduled_start_at:
        Map.get(attrs, :scheduled_start_at) || Map.get(attrs, "scheduled_start_at"),
      scheduled_end_at: Map.get(attrs, :scheduled_end_at) || Map.get(attrs, "scheduled_end_at")
    }

    changeset = Meeting.changeset(meeting, pair)

    cond do
      not can_cancel_meeting?(meeting, user) ->
        {:error, :forbidden}

      meeting.status != "scheduled" ->
        {:error, :not_reschedulable}

      not changeset.valid? ->
        {:error, changeset}

      not Map.has_key?(changeset.changes, :scheduled_start_at) and
          not Map.has_key?(changeset.changes, :scheduled_end_at) ->
        {:ok, meeting}

      true ->
        do_reschedule(meeting, Ecto.Changeset.apply_changes(changeset))
    end
  end

  defp do_reschedule(%Meeting{} = meeting, %Meeting{} = moved) do
    now = DateTime.utc_now()

    from(m in Meeting,
      where: m.id == ^meeting.id and m.status == "scheduled",
      select: m
    )
    |> Repo.update_all(
      set: [
        scheduled_start_at: moved.scheduled_start_at,
        scheduled_end_at: moved.scheduled_end_at,
        updated_at: now
      ],
      inc: [ical_sequence: 1]
    )
    |> case do
      {1, [updated]} ->
        sync_linked_calendar_event(updated)

        Phoenix.PubSub.broadcast(
          Platform.PubSub,
          project_meetings_topic(updated.project_id),
          {:meeting_rescheduled, updated}
        )

        {:ok, updated}

      {0, _} ->
        {:error, :not_reschedulable}
    end
  end

  # ── Edit in place and delete (task 01a1b281 stage 2) ─────────────────────

  @doc """
  May `user` edit `meeting` in place? `can_cancel_meeting?/2` (host,
  creator, org admin, root admin; externals never) AND the meeting is
  `scheduled` AND it has not already finished (`scheduled_end_at` nil or in
  the future). A live, ended or cancelled meeting is not editable.
  """
  @spec can_edit_meeting?(Meeting.t(), map() | nil, DateTime.t()) :: boolean()
  def can_edit_meeting?(meeting, user, now \\ DateTime.utc_now())

  def can_edit_meeting?(%Meeting{status: "scheduled"} = meeting, user, %DateTime{} = now) do
    not past_end?(meeting, now) and can_cancel_meeting?(meeting, user)
  end

  def can_edit_meeting?(_meeting, _user, _now), do: false

  @doc """
  May `user` delete `meeting`? `can_cancel_meeting?/2` AND the meeting is
  over: `cancelled` or `ended`, or `scheduled` with a `scheduled_end_at` in
  the past (it never happened). A live meeting, and a scheduled one still
  ahead, is not deletable: cancel it first.
  """
  @spec can_delete_meeting?(Meeting.t(), map() | nil, DateTime.t()) :: boolean()
  def can_delete_meeting?(meeting, user, now \\ DateTime.utc_now())

  def can_delete_meeting?(%Meeting{} = meeting, user, %DateTime{} = now) do
    deletable_status?(meeting, now) and can_cancel_meeting?(meeting, user)
  end

  def can_delete_meeting?(_meeting, _user, _now), do: false

  defp deletable_status?(%Meeting{status: status}, _now) when status in ["cancelled", "ended"],
    do: true

  defp deletable_status?(%Meeting{status: "scheduled", scheduled_end_at: %DateTime{}} = m, now),
    do: past_end?(m, now)

  defp deletable_status?(%Meeting{}, _now), do: false

  defp past_end?(%Meeting{scheduled_end_at: %DateTime{} = ends_at}, %DateTime{} = now),
    do: DateTime.compare(ends_at, now) != :gt

  defp past_end?(%Meeting{}, _now), do: false

  @doc """
  What saving `attrs` against `meeting` would do, without doing it: the
  answer the edit form's "When you save" summary renders. Built from the
  SAME plan `update_meeting_for_user/3` executes and the SAME recipient rule
  `Platform.Meetings.InviteMailer` sends to (`InviteMailer.audience/2`,
  `InviteMailer.recipient_for/2`), so the sentence and the mail cannot
  disagree.

  `attrs` takes `name`, `description`, `scheduled_start_at`,
  `scheduled_end_at`, `call_enabled` (task 01a1b8a5 stage 1),
  `remove_invite_ids` and `add_invitees` (entries
  shaped like the create sheet's: `%{kind: :user, user_id: ...}`,
  `%{kind: :guest, display_name: ..., email: ...}`,
  `%{kind: :external, email: ...}`), atom or string keys.

  Returns

      %{
        changed: [:name | :description | :time | :call | :invitees],
        update_recipients: [recipient],   # existing invitees, new time/title
        cancel_recipients: [recipient],   # removed invitees, METHOD:CANCEL
        invite_recipients: [recipient],   # added invitees, one invitation
        emails?: boolean(),
        link: "/meetings/<slug>",         # unchanged by any edit
        refusal: nil | :last_invitee
      }

  where each recipient is `%{name, email}`. A notes-only change has
  `emails?: false`.
  """
  @spec preview_meeting_edit(Meeting.t(), map()) :: map()
  def preview_meeting_edit(%Meeting{} = meeting, attrs) when is_map(attrs) do
    plan = plan_edit(meeting, attrs)

    update_recipients =
      if plan.update_invite_ids == [] do
        []
      else
        meeting
        |> InviteMailer.audience(only: plan.update_invite_ids)
        |> Enum.map(fn {_invite, recipient} -> recipient end)
      end

    cancel_recipients =
      plan.removed
      |> Enum.filter(&InviteMailer.calendar_holder?/1)
      |> Enum.map(&InviteMailer.recipient_for(&1, meeting))

    invite_recipients =
      plan.added
      |> Enum.map(&prospective_invite(meeting, &1, plan.live))
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&InviteMailer.recipient_for(&1, meeting))

    [update_recipients, cancel_recipients, invite_recipients] =
      Enum.map(
        [update_recipients, cancel_recipients, invite_recipients],
        fn list ->
          list
          |> Enum.reject(&is_nil/1)
          |> Enum.map(&%{name: Map.get(&1, :name), email: &1.email})
          |> Enum.uniq_by(&String.downcase(&1.email))
        end
      )

    %{
      changed: plan.changed,
      update_recipients: update_recipients,
      cancel_recipients: cancel_recipients,
      invite_recipients: invite_recipients,
      emails?: update_recipients != [] or cancel_recipients != [] or invite_recipients != [],
      link: "/meetings/#{meeting.slug}",
      refusal: plan.refusal
    }
  end

  @doc """
  Edit a scheduled meeting IN PLACE on behalf of a signed-in user: same
  id, same slug, same `/g/<short_code>` guest links, no cancel-and-recreate
  (task 01a1b281 stage 2). `attrs` is `preview_meeting_edit/2`'s.

  In order:

    1. Load through the viewer scope (`viewer_listing_query/1`): an unseen,
       deleted or malformed meeting is `{:error, :not_found}`.
    2. `{:error, :forbidden}` unless `can_edit_meeting?/2`.
    3. `{:error, changeset}` for an invalid name or time pair.
    4. `{:error, :last_invitee}` when the edit would leave a meeting that
       had invitees with none: `recipients_for_meeting/1` would then fall
       back to every chat participant and widen who is told.
    5. ONE transaction: a guarded UPDATE (still `scheduled`, not deleted)
       of the changed fields, incrementing `ical_sequence` iff the time,
       the name or the call toggle changed (all three are on every calendar
       copy; notes are not), `revoke_invite/1` on each removed invite, and
       the linked Calendar event's title and window kept in step.
    6. The update audience is SNAPSHOTTED before anyone is added: the
       existing calendar holders minus the removed. After commit
       `{:meeting_updated, meeting, %{update_invite_ids, cancelled_invite_ids,
       changed}}` is broadcast, and `Platform.Meetings.MeetingNotifier`
       sends `InviteMailer.send_updates(meeting, only: update_invite_ids)`
       and one `InviteMailer.send_cancellation/2` per removed calendar
       holder.
    7. Added invitees then go through `invite_user/3`, `invite_guest/2`
       and `invite_external_user/3`, so each new row takes its own
       `InviteDelivery` claim and gets exactly one invitation, at the new
       SEQUENCE, and no update (they are not in the snapshot).

  A notes-only edit bumps nothing and emails nobody. An edit that changes
  nothing at all writes and broadcasts nothing.

  Returns `{:ok, %{meeting: meeting, added: [invite], failed: [entry]}}`,
  `failed` being the added entries that produced no row.
  """
  @spec update_meeting_for_user(binary(), map(), map() | nil) ::
          {:ok, %{meeting: Meeting.t(), added: [Invite.t()], failed: [map()]}}
          | {:error, :not_found | :forbidden | :last_invitee | :not_editable | Ecto.Changeset.t()}
  def update_meeting_for_user(meeting_id, attrs, %{id: user_id} = user)
      when is_binary(meeting_id) and is_binary(user_id) and is_map(attrs) do
    with {:ok, meeting} <- load_meeting_for_viewer(meeting_id, user),
         true <- can_edit_meeting?(meeting, user) || {:error, :forbidden},
         plan = plan_edit(meeting, attrs),
         true <- plan.changeset.valid? || {:error, plan.changeset},
         nil <- plan.refusal && {:error, plan.refusal},
         {:ok, updated} <- commit_edit(meeting, plan) do
      if plan.changed != [] do
        Phoenix.PubSub.broadcast(
          Platform.PubSub,
          project_meetings_topic(updated.project_id),
          {:meeting_updated, updated,
           %{
             update_invite_ids: plan.update_invite_ids,
             cancelled_invite_ids: plan.cancelled_invite_ids,
             changed: plan.changed
           }}
        )
      end

      {added, failed} = add_edit_invitees(updated, plan.added, user_id)
      {:ok, %{meeting: updated, added: added, failed: failed}}
    end
  end

  def update_meeting_for_user(_meeting_id, _attrs, _user), do: {:error, :not_found}

  # Everything the edit would do, computed once for both the preview and
  # the write.
  defp plan_edit(%Meeting{} = meeting, attrs) do
    changeset = Meeting.edit_changeset(meeting, edit_field_attrs(attrs))
    changes = changeset.changes
    time? = Map.has_key?(changes, :scheduled_start_at) or Map.has_key?(changes, :scheduled_end_at)
    name? = Map.has_key?(changes, :name)
    description? = Map.has_key?(changes, :description)
    # The call toggle (task 01a1b8a5 stage 1) changes the LOCATION every
    # calendar copy carries (`InviteMail` renders the join link there only
    # while the call is on), so it bumps and mails like a time or title.
    call? = Map.has_key?(changes, :call_enabled)

    live = list_invites(meeting.id)
    remove_ids = attr_list(attrs, :remove_invite_ids) |> Enum.filter(&is_binary/1) |> MapSet.new()
    {removed, kept} = Enum.split_with(live, &MapSet.member?(remove_ids, &1.id))
    added = attr_list(attrs, :add_invitees) |> Enum.filter(&is_map/1)
    bump? = time? or name? or call?

    # The snapshot: who holds the event on a calendar NOW, minus whoever this
    # edit removes. Taken before any invitee is added, so an added invitee
    # gets their invitation and never an update as well.
    update_invite_ids =
      if bump? do
        removed_ids = MapSet.new(removed, & &1.id)

        meeting
        |> InviteMailer.audience()
        |> Enum.map(fn {invite, _recipient} -> invite.id end)
        |> Enum.reject(&MapSet.member?(removed_ids, &1))
      else
        []
      end

    changed =
      [
        name? && :name,
        description? && :description,
        time? && :time,
        call? && :call,
        (removed != [] or added != []) && :invitees
      ]
      |> Enum.filter(& &1)

    %{
      changeset: changeset,
      bump?: bump?,
      changed: changed,
      live: live,
      removed: removed,
      added: added,
      update_invite_ids: update_invite_ids,
      cancelled_invite_ids:
        removed |> Enum.filter(&InviteMailer.calendar_holder?/1) |> Enum.map(& &1.id),
      refusal: if(live != [] and removed != [] and kept == [] and added == [], do: :last_invitee)
    }
  end

  @edit_field_keys [:name, :description, :scheduled_start_at, :scheduled_end_at, :call_enabled]

  # Only the keys the caller sent, so an absent field is "unchanged", never
  # "cleared".
  defp edit_field_attrs(attrs) do
    Enum.reduce(@edit_field_keys, %{}, fn key, acc ->
      string_key = Atom.to_string(key)

      cond do
        Map.has_key?(attrs, key) -> Map.put(acc, key, Map.get(attrs, key))
        Map.has_key?(attrs, string_key) -> Map.put(acc, key, Map.get(attrs, string_key))
        true -> acc
      end
    end)
  end

  defp attr_list(attrs, key) when is_atom(key) do
    case Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key)) do
      list when is_list(list) -> list
      _ -> []
    end
  end

  defp commit_edit(%Meeting{} = meeting, plan) do
    changes = plan.changeset.changes

    Repo.transaction(fn ->
      updated =
        if changes == %{} do
          meeting
        else
          write_edit(meeting, changes, plan.bump?)
        end

      Enum.each(plan.removed, &revoke_invite/1)
      sync_linked_calendar_event(updated)
      updated
    end)
  end

  defp write_edit(%Meeting{} = meeting, changes, bump?) do
    set =
      changes
      |> Map.take([:name, :description, :scheduled_start_at, :scheduled_end_at, :call_enabled])
      |> Map.put(:updated_at, DateTime.utc_now())
      |> Enum.to_list()

    inc = if bump?, do: [inc: [ical_sequence: 1]], else: []

    from(m in Meeting,
      where: m.id == ^meeting.id and m.status == "scheduled" and is_nil(m.deleted_at),
      select: m
    )
    |> Repo.update_all([set: set] ++ inc)
    |> case do
      {1, [updated]} -> updated
      {0, _} -> Repo.rollback(:not_editable)
    end
  end

  # A native calendar event linked to this meeting (task 01a1b8a5 stage 1)
  # shows the same title and window, whichever surface edited the meeting: an
  # edit from the meeting page must not leave the Calendar entry behind. Each
  # UPDATE matches only when the value actually differs, so a save that
  # `Platform.Calendar.Authoring` already wrote to the event is a no-op here
  # and an all-day event keeps its dates. A moved window is a timed window,
  # so a time change clears the all-day dates.
  defp sync_linked_calendar_event(%Meeting{scheduled_start_at: %DateTime{}} = meeting) do
    now = DateTime.utc_now()
    linked = from(e in Platform.Calendar.Event, where: e.meeting_id == ^meeting.id)

    linked
    |> where([e], e.title != ^meeting.name)
    |> Repo.update_all(set: [title: meeting.name, updated_at: now], inc: [sequence: 1])

    linked
    |> where(
      [e],
      e.starts_at != ^meeting.scheduled_start_at or e.ends_at != ^meeting.scheduled_end_at
    )
    |> Repo.update_all(
      set: [
        starts_at: meeting.scheduled_start_at,
        ends_at: meeting.scheduled_end_at,
        all_day: false,
        start_date: nil,
        end_date: nil,
        updated_at: now
      ],
      inc: [sequence: 1]
    )

    :ok
  end

  defp sync_linked_calendar_event(%Meeting{}), do: :ok

  # An entry that would add nobody new (already a live invitee) yields nil.
  defp prospective_invite(_meeting, entry, live) do
    case invitee_entry(entry) do
      {:user, user_id, _name, _email} ->
        if Enum.any?(live, &(&1.user_id == user_id)), do: nil, else: %Invite{user_id: user_id}

      {kind, nil, name, email} when kind in [:guest, :external] and is_binary(email) ->
        address = String.trim(email)

        case kind == :external && Repo.get_by(User, email: address) do
          %User{id: user_id} ->
            prospective_invite(nil, %{kind: :user, user_id: user_id}, live)

          _ ->
            if Enum.any?(live, &same_invite_address?(&1, address)),
              do: nil,
              else: %Invite{email: address, display_name: name || address}
        end

      _ ->
        nil
    end
  end

  defp same_invite_address?(%Invite{email: email}, address) when is_binary(email),
    do: String.downcase(String.trim(email)) == String.downcase(address)

  defp same_invite_address?(_invite, _address), do: false

  defp invitee_entry(entry) do
    get = fn key -> Map.get(entry, key) || Map.get(entry, Atom.to_string(key)) end

    kind =
      case get.(:kind) do
        k when k in [:user, "user"] -> :user
        k when k in [:guest, "guest"] -> :guest
        k when k in [:external, "external"] -> :external
        _ -> nil
      end

    case kind do
      :user ->
        case get.(:user_id) do
          id when is_binary(id) -> {:user, id, get.(:display_name), nil}
          _ -> nil
        end

      nil ->
        nil

      kind ->
        {kind, nil, get.(:display_name), get.(:email)}
    end
  end

  defp add_edit_invitees(%Meeting{} = meeting, entries, inviter_user_id) do
    entries
    |> Enum.map(fn entry -> {entry, add_edit_invitee(meeting, entry, inviter_user_id)} end)
    |> Enum.reduce({[], []}, fn
      {_entry, {:ok, %Invite{} = invite}}, {added, failed} ->
        {[invite | added], failed}

      {_entry, {:ok, %{invite: %Invite{} = invite}}}, {added, failed} ->
        {[invite | added], failed}

      {entry, _error}, {added, failed} ->
        {added, [entry | failed]}
    end)
    |> then(fn {added, failed} -> {Enum.reverse(added), Enum.reverse(failed)} end)
  end

  defp add_edit_invitee(meeting, entry, inviter_user_id) do
    case invitee_entry(entry) do
      {:user, user_id, name, _email} ->
        invite_user(meeting, user_id, display_name: name, inviter_user_id: inviter_user_id)

      {:guest, nil, name, email} ->
        invite_guest(meeting, %{display_name: name, email: email, host_user_id: inviter_user_id})

      {:external, nil, name, email} when is_binary(email) ->
        invite_external_user(meeting, email,
          display_name: name || String.trim(email),
          inviter_user_id: inviter_user_id
        )

      _ ->
        {:error, :invalid_invitee}
    end
  end

  @doc """
  Soft-delete a meeting on behalf of a signed-in user (task 01a1b281 stage
  2). Loads through the viewer scope (`{:error, :not_found}` otherwise),
  `{:error, :forbidden}` unless `can_cancel_meeting?/2`, and
  `{:error, :not_deletable}` for a live meeting or a scheduled one still
  ahead (`can_delete_meeting?/2`): cancel it first.

  ONE guarded UPDATE stamps `deleted_at` and `deleted_by_user_id` where
  `deleted_at IS NULL`, so a second delete (stale struct or second window)
  changes nothing and still answers `{:ok, meeting}`. No email is sent:
  a cancelled meeting already told everyone, and a past one is history.
  `{:meeting_deleted, meeting}` is broadcast once, by the call that won.

  The transcript (`meeting_transcripts.meeting_id` stays set), recordings
  (they hang off the room and space) and the chat space are untouched.
  """
  @spec delete_meeting_for_user(binary(), map() | nil) ::
          {:ok, Meeting.t()} | {:error, :not_found | :forbidden | :not_deletable}
  def delete_meeting_for_user(meeting_id, %{id: user_id} = user)
      when is_binary(meeting_id) and is_binary(user_id) do
    with {:ok, meeting} <- load_meeting_for_viewer(meeting_id, user, include_deleted: true),
         true <- can_cancel_meeting?(meeting, user) || {:error, :forbidden},
         true <- can_delete_meeting?(meeting, user) || {:error, :not_deletable} do
      soft_delete(meeting, user_id)
    end
  end

  def delete_meeting_for_user(_meeting_id, _user), do: {:error, :not_found}

  # Already deleted: the same answer, no write and no second broadcast.
  defp soft_delete(%Meeting{deleted_at: %DateTime{}} = meeting, _user_id), do: {:ok, meeting}

  defp soft_delete(%Meeting{} = meeting, user_id) do
    now = DateTime.utc_now()

    from(m in Meeting, where: m.id == ^meeting.id and is_nil(m.deleted_at), select: m)
    |> Repo.update_all(set: [deleted_at: now, deleted_by_user_id: user_id, updated_at: now])
    |> case do
      {1, [deleted]} ->
        Phoenix.PubSub.broadcast(
          Platform.PubSub,
          project_meetings_topic(deleted.project_id),
          {:meeting_deleted, deleted}
        )

        {:ok, deleted}

      {0, _} ->
        {:ok, Repo.get!(Meeting, meeting.id)}
    end
  end

  # ── Move to another project (task 01a23c2b stage 2) ─────────────────────

  @movable_statuses ~w(scheduled live ended)

  @doc """
  May `user` move `meeting` to another project?

  The people half is `can_cancel_meeting?/2`'s: the creator, the host, an
  admin of the meeting's org, or a root admin; external users never. The
  meeting must be `scheduled`, `live` or `ended` and not deleted. This is
  deliberately not `can_edit_meeting?/3`, which is scheduled-only: a Meet now
  room is live from the press, and the point of a move is to fix a room's
  project from inside it.
  """
  @spec can_move_meeting?(Meeting.t(), map() | nil) :: boolean()
  def can_move_meeting?(
        %Meeting{kind: "meeting", deleted_at: nil, status: status} = meeting,
        user
      )
      when status in @movable_statuses,
      do: can_cancel_meeting?(meeting, user)

  def can_move_meeting?(_meeting, _user), do: false

  @doc """
  The projects `user` could move `meeting` into: their visible projects
  (`Platform.Tasks.list_projects_for_user/1`) in the SAME org as the
  meeting's current project, minus that project. A meeting whose project
  has no org has no targets.

  Same org only, because visibility is org isolation, not project
  isolation: a move inside one org changes nobody's access, while a move
  across orgs would change the chat space's org, external scope and the
  guest org checks.
  """
  @spec move_targets_for_user(Meeting.t(), map() | nil) :: [Platform.Tasks.Project.t()]
  def move_targets_for_user(%Meeting{project_id: from_id} = meeting, %{id: user_id} = user)
      when is_binary(from_id) and is_binary(user_id) do
    case resolve_meeting_org_id(meeting) do
      nil ->
        []

      org_id ->
        user
        |> Platform.Tasks.list_projects_for_user()
        |> Enum.filter(&(&1.org_id == org_id and &1.id != from_id))
    end
  end

  def move_targets_for_user(_meeting, _user), do: []

  @doc """
  Move a meeting to another project of the same org, on behalf of a
  signed-in user. In this order:

    1. Load through the viewer scope; unseen, deleted or malformed is
       `{:error, :not_found}`.
    2. `{:error, :forbidden}` unless `can_move_meeting?/2`.
    3. `{:error, :not_a_target}` unless the target is in
       `move_targets_for_user/2` (cross-org and nil-org projects never are).
    4. `{:error, :project_archived}` when the target is not writable.
    5. `{:error, :link_taken}` when the target already holds a meeting with
       this slug, a soft-deleted one included (the unique index on
       `[:project_id, :slug]` is not partial). The slug never changes on a
       move: `/meetings/<slug>`, guest tokens and `/g/<code>` short links
       all resolve by it, so a re-slug would break every one of them.
    6. ONE transaction: an UPDATE of the meeting guarded on
       `project_id == from` (0 rows is `{:error, :conflict}`, a concurrent
       move won), the chat space's `metadata["project_id"]` through
       `Platform.Chat.update_space/2`, and the linked Calendar event's
       project through `Platform.Calendar.move_linked_events/4`. A unique
       violation raised by a racing create is `{:error, :link_taken}`.

  Nothing reaches an external calendar: no `ical_sequence` or event
  `sequence` bump, and no email. The chat space, LiveKit room, transcript
  and summary stay where they are (they hang off the meeting and space),
  so a live call keeps going.

  After commit `{:meeting_moved, meeting, %{from_project_id, to_project_id,
  by_user_id}}` is broadcast on BOTH projects' `project_meetings_topic/1`,
  so a subscriber of either side (including the meeting bar of someone in
  the call, which holds the OLD topic) hears it, and
  `{:project_meetings_topic_added, to}` on `project_meetings_meta_topic/0`
  so long-lived subscribers pick the target topic up.
  """
  @spec move_meeting_for_user(binary(), binary(), map() | nil) ::
          {:ok, Meeting.t()}
          | {:error,
             :not_found
             | :forbidden
             | :not_a_target
             | :project_archived
             | :link_taken
             | :conflict
             | term()}
  def move_meeting_for_user(meeting_id, target_project_id, %{id: user_id} = user)
      when is_binary(meeting_id) and is_binary(target_project_id) and is_binary(user_id) do
    with {:ok, meeting} <- load_meeting_for_viewer(meeting_id, user),
         true <- can_move_meeting?(meeting, user) || {:error, :forbidden},
         true <- move_target?(meeting, target_project_id, user) || {:error, :not_a_target},
         :ok <- Platform.Tenancy.Lifecycle.ensure_project_writable(target_project_id),
         nil <- get_meeting_by_slug(target_project_id, meeting.slug) && {:error, :link_taken},
         {:ok, %{meeting: moved, events: events}} <- commit_move(meeting, target_project_id) do
      Platform.Calendar.broadcast_changed(events)

      info = %{
        from_project_id: meeting.project_id,
        to_project_id: target_project_id,
        by_user_id: user_id
      }

      for project_id <- [meeting.project_id, target_project_id] do
        Phoenix.PubSub.broadcast(
          Platform.PubSub,
          project_meetings_topic(project_id),
          {:meeting_moved, moved, info}
        )
      end

      Phoenix.PubSub.broadcast(
        Platform.PubSub,
        project_meetings_meta_topic(),
        {:project_meetings_topic_added, target_project_id}
      )

      {:ok, moved}
    end
  end

  def move_meeting_for_user(_meeting_id, _target_project_id, _user), do: {:error, :not_found}

  defp move_target?(meeting, target_project_id, user),
    do: Enum.any?(move_targets_for_user(meeting, user), &(&1.id == target_project_id))

  # Public (undocumented) so the `:conflict` branch can be driven with a
  # struct whose project was changed underneath it, the one interleaving a
  # serial test cannot otherwise reach. Not an entry point: it checks nothing.
  #
  # A `dm_call` (ADR 0067) never moves: it has no project, and the database
  # refuses one a project (`meetings_dm_call_has_no_project`). Refused here
  # before any write, and the UPDATE is narrowed to `kind == "meeting"` too.
  @doc false
  def commit_move(%Meeting{kind: "dm_call"}, _to), do: {:error, :not_found}

  def commit_move(%Meeting{id: id, project_id: from_id} = meeting, to) do
    now = DateTime.utc_now()

    Ecto.Multi.new()
    |> Ecto.Multi.run(:meeting, fn repo, _ ->
      # The meetings table is this context's own; the guard on `from_id` is what
      # turns a concurrent move into `:conflict` instead of a double move.
      from(m in Meeting, where: m.id == ^id and m.project_id == ^from_id, select: m)
      |> Meeting.only_meetings()
      |> repo.update_all(set: [project_id: to, updated_at: now])
      |> case do
        {1, [moved]} -> {:ok, moved}
        {0, _} -> {:error, :conflict}
      end
    end)
    |> Ecto.Multi.run(:space, fn _repo, _ -> move_meeting_space(meeting, to) end)
    |> Ecto.Multi.run(:events, fn _repo, _ ->
      {:ok, Platform.Calendar.move_linked_events(id, from_id, to, now)}
    end)
    |> Repo.transaction()
    |> case do
      {:ok, changes} -> {:ok, changes}
      {:error, _step, reason, _changes} -> {:error, reason}
    end
  rescue
    e in Postgrex.Error ->
      if match?(%{postgres: %{constraint: "meetings_project_id_slug_index"}}, e),
        do: {:error, :link_taken},
        else: reraise(e, __STACKTRACE__)
  end

  # The space row stays (same id, same org under the same-org rule); only
  # the project it names moves. `Platform.Deploy.ProjectFiles` reads it.
  defp move_meeting_space(%Meeting{chat_space_id: nil}, _to), do: {:ok, nil}

  defp move_meeting_space(%Meeting{chat_space_id: space_id}, to) do
    case Chat.get_space(space_id) do
      nil ->
        {:ok, nil}

      space ->
        Chat.update_space(space, %{metadata: Map.put(space.metadata || %{}, "project_id", to)})
    end
  end

  # `include_deleted: true` is for `delete_meeting_for_user/2` alone, so a
  # repeated delete answers `{:ok, meeting}` instead of `:not_found`. The
  # viewer rule is the same `viewer_listing_base/1` either way.
  defp load_meeting_for_viewer(meeting_id, user, opts \\ []) do
    query =
      if Keyword.get(opts, :include_deleted, false),
        do: viewer_listing_base(user),
        else: viewer_listing_query(user)

    if Platform.UUID.valid?(meeting_id) do
      case query |> where([m], m.id == ^meeting_id) |> Repo.one() do
        %Meeting{} = meeting -> {:ok, meeting}
        nil -> {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  defp existing_user_participant_id(%Meeting{chat_space_id: nil}, _user_id), do: nil

  defp existing_user_participant_id(%Meeting{chat_space_id: space_id}, user_id) do
    from(p in Platform.Chat.Participant,
      where:
        p.space_id == ^space_id and p.participant_type == "user" and
          p.participant_id == ^user_id,
      select: p.id,
      limit: 1
    )
    |> Repo.one()
  end

  @doc """
  How many people a cancellation notice for `meeting` goes to: the
  notifier's own `recipients_for_meeting/1` count, so the confirm sentence
  and the notice cannot disagree (task 01a19e7f).
  """
  @spec cancellation_audience_count(Meeting.t()) :: non_neg_integer()
  def cancellation_audience_count(%Meeting{} = meeting) do
    recipients_for_meeting(meeting).invitee_count
  end

  @doc """
  Atomically claim the right to notify subscribers that this meeting is off.

  The exact analogue of `mark_notified/1`, against
  `meetings.cancellation_notified_at` instead of `meetings.notified_at`:
  a compare-and-swap via `UPDATE ... WHERE id = ? AND
  cancellation_notified_at IS NULL`, so concurrent callers race the SQL and
  exactly one sees `{1, _}`.

  A separate column from `notified_at` on purpose — a meeting that went live
  and was then called off has legitimately been notified about twice, for two
  different facts, and one column cannot carry both stamps.

  Returns:

    * `{:ok, meeting}` — caller WON; `meeting.cancellation_notified_at` is
      stamped and the caller must fan out.
    * `{:already_notified, meeting}` — somebody else won; do NOT fan out, and
      the stored stamp is the winner's, left untouched.
  """
  @spec mark_cancellation_notified(Meeting.t()) ::
          {:ok, Meeting.t()} | {:already_notified, Meeting.t()}
  def mark_cancellation_notified(%Meeting{cancellation_notified_at: nil} = meeting) do
    now = DateTime.utc_now()

    {count, _} =
      from(m in Meeting,
        where: m.id == ^meeting.id and is_nil(m.cancellation_notified_at),
        update: [set: [cancellation_notified_at: ^now]]
      )
      |> Repo.update_all([])

    case count do
      1 -> {:ok, %{meeting | cancellation_notified_at: now}}
      0 -> {:already_notified, meeting}
    end
  end

  def mark_cancellation_notified(%Meeting{} = meeting), do: {:already_notified, meeting}

  # ── Guest ingress (per-invite chat_space) ────────────────────────────────
  #
  # See `guest_livekit_token/2` (below) for the mint side. The per-invite
  # `chat_space` is IDENTITY BOOKKEEPING for the guest, not the LiveKit
  # routing space: the guest joins the SAME LiveKit room as the host
  # (`space-<meeting.chat_space_id>`, via `room_name_for_space/1`).
  # Rationale in ADR-style comment inline; short version: keeping guests
  # out of the host's chat_space avoids leaking presence/messages across
  # the audience boundary while still letting the phantom-fix guard
  # (`legit_room?/1`, which walks `Chat.get_space/1` on the LiveKit
  # room-derived space_id) admit the host's real chat_space.

  @doc """
  Create a per-invite guest chat space owned by the host.

  This is the identity-bookkeeping row that stage 4 will embed in the
  signed guest-invite payload (`guest_space_id`). It is NOT the space
  used for LiveKit routing — that stays `meeting.chat_space_id`, so the
  guest joins the host's LiveKit room, not a separate one.

  Attributes:
    * `name` — "Guest — <meeting.name>" so operators can eyeball the origin.
    * `slug` — `"guest-<8-char-random>"` (URL-safe base64), unique enough
      not to collide with the meeting's own `meeting-<uuid>` slugs.
    * `kind` — `"guest_meeting"` (dedicated kind so a 24h reaper can
      target it without accidentally sweeping real meeting spaces).
    * `metadata` — `%{"meeting_id" => ..., "host_user_id" => ...}` for
      forensics and for the eventual reaper's `meeting_id`-scoped
      cleanup.
    * `org_id` — inherited from the meeting's project so cross-tenant
      slug uniqueness stays scoped correctly. Preloads the project when
      it's not already loaded on the passed struct.

  Returns `{:ok, %Chat.Space{}}` on success, `{:error, changeset}` on
  changeset failure. Bubbles anything else raised by
  `Platform.Chat.create_space/1` unchanged.
  """
  @spec create_guest_chat_space(Meeting.t(), binary() | nil) ::
          {:ok, Platform.Chat.Space.t()} | {:error, Ecto.Changeset.t()}
  def create_guest_chat_space(%Meeting{} = meeting, host_user_id) do
    org_id = resolve_meeting_org_id(meeting)
    slug_suffix = :crypto.strong_rand_bytes(6) |> Base.url_encode64(padding: false)

    attrs =
      %{
        name: "Guest — #{meeting.name}",
        slug: "guest-#{String.downcase(slug_suffix)}",
        kind: "guest_meeting",
        metadata: %{
          "meeting_id" => meeting.id,
          "host_user_id" => host_user_id
        }
      }
      |> maybe_put_org_id(org_id)

    Chat.create_space(attrs)
  end

  @doc """
  Resolve — or mint — the chat space an EXTERNAL invitee can actually be
  reached in, and make sure both ends of the conversation are in it.

  Task `019fb955-6577-7fb0-8c97-c70d233bba23` stage 4. This is the
  collaborator behind `Platform.Meetings.InviteDelivery`'s external
  carrier; see that moduledoc for why chat is the only surface this
  audience has.

  ## The ticket's premise is only half true, and the other half is this function

  The ticket says the invitee "is scoped to that space by construction"
  because `guest_space_id` is already in the invite token. That holds for
  GUEST invites only. `invite_guest/2` mints a `kind: "guest_meeting"`
  space per link and signs its id into the token. An external QUALIFIED
  USER invite comes from `invite_user/3`, which mints no token and no
  space — so for that audience there is no pre-existing space to point at
  and one has to be resolved or created here.

  ## Why `create_guest_chat_space/2` and not a second constructor

  The space this audience needs has exactly the shape that function
  already builds: `kind: "guest_meeting"` (so the eventual 24h reaper
  targets it without sweeping real meeting spaces), org-scoped to the
  MEETING's project, and carrying `meeting_id` in `metadata` for
  forensics. A parallel constructor would be the same row with a second
  set of bugs.

  ## Order, and what each step buys

    1. `invite.delivery_space_id` set → load and return that space. A
       re-delivery reuses it and never mints a second, so a host who
       re-invites does not scatter one conversation across two rooms. A
       `delivery_space_id` naming a row that no longer exists answers
       `{:error, :delivery_space_missing}` rather than quietly minting a
       replacement — a space that was deleted out from under a recorded
       receipt is an operator event, and inventing a new one would hide
       it while splitting the thread.
    2. Otherwise mint via `create_guest_chat_space/2` and persist the id
       onto the invite. Persisting is what makes step 1 reachable.
    3. Ensure the SENDER's agent participant row.
       `Chat.add_agent_participant/3` is already get-or-insert
       (`chat.ex`'s `do_add_agent_participant/3`), so calling it on every
       delivery is safe and no guard is owed.
    4. Ensure the INVITEE's `participant_type: "user"` row. This is the
       step that makes the space reachable at all:
       `PlatformWeb.Plugs.ExternalUserScope` admits an external user to
       `/chat/:slug` only when `Chat.participant?/2` is true, and
       `Platform.Chat.ExternalScope` narrows every external read to
       `chat_participants` membership — so without this row the message
       is written and unreachable, which is the exact failure the whole
       stage exists to avoid.

  `Chat.add_participant/2` has NO get-or-insert branch and
  `chat_participants_unique` rejects a second insert, so step 4 is
  guarded by a `Repo.get_by/2` mirroring `do_add_agent_participant/3`.
  The `user_id` is checked with `Platform.UUID.valid?/1` first —
  `participant_id` is a `:binary_id`, and `Repo.get_by(_, participant_id:
  nil)` raises `ArgumentError` besides.

  Returns `{:ok, %Platform.Chat.Space{}}`, or `{:error, term}` for a
  missing space, a changeset failure, an archived space
  (`{:error, :space_archived}` out of `Chat.add_participant/2`) or an
  invite with no `user_id` — a guest never routes here.
  """
  @spec delivery_space_for_invite(Invite.t(), Meeting.t()) ::
          {:ok, Platform.Chat.Space.t()} | {:error, term()}
  def delivery_space_for_invite(%Invite{} = invite, %Meeting{} = meeting) do
    with {:ok, space} <- resolve_delivery_space(invite, meeting),
         {:ok, _sender} <- ensure_delivery_sender(space),
         {:ok, _invitee} <- ensure_delivery_invitee(space, invite.user_id) do
      {:ok, space}
    end
  end

  defp resolve_delivery_space(%Invite{delivery_space_id: space_id}, _meeting)
       when is_binary(space_id) do
    case Chat.get_space(space_id) do
      %Platform.Chat.Space{} = space -> {:ok, space}
      nil -> {:error, :delivery_space_missing}
    end
  end

  defp resolve_delivery_space(%Invite{} = invite, %Meeting{} = meeting) do
    with {:ok, space} <- create_guest_chat_space(meeting, invite.user_id),
         {:ok, _invite} <- persist_delivery_space(invite, space) do
      {:ok, space}
    end
  end

  defp persist_delivery_space(%Invite{} = invite, %Platform.Chat.Space{id: space_id}) do
    invite
    |> Invite.changeset(%{delivery_space_id: space_id})
    |> Repo.update()
  end

  # The seeded agent is an AUTHORSHIP IDENTITY and nothing more — no role
  # lookup, no runtime, no model. `SenderSeed.ensure!/0` is idempotent and
  # is called here rather than assumed, so a boot that has not seeded yet
  # (the flag flipped on after start-up) still delivers.
  defp ensure_delivery_sender(%Platform.Chat.Space{id: space_id}) do
    {:ok, agent} = Platform.Meetings.SenderSeed.ensure!()

    Chat.add_agent_participant(space_id, agent, display_name: agent.name)
  end

  defp ensure_delivery_invitee(%Platform.Chat.Space{}, nil), do: {:error, :no_invitee_user}

  defp ensure_delivery_invitee(%Platform.Chat.Space{id: space_id}, user_id)
       when is_binary(user_id) do
    if Platform.UUID.valid?(user_id) do
      case Repo.get_by(Platform.Chat.Participant,
             space_id: space_id,
             participant_type: "user",
             participant_id: user_id
           ) do
        %Platform.Chat.Participant{} = existing ->
          {:ok, existing}

        nil ->
          Chat.add_participant(space_id, %{
            participant_type: "user",
            participant_id: user_id,
            joined_at: DateTime.utc_now()
          })
      end
    else
      {:error, :invalid_user_id}
    end
  end

  @doc """
  Resolve a guest-invite URL (URL `slug` + signed `token`) into the
  state a guest ingress LiveView needs to render.

  Encapsulates the branching the guest ingress LiveView needs:

    * `GuestInvite.verify/1` — signature + expiry check.
    * URL-vs-payload `meeting_slug` tampering guard — payload slug must
      equal the URL slug (else `{:error, :invalid}`).
    * The `meeting_invites` row check — revocation and the row's own
      expiry (see the section below).
    * Meeting resolution + `:chat_space` preload (a deleted meeting whose
      token was signed pre-deletion resolves to `{:error, :invalid}`).
    * Display-name branching — `nil` in the payload signals the
      self-entry flow (`:name_entry`), a non-empty binary lands the guest
      straight `:in_meeting`.

  ## How the meeting is resolved, and why it is not a slug lookup

  Possession of a valid token IS the authority here — that is the design,
  and it is a sound one (dedicated signing key, `Plug.Crypto` `max_age`,
  an independent payload expiry, and the slug tamper guard above). Guests
  have no org memberships by definition, so there is deliberately no
  membership check on this path.

  What the token did not do until task 019f9b14 stage 3 is name its
  subject unambiguously. `meetings` is only `unique_index(:meetings,
  [:project_id, :slug])`, so `standup` can exist in two projects in two
  different orgs. Resolving by slug alone therefore either raised
  `Ecto.MultipleResultsError` (a 500 on a public, unauthenticated
  ingress) or — had it been "fixed" by taking the first match — would
  have admitted a guest holding org A's token into org B's meeting and
  its LiveKit room.

  So:

    * Token carries `meeting_id` (every token minted since that stage):
      resolve by id, then require the loaded row's `slug` to equal the
      URL slug. The id makes the subject exact; the slug re-check is
      defence in depth against a payload whose two identifiers disagree.
    * Token carries no `meeting_id` (legacy, pre-stage tokens): fall back
      to `resolve_meeting_by_slug_unambiguous/1`, which returns the
      meeting on exactly one match and `{:error, :invalid}` on zero or
      two-plus. An ambiguous legacy token is refused rather than gambling
      on a project, and the lookup never raises. With the 24h default
      expiry these age out within a day.

  ## Revocation lives here, not in the token module (task 019fb954)

  An HMAC is stateless: once signed it verifies until its embedded
  expiry passes, and nothing can un-issue it. `GuestInvite.verify/2` is
  a pure function with no `Repo` access and must stay that way, so
  revocation cannot live there. This function is already the
  `Repo`-backed resolver, so the gate goes here — after the signature
  clears, before the meeting is resolved.

  A token minted by `invite_guest/2` names a `meeting_invites` row via
  `:invite_id`. That row is the authority on whether the link still
  works:

    * row missing — `{:error, :invalid}`. A token naming an invite that
      no longer exists is not a capability.
    * `revoked_at` set — `{:error, :revoked}`.
    * row's `expires_at` in the past — `{:error, :expired}`. The row is
      authoritative and the token carries only a copy, so tampering with
      neither alone extends access: the token's expiry is checked by
      `verify/2` and the row's is checked here.
    * row's `meeting_id` disagrees with the payload's — `{:error,
      :invalid}`. `nil` disagrees with a uuid, so a payload carrying an
      `invite_id` but no `meeting_id` (a shape `invite_guest/2` never
      produces) is refused too.

  Because the token names a ROW, revoking one guest is a single-row
  `UPDATE` and touches no shared secret. Do NOT ever implement guest
  revocation by rotating `:meeting_guest_signing_key` or by stamping
  anything on the meeting — either kills every outstanding guest link at
  once, which is the opposite of what this exists to do.

  `invite_id: nil` (every token minted before this task, including
  everything the guest-link mint site in `MeetingLive` still produces)
  skips the lookup entirely and behaves exactly as it did before. That
  compatibility branch is load-bearing until those tokens age out.

  `PlatformWeb.MeetingLive` (with `chrome_mode: :none` on the `meet.`
  host scope) mounts against this resolver so guest-surface behavior
  can't drift from what `Meetings` intends to return. It maps `:revoked`
  onto the same rendered outcome as `:invalid` — a revoked guest is told
  the link does not work, not that it *used* to.

  Return shape:

    * `{:ok, %{state: :name_entry, meeting: %Meeting{}}}` — token
      verified, payload carried `display_name: nil`. The returned
      meeting has `:chat_space` preloaded (later `mint_guest_join_bundle`
      + `guest_join_event_payload` read `meeting.chat_space.slug`).
    * `{:ok, %{state: :in_meeting, meeting: %Meeting{},
      display_name: binary()}}` — token verified, payload carried a
      pre-provisioned display name. Caller should call
      `mint_guest_join_bundle/2` next.
    * `{:error, :expired}` — token past its own `expires_at`, or the
      named invite row past the row's.
    * `{:error, :revoked}` — the named invite row carries a `revoked_at`.
    * `{:error, :invalid}` — signature/shape check failed, slug mismatch,
      the meeting slug no longer resolves, the named invite row is gone,
      or the row and the payload name different meetings.
  """
  @spec resolve_guest_invite(String.t(), String.t()) ::
          {:ok, %{state: :name_entry, meeting: Meeting.t()}}
          | {:ok, %{state: :in_meeting, meeting: Meeting.t(), display_name: String.t()}}
          | {:error, :invalid | :expired | :revoked}
  def resolve_guest_invite(slug, token) when is_binary(slug) and is_binary(token) do
    case GuestInvite.verify(token) do
      {:error, :expired} ->
        {:error, :expired}

      {:error, :invalid} ->
        {:error, :invalid}

      {:ok, %{meeting_slug: payload_slug}} when payload_slug != slug ->
        # Slug tampering: URL says one meeting, payload says another.
        # Treat as invalid rather than trusting the payload — the URL is
        # what the host shared with the guest.
        {:error, :invalid}

      {:ok, %{meeting_slug: ^slug, display_name: display_name} = payload} ->
        # The row gate runs BEFORE the meeting is resolved: a revoked
        # link should not so much as read the meeting it used to admit to.
        with :ok <- check_invite_row(payload) do
          case resolve_invited_meeting(payload, slug) do
            {:error, :invalid} ->
              # Signature checked out but the target meeting has been
              # deleted, never existed, or (legacy slug-only token) the
              # slug matches more than one meeting and we refuse to guess.
              {:error, :invalid}

            {:ok, meeting} when is_binary(display_name) ->
              {:ok, %{state: :in_meeting, meeting: meeting, display_name: display_name}}

            {:ok, meeting} ->
              {:ok, %{state: :name_entry, meeting: meeting}}
          end
        end
    end
  end

  # Legacy token (anything minted before task 019fb954, which is every
  # token in the wild plus everything the `MeetingLive` guest-link mint
  # site still produces): it names no row, so there is nothing to check
  # and the answer must be exactly what it was before this stage. No
  # lookup, no new error. `verify/2` normalises the key in, so this is
  # `nil`-valued rather than absent by the time it reaches here.
  defp check_invite_row(%{invite_id: nil}), do: :ok

  # Row-bound token. The row — not the signature, and not the copy of
  # `expires_at` baked into the payload — decides whether this link still
  # works. See the `## Revocation lives here` section on
  # `resolve_guest_invite/2` for why each branch answers what it does.
  defp check_invite_row(%{invite_id: invite_id} = payload) when is_binary(invite_id) do
    case get_invite(invite_id) do
      nil ->
        {:error, :invalid}

      %Invite{revoked_at: %DateTime{}} ->
        {:error, :revoked}

      %Invite{} = invite ->
        cond do
          invite_row_expired?(invite) -> {:error, :expired}
          invite.meeting_id != Map.get(payload, :meeting_id) -> {:error, :invalid}
          true -> :ok
        end
    end
  end

  # Boundary lookup. `invite_id` comes out of a token payload: the HMAC
  # proves the payload was minted by a holder of the signing key, it does
  # NOT prove the value is a uuid. `Platform.UUID.valid?/1` and NOT
  # `Ecto.UUID.cast/1` — a bare cast hex-encodes any 16-byte binary into a
  # well-formed but INVENTED uuid, and a fabricated id is the last thing
  # you want deciding whether a capability was revoked. A malformed id
  # answers nil here, which the caller folds to `{:error, :invalid}`,
  # rather than raising `Ecto.Query.CastError` out of a public,
  # unauthenticated ingress.
  defp get_invite(invite_id) do
    if Platform.UUID.valid?(invite_id), do: Repo.get(Invite, invite_id), else: nil
  end

  defp invite_row_expired?(%Invite{expires_at: nil}), do: false

  defp invite_row_expired?(%Invite{expires_at: %DateTime{} = expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) == :lt

  # Id-bearing token: the payload names its subject exactly. Still require
  # the row's slug to match the URL slug the host actually shared.
  defp resolve_invited_meeting(%{meeting_id: meeting_id}, slug) when is_binary(meeting_id) do
    case get_meeting(meeting_id) do
      %Meeting{slug: ^slug} = meeting -> {:ok, Repo.preload(meeting, :chat_space)}
      _ -> {:error, :invalid}
    end
  rescue
    # A tampered-but-resigned payload could carry a non-UUID id. Ecto
    # raises on the cast rather than returning nil; a public ingress must
    # not 500 on that.
    #
    # As of task 019fa129 stage 4 this rescue is belt-and-braces: the lookup
    # above now goes through the guarded `get_meeting/1`, which returns nil.
    # Kept because it also covers a cast error raised by `Repo.preload/2`.
    Ecto.Query.CastError -> {:error, :invalid}
  end

  defp resolve_invited_meeting(_payload, slug), do: resolve_meeting_by_slug_unambiguous(slug)

  # Legacy (pre-019f9b14) slug-only token. `limit: 2` + `Repo.all` so 0 / 1 /
  # many are distinguishable without `Repo.get_by/3`'s
  # `Ecto.MultipleResultsError`. Safe-fail on both 0 and 2+: an ambiguous
  # token is refused, never resolved to an arbitrary project's meeting.
  defp resolve_meeting_by_slug_unambiguous(slug) when is_binary(slug) do
    Meeting
    |> where([m], m.slug == ^slug)
    |> limit(2)
    |> Repo.all()
    |> case do
      [meeting] -> {:ok, Repo.preload(meeting, :chat_space)}
      _none_or_ambiguous -> {:error, :invalid}
    end
  end

  @doc """
  Mint a LiveKit join bundle for a guest in the given meeting.

  Thin, name-stable alias over `guest_livekit_token/2` — introduced
  during the shellless-meeting consolidation so the guest ingress in
  `MeetingLive` (under `chrome_mode: :none`) has a "mint bundle" call
  name that names its intent. Returns
  `{:ok, %{token, identity, room_name, livekit_url}}`.
  """
  @spec mint_guest_join_bundle(Meeting.t(), String.t()) ::
          {:ok,
           %{
             token: String.t(),
             identity: String.t(),
             room_name: String.t(),
             livekit_url: String.t() | nil
           }}
          | {:error, :livekit_not_configured | :missing_display_name}
  def mint_guest_join_bundle(%Meeting{} = meeting, display_name),
    do: guest_livekit_token(meeting, display_name)

  @doc """
  Build the `join-meeting` push_event payload for a guest.

  Returns the exact map `MeetingClient` (see meeting_client.js) consumes
  today: `token` + `url` are load-bearing; `room_name` + `space_slug` are
  surfaced for parity with the authenticated path and to aid debug
  logs. Kept public so `MeetingLive`'s guest branch can push the same
  shape without duplicating the map literal at the call site.
  """
  @spec guest_join_event_payload(
          %{
            required(:token) => String.t(),
            required(:livekit_url) => String.t() | nil,
            required(:room_name) => String.t(),
            optional(any()) => any()
          },
          Meeting.t()
        ) :: %{
          token: String.t(),
          url: String.t() | nil,
          room_name: String.t(),
          space_slug: String.t() | nil
        }
  def guest_join_event_payload(bundle, %Meeting{} = meeting) do
    %{
      token: bundle.token,
      url: bundle.livekit_url,
      room_name: bundle.room_name,
      space_slug: meeting.chat_space && meeting.chat_space.slug
    }
  end

  defp maybe_put_org_id(attrs, nil), do: attrs
  defp maybe_put_org_id(attrs, org_id) when is_binary(org_id), do: Map.put(attrs, :org_id, org_id)

  @doc """
  The org `meeting` belongs to (through its project), or nil. Used by
  `Platform.Meetings.InviteMailer` to resolve the org's meeting sender.
  """
  @spec meeting_org_id(Meeting.t()) :: binary() | nil
  def meeting_org_id(%Meeting{} = meeting), do: resolve_meeting_org_id(meeting)

  defp resolve_meeting_org_id(%Meeting{project_id: nil}), do: nil

  defp resolve_meeting_org_id(%Meeting{project_id: project_id}) when is_binary(project_id) do
    case Repo.get(Platform.Tasks.Project, project_id) do
      %Platform.Tasks.Project{org_id: org_id} -> org_id
      _ -> nil
    end
  end

  # ── Invites (task 019fb954) ──────────────────────────────────────────────
  #
  # "Invited" used to be an inference: `MeetingNotifier` derived recipients
  # from the human participants of the meeting's backing chat space. You could
  # therefore not invite anyone who was not already in that space, nor invite
  # anyone *before* that membership existed. `meeting_invites` is the
  # declaration; these four functions are the whole public surface over it.
  #
  # THE GUEST TOKEN BINDS TO THE ROW, NOT TO THE MEETING. `invite_guest/2`
  # mints exactly one token per `meeting_invites` row, and there is
  # deliberately NO meeting-wide invite-link function on this module. A single
  # forwardable link is unattributable: whoever walks through it cannot be told
  # apart from anyone else who was handed the same string, so their speech has
  # no speaker in the transcript and any action item extracted from it has no
  # principal to land on. Per-row tokens also make revocation granular — an
  # issued HMAC cannot be un-issued, so `revoke_invite/1` stamping one row is
  # the only way to kill one guest's link without invalidating every other
  # guest's at the same time. Do not add a `meeting_invite_link/1`.
  #
  # The host picks the expiry per row (task 01a19ea6). A guest added BY NAME
  # in Add people defaults to the meeting's scheduled end
  # (`guest_invite_expiry/3` with `:meeting_end`, 24h when there is no future
  # end); the host can then move one row's expiry to the meeting end, 24h or
  # 7 days (`set_guest_invite_expiry/3`) or, once it has lapsed, mint that
  # person a fresh link (`renew_guest_invite/4`). Every one of those acts on
  # ONE row. There is still no meeting-wide link.

  # Guest links expire in 24h unless the caller says otherwise, matching
  # `GuestInvite`'s own `@default_expiry_seconds` so the row's `expires_at`
  # (authoritative) and the token payload's copy agree by construction.
  @guest_invite_default_expiry_hours 24

  @doc """
  The expiry, in hours, `invite_guest/2` mints a link with when the caller
  names none.

  Exposed so a UI that PROMISES an expiry before the row exists — the
  create sheet stages guests and mints nothing until submit — reads the
  number it will actually get instead of restating it. Two copies of a
  policy number drift, and the drifting copy is the one a user reads.
  """
  @spec guest_invite_default_expiry_hours() :: pos_integer()
  def guest_invite_default_expiry_hours, do: @guest_invite_default_expiry_hours

  @doc """
  Declare a user as an invitee of `meeting`.

  Serves BOTH account-holding kinds. An internal user and an external
  qualified user produce the same row — external-ness is not stored here, it
  is a property of the user's org membership (`org_memberships.external`),
  which `Platform.Accounts.ExternalAdmission.admit/2` already wrote. This
  function deliberately does not re-check that membership: an invite is a
  *declaration*, admission is a separate gate, and conflating them would mean
  a host could not name someone before their access was provisioned — the
  exact limitation this table exists to remove.

  Idempotent on the partial `unique_index(:meeting_invites, [:meeting_id,
  :user_id])`: re-inviting returns the EXISTING row as `{:ok, invite}` rather
  than an error, so a double-submit does not 500 a caller. The insert is still
  attempted and its constraint error still handled, so two concurrent callers
  race to the same row instead of one of them blowing up.

  A REVOKED row is the exception: re-inviting someone who was removed
  reinstates that row (clears `revoked_at` and its delivery receipt) and
  delivers the invitation again, rather than answering `{:ok, revoked_row}`
  for an invite that does not admit them (task 01a1b8a5 stage 5 review).

  Options: `:display_name`, `:email` — both optional, both pass-through. The
  user's own record is authoritative for their name, so these are only useful
  when the host wants to record what they typed.

  `:inviter_user_id` (task 01a10db7 stage 2) names the user doing the
  inviting. When given, the invitee is also offered to
  `Platform.Meetings.Ringing.ring_for_live_invite/3`, which rings them only if
  the meeting is live per the database and they are not the inviter. Without
  it (draft invites from the create sheet, the external path), nothing rings.
  It is also the inviter the invite email names (task 01a1a933 stage 3;
  without it, the meeting's creator).

  `notify_email: false` sends no invite email (the booking path, which
  sends its own confirmation). Default true; see
  `Platform.Meetings.InviteMailer`.

  A `user_id` that is not a well-formed UUID answers `{:error, changeset}` with
  the error on `:user_id`. It is checked with `Platform.UUID.valid?/1` before
  any query: `Repo.get_by/2` RAISES `Ecto.Query.CastError` on a malformed id
  rather than returning nil, and the host-facing UI downstream of this
  function will hand it a value straight out of a LiveView `params` map. An
  `Ecto.UUID.cast/1` guard would NOT do — it hex-encodes any 16-byte binary
  into a well-formed but invented UUID (see `RepoLookupBoundaryTest`).
  """
  @spec invite_user(Meeting.t(), binary(), keyword()) ::
          {:ok, Invite.t()} | {:error, Ecto.Changeset.t()}
  def invite_user(%Meeting{} = meeting, user_id, opts \\ []) when is_binary(user_id) do
    attrs = %{
      meeting_id: meeting.id,
      user_id: user_id,
      display_name: Keyword.get(opts, :display_name),
      email: Keyword.get(opts, :email)
    }

    if Platform.UUID.valid?(user_id) do
      case upsert_user_invite(meeting, user_id, attrs) do
        {:ok, %Invite{} = invite} ->
          deliver_invite(invite, meeting, mail_opts(opts))
          maybe_ring_live_invite(meeting, user_id, Keyword.get(opts, :inviter_user_id))
          {:ok, invite}

        {:error, _changeset} = error ->
          error
      end
    else
      {:error,
       %Invite{}
       |> Invite.changeset(Map.delete(attrs, :user_id))
       |> Ecto.Changeset.add_error(:user_id, "is invalid")}
    end
  end

  defp maybe_ring_live_invite(_meeting, _invitee, nil), do: :ok
  defp maybe_ring_live_invite(_meeting, invitee, invitee), do: :ok

  defp maybe_ring_live_invite(%Meeting{} = meeting, invitee, inviter) when is_binary(inviter) do
    Application.get_env(:platform, :ringing_module, Platform.Meetings.Ringing)
    |> apply(:ring_for_live_invite, [meeting, invitee, inviter])

    :ok
  rescue
    error ->
      Logger.warning(
        "[Meetings] live-invite ringing raised — meeting=#{meeting.id}: " <>
          Exception.message(error)
      )

      :ok
  end

  defp maybe_ring_live_invite(_meeting, _invitee, _inviter), do: :ok

  defp upsert_user_invite(%Meeting{} = meeting, user_id, attrs) do
    case Repo.get_by(Invite, meeting_id: meeting.id, user_id: user_id) do
      %Invite{revoked_at: %DateTime{}} = revoked ->
        reinstate_user_invite(revoked, attrs)

      %Invite{} = existing ->
        {:ok, existing}

      nil ->
        %Invite{}
        |> Invite.changeset(attrs)
        |> Repo.insert()
        |> case do
          {:ok, invite} ->
            {:ok, invite}

          {:error, changeset} ->
            # Lost a race with a concurrent invite of the same user: the
            # unique index fired between our lookup and our insert. The row
            # the other caller wrote is the answer, not an error.
            case Repo.get_by(Invite, meeting_id: meeting.id, user_id: user_id) do
              %Invite{} = existing -> {:ok, existing}
              nil -> {:error, changeset}
            end
        end
    end
  end

  # Re-inviting a member whose invite was revoked (task 01a1b8a5 stage 5
  # review). The partial unique index on `[meeting_id, user_id]` allows one
  # row per member, so the explicit re-invite reinstates THAT row rather
  # than inserting a second: `revoked_at` is cleared, and so is the delivery
  # receipt, because the revoked row's `delivered_at` would make
  # `InviteDelivery`'s claim answer `:already_delivered` and the person
  # would be invited on paper and never told. `delivery_space_id` is kept:
  # an external invitee's delivery space is reused, not re-minted. Before this, the revoked row
  # came back as `{:ok, invite}` and the caller reported success for an
  # invite that stayed revoked. Guarded on `revoked_at IS NOT NULL`, so two
  # racing re-invites reinstate once and both answer the live row.
  defp reinstate_user_invite(%Invite{} = revoked, attrs) do
    now = DateTime.utc_now()

    set =
      [
        revoked_at: nil,
        delivered_at: nil,
        delivery_carrier: nil,
        mail_delivery_id: nil,
        mail_error: nil,
        updated_at: now
      ] ++
        Enum.reject(
          [display_name: attrs[:display_name], email: attrs[:email]],
          fn {_key, value} -> is_nil(value) end
        )

    from(i in Invite, where: i.id == ^revoked.id and not is_nil(i.revoked_at), select: i)
    |> Repo.update_all(set: set)
    |> case do
      {1, [invite]} -> {:ok, invite}
      {0, _} -> {:ok, Repo.get!(Invite, revoked.id)}
    end
  end

  @doc """
  Declare a guest — someone with no account — as an invitee, and mint the
  signed link that lets them in.

  Returns `{:ok, %{invite: %Invite{}, token: binary, url: binary}}`.

  `display_name` is required. The database's `meeting_invites_identity_check`
  enforces it (a row with neither `user_id` nor `display_name` is an
  unattributable invite), but it is validated in the changeset too so the
  caller gets `{:error, changeset}` instead of a raised `Postgrex.Error`.

  Optional `email` — the only address a guest can be reached at, since they
  have no account. Optional `expires_in_hours`, defaulting to
  #{@guest_invite_default_expiry_hours}.

  Optional `expires_at` — an absolute `DateTime` in the future, usually from
  `guest_invite_expiry/3`. It wins over `expires_in_hours` when both are
  given. A past or non-`DateTime` value answers `{:error, changeset}` with
  the error on `:expires_at` and writes nothing: no row, no guest space, no
  token. Never cast a client-supplied timestamp into it.

  ## Order of operations, and why

  The row is inserted FIRST so its id exists to sign into the token. Then a
  per-invite guest chat space (`create_guest_chat_space/2` — identity
  bookkeeping, NOT the LiveKit routing space) and finally the token, carrying
  `invite_id`. That ordering is what makes the token revocable: the id it
  names is already durable when the signature is computed, so
  `revoke_invite/1` has a row to stamp and the resolver has a row to check.

  `expires_at` is written to the row AND copied into the token payload. The
  row is authoritative — a token's expiry cannot be shortened after issue,
  the row's can.

  One call, one row, one token. Calling this twice for two guests on one
  meeting yields two distinct tokens; there is no shared meeting-wide link
  (see the section comment above for why that matters).

  ## The returned `:url` is the short link (task 01a18d0a-ec37)

  The row is inserted with a `short_code` from
  `Platform.Meetings.GuestShortCode` on the same insert, and `:url` is
  `https://<guest host>/g/<short_code>`. `:token` is still returned, for
  callers that read the map, but it is never written anywhere: the short link
  re-mints a token from the row on every hit (`resolve_guest_short_code/1`).
  """
  @spec invite_guest(Meeting.t(), map() | keyword()) ::
          {:ok, %{invite: Invite.t(), token: binary(), url: binary()}}
          | {:error, Ecto.Changeset.t() | atom() | term()}
  def invite_guest(%Meeting{} = meeting, attrs) do
    if GuestInvite.guest_host_configured?() do
      do_invite_guest(meeting, attrs)
    else
      # Gate BEFORE any write. A row inserted here, or a guest chat space
      # minted here, would be an orphan: nothing can ever hand out a link
      # to it. Failing closed means no invite, no space, no token.
      Logger.warning(
        "refusing to mint a guest invite for meeting #{meeting.id}: " <>
          ":meeting_guest_host is not configured (set MEETING_GUEST_HOST)"
      )

      {:error, :guest_host_not_configured}
    end
  end

  # How many fresh codes `insert_guest_invite/2` tries before giving up. A
  # collision of two 128-bit random codes is not expected to happen at all;
  # the bound exists so a unique-violation that is NOT a coincidence (a
  # broken generator, say) fails with the changeset instead of looping.
  @guest_short_code_attempts 3

  defp do_invite_guest(%Meeting{} = meeting, attrs) do
    attrs = normalize_attrs(attrs)

    expiry = guest_invite_expires_at(attrs, DateTime.utc_now())

    expires_at =
      case expiry do
        {:ok, %DateTime{} = at} -> at
        {:error, _message} -> nil
      end

    display_name = Map.get(attrs, :display_name)

    changeset =
      %Invite{}
      |> Invite.changeset(%{
        meeting_id: meeting.id,
        display_name: display_name,
        email: Map.get(attrs, :email),
        expires_at: expires_at
      })
      |> Ecto.Changeset.validate_required([:display_name])
      |> put_expiry_error(expiry)

    with {:ok, invite} <- insert_guest_invite(changeset, @guest_short_code_attempts),
         {:ok, guest_space} <-
           create_guest_chat_space(meeting, Map.get(attrs, :host_user_id)) do
      token =
        GuestInvite.sign(
          meeting.slug,
          DateTime.to_unix(expires_at),
          invite.display_name,
          guest_space_id: guest_space.id,
          meeting_id: meeting.id,
          # The whole point: this token names ONE row, so it can be revoked
          # on its own.
          invite_id: invite.id
        )

      deliver_invite(invite, meeting,
        notify_email: Map.get(attrs, :notify_email, true),
        inviter_user_id: Map.get(attrs, :host_user_id)
      )

      # `token` is returned to the caller (booking links read the map) and
      # written nowhere. The URL handed out is the short one; it re-mints a
      # token from the row on every hit.
      {:ok, %{invite: invite, token: token, url: guest_short_url(invite.short_code)}}
    end
  end

  # The code goes on the SAME insert as the row, so the row and its code
  # commit together: no second write, and no window in which a guest row
  # exists without a short link. On a unique violation of the short_code
  # index, try again with a new code; any other error is returned as is.
  defp insert_guest_invite(changeset, attempts_left) do
    changeset
    |> Ecto.Changeset.put_change(:short_code, GuestShortCode.generate())
    |> Repo.insert()
    |> case do
      {:error, %Ecto.Changeset{errors: errors} = failed}
      when attempts_left > 1 ->
        if Keyword.has_key?(errors, :short_code),
          do: insert_guest_invite(changeset, attempts_left - 1),
          else: {:error, failed}

      result ->
        result
    end
  end

  @doc """
  The personal join URL for a guest invite ROW that already exists.

  `invite_guest/2` returns a token once, at mint time, and nothing stores
  it — a signed token is a capability, not a record. The detail panel has
  to answer "what link do I send this person?" long after that call
  returned, so the answer is re-derived from the row rather than looked
  up.

  ## Short link first (task 01a18d0a-ec37)

  A row carrying a `short_code` gets `https://<guest host>/g/<short_code>`,
  which needs no token in the URL at all: `resolve_guest_short_code/1`
  re-mints one on every hit through the same `guest_token_for_invite/2`
  used below. A row with no code (not expected: codes are written at insert
  and were backfilled) gets the long `/<slug>/<token>` form described here.
  This function is called during render and never writes a code.

  ## Re-minting is not re-issuing

  The new token carries a fresh `signed_at` and is therefore a different
  STRING from the one the host got at mint time, but it names the same
  `meeting_invites` row and the same expiry. Both links live and die
  together: `resolve_guest_invite/2` gates on the ROW's `revoked_at` and
  the ROW's `expires_at`, so revoking the invite kills every token ever
  minted for it. There is no way for this function to widen access — it
  can only restate a capability the row already grants.

  Two guests therefore still get two links that cannot be swapped: each
  token verifies back to its OWN `invite_id`, which is exactly the
  property a meeting-wide link destroys.

  ## `guest_space_id` is deliberately absent

  `invite_guest/2` signs the id of the per-link guest chat space it mints.
  Nothing in the codebase READS that key back out — `verify/2` normalises
  it and every consumer ignores it — and the invite row does not record
  which space it was, so there is nothing to re-sign here and no observable
  difference from omitting it. Recorded rather than papered over: if a
  reader for it ever lands, this function needs a persisted id first.

  ## Guest rows only

  There is no clause for an account-holding invitee (`user_id` set) or for
  an external row awaiting a grant (`expires_at` nil): neither has a signed
  link, so asking for one is a caller bug. It raises `FunctionClauseError`
  naming the shape rather than returning a URL that cannot admit anyone.

  ## No host, no link

  Returns `nil` when `:meeting_guest_host` is unset or blank. The caller
  (`MeetingLive`'s copy control) already treats `nil` as "this row has no
  link to copy", which is the truth in an environment where guest links
  do not resolve anywhere. Interpolating a `nil` host would yield
  `https:///slug/token` — malformed but still minted, which is not
  failing closed.
  """
  @spec guest_invite_link(Meeting.t(), Invite.t()) :: String.t() | nil
  def guest_invite_link(
        %Meeting{id: meeting_id} = meeting,
        %Invite{
          meeting_id: meeting_id,
          user_id: nil,
          expires_at: %DateTime{}
        } = invite
      ) do
    case invite.short_code do
      code when is_binary(code) ->
        guest_short_url(code)

      nil ->
        # Defensive only: every guest row gets a code at insert, and the
        # migration backfilled the rows that predate it. This runs during
        # render (`MeetingLive`'s copy control), so it never writes a code;
        # it falls back to the long form, which still admits.
        guest_invite_url(meeting, guest_token_for_invite(meeting, invite))
    end
  end

  # The one place a token is minted for an EXISTING guest row: the long link
  # above and every short-link hit (`resolve_guest_short_code/1`) both come
  # through here, so the two cannot disagree on what the row grants.
  # `guest_space_id` is deliberately absent; see `guest_invite_link/2`.
  defp guest_token_for_invite(
         %Meeting{id: meeting_id} = meeting,
         %Invite{meeting_id: meeting_id, user_id: nil, expires_at: %DateTime{} = expires_at} =
           invite
       ) do
    GuestInvite.sign(
      meeting.slug,
      DateTime.to_unix(expires_at),
      invite.display_name,
      meeting_id: meeting.id,
      invite_id: invite.id
    )
  end

  @doc """
  Resolve the code from a short guest link (`/g/<code>`) into the meeting and
  a freshly minted guest token for it (task 01a18d0a-ec37).

  Nothing is stored but the code. The token is re-minted from the invite row
  with `guest_token_for_invite/2`, exactly as `guest_invite_link/2` does, and
  then passed UNCHANGED through `resolve_guest_invite/2`. That is the whole
  check: expiry comes from the row's `expires_at`, revocation from its
  `revoked_at` (both via `check_invite_row/1`), and a deleted meeting fails
  the meeting lookup there. This function never extends an expiry and never
  mints for an account-holder row (`user_id` set), which has no guest link.

    * `{:ok, %{meeting: meeting, token: token}}` — the caller redirects to
      `/<meeting.slug>/<token>`, the existing guest ingress, which verifies
      the token again on mount.
    * `{:error, :invalid}` — malformed code (refused before any query), no
      guest row with this code, or anything `resolve_guest_invite/2` calls
      invalid.
    * `{:error, :expired}` / `{:error, :revoked}` — from the row.
  """
  @spec resolve_guest_short_code(term()) ::
          {:ok, %{meeting: Meeting.t(), token: String.t()}}
          | {:error, :invalid | :expired | :revoked}
  def resolve_guest_short_code(code) do
    if GuestShortCode.valid_format?(code) do
      do_resolve_guest_short_code(code)
    else
      {:error, :invalid}
    end
  end

  defp do_resolve_guest_short_code(code) do
    query =
      from(i in Invite,
        join: m in assoc(i, :meeting),
        where: i.short_code == ^code and is_nil(i.user_id) and not is_nil(i.expires_at),
        preload: [meeting: m]
      )

    case Repo.one(query) do
      %Invite{meeting: %Meeting{} = meeting} = invite ->
        token = guest_token_for_invite(meeting, invite)

        case resolve_guest_invite(meeting.slug, token) do
          {:ok, %{meeting: resolved}} -> {:ok, %{meeting: resolved, token: token}}
          {:error, reason} -> {:error, reason}
        end

      nil ->
        {:error, :invalid}
    end
  end

  # ── In-call human invites (task 01a18d0a-ec37 stage 2) ───────────────────

  @doc """
  Whether `user` may invite people into `meeting` from inside the live call.

  Not host-only: any signed-in human with access to the meeting may invite.
  Access is either of the two rules the call surfaces already admit on:

    * a `chat_participants` row in the meeting's bound space
      (`SpaceAccess.authorize_writer/2`), which is how a quickmeet caller and
      every room participant got into the call, or
    * the meeting listing rule (`get_meeting_for_user/2`), which is how a
      `/meetings/:slug` viewer got onto the page.

  A `nil` user (an anonymous guest) and a user record with no binary id are
  refused before any query.
  """
  @spec human_inviter?(Meeting.t() | nil, map() | nil) :: boolean()
  def human_inviter?(%Meeting{} = meeting, %{id: user_id} = user) when is_binary(user_id) do
    space_member? =
      is_binary(meeting.chat_space_id) and
        match?({:ok, _}, SpaceAccess.authorize_writer(meeting.chat_space_id, {:user, user_id}))

    space_member? or match?({:ok, _}, get_meeting_for_user(user, meeting.id))
  end

  def human_inviter?(_meeting, _user), do: false

  @doc """
  Record an email address on an EXISTING guest invite ("+ Add email
  (optional)" in the call's human invite control).

  The row is the one `invite_guest/2` returned, held by the caller; nothing is
  looked up. It must belong to `meeting` and be a guest row (`user_id` nil),
  or this raises `FunctionClauseError` naming the shape. The address goes
  through `Invite.changeset/2`, so a malformed one answers
  `{:error, changeset}` and leaves the invite (and its link) untouched. A row
  deleted in the meantime answers `{:error, changeset}` with the error on
  `:id` rather than raising.

  No delivery is attempted: there is no outbound email path in this
  repository (see `Platform.Meetings.InviteDelivery`), so the address is
  recorded on the row, not sent to.
  """
  @spec add_guest_invite_email(Meeting.t(), Invite.t(), term()) ::
          {:ok, Invite.t()} | {:error, Ecto.Changeset.t()}
  def add_guest_invite_email(
        %Meeting{id: meeting_id},
        %Invite{meeting_id: meeting_id, user_id: nil} = invite,
        email
      ) do
    invite
    |> Invite.changeset(%{email: email |> to_string() |> String.trim()})
    |> Ecto.Changeset.validate_required([:email], message: "enter an email address")
    |> Repo.update(stale_error_field: :id)
  end

  # `:expires_at` (absolute) wins over `:expires_in_hours` (relative). An
  # explicit `:expires_at` that is not a future `DateTime` is refused rather
  # than replaced by the default: a caller that named a moment and got a
  # different one would hand out a link that dies at a time nobody chose.
  defp guest_invite_expires_at(attrs, now) do
    case Map.fetch(attrs, :expires_at) do
      {:ok, %DateTime{} = at} ->
        if DateTime.compare(at, now) == :gt,
          do: {:ok, at},
          else: {:error, "must be in the future"}

      {:ok, nil} ->
        {:ok, default_guest_expires_at(attrs, now)}

      {:ok, _other} ->
        {:error, "is invalid"}

      :error ->
        {:ok, default_guest_expires_at(attrs, now)}
    end
  end

  defp default_guest_expires_at(attrs, now) do
    hours = Map.get(attrs, :expires_in_hours) || @guest_invite_default_expiry_hours
    DateTime.add(now, trunc(hours * 3600), :second)
  end

  defp put_expiry_error(changeset, {:ok, _at}), do: changeset

  defp put_expiry_error(changeset, {:error, message}),
    do: Ecto.Changeset.add_error(changeset, :expires_at, message)

  # The fallback the UI names when a meeting has no future scheduled end.
  @guest_invite_fallback_hours 24

  @doc """
  The absolute expiry a host's CHOICE resolves to for a guest link on
  `meeting` (task 01a19ea6).

    * `:meeting_end` — `meeting.scheduled_end_at` when it is set AND after
      `now`; otherwise `now` + #{@guest_invite_fallback_hours}h, the fallback
      the UI names (`meeting_end_expiry?/2` says which one applied).
    * `:hours_24` — `now` + 24 hours.
    * `:days_7` — `now` + 7 days.

  Any other choice raises `ArgumentError`. Choices are atoms the caller maps
  from a fixed string allowlist; a client-supplied timestamp is never cast.
  """
  @spec guest_invite_expiry(Meeting.t(), :meeting_end | :hours_24 | :days_7, DateTime.t()) ::
          DateTime.t()
  def guest_invite_expiry(meeting, choice, now \\ DateTime.utc_now())

  def guest_invite_expiry(%Meeting{} = meeting, :meeting_end, %DateTime{} = now) do
    if meeting_end_expiry?(meeting, now),
      do: meeting.scheduled_end_at,
      else: DateTime.add(now, @guest_invite_fallback_hours * 3600, :second)
  end

  def guest_invite_expiry(%Meeting{}, :hours_24, %DateTime{} = now),
    do: DateTime.add(now, 24 * 3600, :second)

  def guest_invite_expiry(%Meeting{}, :days_7, %DateTime{} = now),
    do: DateTime.add(now, 7 * 24 * 3600, :second)

  def guest_invite_expiry(%Meeting{}, choice, _now) do
    raise ArgumentError, "no guest invite expiry choice #{inspect(choice)}"
  end

  @doc """
  Whether `guest_invite_expiry(meeting, :meeting_end, now)` resolves to the
  meeting's real scheduled end (`true`) or fell back to 24 hours because
  there is no scheduled end, or it is not after `now` (`false`).
  """
  @spec meeting_end_expiry?(Meeting.t(), DateTime.t()) :: boolean()
  def meeting_end_expiry?(meeting, now \\ DateTime.utc_now())

  def meeting_end_expiry?(%Meeting{scheduled_end_at: %DateTime{} = ends_at}, %DateTime{} = now),
    do: DateTime.compare(ends_at, now) == :gt

  def meeting_end_expiry?(%Meeting{}, %DateTime{}), do: false

  @doc """
  Move ONE guest row's expiry to the host's `choice` (see
  `guest_invite_expiry/3`). Returns `{:ok, invite}`.

  The row is loaded by `invite_id` SCOPED to `meeting.id`, guest rows only
  (`user_id` nil, an `expires_at` set) and not revoked. A forged id from
  another meeting, a member row, a revoked row or a malformed id answers
  `{:error, :not_found}` and writes nothing. A row that has already expired
  answers `{:error, :expired}`: that person gets a new link through
  `renew_guest_invite/4` instead, so a lapsed link is never silently revived.

  Only `expires_at` changes. Nothing is re-delivered. Because
  `resolve_guest_invite/2` gates on the ROW's `expires_at`, the change
  reaches a link that was already shared, as far as that link's own baked
  expiry allows.
  """
  @spec set_guest_invite_expiry(Meeting.t(), binary(), :meeting_end | :hours_24 | :days_7) ::
          {:ok, Invite.t()} | {:error, :not_found | :expired | Ecto.Changeset.t()}
  def set_guest_invite_expiry(%Meeting{} = meeting, invite_id, choice) do
    now = DateTime.utc_now()
    expires_at = guest_invite_expiry(meeting, choice, now)

    case get_live_guest_invite(meeting, invite_id) do
      nil ->
        {:error, :not_found}

      %Invite{} = invite ->
        if guest_row_expired?(invite, now) do
          {:error, :expired}
        else
          invite
          |> Ecto.Changeset.change(expires_at: expires_at)
          |> Repo.update()
        end
    end
  end

  @doc """
  Give a guest whose link has EXPIRED a fresh one (task 01a19ea6).

  Returns `{:ok, %{invite, token, url}}`, the shape `invite_guest/2` returns.

  Only for a guest row of `meeting` (scoped exactly as
  `set_guest_invite_expiry/3`) whose `expires_at` is past and `revoked_at`
  nil. A missing, forged, member or revoked row answers `{:error, :not_found}`;
  a row that has not expired answers `{:error, :not_expired}`. Both write
  nothing: renewal is not a second live link for the same person.

  ## Mint first, then revoke

  A NEW per-person row is minted through `invite_guest/2` (same display name
  and email, `expires_at` from `guest_invite_expiry/3`): a new token, a new
  guest chat space and the normal delivery record. Only THEN is the old row
  revoked. The other order leaves a window in which `list_invites/2` can be
  empty, and an empty invite list widens `recipients_for_meeting/1` to every
  participant of the backing space (see the `InviteControl` moduledoc).

  The old row is REVOKED, not left: its link is already dead by expiry, and
  the revocation stamps when it was replaced and drops it from
  `list_invites/2`, so the list shows one row for that person.

  The old row is locked for the duration, so two renewals racing on one row
  mint one new link, not two.
  """
  @spec renew_guest_invite(
          Meeting.t(),
          binary(),
          :meeting_end | :hours_24 | :days_7,
          binary() | nil
        ) ::
          {:ok, %{invite: Invite.t(), token: binary(), url: binary()}}
          | {:error, :not_found | :not_expired | term()}
  def renew_guest_invite(%Meeting{} = meeting, invite_id, choice, host_user_id) do
    now = DateTime.utc_now()
    expires_at = guest_invite_expiry(meeting, choice, now)

    Repo.transaction(fn ->
      with %Invite{} = old <- get_live_guest_invite(meeting, invite_id, lock: true),
           true <- guest_row_expired?(old, now) || :not_expired,
           {:ok, minted} <-
             invite_guest(meeting, %{
               display_name: old.display_name,
               email: old.email,
               host_user_id: host_user_id,
               expires_at: expires_at
             }),
           {:ok, _revoked} <- revoke_invite(old) do
        minted
      else
        nil -> Repo.rollback(:not_found)
        :not_expired -> Repo.rollback(:not_expired)
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  # A guest row of THIS meeting that still carries a link: user_id nil,
  # expires_at set, not revoked. Everything else is `nil`, so a forged id
  # cannot reach a member row or another meeting's guest.
  defp get_live_guest_invite(meeting, invite_id, opts \\ [])

  defp get_live_guest_invite(%Meeting{id: meeting_id}, invite_id, opts)
       when is_binary(invite_id) do
    if Platform.UUID.valid?(invite_id) do
      query =
        from(i in Invite,
          where:
            i.id == ^invite_id and i.meeting_id == ^meeting_id and is_nil(i.user_id) and
              not is_nil(i.expires_at)
        )
        |> exclude_revoked()

      query = if Keyword.get(opts, :lock, false), do: lock(query, "FOR UPDATE"), else: query

      Repo.one(query)
    end
  end

  defp get_live_guest_invite(_meeting, _invite_id, _opts), do: nil

  defp guest_row_expired?(%Invite{expires_at: %DateTime{} = at}, now),
    do: DateTime.compare(at, now) != :gt

  # ── External invites (task 019fb955-1d7b, stage 2) ───────────────────────
  #
  # One input from the host's picker has to answer three questions — is this
  # a member, an external account-holder, or a stranger — and the stranger
  # branch has to survive a unique index that bites on the SECOND meeting,
  # not the first. `resolve_invite_candidates/2` answers the first question;
  # `invite_external_user/3` acts on the other two.

  # Deliberately the SAME predicate `Platform.Accounts.User.changeset/2`
  # validates `:email` with. The picker must not offer an address the
  # account schema would later refuse — that would be an invite that can
  # never resolve to a login.
  @invite_email_format ~r/^[^\s]+@[^\s]+$/

  @doc """
  Resolve one picker query into the two things a host may act on: the
  account-holders it matches, and — **only when it matches none** — the
  external address it could be.

  Returns `%{users: [User.t()], email: binary() | nil}`.

  ## The two are mutually exclusive by construction

  A query that matches a member must never also offer "invite as external
  guest": the host picks the wrong one, and a colleague who already has an
  account gets a staged external grant instead of the membership they
  have. Making that impossible in a template `:if` is one edit away from
  regressing, so it is enforced structurally here — `guest_option/3`
  dispatches on the users list and the non-empty head returns `nil` before
  the address is ever examined. There is no code path that populates both.

  ## Search is not re-implemented

  `users` comes from `Platform.Accounts.list_users/1`, which already ilikes
  name OR email and already drops `archived_at` rows. This mirrors
  `PlatformWeb.Live.Chat.NewConversationComponent`'s picker: the same
  server-side filter runs on open and on every keystroke, so a second
  search with its own drift is neither needed nor wanted.

  ## Options

    * `:exclude_user_ids` — user ids already invited or staged in this
      picker session. Dropped from `users`.
    * `:exclude_emails` — addresses already invited or staged. Dropped from
      `users` (matching on `User.email`) **and** suppressed as the `:email`
      option, so the same person cannot be added twice from either side of
      the fork.
  """
  @spec resolve_invite_candidates(binary() | nil, keyword()) ::
          %{users: [User.t()], email: binary() | nil}
  def resolve_invite_candidates(query, opts \\ []) do
    trimmed = query |> to_string() |> String.trim()

    excluded_ids = opts |> Keyword.get(:exclude_user_ids, []) |> MapSet.new()

    excluded_emails =
      opts
      |> Keyword.get(:exclude_emails, [])
      |> Enum.map(&String.trim(to_string(&1)))
      |> MapSet.new()

    matched = Accounts.list_users(query: trimmed)

    users =
      Enum.reject(matched, fn user ->
        MapSet.member?(excluded_ids, user.id) or MapSet.member?(excluded_emails, user.email)
      end)

    # The guest option is decided against the UNFILTERED match set, not the
    # post-exclusion one. Otherwise excluding an already-invited member
    # empties `users` and the fork re-opens on their own address — offering
    # to stage an external grant for a colleague who has an account. The
    # invariant is "this query matches a member", which exclusion does not
    # change.
    %{users: users, email: guest_option(trimmed, matched, excluded_emails)}
  end

  # A match on a member forecloses the external option. This head is the
  # enforcement — not a caller-side check.
  defp guest_option(_trimmed, [_ | _], _excluded), do: nil

  defp guest_option(trimmed, [], excluded) do
    if Regex.match?(@invite_email_format, trimmed) and
         not MapSet.member?(excluded, trimmed) do
      trimmed
    else
      nil
    end
  end

  @doc """
  Invite an email address that the host typed rather than picked, staging
  whatever access the invitee will need to actually arrive.

  Returns `{:ok, %Invite{}}` or `{:error, changeset | reason}`.

  ## Why a real grant row, not a note-to-self

  `PlatformWeb.Plugs.ExternalUserScope` is a fail-closed allowlist. An
  external user who signs in carrying no grant lands in the external
  holding view and can never reach `/meetings/:slug` — so an invite that
  merely *records intent* is an invite guaranteed to fail at the door.
  A staged `pending_external_grants` row is the least privilege this
  system can express (one space, role `member`, empty DM allowlist), and
  `Platform.Tenancy.ExternalGrants.apply_grant/2` materializes it on first
  login with no admin step in between. That is what lets the dropdown stay
  open to every host instead of routing through an operator.

  ## Three branches, one address

    1. **The address already has a `users` row.** Delegate to
       `invite_user/3` (idempotent on `[:meeting_id, :user_id]`) and seat
       them in this meeting's chat space with
       `ExternalGrants.add_space_participants/2`. That helper exists
       precisely so an already-provisioned external user does not get a
       second grant row — see its docstring; do not re-derive it.

    2. **No user, but a grant row exists for the address.** Widen the grant
       on file via `ExternalGrants.add_pending_space_grant/2` rather than
       inserting a second one.

    3. **Neither.** `ExternalGrants.create_grant/1` at the least-privileged
       shape, `target_org_id` resolved meeting -> project -> org.

  ## The index that forces branches 2 and 3 apart

  `pending_external_grants` carries `unique_index([:email]) WHERE email IS
  NOT NULL`, and it is **not** partial on `applied_at`. An applied grant
  still occupies the slot. So a naive `create_grant/1` for the same address
  on a SECOND meeting violates the index — and keeps violating it forever
  once the first grant has been applied.

  The branch is taken on `ExternalGrants.get_grant_by_email/1`, NOT on
  `lookup_by_email_or_sub/1`. The latter filters `applied_at IS NULL` and
  is therefore blind to exactly the rows that would kill the insert;
  branching on it is fail-open.

  ## The invite row

  Written in all three branches, because an invitee who does not render is
  not invited. Branch 1 sets `user_id`. Branches 2 and 3 write `email`
  with `user_id` NULL, `expires_at` NULL and no token — this is an
  external invite awaiting a login, NOT a guest with a signed link.

  Two consequences worth naming:

    * `display_name` is set (defaulting to the address) because
      `meeting_invites_identity_check` requires `user_id IS NOT NULL OR
      display_name IS NOT NULL`. An email-only row with a NULL
      `display_name` raises `Postgrex.Error`; it is not a legal row.
    * `Invite.kind/1` returns `:guest` for this row, since it dispatches on
      `user_id: nil`. Any UI tag distinguishing external-invite from guest
      must therefore NOT be derived from `kind/1` alone.

  Idempotent per `[meeting_id, email]`: there is no unique index covering
  that pair (the one on the table is partial on `user_id IS NOT NULL`, so
  it does not constrain these rows), so re-invites are deduped by lookup
  before insert.

  ## Options

    * `:display_name` — what the host typed, if anything. Defaults to the
      address.
  """
  @spec invite_external_user(Meeting.t(), binary(), keyword()) ::
          {:ok, Invite.t()} | {:error, Ecto.Changeset.t() | term()}
  def invite_external_user(%Meeting{} = meeting, email, opts \\ []) when is_binary(email) do
    address = String.trim(email)
    space_grant = %{"space_id" => meeting.chat_space_id, "role" => "member"}

    case Repo.get_by(User, email: address) do
      %User{} = user ->
        # Branch 1. Seat them BEFORE the invite row so the delivery that
        # `invite_user/3` runs in-line has a space the recipient is in.
        with :ok <- ExternalGrants.add_space_participants(user, [space_grant]) do
          invite_user(meeting, user.id, Keyword.put(opts, :email, address))
        end

      nil ->
        with {:ok, _grant} <- stage_external_grant(meeting, address, space_grant) do
          upsert_external_invite(meeting, address, opts)
        end
    end
  end

  # Branches 2 and 3. Reads through `get_grant_by_email/1` — the
  # applied-blind `lookup_by_email_or_sub/1` would return nil for a row
  # that still owns the unique-index slot.
  defp stage_external_grant(%Meeting{} = meeting, address, space_grant) do
    case ExternalGrants.get_grant_by_email(address) do
      %PendingExternalGrant{} = grant ->
        ExternalGrants.add_pending_space_grant(grant, space_grant)

      nil ->
        ExternalGrants.create_grant(%{
          email: address,
          target_org_id: external_grant_org_id!(meeting),
          space_grants: [space_grant],
          dm_allowlist_org_ids: [],
          applied_at: nil
        })
    end
  end

  # `target_org_id` is NOT NULL and a grant staged into the wrong org is a
  # silent privilege error, so an unresolvable org RAISES rather than
  # defaulting. `meetings.project_id` is NOT NULL with an FK, so reaching
  # here means the project carries no `org_id` — a broken row, not a case
  # to paper over.
  defp external_grant_org_id!(%Meeting{} = meeting) do
    case resolve_meeting_org_id(meeting) do
      org_id when is_binary(org_id) ->
        org_id

      nil ->
        raise ArgumentError,
              "cannot stage an external grant for meeting #{meeting.id}: " <>
                "its project resolves to no org_id"
    end
  end

  # No unique index covers [meeting_id, email] for user_id-NULL rows, so
  # dedupe is a lookup. Scoped to `is_nil(user_id)` on purpose: branch 1
  # writes a row carrying BOTH a user_id and this address, and that row is
  # a different invite with a different owner.
  defp upsert_external_invite(%Meeting{} = meeting, address, opts) do
    # A revoked row is not an invite (task 01a1b8a5 stage 5 review): it
    # stays as evidence and a re-invite writes a live row beside it. No
    # unique index covers these rows, so nothing forces reinstatement.
    result =
      Invite
      |> where([i], i.meeting_id == ^meeting.id and i.email == ^address and is_nil(i.user_id))
      |> exclude_revoked()
      |> order_by([i], asc: i.inserted_at)
      |> limit(1)
      |> Repo.one()
      |> case do
        %Invite{} = existing ->
          {:ok, existing}

        nil ->
          %Invite{}
          |> Invite.changeset(%{
            meeting_id: meeting.id,
            email: address,
            display_name: Keyword.get(opts, :display_name) || address
          })
          |> Repo.insert()
      end

    with {:ok, invite} <- result do
      deliver_invite(invite, meeting, mail_opts(opts))
      {:ok, invite}
    end
  end

  @doc """
  Build the calendar-link path for `meeting`.

  Returns a PATH, not a URL — no scheme, no host. `core` is a public
  repository and nothing here hardcodes or threads a hostname; the caller
  that renders this into a UI or a message is responsible for absolutising
  it against its own endpoint.

  The token is a per-MEETING bearer capability minted by
  `Platform.Meetings.CalendarLink` — one meeting, one link, no expiry.
  Contrast `invite_guest/2`, whose token is per-invite and admits to a
  room; this one discloses calendar metadata only.
  """
  @spec calendar_link_path(Meeting.t()) :: String.t()
  def calendar_link_path(%Meeting{id: id}) when is_binary(id) do
    "/meetings/#{id}/invite.ics?token=#{CalendarLink.sign(id)}"
  end

  # Delivery runs SYNCHRONOUSLY AND IN-LINE on the success path of both
  # invite functions — not as a PubSub broadcast consumed by a GenServer.
  # "Cannot fail for want of a role" means the send sits in the same call
  # stack as the insert, with no runtime, no dispatcher and no role lookup
  # in between; a dropped subscription is invisible.
  #
  # It is a side effect and stays one: it never changes either function's
  # return shape, and a raise inside it never turns a committed invite row
  # into an error for the caller. Same posture as
  # `MeetingNotifier.emit_inbox_row/4`.
  #
  # `opts` are the invite email's (task 01a1a933 stage 3): `notify_email`,
  # `inviter_user_id`, `inviter_time_zone`. See `InviteDelivery.deliver/3`.
  defp deliver_invite(%Invite{} = invite, %Meeting{} = meeting, opts) do
    InviteDelivery.deliver(invite, meeting, opts)
  rescue
    error ->
      Logger.warning(
        "[Meetings] invite delivery raised — invite=#{invite.id} " <>
          "meeting=#{meeting.id}: #{inspect(error)}"
      )

      {:error, :delivery_raised}
  end

  # The invite-email options `invite_user/3` and the external path accept.
  defp mail_opts(opts) do
    [
      notify_email: Keyword.get(opts, :notify_email, true),
      inviter_user_id: Keyword.get(opts, :inviter_user_id),
      inviter_time_zone: Keyword.get(opts, :inviter_time_zone)
    ]
  end

  @doc """
  Did the invite email for `invite` fail (task 01a1a933 stage 3)? True when
  no email was queued for a reason the host should act on (`mail_error`),
  or when the preloaded `:mail_delivery` was later `failed` or `refused`.
  Mirrors `Platform.Calendar.BookingLinks.receipts/1`. An opted-out member,
  a name-only guest or an unloaded delivery with no error is not a failure.
  """
  @spec invite_mail_failed?(Invite.t()) :: boolean()
  def invite_mail_failed?(%Invite{mail_error: error}) when is_binary(error) and error != "",
    do: true

  def invite_mail_failed?(%Invite{mail_delivery: %Platform.Mail.Delivery{status: status}}),
    do: status in ["failed", "refused"]

  def invite_mail_failed?(%Invite{}), do: false

  @doc """
  List a meeting's declared invitees, oldest first.

  `include_revoked: false` by default — a revoked invitee is not an invitee,
  and every reader in v1 (the notifier above all) wants the live set. Pass
  `include_revoked: true` for an audit view.

  `preload: assocs` preloads the given associations (e.g. `[:user]` for a
  member invitee's name) so web callers need not reach for `Repo` themselves.

  Ordered by `inserted_at`, with `id` as a tiebreak so the order is total
  rather than merely usually-stable; ids are UUIDv7, so the tiebreak sorts the
  same direction as the timestamp.

  A malformed `meeting_id` answers `[]`. `where: i.meeting_id == ^meeting_id`
  pins a UUID column, so it raises `Ecto.Query.CastError` on a bad id exactly
  as `Repo.get/2` would — an empty invitee list is the same answer the query
  would give for any id that names no meeting.
  """
  @spec list_invites(binary(), keyword()) :: [Invite.t()]
  def list_invites(meeting_id, opts \\ [])

  def list_invites(meeting_id, opts) when is_binary(meeting_id) do
    if Platform.UUID.valid?(meeting_id) do
      do_list_invites(meeting_id, opts)
    else
      []
    end
  end

  defp do_list_invites(meeting_id, opts) do
    query =
      from(i in Invite,
        where: i.meeting_id == ^meeting_id,
        order_by: [asc: i.inserted_at, asc: i.id]
      )

    query =
      if Keyword.get(opts, :include_revoked, false) do
        query
      else
        exclude_revoked(query)
      end

    query
    |> Repo.all()
    |> Repo.preload(Keyword.get(opts, :preload, []))
  end

  # The single definition of "not revoked" on this module. `do_list_invites/2`
  # and `active_invite_query/1` both compose it, so a change to what revocation
  # means cannot land in the listing and miss the access gate.
  defp exclude_revoked(query), do: from(i in query, where: is_nil(i.revoked_at))

  @rsvp_answers ~w(accepted tentative declined)

  @doc """
  Record `user`'s answer to their invite to `meeting`: `"accepted"`,
  `"tentative"` or `"declined"`.

  Updates every LIVE invite this user holds for the meeting (the same
  identity rule as `invited_meeting_ids_query/1`: `user_id`, or an
  address-only invite matching their email). When the answer changes
  anything, the same transaction bumps `meetings.ical_sequence` and
  `updated_at`, so the calendar feed's SEQUENCE, DTSTAMP and LAST-MODIFIED
  advance and a subscribed client replaces the event with the new
  attendee status (`Platform.Meetings.CalendarFeed`). Answering the same
  thing twice writes nothing.

  Returns `{:ok, status}`, `{:error, :not_invited}` when the user holds no
  live invite, or `{:error, :invalid_status}`.
  """
  @spec respond_to_invite(Meeting.t() | binary(), map(), String.t()) ::
          {:ok, String.t()} | {:error, :not_invited | :invalid_status}
  def respond_to_invite(%Meeting{id: id}, user, status), do: respond_to_invite(id, user, status)

  def respond_to_invite(meeting_id, %{id: user_id} = user, status)
      when is_binary(meeting_id) and is_binary(user_id) and status in @rsvp_answers do
    if Platform.UUID.valid?(meeting_id) do
      invite_ids =
        user
        |> active_invite_query()
        |> where([i, _m], i.meeting_id == ^meeting_id)
        |> select([i, _m], i.id)
        |> Repo.all()

      case invite_ids do
        [] -> {:error, :not_invited}
        ids -> record_rsvp(meeting_id, ids, status)
      end
    else
      {:error, :not_invited}
    end
  end

  def respond_to_invite(_meeting, %{id: user_id}, _status) when is_binary(user_id),
    do: {:error, :invalid_status}

  def respond_to_invite(_meeting, _user, _status), do: {:error, :not_invited}

  defp record_rsvp(meeting_id, invite_ids, status) do
    now = DateTime.utc_now()

    Repo.transaction(fn ->
      {changed, _} =
        from(i in Invite, where: i.id in ^invite_ids and i.rsvp_status != ^status)
        |> Repo.update_all(set: [rsvp_status: status, rsvp_at: now, updated_at: now])

      if changed > 0 do
        from(m in Meeting, where: m.id == ^meeting_id)
        |> Repo.update_all(set: [updated_at: now], inc: [ical_sequence: 1])
      end

      status
    end)
  end

  @doc """
  The answer `user` gave to their invite to `meeting`: `"invited"` (none
  yet), `"accepted"`, `"tentative"` or `"declined"`, or `nil` when they
  hold no live invite (so there is nothing to answer).
  """
  @spec invite_rsvp(Meeting.t(), map() | nil) :: String.t() | nil
  def invite_rsvp(%Meeting{id: meeting_id}, %{id: user_id} = user) when is_binary(user_id) do
    user
    |> active_invite_query()
    |> where([i, _m], i.meeting_id == ^meeting_id)
    |> select([i, _m], i.rsvp_status)
    |> Repo.all()
    |> case do
      [] -> nil
      statuses -> Enum.find(statuses, "invited", &(&1 != "invited"))
    end
  end

  def invite_rsvp(_meeting, _user), do: nil

  @doc """
  The organizer and invitees of each of `meetings`, for iCalendar output
  (`Platform.Meetings.CalendarFeed.render/2`, `Platform.Meetings.InviteIcs`).

  Returns `%{meeting_id => %{organizer: {name, email} | nil, attendees:
  [%{name, address, partstat}], updated_at: DateTime}}`. Invitees are the
  live (non-revoked) invites, in invite order: a member by their account
  name and email, a guest by display name and address (or `urn:uuid:` of
  the invite when they have none); one line per address. The organizer is
  the meeting's creator.
  """
  @spec calendar_parties([Meeting.t()]) :: %{binary() => map()}
  def calendar_parties([]), do: %{}

  def calendar_parties(meetings) when is_list(meetings) do
    ids = Enum.map(meetings, & &1.id)

    invites =
      from(i in Invite,
        where: i.meeting_id in ^ids,
        order_by: [asc: i.inserted_at, asc: i.id],
        preload: [:user]
      )
      |> exclude_revoked()
      |> Repo.all()
      |> Enum.group_by(& &1.meeting_id)

    creators =
      meetings
      |> Enum.map(& &1.created_by_user_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()
      |> then(&Repo.all(from(u in User, where: u.id in ^&1)))
      |> Map.new(&{&1.id, &1})

    Map.new(meetings, fn meeting ->
      organizer =
        case Map.get(creators, meeting.created_by_user_id) do
          %User{email: email, name: name} when is_binary(email) and email != "" -> {name, email}
          _ -> nil
        end

      attendees =
        invites
        |> Map.get(meeting.id, [])
        |> Enum.map(&calendar_attendee/1)
        |> Enum.uniq_by(&String.downcase(&1.address))

      {meeting.id, %{organizer: organizer, attendees: attendees, updated_at: meeting.updated_at}}
    end)
  end

  defp calendar_attendee(%Invite{user: %User{} = user} = invite) do
    %{
      name: present_or(user.name, invite.display_name),
      address: present_or(user.email, invite.email) || "urn:uuid:" <> invite.id,
      partstat: Invite.rsvp_partstat(invite)
    }
  end

  defp calendar_attendee(%Invite{} = invite) do
    %{
      name: invite.display_name,
      address: present_or(invite.email, nil) || "urn:uuid:" <> invite.id,
      partstat: Invite.rsvp_partstat(invite)
    }
  end

  defp present_or(value, fallback) do
    if is_binary(value) and String.trim(value) != "", do: String.trim(value), else: fallback
  end

  @doc """
  Does `user` hold a live invite to a meeting with this `slug`?

  The route-level half of external meeting access. `invited_to_space?/2` below
  answers the same question keyed on the meeting's backing chat space.

  ## Why this keys on the INVITE ROW and not on space membership

  `invite_external_user/3` already seats the invitee in `meeting.chat_space_id`,
  and `fetch_meeting_for_user/2` already authorises external users through
  `Chat.ExternalScope.visible_space_id?/2` against that participant row. So
  membership is the SECOND layer and it runs AFTER this one — the two are ANDed
  by being in series, and this function supplies the part membership cannot
  express.

  The direction that matters is revocation. `revoke_invite/1` stamps
  `revoked_at` and deliberately does NOT delete the participant row (the row is
  evidence, and tearing down space membership is a separate decision with its
  own blast radius). A membership-keyed gate would therefore keep admitting a
  revoked invitee forever. Keying on the row makes revocation effective at the
  route.

  The opposite divergence — an invite whose space grant never applied — fails
  safe: this function admits, `fetch_meeting_for_user/2` denies, nothing leaks.

  Do NOT relax this into `invited? or member?`. An OR reinstates exactly the
  revoked invitee the row check exists to exclude.

  ## Why the email disjunct is load-bearing rather than defensive

  `invite_external_user/3` writes `user_id: nil` plus `email` for an invitee who
  has no account yet, and stages a pending grant.
  `Platform.Accounts.ExternalAdmission` applies that grant at first login —
  minting the user, the external org membership and the chat participant row —
  but NOTHING backfills `meeting_invites.user_id`. A gate keyed on `user_id`
  alone would deny precisely the flow this stack was built for: invite an
  address, they log in, they attend. Hence the `is_nil(i.user_id) and
  lower(email) = lower(email)` branch, matched case-insensitively because
  neither column is normalised on write.

  Backfilling `user_id` at admission is NOT the fix: that is a shared login path
  owned by another stack, and it puts a write on a read gate.

  ## No slug resolution happens here

  `meetings.slug` is unique per PROJECT only (`unique_index(:meetings,
  [:project_id, :slug])`), so there is no such thing as "the meeting with this
  slug" — a slug-only `Repo.get_by/2` raises `Ecto.MultipleResultsError` the
  moment two projects pick the same one. The whole question is therefore asked
  as a single `Repo.exists?` over a join: does ANY live invite addressed to this
  user hang off ANY meeting carrying this slug? Existence is well-defined where
  identity is not.

  ## Totality

  Callers pass values straight off a session assign and a URL segment, so this
  answers `false` rather than raising for a nil or non-binary slug, a nil user,
  a user without a binary `:id`, and a user whose `:email` is nil — the last by
  building the query WITHOUT the email disjunct rather than letting `lower(NULL)`
  into SQL. `slug` is a plain string column, so no UUID cast is reachable.
  """
  @spec invited_to_slug?(term(), term()) :: boolean()
  def invited_to_slug?(slug, %{id: user_id} = user)
      when is_binary(slug) and is_binary(user_id) do
    user
    |> active_invite_query()
    |> where([_i, m], m.slug == ^slug)
    |> Repo.exists?()
  end

  def invited_to_slug?(_slug, _user), do: false

  @doc """
  Does `user` hold a live invite to the meeting backed by this chat space?

  Same predicate as `invited_to_slug?/2` — same rows, same liveness conditions,
  same email disjunct — asked with the meeting identified by
  `meetings.chat_space_id` instead of by slug. The join seam that consumes it
  has a space id in hand and no slug.

  `chat_space_id` is a uuid column, so a malformed id is filtered with
  `Platform.UUID.valid?/1` before it reaches `Repo` — the same guard
  `list_invites/2` uses — because a cast failure inside the query raises
  `Ecto.Query.CastError` instead of answering the boolean the caller asked for.

  A space that backs no meeting answers `false`: the join finds no meeting row,
  so there is nothing for the invite to hang off.
  """
  @spec invited_to_space?(term(), term()) :: boolean()
  def invited_to_space?(space_id, %{id: user_id} = user)
      when is_binary(space_id) and is_binary(user_id) do
    if Platform.UUID.valid?(space_id) do
      user
      |> active_invite_query()
      |> where([_i, m], m.chat_space_id == ^space_id)
      |> Repo.exists?()
    else
      false
    end
  end

  def invited_to_space?(_space_id, _user), do: false

  # The conditions shared by both entry points: a live invite row, joined to
  # its meeting, addressed to this user. The caller adds the clause that picks
  # the meeting out.
  #
  # The email disjunct is omitted entirely when the account carries no address,
  # rather than being compared against a nil parameter — `lower(NULL) =
  # lower(NULL)` is NULL, not true, but a nil binding also has no inferrable
  # type for the parameter, which is a raise rather than a `false`.
  defp active_invite_query(user) do
    user_id = user.id

    query =
      from(i in Invite,
        join: m in Meeting,
        on: m.id == i.meeting_id,
        where: is_nil(i.expires_at) or i.expires_at > ^DateTime.utc_now()
      )
      |> exclude_revoked()

    case Map.get(user, :email) do
      email when is_binary(email) ->
        where(
          query,
          [i, _m],
          i.user_id == ^user_id or
            (is_nil(i.user_id) and fragment("lower(?) = lower(?)", i.email, ^email))
        )

      _ ->
        where(query, [i, _m], i.user_id == ^user_id)
    end
  end

  @doc """
  Revoke an invite, by struct or by id. Returns `{:ok, invite}` with
  `revoked_at` stamped, or `{:error, :not_found}` for an unknown id.

  Idempotent, and idempotent against the ROW rather than against the struct
  the caller happens to be holding: the update is guarded by `is_nil(
  revoked_at)` in SQL, so a second revoke — even one passing a stale struct
  loaded before the first — returns the row with its ORIGINAL `revoked_at`
  rather than re-stamping it. That matters because `revoked_at` is evidence of
  when access was cut; silently moving it forward would rewrite that record.

  A malformed id answers `{:error, :not_found}` — the site's existing miss
  return — rather than raising. Both the guarded `UPDATE ... WHERE id = $1`
  and the `Repo.get/2` behind it pin a UUID column and so raise
  `Ecto.Query.CastError` on a bad id, and the revoke control that will call
  this is a `phx-value-` attribute: attacker-supplied by definition.
  """
  @spec revoke_invite(Invite.t() | binary()) :: {:ok, Invite.t()} | {:error, :not_found}
  def revoke_invite(%Invite{id: id}), do: revoke_invite(id)

  def revoke_invite(invite_id) when is_binary(invite_id) do
    if Platform.UUID.valid?(invite_id) do
      do_revoke_invite(invite_id)
    else
      {:error, :not_found}
    end
  end

  defp do_revoke_invite(invite_id) do
    now = DateTime.utc_now()

    query =
      from(i in Invite,
        where: i.id == ^invite_id and is_nil(i.revoked_at),
        select: i
      )

    case Repo.update_all(query, set: [revoked_at: now, updated_at: now]) do
      {1, [invite]} ->
        {:ok, invite}

      {0, _} ->
        case Repo.get(Invite, invite_id) do
          %Invite{} = already_revoked -> {:ok, already_revoked}
          nil -> {:error, :not_found}
        end
    end
  end

  @doc """
  Resolve who should be notified about `meeting`, and say which rule answered.

  Returns

      %{
        source: :invites | :chat_participants,
        user_ids: [binary()],
        chat_participants: [Platform.Chat.Participant.t()],
        invitee_count: non_neg_integer()
      }

  ## Why this is a context function and not private to `MeetingNotifier`

  The notifier is a supervised GenServer, so a rule living inside it can only
  be tested by booting it under `start_supervised/1` inside the Ecto sandbox
  and inferring the rule from its side effects. A plain context function is
  callable directly, which is what lets the fallback below be pinned on its
  own terms rather than through an inbox emit.

  ## The empty-invite fallback is the production path, not an edge case

  Every meeting that existed before `meeting_invites` has zero invite rows, and
  will keep having zero until a host declares one. So the `[]` branch has to
  reproduce the previous behaviour EXACTLY — `Chat.list_participants(
  chat_space_id, participant_type: "user")`, host dropped by chat-participant
  ROW id. If it does not, every pre-existing meeting silently stops notifying:
  an empty recipient list raises nothing, logs no error, and returns `:ok`.

  That is why `user_ids` on this branch is a bare `Enum.map/2` over
  `participant_id` with no `uniq/1` and no nil rejection. Both would look like
  tidying and neither is: they would change what the only path production
  currently takes does. Filtering belongs on the `:invites` branch, which is
  new and has no behaviour to preserve.

  ## `:invites` deliberately carries no chat participants

  `chat_participants: []` on the invite branch is not an omission. The point of
  a declared invitee set is that an invitee need not be in the meeting's chat
  space at all, so a caller reaching for a chat-participant row here would be
  reintroducing the bug this table exists to fix. There is nothing to hand it.

  `user_ids` excludes the host, resolved from `host_participant_id` — for a
  `participant_type: "user"` chat row, `participant_id` holds the `users.id`.
  A host does not need to be told about their own meeting.

  `invitee_count` counts every non-revoked invite except a host self-invite,
  **guests included**. A guest is an invitee even though they get no push and
  no inbox row (they have no account; their channel is the per-invite link), so
  the "N invited" a recipient reads has to match the list the host typed. It is
  therefore NOT `length(user_ids)`, and the two genuinely differ whenever a
  guest is invited.
  """
  @spec recipients_for_meeting(Meeting.t()) :: %{
          source: :invites | :chat_participants,
          user_ids: [binary()],
          chat_participants: [Chat.Participant.t()],
          invitee_count: non_neg_integer()
        }
  def recipients_for_meeting(%Meeting{} = meeting) do
    case list_invites(meeting.id) do
      [] -> recipients_from_chat_participants(meeting)
      invites -> recipients_from_invites(meeting, invites)
    end
  end

  defp recipients_from_chat_participants(%Meeting{} = meeting) do
    chat_participants = Chat.list_participants(meeting.chat_space_id, participant_type: "user")

    non_host = Enum.reject(chat_participants, &(&1.id == meeting.host_participant_id))

    %{
      source: :chat_participants,
      user_ids: Enum.map(non_host, & &1.participant_id),
      chat_participants: chat_participants,
      invitee_count: length(non_host)
    }
  end

  defp recipients_from_invites(%Meeting{} = meeting, invites) do
    host_user_id = host_user_id(meeting)

    non_host_invites =
      Enum.reject(invites, fn invite ->
        not is_nil(host_user_id) and invite.user_id == host_user_id
      end)

    user_ids =
      non_host_invites
      |> Enum.map(& &1.user_id)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    %{
      source: :invites,
      user_ids: user_ids,
      chat_participants: [],
      invitee_count: length(non_host_invites)
    }
  end

  # Resolved by query rather than off a preload: callers hand us whatever
  # `%Meeting{}` they are holding, and a `%Ecto.Association.NotLoaded{}` here
  # would silently read as "no host" — which quietly re-invites the host.
  @doc """
  The `users.id` of `meeting`'s host, read from its `host_participant_id`
  chat row, or nil when the meeting has no host or the host is not a user.
  """
  @spec host_user_id(Meeting.t()) :: binary() | nil
  def host_user_id(%Meeting{host_participant_id: nil}), do: nil

  def host_user_id(%Meeting{host_participant_id: participant_id}) do
    case Chat.get_participant(participant_id) do
      %Chat.Participant{participant_type: "user", participant_id: user_id} -> user_id
      _ -> nil
    end
  end

  # Single choke point for guest URLs. `nil` out means "no such link in
  # this environment"; it never interpolates an absent host, because
  # "https://#{nil}/..." is `https:///slug/token` — malformed but still
  # minted, and still handed to a human as if it worked.
  # Short form, `https://<guest host>/g/<code>`. Same nil-when-unset rule as
  # the long form below, for the same reason.
  defp guest_short_url(code) when is_binary(code) do
    if GuestInvite.guest_host_configured?() do
      "https://#{GuestInvite.guest_host()}/g/#{code}"
    else
      Logger.warning(
        "no short guest invite URL: " <>
          ":meeting_guest_host is not configured (set MEETING_GUEST_HOST)"
      )

      nil
    end
  end

  defp guest_invite_url(%Meeting{} = meeting, token) do
    if GuestInvite.guest_host_configured?() do
      "https://#{GuestInvite.guest_host()}/#{meeting.slug}/#{token}"
    else
      Logger.warning(
        "no guest invite URL for meeting #{meeting.id}: " <>
          ":meeting_guest_host is not configured (set MEETING_GUEST_HOST)"
      )

      nil
    end
  end

  # ── Meeting helpers (private) ────────────────────────────────────────────

  defp normalize_attrs(attrs) do
    Map.new(attrs, fn
      {k, v} when is_binary(k) -> {String.to_existing_atom(k), v}
      {k, v} -> {k, v}
    end)
  rescue
    ArgumentError -> Map.new(attrs, fn {k, v} -> {k, v} end)
  end

  defp require_present(value, _field) when is_binary(value) and value != "", do: :ok
  defp require_present(_value, field), do: {:error, {:missing, field}}

  defp explicit_slug(slug) when is_binary(slug) and slug != "", do: slug
  defp explicit_slug(_slug), do: nil

  # ── Rooms ────────────────────────────────────────────────────────────────

  @doc "Find or create a room by its LiveKit room name."
  @spec find_or_create_room(String.t()) :: {:ok, Room.t()} | {:error, Ecto.Changeset.t()}
  def find_or_create_room(livekit_room_name) do
    case Repo.get_by(Room, livekit_room_name: livekit_room_name) do
      nil ->
        %Room{}
        |> Room.changeset(%{livekit_room_name: livekit_room_name})
        |> Repo.insert()

      room ->
        {:ok, room}
    end
  end

  @doc "Get a room by ID. `nil` for an absent id and for a malformed one."
  @spec get_room(term()) :: Room.t() | nil
  def get_room(id) do
    if Platform.UUID.valid?(id), do: Repo.get(Room, id), else: nil
  end

  @doc "Get a room by LiveKit room name."
  @spec get_room_by_name(String.t()) :: Room.t() | nil
  def get_room_by_name(name), do: Repo.get_by(Room, livekit_room_name: name)

  # App-controlled LiveKit room names are always `space-<uuidv4>` — see
  # `room_name_for_space/1`. LiveKit's own auto-generated room names
  # (produced when a room is materialised without the app calling
  # `CreateRoom` first) look like `RM_<random>`. The guard below lets
  # webhook + transcript-persistence code cheaply reject events for
  # rooms this app never registered — including stray `room_started`
  # deliveries for phantom LiveKit rooms.
  @app_room_name_regex ~r/^space-[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/

  @doc """
  Whether a LiveKit room name is one this app registered.

  Returns `true` for names matching the canonical `space-<uuid>`
  pattern produced by `room_name_for_space/1`. Returns `false` for
  everything else — most notably LiveKit's auto-generated `RM_<random>`
  identifiers, which show up when a room materialises without a prior
  `CreateRoom` (e.g. a client with a stale/mis-scoped token, or a
  webhook replay after room GC).

  Pattern-only by design: the DB fallback lives in the second layer
  of defence (post-hoc cleanup on `room_finished`) so the hot webhook
  path stays cheap under bursty delivery.
  """
  @spec app_registered_room?(term()) :: boolean()
  def app_registered_room?(name) when is_binary(name) do
    Regex.match?(@app_room_name_regex, name)
  end

  def app_registered_room?(_), do: false

  @doc """
  Tightened room guard: name matches `space-<uuid>` AND the derived
  `space_id` resolves to a real row in `chat_spaces`.

  This is the second-generation guard added for task 019f3312 (phantom
  meeting flood). The regex-only `app_registered_room?/1` accepts any
  well-formed `space-<uuid>` name — including UUIDs that were never
  materialised as a Burrow chat space. That leaves the webhook path
  open to attacker-crafted names of the form `space-<random-uuid>` that
  match the regex but point at nothing. `legit_room?/1` closes that
  hole by requiring the space actually exists.

  Accepts the LiveKit webhook room-payload shape
  `%{"name" => name, "sid" => sid}` (either key may be missing / nil).
  Returns `true` only when:

    * `name` is a binary matching the canonical `space-<uuid>` regex, AND
    * the extracted UUID resolves to a `Chat.Space` row via
      `Platform.Chat.get_space/1`.

  Any deviation — malformed payload, `RM_<random>` name, well-formed
  name for a non-existent space — returns `false`. Callers should
  route to the "ignored / unregistered room" branch on `false`.
  """
  @spec legit_room?(term()) :: boolean()
  def legit_room?(%{"name" => name}) when is_binary(name) do
    is_binary(space_id_for_room_name(name))
  end

  def legit_room?(_), do: false

  @doc """
  Ensure a meeting room exists for a space.

  Uses `"space:{space_id}"` as the LiveKit room name. If a room already
  exists for this space, returns it; otherwise creates one. Also attempts
  to create the room on the LiveKit server via Twirp API (gracefully
  handles failure).
  """
  @spec ensure_room(binary()) :: {:ok, Room.t()} | {:error, Ecto.Changeset.t()}
  def ensure_room(space_id) do
    room_name = room_name_for_space(space_id)

    case Repo.get_by(Room, space_id: space_id) do
      nil ->
        # Create room in LiveKit via Twirp API
        case ensure_livekit_room(room_name) do
          :ok ->
            :ok

          {:error, reason} ->
            Logger.warning(
              "[Meetings] LiveKit CreateRoom failed: #{inspect(reason)}, proceeding with DB only"
            )
        end

        %Room{}
        |> Room.changeset(%{livekit_room_name: room_name, space_id: space_id})
        |> Repo.insert()
        |> adopt_concurrent_room(space_id)

      room ->
        {:ok, room}
    end
  end

  # Two joins on a room-less space race the read above: both see no row,
  # both insert, and the loser trips the `space_id` unique index. Before
  # task 01a18d0a stage 4 that error reached `join_for_user/3`, so the
  # second person's Join silently did nothing (two people pressing Join on
  # a scheduled meeting at the same instant). The winner's row is the room
  # both of them want; return it.
  defp adopt_concurrent_room({:ok, room}, _space_id), do: {:ok, room}

  defp adopt_concurrent_room({:error, %Ecto.Changeset{errors: errors}} = error, space_id) do
    unique? =
      Enum.any?(errors, fn {field, {_msg, opts}} ->
        field in [:space_id, :livekit_room_name] and opts[:constraint] == :unique
      end)

    case unique? && Repo.get_by(Room, space_id: space_id) do
      %Room{} = room -> {:ok, room}
      _ -> error
    end
  end

  @live_room_statuses ~w(active recording)

  @doc """
  The room statuses that mean "a call is live in this room": `"active"`
  and `"recording"` (a recording runs inside a live call). The one list
  `get_active_room/1`, `get_live_room/1` and the ringing busy check share.
  """
  @spec live_room_statuses() :: [String.t()]
  def live_room_statuses, do: @live_room_statuses

  @doc """
  Get the live room for a space (status in `live_room_statuses/0`, so a
  recording room counts), newest first, if any.
  """
  @spec get_active_room(binary()) :: Room.t() | nil
  def get_active_room(space_id) do
    Room
    |> where([r], r.space_id == ^space_id and r.status in ^@live_room_statuses)
    |> order_by([r], desc: r.inserted_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  The live room for a space: status in `live_room_statuses/0` (`"active"`
  OR `"recording"`), newest first, or nil (task 01a223a2 v3 stage 2).
  Same match as `get_active_room/1`, which now also counts a recording
  room.
  """
  @spec get_live_room(binary()) :: Room.t() | nil
  def get_live_room(space_id) do
    Room
    |> where([r], r.space_id == ^space_id and r.status in ^@live_room_statuses)
    |> order_by([r], desc: r.inserted_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc "Update room status to active."
  @spec activate_room(Room.t()) :: {:ok, Room.t()} | {:error, Ecto.Changeset.t()}
  def activate_room(%Room{} = room) do
    result =
      room
      |> Room.changeset(%{status: "active"})
      |> Repo.update()

    case result do
      {:ok, updated_room} ->
        MeetingsPubSub.broadcast_room(room.id, {:room_activated, updated_room})
        broadcast_presence_change(room.id, room.space_id)
        {:ok, updated_room}

      error ->
        error
    end
  end

  @doc "Set room to idle and mark all active participants as left."
  @spec finish_room(Room.t()) :: {:ok, Room.t()} | {:error, Ecto.Changeset.t()}
  def finish_room(%Room{} = room) do
    now = DateTime.utc_now()

    # The people whose rows this closes (task 01a2bd9f, Moore's must (b)):
    # each one's call state goes with the call, below.
    people =
      from(p in Participant,
        where: p.room_id == ^room.id and is_nil(p.left_at) and not is_nil(p.user_id),
        distinct: true,
        select: p.user_id
      )
      |> Repo.all()

    # Mark all active participants as left
    from(p in Participant,
      where: p.room_id == ^room.id and is_nil(p.left_at)
    )
    |> Repo.update_all(set: [left_at: now])

    Enum.each(people, &release_call_state(room.space_id, &1))

    result =
      room
      |> Room.changeset(%{status: "idle"})
      |> Repo.update()

    case result do
      {:ok, updated_room} ->
        MeetingsPubSub.broadcast_room(room.id, {:room_finished, updated_room})
        broadcast_presence_change(room.id, room.space_id)
        {:ok, updated_room}

      error ->
        error
    end
  end

  # ── Session mode ─────────────────────────────────────────────────────────
  #
  # Task 01a174e2. A user<->agent DM has ONE room, `"space-<dm id>"`, shared
  # by the Voice tab's 1:1 session and by a DM call. LiveKit's `room_finished`
  # cannot tell them apart, so the session that is using the room says so in
  # `meeting_rooms.config` (jsonb, otherwise unused, so no migration):
  #
  #     %{"session_mode" => "voice_1to1", "session_mode_at" => "<ISO8601 utc>"}
  #
  # The writers are `VoiceSession.start/3` (stamps, unless the room is
  # already "active", i.e. a call is live), `join_for_user/3` (always clears:
  # the call wins) and the `room_finished` webhook (clears after handling).
  # `voice_1to1_room?/1` is what the webhook reads to skip meeting
  # finalization. Both writes are single atomic jsonb updates, so other config
  # keys are preserved and a concurrent writer is never clobbered.

  @session_mode_key "session_mode"
  @session_mode_at_key "session_mode_at"
  @session_modes ~w(voice_1to1)

  @doc """
  Stamp `room`'s session mode (`"voice_1to1"` is the only mode) into
  `meeting_rooms.config`, with `"session_mode_at"` = now (ISO8601 UTC).
  Merges into the stored config, preserving other keys. Returns the fresh row,
  or `{:error, :not_found}` when the room is gone.
  """
  @spec set_session_mode(Room.t(), String.t()) :: {:ok, Room.t()} | {:error, :not_found}
  def set_session_mode(%Room{id: id}, mode) when mode in @session_modes do
    stamp = %{
      @session_mode_key => mode,
      @session_mode_at_key => DateTime.to_iso8601(DateTime.utc_now())
    }

    from(r in Room,
      where: r.id == ^id,
      select: r,
      update: [
        set: [
          config: fragment("coalesce(?, '{}'::jsonb) || ?", r.config, type(^stamp, :map)),
          updated_at: ^DateTime.utc_now()
        ]
      ]
    )
    |> Repo.update_all([])
    |> case do
      {1, [room]} -> {:ok, room}
      _ -> {:error, :not_found}
    end
  end

  @doc """
  Remove `room`'s session mode (both keys) from `meeting_rooms.config`,
  preserving other keys. A no-op write when no mode is stored. Returns the
  room with the keys gone.
  """
  @spec clear_session_mode(Room.t()) :: {:ok, Room.t()}
  def clear_session_mode(%Room{id: id} = room) do
    from(r in Room,
      where: r.id == ^id and fragment("(? -> ?) IS NOT NULL", r.config, ^@session_mode_key),
      select: r,
      update: [
        set: [
          config: fragment("? - ? - ?", r.config, ^@session_mode_key, ^@session_mode_at_key),
          updated_at: ^DateTime.utc_now()
        ]
      ]
    )
    |> Repo.update_all([])
    |> case do
      {1, [cleared]} ->
        {:ok, cleared}

      _ ->
        config = Map.drop(room.config || %{}, [@session_mode_key, @session_mode_at_key])
        {:ok, %{room | config: config}}
    end
  end

  @doc """
  True when `room` is stamped as a Voice tab 1:1 session (see
  `set_session_mode/2`). Reads the struct it is given; nil-safe.
  """
  @spec voice_1to1_room?(Room.t() | nil) :: boolean()
  def voice_1to1_room?(%Room{config: %{@session_mode_key => "voice_1to1"}}), do: true
  def voice_1to1_room?(_), do: false

  @doc """
  When `room`'s session mode was stamped, or nil (no mode, or an unreadable
  stamp).
  """
  @spec session_mode_started_at(Room.t() | nil) :: DateTime.t() | nil
  def session_mode_started_at(%Room{config: %{@session_mode_at_key => at}}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  def session_mode_started_at(_), do: nil

  # ── Participants ─────────────────────────────────────────────────────────

  @doc """
  Record a participant joining a room.

  Broadcasts `{:participant_joined, participant}` on the room topic and
  updates the presence summary for the sidebar.
  """
  @spec participant_joined(Room.t(), map()) ::
          {:ok, Participant.t()} | {:error, Ecto.Changeset.t()}
  def participant_joined(%Room{} = room, attrs) do
    result =
      %Participant{}
      |> Participant.changeset(
        Map.merge(attrs, %{
          room_id: room.id,
          joined_at: Map.get(attrs, :joined_at, DateTime.utc_now())
        })
      )
      |> Repo.insert()

    case result do
      {:ok, participant} ->
        MeetingsPubSub.broadcast_room(room.id, {:participant_joined, participant})
        broadcast_presence_change(room.id, room.space_id)
        {:ok, participant}

      error ->
        error
    end
  end

  @doc """
  Record a participant leaving a room.

  Finds the most recent active participant record matching the identity,
  sets `left_at`, and broadcasts the change.
  """
  @spec participant_left(Room.t(), String.t()) ::
          {:ok, Participant.t()} | {:error, :not_found}
  def participant_left(%Room{} = room, display_name) do
    query =
      from(p in Participant,
        where: p.room_id == ^room.id and p.display_name == ^display_name and is_nil(p.left_at),
        order_by: [desc: p.joined_at],
        limit: 1
      )

    case Repo.one(query) do
      nil ->
        {:error, :not_found}

      participant ->
        {:ok, updated} =
          participant
          |> Participant.changeset(%{left_at: DateTime.utc_now()})
          |> Repo.update()

        MeetingsPubSub.broadcast_room(room.id, {:participant_left, updated})
        broadcast_presence_change(room.id, room.space_id)
        {:ok, updated}
    end
  end

  @companion_prefix "video:user:"

  @doc """
  Parse a LiveKit participant identity string into a typed FK tuple.

  Burrow mints identities as `"user:<uuid>"` (human joiners, see
  `MeetingHooks.do_join/1`), `"agent:<uuid>"` (agent runtime), and
  `"guest:<random-uuid>"` (guest ingress via `meet.example.com`
  — see `guest_livekit_token/2`). Returns `{:user, uuid}` /
  `{:agent, uuid}` / `{:guest, uuid}` for a well-formed identity, or
  `:unknown` for anything else (no prefix, bad UUID, nil) — mirroring the
  defensive validation style of `space_id_from_room_name/1` in the webhook
  controller.

  Guest identities carry a randomly-minted UUID (not a Burrow user or
  agent FK) — the `{:guest, _}` tuple downstream yields a nil-FK
  participant row that dedupes by display_name, so the guest surfaces in
  the participant rail with the name from the JWT `name` claim without
  attempting to resolve a bogus foreign key.
  """
  @spec parse_identity(String.t() | nil) ::
          {:user, binary()}
          | {:agent, binary()}
          | {:guest, binary()}
          | {:companion, binary()}
          | :unknown
  def parse_identity("user:" <> uuid), do: cast_identity(:user, uuid)
  def parse_identity("agent:" <> uuid), do: cast_identity(:agent, uuid)
  def parse_identity("guest:" <> uuid), do: cast_identity(:guest, uuid)
  def parse_identity(@companion_prefix <> uuid), do: cast_identity(:companion, uuid)
  def parse_identity(_), do: :unknown

  # ── Companion identities (task 01a13ca2 stage 1) ─────────────────────────
  #
  # The Burrow iOS app keeps call AUDIO on its native LiveKit connection
  # (`user:<uuid>`) and opens a SECOND, video-only connection from the page
  # for camera publish and video viewing. That second connection is the
  # person's "companion", identity `video:user:<uuid>`.
  #
  # The prefix is deliberately NOT `user:`-prefixed: `parse_identity/1` casts
  # whatever follows `user:` as a UUID, and prefix tests elsewhere
  # (`"user:" <>` matches in the LiveViews) would mistake a `user:<uuid>/video`
  # form for the person. The same prefix string exists in the page JS
  # (`personIdentity` in participant_label.js) and in Swift
  # (`CallParticipant.isCompanion`); all three are pinned by the shared
  # fixture `test/support/fixtures/companion_identities_v1.json`.

  @doc """
  The companion identity of `user_id`: `"video:user:" <> user_id`.
  """
  @spec companion_identity(binary()) :: String.t()
  def companion_identity(user_id) when is_binary(user_id), do: @companion_prefix <> user_id

  @doc """
  The PERSON a LiveKit identity belongs to: a companion
  `"video:user:<rest>"` folds to `"user:<rest>"`; any other string, or nil,
  is returned unchanged. Use it wherever a roster, head count or presence
  check must count people rather than connections.
  """
  @spec person_identity(String.t() | nil) :: String.t() | nil
  def person_identity(@companion_prefix <> rest), do: "user:" <> rest
  def person_identity(identity), do: identity

  @doc """
  True when `identity` is a companion (video-only) connection, i.e. it starts
  with `"video:user:"`. A plain prefix test, so it answers for a malformed
  suffix too: the webhook must ignore every companion-shaped identity, not
  only the well-formed ones.
  """
  @spec companion_identity?(term()) :: boolean()
  def companion_identity?(@companion_prefix <> _), do: true
  def companion_identity?(_), do: false

  @doc """
  True when a LiveKit participant identity names a Burrow AGENT.

  A deliberate PREFIX test, and deliberately NOT `parse_identity/1`.
  Burrow mints agent identities in two different shapes and only one of
  them parses:

    * `generate_agent_token/3` mints `"agent:" <> agent.slug` — this is
      the identity on the token an agent actually joins a LiveKit room
      with, so it is the identity that would be stamped on any segment
      an agent's speech produced;
    * `MeetingLive` keys its participant tiles `"agent:" <> agent.id`.

  `parse_identity/1` casts the suffix as a UUID and therefore answers
  `:unknown` for the slug form. A guard written on `parse_identity/1`
  would pass agent speech straight through for exactly the identity the
  audio-publish path mints, and would do so silently — which is why
  this predicate exists as its own named function next to it rather
  than as a `{:agent, _}` match at the call site.

  Answers `false` for a bare `"agent:"` with no suffix (that names
  nobody), for `nil`, and for non-Burrow prefixes such as
  `"transcriber:"` or the bare `"meeting-transcriber"` dispatch name —
  those are out-of-repo workers, not agents, and unlike agents they
  never publish speech.
  """
  @spec agent_identity?(term()) :: boolean()
  def agent_identity?("agent:" <> suffix) when byte_size(suffix) > 0, do: true
  def agent_identity?(_), do: false

  # Platform.UUID.cast/1, NOT Ecto.UUID.cast/1. This is a FABRICATED-VALUE
  # bug, not a raise: `uuid` is the suffix of a LiveKit webhook `identity`
  # string, and a bare `Ecto.UUID.cast/1` hex-encodes any 16-byte suffix into
  # a well-formed but INVENTED uuid, which is then persisted as the
  # `meeting_participants.user_id` / `.agent_id` FOREIGN KEY. Nothing raises,
  # so an assert_raise-shaped test can never catch a regression here — assert
  # that `parse_identity/1` returns `:unknown` for a 16-character suffix.
  defp cast_identity(kind, uuid) do
    case Platform.UUID.cast(uuid) do
      {:ok, valid} -> {kind, valid}
      :error -> :unknown
    end
  end

  @doc """
  Idempotently upsert a `meeting_participants` row for a live LiveKit
  joiner identified by a webhook `participant_joined` event.

  Parses the LiveKit `identity` into a resolvable `user_id`/`agent_id`
  FK so the render path (`active_participants_for_space/1` →
  `resolve_identity/1`) shows the participant's real name instead of the
  literal "User". An identity that does not parse yields a nil-FK row
  carrying just the `name`.

  Find-or-reactivate: if an active (`left_at IS NULL`) row already exists
  for this room + identity, returns it unchanged — LiveKit re-fires
  `participant_joined` on reconnect, and we want one stable row, not a
  duplicate. Otherwise inserts via `participant_joined/2`, reusing its
  broadcast block.

  Match key: `(room_id, user_id)` when a user FK is present, else
  `(room_id, agent_id)`, else `(room_id, display_name)` so identityless
  rows still dedupe by name.

  `:livekit_seen_at` (an ISO8601 string) is passed ONLY by the LiveKit
  `participant_joined` webhook: it is stored as `metadata["livekit_seen_at"]`
  and marks the row as confirmed by LiveKit, which is what keeps a DM call
  counted as occupied past `Platform.Meetings.DmCall`'s unconfirmed-row cap
  (task 01a28136). A row already stamped keeps its first stamp, and every
  later upsert (a reconnect, or `join_for_user/3` again) MERGES `metadata`,
  so the stamp is never dropped.

  `refresh_joined_at: true` (passed only by `join_for_user/3`) moves an
  existing un-left row's `joined_at` to now when LiveKit has not confirmed
  it: a person pressing join again is a fresh, unconfirmed join, and an old
  `joined_at` would read as an aged-out ghost to `DmCall`'s cap, so the
  callee's answer would end the call the caller just started.
  """
  @spec upsert_live_participant(Room.t(), %{
          required(:identity) => String.t() | nil,
          required(:name) => String.t() | nil,
          optional(:sid) => String.t() | nil,
          optional(:livekit_seen_at) => String.t() | nil,
          optional(:refresh_joined_at) => boolean(),
          optional(:holder) => :native | :web | nil
        }) ::
          {:ok, Participant.t()} | {:error, Ecto.Changeset.t() | :companion_identity}
  def upsert_live_participant(%Room{} = room, %{identity: identity} = attrs) do
    if companion_identity?(identity) do
      # A companion (video-only) connection is the SAME person as their
      # `user:` connection, never a roster row of its own: no nil-FK row named
      # after the person, no `{:participant_joined, _}` broadcast, no inbox
      # dismissal. The webhook already short-circuits; this is the context's
      # own refusal so no other caller can write one either.
      {:error, :companion_identity}
    else
      do_upsert_live_participant(room, identity, attrs)
    end
  end

  defp do_upsert_live_participant(%Room{} = room, identity, attrs) do
    name = Map.get(attrs, :name)
    parsed = parse_identity(identity)
    fk = identity_fk(parsed)
    display_name = name || display_name_from_identity(parsed) || "User"

    # 019f498d re-dispatch: store the LiveKit `identity` in the row's
    # metadata so the render layer can produce a `data-participant`
    # attribute that matches the LiveKit identity the JS hook sees. This
    # matters most for guest rows (nil user/agent FK, random `guest:<id>`
    # identity that isn't derivable from the DB row otherwise), and is
    # a safe no-op for auth rows (metadata identity == "user:<uuid>" ==
    # what `gallery_identity/1` already produces from `:participant_id`).
    metadata =
      if is_binary(identity),
        do: %{"identity" => identity},
        else: %{}

    # Task 01a1117f stage 2: also remember WHICH LiveKit session this row is,
    # so `mark_live_participant_left/2` can tell a stale session's leave from
    # the live one's. See `superseded_leave?/2`.
    metadata =
      case Map.get(attrs, :sid) do
        sid when is_binary(sid) and sid != "" and map_size(metadata) > 0 ->
          Map.put(metadata, "sid", sid)

        _ ->
          metadata
      end

    # Task 01a28136: the webhook's LiveKit confirmation (see the @doc).
    metadata =
      case Map.get(attrs, :livekit_seen_at) do
        seen when is_binary(seen) and seen != "" -> Map.put(metadata, "livekit_seen_at", seen)
        _ -> metadata
      end

    # Task 01a2bd9f: who holds the call (`join_for_user/4`'s `:holder`).
    metadata =
      case Map.get(attrs, :holder) do
        holder when holder in [:native, :web] -> Map.put(metadata, "holder", to_string(holder))
        _ -> metadata
      end

    existing =
      case voice_worker_row(room, parsed, identity, name) do
        %Participant{} = row -> row
        nil -> find_active_participant(room.id, fk, display_name)
      end

    case existing do
      %Participant{} = existing ->
        maybe_backfill_identity(room, existing, metadata, Map.get(attrs, :refresh_joined_at))

      nil ->
        case participant_joined(
               room,
               Map.merge(fk, %{display_name: display_name, metadata: metadata})
             ) do
          {:ok, _participant} = ok ->
            # Genuinely new active row = a real join (not a reconnect/backfill):
            # clear this user's meeting_starting inbox row for the space's live
            # meeting. Fire-and-forget — never fails the join.
            maybe_dismiss_meeting_inbox(room, parsed)
            ok

          error ->
            error
        end
    end
  end

  # Only a resolvable user identity dismisses; agent/guest/unknown are no-ops.
  # A nil live meeting is a safe no-op, and any dismissal error is swallowed so
  # it can't fail the join.
  defp maybe_dismiss_meeting_inbox(%Room{space_id: space_id}, {:user, user_id}) do
    case get_live_meeting_for_space(space_id) do
      %Meeting{} = meeting ->
        inbox_module().dismiss_by_source(user_id, "meeting", meeting.id)

      nil ->
        :ok
    end
  rescue
    error ->
      Logger.warning(
        "[Meetings] inbox dismiss_by_source failed — user=#{user_id}: #{inspect(error)}"
      )

      :error
  end

  defp maybe_dismiss_meeting_inbox(_room, _parsed), do: :ok

  defp inbox_module do
    Application.get_env(:platform, :inbox_module, Platform.Inbox)
  end

  # Idempotently backfill `metadata["identity"]` on an existing active row
  # so a reconnect (or a guest-side upsert after the webhook already ran)
  # doesn't drop the identity we need to match tiles to LiveKit tracks.
  #
  # AND ANNOUNCE IT (task 01a0691d stage 3). Only the NEW-row branch of
  # `upsert_live_participant/2` broadcast, via `participant_joined/2`, and an
  # INVITED agent never takes that branch: `invite_agent/3` writes its roster
  # row first, so when the worker actually arrives it matches an existing row
  # and lands here, on an identity backfill. With a bare `Repo.update` the
  # People tab on every open surface went on showing "Invite sent, no answer
  # yet" for an agent that was already in the call, for the rest of the
  # meeting.
  #
  # Both broadcasts, because the two surfaces listen on different topics:
  # `{:participant_updated, _}` on the ROOM topic is what `/meetings`'
  # `handle_info/2` re-derives its rail on, and `broadcast_presence_change/2`
  # is the per-space topic the quickmeet's presence path folds. Neither is new
  # machinery — this is the same pair `participant_joined/2` already fires on
  # the branch next door.
  #
  # A changed `"sid"` alone also writes (task 01a1117f stage 2): the same
  # identity joining again as a new LiveKit session must move the row to that
  # session, or the old session's late leave would close it.
  defp maybe_backfill_identity(%Room{} = room, %Participant{} = existing, metadata, refresh) do
    current = existing.metadata || %{}
    # A row LiveKit already confirmed keeps its first `livekit_seen_at`, so a
    # reconnect re-stamping it is not a write of its own (task 01a28136).
    metadata =
      if Map.has_key?(current, "livekit_seen_at"),
        do: Map.delete(metadata, "livekit_seen_at"),
        else: metadata

    merged = Map.merge(current, metadata)

    # Task 01a28136: a re-join through `join_for_user/3` on a row LiveKit
    # never confirmed restarts its unconfirmed window (see the @doc).
    changes =
      if refresh == true and not Map.has_key?(current, "livekit_seen_at"),
        do: %{joined_at: DateTime.utc_now()},
        else: %{}

    changes =
      if map_size(metadata) > 0 and merged != current,
        do: Map.put(changes, :metadata, merged),
        else: changes

    if changes != %{} do
      case existing
           |> Participant.changeset(changes)
           |> Repo.update() do
        {:ok, updated} ->
          MeetingsPubSub.broadcast_room(room.id, {:participant_updated, updated})
          broadcast_presence_change(room.id, room.space_id)
          {:ok, updated}

        error ->
          error
      end
    else
      {:ok, existing}
    end
  end

  @doc """
  Mark a live participant as having left, resolving the same match key
  `upsert_live_participant/2` uses (user_id/agent_id first, then
  display_name). Generalizes `participant_left/2` (which matches only on
  display_name) so an identity-bearing leave is resolved by FK even when
  the LiveKit `name` differs from the stored `display_name`.

  Returns `{:error, :not_found}` when no active row matches (e.g. a leave
  for a participant we never recorded) — callers should tolerate this.

  Returns `{:error, :superseded}`, and leaves the row open, when the leave
  carries a LiveKit participant `:sid` and the row records a DIFFERENT one
  (task 01a1117f stage 2). That is an older session of the same identity
  being disconnected after a newer one took its place: LiveKit allows one
  participant per identity per room and drops the older one
  (`DUPLICATE_IDENTITY`). The voice worker joins as `agent:<uuid>`, and a
  pending invite can be clicked again (`invite_agent/3` always re-dispatches),
  so two jobs can join under one identity. Without this check, the first
  session's leave would close the row of the agent that is still in the call.
  A leave with no `:sid`, or a row with none recorded, is never superseded.

  Also `{:error, :superseded}`, whatever the sids, when the leave carries
  `:disconnect_reason` `DUPLICATE_IDENTITY` (task 01a2391c stage 6, ADR 0067
  addendum 3). That reason is LiveKit's own statement that ANOTHER connection
  with this identity joined the room and replaced the one now leaving, so the
  person is still in the call. It is what a person's second device produces:
  the iOS app and a browser both join as `user:<id>`, and the row is one per
  (room, user), so the replaced connection's leave would otherwise close the
  row of the connection that is still talking. Clients that see the reason
  pass it (`meeting_client.js`'s `meeting_left`, the app's leave POST) and so
  does the `participant_left` webhook (`disconnectReason`). See
  `replaced_connection?/1` for the accepted spellings.
  """
  @spec mark_live_participant_left(Room.t(), %{
          required(:identity) => String.t() | nil,
          required(:name) => String.t() | nil,
          optional(:sid) => String.t() | nil,
          optional(:disconnect_reason) => term()
        }) ::
          {:ok, Participant.t()} | {:error, :not_found | :superseded | :companion_identity}
  def mark_live_participant_left(%Room{} = room, %{identity: identity} = attrs) do
    if companion_identity?(identity) do
      # A companion owns no row. Falling through would match the PERSON's
      # active row by display name (`find_active_participant/3`, nil-FK
      # branch) and end it while their audio connection is still live.
      {:error, :companion_identity}
    else
      do_mark_live_participant_left(room, identity, attrs)
    end
  end

  defp do_mark_live_participant_left(%Room{} = room, identity, attrs) do
    name = Map.get(attrs, :name)
    parsed = parse_identity(identity)
    fk = identity_fk(parsed)
    display_name = name || display_name_from_identity(parsed)

    # Identity first (task 01a1117f stage 1): a row whose stored LiveKit
    # identity is exactly this one is the row this participant joined as,
    # whatever its FK or name. This is what closes a voice-worker row that
    # `voice_worker_row/4` folded onto an agent's invite row: that row is
    # named after the agent and keyed by `agent_id`, neither of which a
    # `agent-AJ_…` leave with no name can reach.
    participant =
      find_active_participant_by_identity(room.id, identity) ||
        find_active_participant(room.id, fk, display_name)

    cond do
      is_nil(participant) ->
        {:error, :not_found}

      replaced_connection?(Map.get(attrs, :disconnect_reason)) ->
        {:error, :superseded}

      superseded_leave?(participant, Map.get(attrs, :sid)) ->
        {:error, :superseded}

      true ->
        {:ok, updated} =
          participant
          |> Participant.changeset(%{left_at: DateTime.utc_now()})
          |> Repo.update()

        MeetingsPubSub.broadcast_room(room.id, {:participant_left, updated})
        broadcast_presence_change(room.id, room.space_id)
        {:ok, updated}
    end
  end

  # ── The authenticated join (task 01a10db7 stage 1) ─────────────────────────

  @doc """
  Join `user_id` to the LiveKit call of chat space `space_id` and mint the
  token for it. The ONE join sequence: the web join
  (`PlatformWeb.ChatLive.MeetingHooks.join/1`, reached from ChatLive's
  `meeting_join` and MeetingLive's `:auto_join`) and the native app's join
  (`Platform.Mobile.NativeCall.join/2`) both call this, so the order below and
  the two bug fixes it carries exist exactly once.

  In order:

    1. `authorize_join/2` — an external user needs a live invite to the space
       (refusal emits `[:platform, :auth, :access_blocked]` and writes
       nothing);
    2. `Membership.ensure_chat_space_participant/3` — FIRST, before any room
       or token work (task 019e2d1a stage 4: gating on a pre-existing
       participant row silently no-op'd a fresh user's join);
    3. `ensure_room/1`, `clear_session_mode/1` (a call in a DM wins over a
       Voice tab session sharing the room), then `activate_room_on_join/1`;
    4. `upsert_live_participant/2` with identity `user:<id>` (the v4 fix: the
       `participant_joined` webhook alone left the roster empty);
    5. `generate_token/2`.

  `display_name` is the caller's best name for the user; the participant
  row's own name wins when it is a real one (`grant_name/2`).

  Returns `{:ok, %{token, room, participant, identity, name}}`,
  `{:error, :join_not_permitted}` on refusal, or the first failing step's
  error. The token is a bearer credential for the room: never log it.

  `opts[:dm_call]` is passed to `ensure_dm_call/3`. A callee answering a
  ring passes `dm_call: [only: meeting_id]` (task 01a28136 stage 1,
  `Platform.Mobile.NativeCall.join/2`): when that call is over the join
  fails with `{:error, :meeting_over}` before the joiner's live
  participant row or token exist, and nothing is created or rung.

  `opts[:holder]` (`:native` or `:web`) names who holds the call: the
  native app's join passes `:native`, the web join `:web` (or `:native`
  when a page joins on its own plugin's report). It is kept on the live
  participant row as `metadata["holder"]`, which outlives
  `release_call_state/2`, so `restore_call_state/2` writes back the kind
  the call had (task 01a2bd9f, Moore's review of stage 3 item 2).
  """
  @spec join_for_user(binary(), binary(), String.t() | nil, keyword()) ::
          {:ok,
           %{
             token: String.t(),
             room: %Room{},
             participant: %Platform.Chat.Participant{},
             identity: String.t(),
             name: String.t(),
             dm_call: %Meeting{} | nil
           }}
          | {:error, :join_not_permitted | :call_disabled | term()}
  def join_for_user(space_id, user_id, display_name, opts \\ [])

  def join_for_user(space_id, user_id, display_name, opts)
      when is_binary(space_id) and is_binary(user_id) do
    with :ok <- authorize_join(space_id, user_id),
         {:ok, participant} <-
           Membership.ensure_chat_space_participant(space_id, user_id, display_name),
         {:ok, room} <- ensure_room(space_id),
         # A human call in this room wins over a Voice tab session sharing it
         # (task 01a174e2): clear the mode so `room_finished` summarizes it.
         {:ok, room} <- clear_session_mode(room),
         {:ok, room} <- activate_room_on_join(room),
         # A DM or group-DM call becomes a `dm_call` meeting row (task
         # 01a2391c stage 2, ADR 0067). BEFORE the caller's live participant
         # row below, so that row cannot make a stale call look active. A
         # no-op `{:ok, nil}` for every other space kind.
         dm_call = dm_call_on_join(space_id, user_id, Keyword.get(opts, :dm_call, [])),
         # An answer to a ring on a call that is over joins nothing (task
         # 01a28136 stage 1): refused here, before the live participant row.
         :ok <- refuse_dm_call_over(dm_call),
         identity = "user:#{user_id}",
         # Prefer the caller's resolved name over a stale/blank participant
         # row name (legacy rows may carry the literal "User") so the
         # LiveKit-published tile shows the real name immediately.
         name = grant_name(participant.display_name, display_name),
         # v4 fix: insert the joiner's `meeting_participants` row HERE, on the
         # real join — not only via the LiveKit `participant_joined` webhook.
         # `upsert_live_participant/2` is the ONLY writer of that table, and
         # the webhook (livekit_webhook_controller) can't reach the ephemeral
         # dev container, so the server-presence roster
         # (`active_participants_for_space/1`, shared by /chat quick-meet AND
         # /meetings) was always empty for a genuine local join. Dual-path,
         # safe by design: this insert is deterministic + dev-testable, and
         # the webhook stays as the idempotent backup for SFU-reported and
         # remote participants. `upsert_live_participant/2` is
         # find-or-reactivate keyed on (room_id, user_id), so when the prod
         # `participant_joined` webhook later fires for the same `user:<id>`
         # identity it returns the SAME row — no duplicate. The insert path
         # broadcasts `{:participant_joined, p}` + presence_change internally.
         {:ok, _live_participant} <-
           upsert_live_participant(room, %{
             identity: identity,
             name: name,
             refresh_joined_at: true,
             holder: Keyword.get(opts, :holder)
           }),
         {:ok, token} <- generate_token(room, %{identity: identity, name: name}) do
      # Ring only a call this join CREATED, and only now that the token step
      # succeeded: a failed join rings nobody, and the callee's answer or the
      # caller's web-to-native hand-off (`:reused`) never rings again.
      with {:ok, %Meeting{} = meeting, :created} <- dm_call,
           do: Platform.Meetings.DmCall.ring(meeting)

      # `dm_call` is the row this join landed in (task 01a285a2): when
      # `DmCall.ensure/2` ended an emptied live row and created a new one, a
      # caller that loaded the meeting before joining holds the OLD row.
      {:ok,
       %{
         token: token,
         room: room,
         participant: participant,
         identity: identity,
         name: name,
         dm_call: landed_dm_call(dm_call)
       }}
    end
  end

  def join_for_user(_space_id, _user_id, _display_name, _opts), do: {:error, :invalid_join}

  defp landed_dm_call({:ok, %Meeting{} = meeting, _created_or_reused}), do: meeting
  defp landed_dm_call(_none), do: nil

  # A DM-call failure never fails the join: the call still works on the web
  # path, it just does not ring. The one exception is an answer
  # (`only: meeting_id`) to a call that is over: that join must fail, or the
  # callee would sit alone in an empty call.
  defp dm_call_on_join(space_id, user_id, dm_call_opts) do
    case ensure_dm_call(space_id, user_id, dm_call_opts) do
      # Only the `only:` mode answers this.
      {:error, :meeting_over} = over ->
        over

      {:error, reason} ->
        Logger.warning("[Meetings] ensure_dm_call failed — space=#{space_id}: #{inspect(reason)}")

        {:ok, nil}

      result ->
        result
    end
  end

  defp refuse_dm_call_over({:error, :meeting_over}), do: {:error, :meeting_over}
  defp refuse_dm_call_over(_dm_call), do: :ok

  # ── The join gate ────────────────────────────────────────────────────────
  #
  # Loading a meeting page and joining its call are DIFFERENT gates, and
  # until task 019fb955-f8b1 stage 4 only the first one existed.
  # `generate_token/2` performs no membership check of its own, and the join
  # is reached from more than the meeting page: `chat_live.html.heex` renders
  # a "Meet" button gated on `@meetings_enabled && !@in_meeting` — NOT on
  # `!@external?` — and the native app joins by meeting id. The LiveKit room
  # is keyed off the space (`room_name_for_space/1`), so every surface lands
  # in the SAME room. An external user seated in a meeting's bound chat space
  # could therefore join the call from the chat host without ever touching
  # the meet host.
  #
  # So the gate lives HERE, once, inside `join_for_user/3`, where every
  # surface passes through it, rather than being duplicated per caller.
  # Hiding the button is cosmetics; this is the fence.
  defp authorize_join(space_id, user_id) do
    cond do
      not join_permitted?(space_id, user_id) ->
        emit_join_blocked(space_id, user_id)
        {:error, :join_not_permitted}

      call_disabled_for_space?(space_id) ->
        {:error, :call_disabled}

      true ->
        :ok
    end
  end

  @doc """
  Is the call switched off for the meeting that owns chat space `space_id`
  (task 01a1b8a5 stage 4)? True when a non-deleted meeting bound to the
  space carries `call_enabled: false`.

  The server-side half of the call toggle. `join_for_user/3` and
  `companion_token_for_user/3` (every web, chat and native-app join) refuse
  with `{:error, :call_disabled}` and mint no token; the guest mint
  (`guest_livekit_token/2`) refuses the same way. Hiding the Join button is
  cosmetics; this is the fence. A plain chat space, or a meet-now space,
  has no such meeting and is unaffected.
  """
  @spec call_disabled_for_space?(binary()) :: boolean()
  def call_disabled_for_space?(space_id) when is_binary(space_id) do
    Platform.UUID.valid?(space_id) and
      Repo.exists?(
        from(m in Meeting,
          where: m.chat_space_id == ^space_id and m.call_enabled == false and is_nil(m.deleted_at)
        )
      )
  end

  def call_disabled_for_space?(_space_id), do: false

  @doc "Does `meeting` offer a Burrow call? `call_enabled` defaults to true."
  @spec call_enabled?(Meeting.t() | map()) :: boolean()
  def call_enabled?(%{call_enabled: false}), do: false
  def call_enabled?(_meeting), do: true

  # An external user may join only a call whose space they hold a live invite
  # to. Internal users are unaffected — and pay no query for the privilege:
  # the account is loaded only inside the external branch, so the internal
  # path is behaviourally identical to the one before this gate existed.
  #
  # `Tenancy.external_user?/1` is the same predicate the request-path plug and
  # `Chat.ExternalScope` already use. Do not grow a second one.
  @doc """
  Whether `user_id` may join the call of chat space `space_id`: always for an
  internal user, and for an external user only with a live invite to it.

  The predicate behind `join_for_user/3`'s gate, without the gate's
  `access_blocked` telemetry: `Platform.Meetings.Ringing` asks it of every
  invitee before ringing, and a ring that is merely not sent is not an access
  attempt.
  """
  @spec join_permitted?(binary(), binary()) :: boolean()
  def join_permitted?(space_id, user_id) do
    if Platform.Tenancy.external_user?(%{id: user_id}) do
      invited_to_space?(space_id, Accounts.get_user(user_id))
    else
      true
    end
  end

  # The refusal is silent to the user by design — no distinguishing flash or
  # body, so a caller cannot probe which spaces back a meeting. It is not
  # silent to the operator: this feeds `Platform.Audit` through the same
  # `[:platform, :auth, :access_blocked]` event the request-path denials use.
  defp emit_join_blocked(space_id, user_id) do
    :telemetry.execute(
      [:platform, :auth, :access_blocked],
      %{system_time: System.system_time()},
      %{
        action: "blocked",
        actor_id: user_id,
        actor_type: "user",
        resource_type: "chat_space",
        resource_id: space_id,
        reason: "external_meeting_join_denied"
      }
    )
  end

  # Room lifecycle (task 019e4b3e v4 stage 1): `activate_room/1` previously
  # had ZERO callers, so `ensure_room/1` left rooms at the schema default
  # `status="idle"`. `get_active_room/1` filters `status=="active"`, so
  # `active_participants_for_space/1` (and the presence rail on BOTH the
  # /meetings and /chat surfaces) always saw an empty list. A room must become
  # "active" exactly when the first real participant joins — and
  # `join_for_user/3` is the single shared join entrypoint, so activating here
  # fixes presence sourcing on every surface in one place and keeps
  # room-active + has-participant atomic.
  #
  # Gated on `status != "active"` so an already-active room skips the
  # redundant write and the spurious `:room_activated`/presence broadcast.
  #
  # Deactivation symmetry lives in the LiveKit `room_finished` webhook
  # (livekit_webhook_controller.ex), which calls `finish_room/1` when LiveKit
  # reports the room emptied. Explicit per-user leaves flow through
  # `leave_for_user/2` + the `participant_left` webhook.
  defp activate_room_on_join(%Room{status: "active"} = room), do: {:ok, room}
  defp activate_room_on_join(%Room{} = room), do: activate_room(room)

  # Choose the LiveKit `name` grant. The participant row's display_name wins
  # only when it is a real, non-"User" name; otherwise fall back to the
  # caller's resolved name.
  defp grant_name(participant_name, _resolved)
       when is_binary(participant_name) and participant_name != "" and participant_name != "User",
       do: participant_name

  defp grant_name(_participant_name, resolved), do: resolved

  # True when the leave names a LiveKit session other than the one the row
  # last joined as. Both sids must be known; see `mark_live_participant_left/2`.
  defp superseded_leave?(%Participant{metadata: %{"sid" => row_sid}}, leave_sid)
       when is_binary(row_sid) and row_sid != "" and is_binary(leave_sid) and leave_sid != "",
       do: row_sid != leave_sid

  defp superseded_leave?(_participant, _leave_sid), do: false

  @doc """
  True when a leave's disconnect reason is LiveKit's `DUPLICATE_IDENTITY`:
  the leaving connection was replaced by a newer connection with the SAME
  identity, which is still in the room (task 01a2391c stage 6). Accepts the
  spellings each reporter uses: `"duplicate_identity"` (the web client and
  the iOS app), `"DUPLICATE_IDENTITY"` (the webhook's protobuf JSON enum
  name) and `2` (the enum's wire value). Anything else, nil included, is a
  real leave.
  """
  @spec replaced_connection?(term()) :: boolean()
  def replaced_connection?(reason) when reason in ["duplicate_identity", "DUPLICATE_IDENTITY", 2],
    do: true

  def replaced_connection?(_reason), do: false

  @doc """
  The server closed `user_id`'s participant row in `space_id` (the LiveKit
  `participant_left` / `room_finished` webhooks), so their per-user call
  state (`Platform.Meetings.State`) goes with it (task 01a2bd9f, Moore's must
  (b)): otherwise every page keeps "In call" and a later page restores a call
  that is over. Cleared, with the left broadcast every tab hears, only while
  the state names THIS space and the person has no open participant row left
  there: a late webhook for an old connection never takes the call they are
  back in, and a row naming another call is that call's. A replaced
  connection (`duplicate_identity`) never reaches here: its leave is
  superseded and closes no row.
  """
  @spec release_call_state(binary() | nil, binary() | nil) :: :ok
  def release_call_state(space_id, user_id) when is_binary(space_id) and is_binary(user_id) do
    with %{space_id: ^space_id} <- Platform.Meetings.State.get_for_user(user_id),
         nil <- active_participant_for_user_in_space(space_id, user_id) do
      Platform.Meetings.State.broadcast_left(user_id)
    end

    :ok
  end

  def release_call_state(_space_id, _user_id), do: :ok

  @doc """
  LiveKit reports `user_id` joined in `space_id` again (`participant_joined`)
  after their call state was released (task 01a2bd9f stage 3, Moore's item
  2): after a longer network loss `participant_left` closed the row and
  `release_call_state/2` cleared the state, so the banner went while the
  person was still talking. Written back only when the person has NO call
  state at all and now has an open participant row in this space. A state
  naming any space, this one included, is left as it is.

  Written back as the kind the call had: the holder the last join recorded
  on this person's participant rows in the room (`join_for_user/4`'s
  `:holder`), so a computer tab's call comes back web and the phone's
  native. With no recorded holder it is native (a browser tab never takes
  a native row on its own). Then `State.broadcast_restored/2` tells the
  person's views, so a page whose tab reported its marker before this row
  existed re-evaluates that report.
  """
  @spec restore_call_state(binary() | nil, binary() | nil) :: :ok
  def restore_call_state(space_id, user_id) when is_binary(space_id) and is_binary(user_id) do
    with nil <- Platform.Meetings.State.get_for_user(user_id),
         %Participant{} <- active_participant_for_user_in_space(space_id, user_id),
         %Chat.Space{} = space <- Chat.get_space(space_id) do
      {kind, slug, name} = restored_call(space, user_id)

      Platform.Meetings.State.broadcast_joined(user_id, space_id, name, space.slug, slug, kind,
        native: last_holder(space_id, user_id) != "web"
      )

      Platform.Meetings.State.broadcast_restored(user_id, space_id)
    end

    :ok
  end

  def restore_call_state(_space_id, _user_id), do: :ok

  @doc """
  Who holds `user_id`'s call in `space_id`: `:native` (the phone's iOS app),
  `:web` (a browser tab), or nil when they hold no call there (task
  01a2bd9f, Moore's round 2 must 1).

  The per-user call state (`Platform.Meetings.State`) answers when it names
  this space; one naming another space is that call's, so nil. With no call
  state at all (it lives in memory, and every server restart wipes it while
  LiveKit and the open participant row still have the person in the call),
  the open participant row answers: the holder the latest join recorded in
  the room (`join_for_user/4`'s `:holder`, closed rows included, as
  `restore_call_state/2` reads it). An open row with no recorded holder (one
  written before holders were recorded) is native: a browser tab never takes
  a call it cannot show is its own.
  """
  @spec call_holder(binary() | nil, binary() | nil) :: :native | :web | nil
  def call_holder(space_id, user_id) when is_binary(space_id) and is_binary(user_id) do
    case Platform.Meetings.State.get_for_user(user_id) do
      %{space_id: ^space_id} = row ->
        if Platform.Meetings.State.native_join?(row), do: :native, else: :web

      %{} ->
        nil

      nil ->
        with %Participant{} <- active_participant_for_user_in_space(space_id, user_id) do
          if last_holder(space_id, user_id) == "web", do: :web, else: :native
        end
    end
  end

  def call_holder(_space_id, _user_id), do: nil

  # The holder the latest join recorded on `user_id`'s rows in the space's
  # active room, closed rows included: a reconnect's new row (written by the
  # webhook) carries none, the row the release closed does.
  defp last_holder(space_id, user_id) do
    case get_active_room(space_id) do
      %Room{id: room_id} ->
        Repo.one(
          from(p in Participant,
            where:
              p.room_id == ^room_id and p.user_id == ^user_id and
                fragment("(?->>'holder') IS NOT NULL", p.metadata),
            order_by: [desc: p.joined_at],
            limit: 1,
            select: fragment("?->>'holder'", p.metadata)
          )
        )

      nil ->
        nil
    end
  end

  # The kind, meeting slug and name the native join writes
  # (`Platform.Mobile.NativeCall`), or a quick call's.
  defp restored_call(%Chat.Space{} = space, user_id) do
    case get_live_meeting_for_space(space.id) do
      %Meeting{slug: slug, name: name} when is_binary(slug) ->
        {:meeting, slug, name}

      _ when space.kind in ["dm", "group"] ->
        {:dm_call, nil, Platform.Meetings.DmCall.name_for_viewer(space, user_id)}

      _ ->
        {:chat_call, nil, space.name}
    end
  end

  @doc """
  Fire-and-forget durable cleanup for an explicit user-initiated leave,
  callable from any surface (in-chat MeetingHooks event handler OR the
  persistent meeting mini-bar in `ShellLive`) without depending on the
  caller's LiveView assigns shape.

  Resolves the active room for `space_id`, then delegates to
  `mark_live_participant_left/2` with the canonical `"user:<uuid>"`
  identity that `upsert_live_participant/2` recorded on join. Returns
  `:ok` in every case — every nil/error branch (no active room, no
  participant row, etc.) is tolerated as a safe no-op so the helper can
  be called speculatively (e.g. by the mini-bar Leave button even when
  no meeting is active).

  See `MeetingHooks.stamp_local_left/1` for the leave-path contract and
  asymmetry-with-`on_terminate/1` rationale this helper preserves.

  Options:

    * `:disconnect_reason` — the departing connection's LiveKit disconnect
      reason, when the client knows it. A `DUPLICATE_IDENTITY` leave stamps
      nothing: the user's other connection replaced this one and is still
      in the call (task 01a2391c stage 6, see `mark_live_participant_left/2`).
  """
  @spec leave_for_user(binary(), binary(), keyword()) :: :ok
  def leave_for_user(space_id, user_id, opts \\ [])

  def leave_for_user(space_id, user_id, opts) when is_binary(space_id) and is_binary(user_id) do
    with %Room{} = room <- get_active_room(space_id) do
      mark_live_participant_left(room, %{
        identity: "user:#{user_id}",
        name: nil,
        disconnect_reason: Keyword.get(opts, :disconnect_reason)
      })
    end

    :ok
  end

  def leave_for_user(_space_id, _user_id, _opts), do: :ok

  # FK attrs map for a parsed identity — drives both insert attrs and the
  # match-key lookup. Guest identities carry a randomly-minted UUID (not a
  # Burrow FK) so the map is empty — the resulting participant row dedupes
  # by display_name, matching the phone/SIP `:unknown` path.
  defp identity_fk({:user, uuid}), do: %{user_id: uuid}
  defp identity_fk({:agent, uuid}), do: %{agent_id: uuid}
  defp identity_fk({:guest, _uuid}), do: %{}
  # A companion's suffix IS a user uuid, but the connection is not the user's
  # roster seat: never a user FK. (Both writers refuse companions before they
  # get here; this clause keeps the function total and the intent explicit.)
  defp identity_fk({:companion, _uuid}), do: %{}
  defp identity_fk(:unknown), do: %{}

  defp display_name_from_identity(_), do: nil

  # ── Voice worker identity (task 01a1117f stage 1) ─────────────────────
  #
  # A livekit-agents worker joins under the SDK's default identity
  # `"agent-" <> job.id` (livekit-agents `JobRequest.accept`), and LiveKit job
  # ids are `AJ_…`. That shape does not parse (`parse_identity/1` answers
  # `:unknown`), so before this the worker became a SECOND, nil-FK row named
  # "User" next to the agent's own invite row, and rendered as "Unknown
  # participant". The worker is told to join as `agent:<agent_uuid>` through
  # the dispatch metadata (see `dispatch_meeting_join_via_livekit/4`), which
  # `parse_identity/1` already resolves; this fold covers the deployed worker
  # until it reads that key, and any worker that ignores it.
  #
  # It folds only when the answer is unambiguous: the joiner is not a
  # transcriber, and EXACTLY ONE active row in the room is an agent's
  # invite row (agent FK, no identity stamped yet) whose agent is dispatched
  # through LiveKit Agent Dispatch (`livekit_dispatch_target/1`). With none,
  # or with two such agents invited, it returns nil and the caller inserts
  # the nil-FK row exactly as before.
  #
  # A row already carrying this identity wins first, so a reconnect (LiveKit
  # re-fires `participant_joined`) lands on the folded row rather than
  # inserting a "User" row next to it.
  @voice_worker_identity_prefix "agent-AJ_"

  defp voice_worker_row(%Room{} = room, :unknown, identity, name)
       when is_binary(identity) do
    if voice_worker_identity?(identity) and
         not transcriber_participant?(%{identity: identity, name: name}) do
      find_active_participant_by_identity(room.id, identity) ||
        single_voice_worker_candidate(room.id)
    end
  end

  defp voice_worker_row(_room, _parsed, _identity, _name), do: nil

  @doc """
  Whether `identity` is in LiveKit's agent-job shape (`agent-AJ_…`), the
  identity a livekit-agents worker joins under when it is not told one
  (`"agent-" <> job.id`, job ids are `AJ_…`).

  Core mints only `user:`, `agent:`, `guest:` and `transcriber:` identities,
  so this shape always names a LiveKit worker, never a person. Non-binaries
  answer `false`.
  """
  @spec voice_worker_identity?(term()) :: boolean()
  def voice_worker_identity?(identity) when is_binary(identity),
    do: String.starts_with?(identity, @voice_worker_identity_prefix)

  def voice_worker_identity?(_), do: false

  defp single_voice_worker_candidate(room_id) do
    from(p in Participant,
      where:
        p.room_id == ^room_id and is_nil(p.left_at) and not is_nil(p.agent_id) and
          fragment("(?->>'identity') IS NULL", p.metadata),
      preload: [:agent]
    )
    |> Repo.all()
    |> Enum.filter(fn
      %Participant{agent: %Agent{} = agent} ->
        match?({:ok, _target}, livekit_dispatch_target(agent))

      _ ->
        false
    end)
    |> case do
      [%Participant{} = only] -> only
      _none_or_several -> nil
    end
  end

  # The active row whose stored LiveKit identity is exactly `identity`.
  defp find_active_participant_by_identity(room_id, identity) when is_binary(identity) do
    Repo.one(
      from(p in Participant,
        where:
          p.room_id == ^room_id and is_nil(p.left_at) and
            fragment("(?->>'identity') = ?", p.metadata, ^identity),
        order_by: [desc: p.joined_at],
        limit: 1
      )
    )
  end

  defp find_active_participant_by_identity(_room_id, _identity), do: nil

  # Find an active (not-yet-left) participant by the strongest available
  # key: user_id, then agent_id, then display_name.
  defp find_active_participant(room_id, %{user_id: user_id}, _display_name)
       when is_binary(user_id) do
    Repo.one(
      from(p in Participant,
        where: p.room_id == ^room_id and p.user_id == ^user_id and is_nil(p.left_at),
        order_by: [desc: p.joined_at],
        limit: 1
      )
    )
  end

  defp find_active_participant(room_id, %{agent_id: agent_id}, _display_name)
       when is_binary(agent_id) do
    Repo.one(
      from(p in Participant,
        where: p.room_id == ^room_id and p.agent_id == ^agent_id and is_nil(p.left_at),
        order_by: [desc: p.joined_at],
        limit: 1
      )
    )
  end

  defp find_active_participant(_room_id, _fk, nil), do: nil

  defp find_active_participant(room_id, _fk, display_name) when is_binary(display_name) do
    Repo.one(
      from(p in Participant,
        where: p.room_id == ^room_id and p.display_name == ^display_name and is_nil(p.left_at),
        order_by: [desc: p.joined_at],
        limit: 1
      )
    )
  end

  @doc """
  List active (not yet left) participants in a room, preloading user and
  agent associations for display name and avatar resolution.
  """
  @spec active_participants(binary()) :: [Participant.t()]
  def active_participants(room_id) do
    from(p in Participant,
      where: p.room_id == ^room_id and is_nil(p.left_at),
      order_by: [asc: p.joined_at],
      preload: [:user, :agent]
    )
    |> Repo.all()
  end

  @agent_roster_limit 8

  @doc """
  A bounded, human-readable roster of the OTHER agents currently active in
  `room_id`, for a delegating agent (Burrow) to hand off to.

  Built from `active_participants/1` — already excludes left participants
  via `is_nil(p.left_at)` and already preloads `:agent` — filtered down to
  rows whose `.agent` is a real `%Agent{}` (this drops human/user
  participants AND the transcriber in one pass: both land as `agent_id:
  nil` participant rows, same as `transcriber_participant?/1` relies on,
  so no separate transcriber check is needed here).

  `exclude_agent_id` drops the delegating agent's own participant row —
  Burrow never lists herself as her own delegation target.

  Each surviving row maps to `%{name:, slug:, capability:}`, where
  `capability` comes from `role_template_capability/1` and is `nil` for
  the common case of an agent not created from an onboarding template.
  Capped at `#{@agent_roster_limit}` and sorted by name so the payload
  stays bounded in a crowded room.
  """
  @spec agent_roster_for_room(binary(), binary() | nil) :: [
          %{name: String.t(), slug: String.t() | nil, capability: String.t() | nil}
        ]
  def agent_roster_for_room(room_id, exclude_agent_id) do
    room_id
    |> active_participants()
    |> Enum.filter(fn
      %Participant{agent: %Agent{} = agent} -> agent.id != exclude_agent_id
      _ -> false
    end)
    |> Enum.map(fn %Participant{agent: %Agent{} = agent} ->
      %{
        name: agent.name,
        slug: agent.slug,
        capability: role_template_capability(agent)
      }
    end)
    |> Enum.sort_by(& &1.name)
    |> Enum.take(@agent_roster_limit)
  end

  @doc """
  Human-readable capability text for `agent`, sourced from the onboarding
  role template it was created from (ADR-0015) — the only place in this
  codebase today that carries per-agent, human-readable capability text.

  Reads `agent.metadata["template_id"]` and looks it up against
  `PlatformWeb.ControlCenter.OnboardingEvents.role_templates/0`, returning
  the template's `description`. Returns `nil` when the agent has no
  `template_id` or it doesn't match any known template — the common case,
  since most agents are not created from a template.
  """
  @spec role_template_capability(Agent.t()) :: String.t() | nil
  def role_template_capability(%Agent{metadata: metadata}) do
    template_id = (is_map(metadata) && Map.get(metadata, "template_id")) || nil

    case template_id do
      nil ->
        nil

      template_id ->
        PlatformWeb.ControlCenter.OnboardingEvents.role_templates()
        |> Enum.find(&(&1.id == template_id))
        |> case do
          %{description: description} -> description
          nil -> nil
        end
    end
  end

  # ── Transcriber presence ─────────────────────────────────────────────────

  # Substrings matched against BOTH `display_name` and
  # `metadata["identity"]` of a `meeting_participants` row. The match is
  # case-insensitive by downcasing the haystacks only (see
  # `marker_match?/1`), so every entry here must be lowercase.
  #
  # Both of those fields arrive on the LiveKit `participant_joined`
  # webhook and are minted by the external transcriber worker, which does
  # not live in this repo (ADR 0036). Nothing here produces either literal
  # on a participant row, so neither entry can be confirmed or refuted
  # from this codebase — do NOT prune one for looking speculative.
  # Narrowing this list silently restores the failure the check exists to
  # catch (an empty transcript reported as a cheerful success), and the
  # suite seeds its own rows, so tests staying green is not evidence.
  #
  # `parse_identity/1` returns `:unknown` for a `transcriber:` identity.
  # That is WHY such a participant lands as a nil-FK row and has to be
  # matched by these strings at all; it is not evidence that no worker
  # joins with that prefix. `parse_identity/1` only governs the
  # identities Burrow itself mints (`user:` / `agent:` / `guest:`).
  #
  # `"meeting-transcriber"` is the literal the token/room-creation path
  # dispatches as `agentName` — a dispatch-rule name, which is not
  # necessarily the identity or display name the worker then joins with.
  #
  # Overridable at runtime (`transcriber_identity_markers/0`), so a row
  # shape observed in the field can be added without a deploy.
  @transcriber_identity_markers ["meeting-transcriber", "transcriber:"]

  # A transcriber emits its first segment within seconds of the first
  # speech, so a session that ran two minutes with a live transcriber and
  # produced literally nothing is a delivery failure, not silence. Below
  # this window an agent that connects and drops is indistinguishable
  # from a room nobody used, and a sub-two-minute meeting with no speech
  # is genuinely plausible.
  @transcriber_presence_threshold_seconds 120

  @doc """
  Longest presence window, in seconds, among transcriber-marker
  participants of the room a transcript belongs to.

  IMPORTANT: `meeting_transcripts.room_id` is a LiveKit room NAME
  (a string), while `meeting_participants.room_id` is the
  `meeting_rooms` UUID FK. They are not the same key — joining them
  directly returns `[]` silently. This resolves through
  `get_room_by_name/1` first and only then queries participants by
  `room.id`.

  A nil `left_at` is read as "still present, measure to now": at
  finalisation time `room_finished` can fire before every leave webhook
  lands, so nil is the normal case, not a bug.

  Returns `0` when the room does not resolve or no marker row matches.
  """
  @spec transcriber_presence_seconds(Transcript.t() | String.t() | nil) :: non_neg_integer()
  def transcriber_presence_seconds(%Transcript{room_id: room_name}),
    do: transcriber_presence_seconds(room_name)

  def transcriber_presence_seconds(room_name) when is_binary(room_name) do
    case get_room_by_name(room_name) do
      nil ->
        0

      room ->
        now = DateTime.utc_now()

        from(p in Participant, where: p.room_id == ^room.id)
        |> Repo.all()
        |> Enum.filter(&transcriber_marker?/1)
        |> Enum.map(fn p ->
          case p.joined_at do
            nil -> 0
            joined_at -> max(DateTime.diff(p.left_at || now, joined_at), 0)
          end
        end)
        |> Enum.max(fn -> 0 end)
    end
  end

  def transcriber_presence_seconds(_), do: 0

  @doc """
  Whether a transcriber was present in the transcript's room for at
  least the configured threshold (default
  #{@transcriber_presence_threshold_seconds} seconds).

  This is the discriminator between "nobody spoke" and "the transcriber
  was there and delivered nothing".
  """
  @spec transcriber_present_for_threshold?(Transcript.t() | String.t() | nil) :: boolean()
  def transcriber_present_for_threshold?(transcript) do
    transcriber_presence_seconds(transcript) >= transcriber_presence_threshold_seconds()
  end

  @doc """
  Whether a participant is the meeting transcriber, and so should be
  hidden from the participant UI.

  Accepts either a `meeting_participants` row or a LiveKit-participant
  shaped map (`:identity` and/or `:name` / `:display_name` keys).

  A row carrying a `user_id` or `agent_id` FK is a human or a Burrow agent
  by construction and is NEVER a transcriber, whatever its strings say.
  That FK guard is what makes "a human never loses their tile" structural
  rather than a property of the marker strings. It applies to this hide
  predicate only; `transcriber_presence_seconds/1` keeps its own matching.

  Only rows with neither FK are matched, against `display_name` and
  `metadata["identity"]`, using `transcriber_identity_markers/0`. The
  LiveKit participant `kind` is deliberately not consulted: the webhook
  path does not persist it on the row, and the identity markers are the
  authority.
  """
  @spec transcriber_participant?(Participant.t() | map() | term()) :: boolean()
  def transcriber_participant?(%Participant{user_id: nil, agent_id: nil} = participant),
    do: marker_match?([participant.display_name, participant_identity(participant)])

  def transcriber_participant?(%Participant{}), do: false

  def transcriber_participant?(%{} = participant)
      when is_map_key(participant, :identity) or is_map_key(participant, :name) or
             is_map_key(participant, :display_name) do
    marker_match?([
      Map.get(participant, :identity),
      Map.get(participant, :name),
      Map.get(participant, :display_name)
    ])
  end

  def transcriber_participant?(_), do: false

  @doc """
  Whether a `meeting_participants` row is a LiveKit voice worker that could
  not be resolved to its agent (task 01a1117f stage 3).

  True only for a row with NEITHER FK whose `metadata["identity"]` is in
  LiveKit's agent-job shape (`voice_worker_identity?/1`, `agent-AJ_…`).
  `upsert_live_participant/2` folds such a join onto the one
  LiveKit-dispatched agent invited to the room; a row that still matches
  here is one that fold could not place (zero or several candidates).

  Such a row is a worker, never a person, so `MeetingLive.meeting_presence/1`
  drops it from the participant list, as it does the transcriber. It is a
  separate predicate on purpose: it does not light the transcribing pill,
  and it is keyed on the identity shape alone, never on a display name.
  Every other unresolvable identity is NOT matched and keeps rendering as
  "Unknown participant", because hiding a possible human is worse than an
  ugly label.
  """
  @spec unresolved_agent_worker_participant?(Participant.t() | term()) :: boolean()
  def unresolved_agent_worker_participant?(
        %Participant{user_id: nil, agent_id: nil} = participant
      ),
      do: voice_worker_identity?(participant_identity(participant))

  def unresolved_agent_worker_participant?(_), do: false

  defp transcriber_marker?(%Participant{} = participant),
    do: marker_match?([participant.display_name, participant_identity(participant)])

  defp participant_identity(%Participant{metadata: %{"identity" => value}}) when is_binary(value),
    do: value

  defp participant_identity(%Participant{}), do: nil

  # Case-insensitive substring match of any configured marker against the
  # binary haystacks. Non-binaries (nil, missing metadata) are dropped.
  @spec marker_match?([String.t() | nil]) :: boolean()
  defp marker_match?(haystacks) when is_list(haystacks) do
    haystacks =
      haystacks
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&String.downcase/1)

    Enum.any?(transcriber_identity_markers(), fn marker ->
      Enum.any?(haystacks, &String.contains?(&1, marker))
    end)
  end

  @doc """
  The substrings that identify a transcriber participant, matched
  case-insensitively against `display_name` and `metadata["identity"]`.

  This is the ONLY source of the marker list: read it from here rather
  than copying it. Overridable at runtime via
  `config :platform, :transcriber_identity_markers`; every entry must be
  lowercase, because only the haystacks are downcased.
  """
  @spec transcriber_identity_markers() :: [String.t()]
  def transcriber_identity_markers do
    Application.get_env(:platform, :transcriber_identity_markers, @transcriber_identity_markers)
  end

  defp transcriber_presence_threshold_seconds do
    Application.get_env(
      :platform,
      :transcriber_presence_threshold_seconds,
      @transcriber_presence_threshold_seconds
    )
  end

  @doc """
  When the meeting in `space_id` started being transcribed: the earliest
  `joined_at` among its ACTIVE transcriber rows (`transcriber_participant?/1`),
  or `nil` when no transcriber is present (task 01a1eb27 stage 1).

  The transcriber is auto-dispatched by LiveKit at room creation, so this is
  a read of participant rows, never a record of anyone starting it. It goes
  `nil` the moment the last transcriber row gets `left_at`, exactly as the
  `:transcriber_present?` pill does. A non-binary `space_id` returns `nil`.
  """
  @spec transcription_started_at(term()) :: DateTime.t() | nil
  def transcription_started_at(space_id) when is_binary(space_id) do
    space_id
    |> active_participants_for_space()
    |> Enum.filter(&transcriber_participant?/1)
    |> earliest_joined_at()
  end

  def transcription_started_at(_), do: nil

  @doc """
  The earliest `joined_at` in a list of participant rows, or `nil` for an
  empty list. The caller decides which rows count (see
  `transcription_started_at/1`), so a split it already did is not repeated.
  """
  @spec earliest_joined_at([Participant.t()]) :: DateTime.t() | nil
  def earliest_joined_at([]), do: nil

  def earliest_joined_at(rows) when is_list(rows) do
    rows
    |> Enum.map(& &1.joined_at)
    |> Enum.reject(&is_nil/1)
    |> Enum.min(DateTime, fn -> nil end)
  end

  # ── Space-level presence queries ─────────────────────────────────────────

  @doc """
  List all active (connected) participants for a space's current meeting.
  Returns an empty list if no active meeting exists. Preloads user/agent.
  """
  @spec active_participants_for_space(binary()) :: [Participant.t()]
  def active_participants_for_space(space_id) do
    case get_active_room(space_id) do
      nil -> []
      room -> active_participants(room.id)
    end
  end

  @doc """
  Return the active (`left_at IS NULL`) participant row for a given user in
  a space's current meeting, or `nil`.

  Used by the LiveView reconnect path (`MeetingHooks.attach/1`) to detect
  that a user was already in the live meeting before a transient socket
  drop, so the reconnect mount can restore `:in_meeting` and re-push
  `join-meeting` instead of resetting state. Resolves the active room via
  `get_active_room/1` and matches on `user_id` (the FK the live join path
  records via `upsert_live_participant/2`).
  """
  @spec active_participant_for_user_in_space(binary(), binary()) :: Participant.t() | nil
  def active_participant_for_user_in_space(space_id, user_id)
      when is_binary(space_id) and is_binary(user_id) do
    case get_active_room(space_id) do
      nil ->
        nil

      room ->
        Repo.one(
          from(p in Participant,
            where: p.room_id == ^room.id and p.user_id == ^user_id and is_nil(p.left_at),
            order_by: [desc: p.joined_at],
            limit: 1
          )
        )
    end
  end

  def active_participant_for_user_in_space(_space_id, _user_id), do: nil

  @doc """
  The call `user_id` holds in a space OTHER than `space_id`, as its
  `Platform.Meetings.State` entry, or nil (task 01a2ba9f stage 4). "Holds"
  is the in-call strip's own test plus a participant row still open there,
  so a state entry whose row was closed (the LiveKit webhook after a crash)
  never blocks a new call.

  One call at a time: every join surface refuses a join while this is set
  (the web join in `PlatformWeb.ChatLive.MeetingHooks`, MeetingLive's
  start, and `Platform.Mobile.NativeCall.join/2`), because a second join
  opens a second Room and a second participant row and the first row never
  closes.
  """
  @spec call_elsewhere(binary() | nil, binary() | nil) :: map() | nil
  def call_elsewhere(user_id, space_id) when is_binary(user_id) do
    with %{space_id: other} = held when is_binary(other) and other != space_id <-
           Platform.Meetings.State.get_for_user(user_id),
         %{} <- active_participant_for_user_in_space(other, user_id) do
      held
    else
      _ -> nil
    end
  end

  def call_elsewhere(_user_id, _space_id), do: nil

  @doc "Count active participants for a space's current meeting."
  @spec active_participant_count(binary()) :: non_neg_integer()
  def active_participant_count(space_id) do
    case get_active_room(space_id) do
      nil ->
        0

      room ->
        from(p in Participant,
          where: p.room_id == ^room.id and is_nil(p.left_at)
        )
        |> Repo.aggregate(:count)
    end
  end

  @doc """
  For a list of space IDs, return a map of `%{space_id => participant_count}`
  for spaces that have an active meeting with at least one participant.

  Used by the sidebar to show meeting indicators efficiently in a single query.
  """
  @spec active_meeting_counts([binary()]) :: %{binary() => non_neg_integer()}
  def active_meeting_counts([]), do: %{}

  def active_meeting_counts(space_ids) when is_list(space_ids) do
    Room
    |> join(:inner, [r], p in Participant, on: p.room_id == r.id and is_nil(p.left_at))
    |> where([r, _p], r.space_id in ^space_ids and r.status == "active")
    |> group_by([r, _p], r.space_id)
    |> select([r, p], {r.space_id, count(p.id)})
    |> Repo.all()
    |> Map.new()
  end

  # ── Token Generation ─────────────────────────────────────────────────────

  @doc """
  Generate a LiveKit access token (JWT) for a user to join a room.

  The token is an HS256 JWT signed with `LIVEKIT_API_SECRET`, containing:
  - `iss` — the API key
  - `sub` — the user identity
  - `exp` — expiry (default 6 hours)
  - `video` — grant with room name and permissions

  Two clauses:

    * `generate_token(%Room{}, %{identity: _, name: _})` — takes the room
      struct and returns `{:ok, token_string}` or `{:error, reason}`.
    * `generate_token(room_name, identity)` when both are binaries — the
      room-name-string form, equivalent to `generate_token(room_name,
      identity, [])`. See `generate_token/3` for the available options.
  """
  @spec generate_token(Room.t(), map()) :: {:ok, String.t()} | {:error, atom()}
  def generate_token(%Room{} = room, %{identity: identity, name: name}) do
    build_room_token(room, identity, name, %{}, %{})
  end

  # Room-name-string form of `generate_token/2`; documented on the first clause
  # above, since @doc is per name/arity and a second one would be discarded.
  def generate_token(room_name, identity) when is_binary(room_name) and is_binary(identity) do
    generate_token(room_name, identity, [])
  end

  # The ONE builder behind `generate_token/2` and `companion_token_for_user/3`,
  # so the TTL (6 h), the `video.room` scope and the room config cannot drift
  # between a person's token and their companion's. `video_overrides` is
  # merged over the default grant; `extra_claims` adds top-level claims.
  defp build_room_token(%Room{} = room, identity, name, video_overrides, extra_claims) do
    config = livekit_config()
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      now = System.system_time(:second)
      ttl = 6 * 60 * 60

      video =
        Map.merge(
          %{
            "room" => room.livekit_room_name,
            "roomJoin" => true,
            "canPublish" => true,
            "canSubscribe" => true,
            "canPublishData" => true
          },
          video_overrides
        )

      claims =
        %{
          "iss" => api_key,
          "sub" => identity,
          "nbf" => now,
          "exp" => now + ttl,
          "jti" => Ecto.UUID.generate(),
          "name" => name,
          "video" => video
        }
        |> Map.merge(extra_claims)
        |> maybe_put_room_config(room.livekit_room_name)

      {:ok, encode_jwt(claims, api_secret)}
    end
  end

  # The only sources a companion may publish. NO "microphone": the SFU must
  # refuse a companion mic so call audio can never play twice (the person's
  # native connection carries audio).
  @companion_publish_sources ["camera", "screen_share"]

  @doc """
  Mint the token for `user_id`'s video-only COMPANION connection to the call
  of chat space `space_id` (task 01a13ca2 stage 1).

  The iOS app keeps audio on its native `user:<uuid>` connection; the page
  opens a second connection as `companion_identity(user_id)`
  (`"video:user:<uuid>"`) for camera publish and video viewing.

  Passes the SAME `authorize_join/2` gate as `join_for_user/3`, then looks
  the room up with `ensure_room/1`. Unlike `join_for_user/3` it deliberately
  does NOT ensure a chat participant, activate the room, or upsert a
  `meeting_participants` row, so a companion causes no join broadcast, no
  attendance and no agent-visible roster entry. Mints through the same
  builder as `generate_token/2` (same TTL and room), with the grant narrowed
  to `canPublishSources: ["camera", "screen_share"]` and `canPublishData:
  false`, plus the participant attribute `companion_of: "user:<uuid>"`. The
  `name` is the person's, so any label that falls back to it still reads as
  the person.

  Returns `{:ok, %{token, room, identity}}` or `{:error, :join_not_permitted}`
  (or the room lookup's / builder's error). The token is a bearer credential
  for the room: never log it.
  """
  @spec companion_token_for_user(binary(), binary(), String.t() | nil) ::
          {:ok, %{token: String.t(), room: Room.t(), identity: String.t()}}
          | {:error, :join_not_permitted | :invalid_join | term()}
  def companion_token_for_user(space_id, user_id, display_name)
      when is_binary(space_id) and is_binary(user_id) do
    identity = companion_identity(user_id)

    with :ok <- authorize_join(space_id, user_id),
         {:ok, room} <- ensure_room(space_id),
         {:ok, token} <-
           build_room_token(
             room,
             identity,
             display_name,
             %{"canPublishSources" => @companion_publish_sources, "canPublishData" => false},
             %{"attributes" => %{"companion_of" => "user:" <> user_id}}
           ) do
      {:ok, %{token: token, room: room, identity: identity}}
    end
  end

  def companion_token_for_user(_space_id, _user_id, _display_name), do: {:error, :invalid_join}

  @doc """
  Generate a LiveKit access token from a room name string.

  Simpler API for cases where you have the room name directly
  (e.g. from `ensure_room/1` or `room_name_for_space/1`).

  Options:
    - `:name` — display name (defaults to identity)
    - `:ttl` — token TTL in seconds (default: 6 hours)

  Returns the signed JWT string.
  """
  def generate_token(room_name, identity, opts)
      when is_binary(room_name) and is_binary(identity) do
    config = livekit_config()
    name = Keyword.get(opts, :name, identity)
    ttl = Keyword.get(opts, :ttl, 21_600)

    now = System.system_time(:second)

    claims =
      %{
        "iss" => config[:api_key],
        "sub" => identity,
        "nbf" => now,
        "exp" => now + ttl,
        "jti" => :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false),
        "name" => name,
        "video" => %{
          "room" => room_name,
          "roomJoin" => true,
          "canPublish" => true,
          "canSubscribe" => true,
          "canPublishData" => true
        }
      }
      |> maybe_put_room_config(room_name)

    sign_jwt(claims, config[:api_secret])
  end

  # When the room is a meeting space (space-<uuid>), explicitly dispatch the
  # meeting-transcriber agent. This keeps the voice-assistant agent (which
  # handles phone-call rooms) out of meetings — LiveKit routes by agentName.
  defp maybe_put_room_config(claims, "space-" <> _) do
    Map.put(claims, "roomConfig", %{
      "agents" => [%{"agentName" => transcriber_agent_name()}]
    })
  end

  defp maybe_put_room_config(claims, _room_name), do: claims

  @default_transcriber_agent_name "meeting-transcriber"

  @doc """
  The LiveKit agent name core dispatches the meeting transcriber as.

  Read from `config :platform, :meeting_transcriber_agent_name`
  (`MEETING_TRANSCRIBER_AGENT_NAME`), defaulting to `"meeting-transcriber"`.
  Installs that share one LiveKit server each run their own transcriber
  worker under a distinct name, so a room is only ever joined by the worker
  that persists segments back to the install that owns it.

  This is a DISPATCH name only. Transcriber participants are recognised by
  `transcriber_identity_markers/0` (substring match, including the
  `"transcriber:"` identity prefix the worker joins with), so a different
  name here does not change participant detection.
  """
  @spec transcriber_agent_name() :: String.t()
  def transcriber_agent_name do
    case Application.get_env(:platform, :meeting_transcriber_agent_name) do
      name when is_binary(name) and name != "" -> name
      _ -> @default_transcriber_agent_name
    end
  end

  @doc """
  Generate a LiveKit access token for an agent worker.

  Agent tokens include `hidden: true` metadata so agent participants
  are not shown in the participant list by default.

  Returns `{:ok, jwt}` or `{:error, :livekit_not_configured}`.
  """
  @spec generate_agent_token(Room.t(), map()) :: {:ok, String.t()} | {:error, atom()}
  def generate_agent_token(%Room{} = room, %{identity: identity, name: name}) do
    config = livekit_config()
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      grants = %{
        "video" => %{
          "room" => room.livekit_room_name,
          "roomJoin" => true,
          "canPublish" => true,
          "canSubscribe" => true,
          "canPublishData" => true
        },
        "metadata" => Jason.encode!(%{"agent" => true, "hidden" => false})
      }

      {:ok, build_jwt(identity, name, grants)}
    end
  end

  # ── Guest LiveKit token ──────────────────────────────────────────────────

  # Guest tokens are short-TTL (30 min) — shorter than user tokens
  # (6h) because a guest invite is a single-use "click and join" ticket.
  # The operator's note about the phantom-fix rotation of LIVEKIT_API_KEY /
  # LIVEKIT_API_SECRET applies here: tokens are minted ON-DEMAND at
  # click time (MeetingLive guest-mount branch), never pre-generated at
  # invite-generation time, so an API key rotation cannot invalidate an
  # in-hand invite URL.
  @guest_token_ttl_seconds 30 * 60

  @doc """
  Mint a LiveKit access token for a guest joining `meeting`'s room.

  The guest joins the SAME LiveKit room as the host — the room name is
  derived from `meeting.chat_space_id` via `room_name_for_space/1` so
  the phantom-fix guard (`legit_room?/1`, which validates
  `space-<uuid>` against `Chat.get_space/1`) admits the guest webhook
  path just like the host's.

  Token claims:

    * `iss` — the LiveKit API key
    * `sub` / `identity` — `"guest:<random-uuid>"` (random per mint;
      never a Burrow user or agent FK)
    * `name` — `"<display_name> (guest)"` — the ` (guest)` suffix is an
      impersonation-guard mitigation that surfaces to every other
      participant's rail so an operator can eyeball guest vs member
      instantly.
    * `exp` — mint time + 30 minutes (short-TTL join ticket).
    * `video` — full participant grants (`canPublish`, `canSubscribe`,
      `canPublishData`) so the guest experience matches a regular
      joiner.

  The `roomConfig.agents` dispatch (via `maybe_put_room_config/2`) is
  preserved so a guest-triggered room-create still dispatches the
  `meeting-transcriber` — no-op on already-created rooms per the
  existing comment in that helper.

  Returns:

    * `{:ok, %{token: token, identity: identity, room_name: room_name,
      livekit_url: url}}` — every field the LiveView's `MeetingClient`
      hook context needs, in one hop.
    * `{:error, :livekit_not_configured}` — matches
      `generate_token/2`'s missing-config surface.
    * `{:error, :missing_display_name}` — the caller passed empty/nil
      instead of a non-empty binary; the token grants surface a
      display name to every other participant, so a nil name is a
      programmer error, not a runtime one.
  """
  @spec guest_livekit_token(Meeting.t(), String.t()) ::
          {:ok,
           %{
             token: String.t(),
             identity: String.t(),
             room_name: String.t(),
             livekit_url: String.t() | nil
           }}
          | {:error, :livekit_not_configured | :missing_display_name | :call_disabled}
  def guest_livekit_token(%Meeting{chat_space_id: chat_space_id} = meeting, display_name)
      when is_binary(chat_space_id) and is_binary(display_name) do
    trimmed = String.trim(display_name)

    cond do
      # The call toggle's fence on the guest path (task 01a1b8a5 stage 4).
      not call_enabled?(meeting) ->
        {:error, :call_disabled}

      trimmed == "" ->
        {:error, :missing_display_name}

      true ->
        do_guest_livekit_token(chat_space_id, trimmed, new_guest_identity())
    end
  end

  def guest_livekit_token(%Meeting{}, _display_name), do: {:error, :missing_display_name}

  @doc """
  A fresh token for a guest who is ALREADY in the call, for the client's
  rejoin after a network drop. Same room, same `guest:` identity, same
  display name as the original `guest_livekit_token/2` mint, so LiveKit sees
  the same participant coming back and the guest never becomes anything
  other than a guest. Only a `guest:`-prefixed identity is accepted: this
  cannot be used to mint a `user:` or `agent:` token.
  """
  @spec guest_rejoin_token(Meeting.t(), String.t(), String.t()) ::
          {:ok,
           %{
             token: String.t(),
             identity: String.t(),
             room_name: String.t(),
             livekit_url: String.t() | nil
           }}
          | {:error, :livekit_not_configured | :missing_display_name | :invalid_identity}
  def guest_rejoin_token(
        %Meeting{chat_space_id: space_id},
        "guest:" <> _ = identity,
        display_name
      )
      when is_binary(space_id) and is_binary(display_name) do
    case String.trim(display_name) do
      "" -> {:error, :missing_display_name}
      trimmed -> do_guest_livekit_token(space_id, trimmed, identity)
    end
  end

  def guest_rejoin_token(_meeting, _identity, _display_name), do: {:error, :invalid_identity}

  defp new_guest_identity do
    "guest:" <> (:crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false))
  end

  defp do_guest_livekit_token(chat_space_id, display_name, identity) do
    config = livekit_config()
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(api_key) or api_key == "" or is_nil(api_secret) or api_secret == "" do
      {:error, :livekit_not_configured}
    else
      room_name = room_name_for_space(chat_space_id)
      now = System.system_time(:second)

      claims =
        %{
          "iss" => api_key,
          "sub" => identity,
          "nbf" => now,
          "exp" => now + @guest_token_ttl_seconds,
          "jti" => Ecto.UUID.generate(),
          "name" => "#{display_name} (guest)",
          "video" => %{
            "room" => room_name,
            "roomJoin" => true,
            "canPublish" => true,
            "canSubscribe" => true,
            "canPublishData" => true
          }
        }
        |> maybe_put_room_config(room_name)

      {:ok,
       %{
         token: encode_jwt(claims, api_secret),
         identity: identity,
         room_name: room_name,
         livekit_url: config[:url]
       }}
    end
  end

  # ── Recordings ───────────────────────────────────────────────────────────

  @doc """
  Returns the room's LIVE recording: the most recently inserted
  `meeting_recordings` row in `recording` status, or `nil` when it has none.

  `"recording"` is the only status that means capture is happening right
  now. `processing`, `ready` and `failed` all mean it has stopped, so all
  three answer `nil`. The question this answers is "is this room being
  captured", NOT "does this room have a recording": it backs a consent
  indicator, where a row that outlives the capture would keep telling
  people they are being recorded after they have stopped being recorded.
  """
  @spec live_recording_for_room(term()) :: Recording.t() | nil
  def live_recording_for_room(room_id) do
    # Guarded for the reason `get_transcript/1` is: `where: r.room_id ==
    # ^room_id` raises the same `Ecto.Query.CastError` as `Repo.get/2` on a
    # malformed binary. The room_id reaches this from a LiveView assign and
    # from a `{:recording_updated, _}` broadcast payload, and a malformed
    # one must read as "nothing is recording" rather than take the header
    # render down.
    if Platform.UUID.valid?(room_id) do
      Recording
      |> where([r], r.room_id == ^room_id and r.status == "recording")
      |> order_by([r], desc: r.inserted_at)
      |> limit(1)
      |> Repo.one()
    else
      nil
    end
  end

  @doc """
  Start a recording for a room. Creates a recording entry in `recording`
  status.

  Returns `{:ok, recording}` or `{:error, changeset | :meetings_disabled}`.
  """
  @spec start_recording(String.t(), map()) :: {:ok, Recording.t()} | {:error, term()}
  def start_recording(room_id, attrs \\ %{}) do
    with :ok <- guard_enabled() do
      room = Repo.get!(Room, room_id)

      recording_attrs =
        Map.merge(attrs, %{
          room_id: room_id,
          space_id: room.space_id,
          status: "recording"
        })

      result =
        Repo.transaction(fn ->
          lock_transcript_space(room.space_id)

          recording =
            case %Recording{} |> Recording.changeset(recording_attrs) |> Repo.insert() do
              {:ok, recording} -> recording
              {:error, changeset} -> Repo.rollback(changeset)
            end

          if owner = transcript_meeting_at(room.space_id, DateTime.utc_now()),
            do: Platform.Meetings.Completion.reopened(owner.id, capture_started: true)

          room |> Room.changeset(%{status: "recording"}) |> Repo.update!()
          recording
        end)

      broadcast_recording_updated(result)
    end
  end

  @doc """
  Stop a recording — transitions it from `recording` to `processing`.

  Returns `{:ok, recording}` or `{:error, :not_found | :meetings_disabled}`.
  """
  @spec stop_recording(String.t()) :: {:ok, Recording.t()} | {:error, term()}
  def stop_recording(recording_id) do
    # `recording_id` arrives on the egress webhook body and on meeting LiveView
    # events. Malformed folds into the existing :not_found contract.
    with :ok <- guard_enabled(),
         true <- Platform.UUID.valid?(recording_id) || {:error, :not_found} do
      case Repo.get(Recording, recording_id) do
        nil ->
          {:error, :not_found}

        %Recording{status: "recording"} = recording ->
          recording
          |> Recording.changeset(%{status: "processing"})
          |> Repo.update()
          |> broadcast_recording_updated()

        _recording ->
          {:error, :invalid_status}
      end
    end
  end

  @doc """
  Mark a recording as completed with file details.

  Transitions the recording to `ready` status and stores duration,
  file URL, and file size.

  Returns `{:ok, recording}` or `{:error, :not_found | :meetings_disabled}`.
  """
  @spec recording_completed(String.t(), map()) :: {:ok, Recording.t()} | {:error, term()}
  def recording_completed(recording_id, attrs) do
    with :ok <- guard_enabled(),
         true <- Platform.UUID.valid?(recording_id) || {:error, :not_found} do
      case Repo.get(Recording, recording_id) do
        nil ->
          {:error, :not_found}

        %Recording{status: status} = recording when status in ~w(recording processing) ->
          recording
          |> Recording.changeset(Map.merge(attrs, %{status: "ready"}))
          |> Repo.update()
          |> broadcast_recording_updated()

        _recording ->
          {:error, :invalid_status}
      end
    end
  end

  # Every recording write announces itself on the room topic the call
  # LiveView is ALREADY subscribed to (`MeetingsPubSub.subscribe_room/1`,
  # via `MeetingLive.subscribe_room_once/2`), mirroring `activate_room/1`.
  # Deliberately one topic, not a `meetings:recording:<room_id>` of its own:
  # a second topic would need a second subscription in every consumer.
  #
  # It carries the whole `%Recording{}` rather than the status alone so a
  # subscriber can tell WHICH recording changed without a re-read.
  #
  # It also wakes the call's fallback notices on the room's SERVICE topic
  # (task 01a223a2 v3 stage 3): `{:meeting_service_recording, room_id}`, so
  # the down strap's recording wording follows a recording on both call
  # surfaces, including the chat quick-meet, which never takes the room
  # topic. The message carries no state; the hooks re-read
  # `live_recording_for_room/1`.
  defp broadcast_recording_updated({:ok, %Recording{} = recording} = result) do
    MeetingsPubSub.broadcast_room(recording.room_id, {:recording_updated, recording})

    Phoenix.PubSub.broadcast(
      Platform.PubSub,
      MeetingsPubSub.service_topic(recording.room_id),
      {:meeting_service_recording, recording.room_id}
    )

    result
  end

  defp broadcast_recording_updated(result), do: result

  # ── Transcripts ────────────────────────────────────────────────────────────

  @doc """
  Create a new transcript record for a meeting room.
  """
  @spec create_transcript(map()) :: {:ok, Transcript.t()} | {:error, Ecto.Changeset.t()}
  def create_transcript(attrs) do
    attrs = Map.new(attrs, fn {key, value} -> {to_string(key), value} end)
    started_at = Map.get(attrs, "started_at") || DateTime.utc_now()
    owner = transcript_meeting_at(attrs["space_id"], started_at)

    attrs =
      attrs
      |> Map.put("started_at", started_at)
      |> Map.put("meeting_id", if(owner, do: owner.id))

    Repo.transaction(fn ->
      lock_transcript_space(attrs["space_id"])

      transcript =
        case %Transcript{} |> Transcript.changeset(attrs) |> Repo.insert() do
          {:ok, transcript} -> transcript
          {:error, changeset} -> Repo.rollback(changeset)
        end

      if (transcript.status == "recording" and Map.get(attrs, "capture_started", true)) or
           transcript.segments != [],
         do:
           Platform.Meetings.Completion.input_changed(transcript,
             capture_started: transcript.status == "recording"
           )

      transcript
    end)
  end

  @doc """
  Get a transcript by ID.
  """
  @spec get_transcript(term()) :: Transcript.t() | nil
  def get_transcript(id) do
    # Reached with `trigger_meta[:transcript_id]` off responsibility payloads.
    # UNSCOPED: it does not look at a viewer. The download route goes through
    # `get_transcript_for_user/2` instead (task 01a1b288).
    if Platform.UUID.valid?(id), do: Repo.get(Transcript, id), else: nil
  end

  @doc """
  Get a transcript by id for a VIEWER — the read behind
  `GET /api/transcripts/:id/download` (task 01a1b288).

  A transcript is readable by exactly the viewers who could open its meeting:

    * `meeting_id` set — the meeting viewer rule, `get_meeting_for_user/2`
      (root admin sees all; an external user sees meetings they hold a live
      invite for; an internal user sees meetings of their orgs' projects).
      This is ORG isolation, not a per-participant ACL.
    * `meeting_id` nil (a call with no covering meeting) — a root admin, or a
      user participant of the transcript's space who can also see that space
      under `ExternalScope`. A nil `space_id` fails closed.

  A malformed or missing id, a nil or id-less user, and an out-of-scope
  transcript all answer `{:error, :not_found}`, so ids are not probeable.
  """
  # The meeting is resolved with `include_deleted: true` (task 01a1b281
  # stage 4): a soft-deleted meeting's transcript is kept, and the delete
  # confirm promises it stays downloadable. The viewer rule is unchanged;
  # only the deleted filter is left off here.
  @spec get_transcript_for_user(map() | nil, term()) ::
          {:ok, Transcript.t()} | {:error, :not_found}
  def get_transcript_for_user(%{id: user_id} = user, transcript_id) when is_binary(user_id) do
    case get_transcript(transcript_id) do
      %Transcript{} = transcript ->
        if transcript_viewable?(transcript, user),
          do: {:ok, transcript},
          else: {:error, :not_found}

      nil ->
        {:error, :not_found}
    end
  end

  def get_transcript_for_user(_user, _transcript_id), do: {:error, :not_found}

  defp transcript_viewable?(%Transcript{meeting_id: meeting_id}, user)
       when is_binary(meeting_id) do
    match?({:ok, _}, load_meeting_for_viewer(meeting_id, user, include_deleted: true))
  end

  defp transcript_viewable?(%Transcript{space_id: space_id}, user) when is_binary(space_id) do
    Platform.Tenancy.root_admin?(user) or
      (Chat.participant?(space_id, user.id) and
         ExternalScope.visible_space_id?(space_id, Access.Scope.for_user(user)))
  end

  defp transcript_viewable?(_transcript, _user), do: false

  @doc """
  Get the active (recording-status) transcript for a room.

  Returns `nil` if no active transcript exists.
  """
  @spec get_transcript_for_room(String.t()) :: Transcript.t() | nil
  def get_transcript_for_room(room_id) do
    Transcript
    |> where([t], t.room_id == ^room_id and t.status == "recording")
    |> order_by([t], desc: t.inserted_at)
    |> limit(1)
    |> Repo.one()
  end

  @doc """
  Return every transcript row for a room, oldest first, with no status filter.

  Deliberately unfiltered. `get_transcript_for_room/1` above answers only
  with rows still in `"recording"`, which is why a room can end up holding
  more than one row: once the first row moves to `processing`/`failed`,
  `ensure_transcript/1` sees nil and inserts a second one. Any question
  about a ROOM (does it hold content? which row should be summarised?) has
  to be asked over all of its rows, not over the newest recording one.
  """
  @spec list_transcripts_for_room(String.t()) :: [Transcript.t()]
  def list_transcripts_for_room(room_id) when is_binary(room_id) do
    from(t in Transcript,
      where: t.room_id == ^room_id,
      order_by: [asc: t.inserted_at]
    )
    |> Repo.all()
  end

  @doc """
  True when ANY transcript row for the room holds at least one segment.

  This is the whole-room predicate. A negative claim about a room — "no
  transcript arrived for this meeting" — is only true when it holds for
  every row of that room; checking a single row is the defect this exists
  to close.

  Expect `false` for the large majority of rooms. `segments` is
  `jsonb NOT NULL DEFAULT '[]'` and an empty transcript row is the normal
  state of the table, not a rare artifact (measured: ~84% of rows carry
  zero segments). A mostly-false answer here is the table's shape, not a
  broken query.
  """
  @spec room_has_segments?(String.t()) :: boolean()
  def room_has_segments?(room_id) when is_binary(room_id) do
    from(t in Transcript,
      where: t.room_id == ^room_id and fragment("jsonb_array_length(?) > 0", t.segments),
      select: 1,
      limit: 1
    )
    |> Repo.one()
    |> is_integer()
  end

  @doc """
  Return the transcript row a summary should be generated from for a room.

  Picks the row with the MOST segments; ties break toward the OLDEST
  `inserted_at`. Returns `nil` when the room has no rows at all.

  Ordering by segment count rather than recency is the point: the newest
  row for a room is frequently an empty shadow opened by a late rejoin
  after the real row left `recording`, and summarising it produces prose
  claiming the meeting had no transcribed content while a populated
  sibling sits beside it.

  Returns the row even when its status is `failed` or `complete` — whether
  a terminal row should be re-summarised is the caller's decision, not
  this query's.

  ## A `recording` row holding content comes first

  The room name is per SPACE (`room_name_for_space/1`), so one room holds
  the transcripts of every call ever made in that space. Ranking by segment
  count alone let an EARLIER call's larger, already-`complete` row win the
  `room_finished` of a later call: the webhook then answered "already
  finalized" and the later call's row stayed `recording` forever, never
  finalized and never summarised. The row still being written is the one
  this `room_finished` is about, so a `recording` row with segments
  outranks every other; the segment-count rule still decides among the
  rest (and still keeps an empty rejoin shadow from winning, since an
  empty row does not qualify).
  """
  @spec get_summarizable_transcript_for_room(String.t()) :: Transcript.t() | nil
  def get_summarizable_transcript_for_room(room_id) when is_binary(room_id) do
    from(t in Transcript,
      where: t.room_id == ^room_id,
      order_by: [
        desc:
          fragment(
            "(? = 'recording' AND jsonb_array_length(?) > 0)",
            t.status,
            t.segments
          ),
        desc: fragment("jsonb_array_length(?)", t.segments),
        asc: t.inserted_at
      ],
      limit: 1
    )
    |> Repo.one()
  end

  @doc """
  Diagnostic, read-only: every room holding more than one transcript row.

  Returns `%{room_id: String.t(), count: integer(), populated_count: integer()}`
  maps, noisiest room first. `populated_count` is how many of that room's rows
  actually carry segments, so a `count: 2, populated_count: 1` row is the
  shadow shape described on `get_summarizable_transcript_for_room/1`.
  """
  @spec list_rooms_with_multiple_transcripts() :: [
          %{room_id: String.t(), count: integer(), populated_count: integer()}
        ]
  def list_rooms_with_multiple_transcripts do
    from(t in Transcript,
      group_by: t.room_id,
      having: count(t.id) > 1,
      order_by: [desc: count(t.id), asc: t.room_id],
      select: %{
        room_id: t.room_id,
        count: count(t.id),
        populated_count: fragment("count(*) FILTER (WHERE jsonb_array_length(?) > 0)", t.segments)
      }
    )
    |> Repo.all()
  end

  @doc """
  Diagnostic, read-only: transcripts that failed silently.

  A row qualifies when it is `status: "failed"`, has a NULL `summary`, and
  holds at least one segment — i.e. the content arrived, no summary was ever
  produced, and nothing recorded why. Sizing that population is the point:

      Platform.Meetings.list_silently_failed_transcripts() |> length()

  Shipped as a tested function rather than a console script so the count is
  reproducible and the definition of "silently failed" lives in one place.
  """
  @spec list_silently_failed_transcripts() :: [Transcript.t()]
  def list_silently_failed_transcripts do
    from(t in Transcript,
      where:
        t.status == "failed" and is_nil(t.summary) and
          fragment("jsonb_array_length(?) > 0", t.segments),
      order_by: [asc: t.inserted_at]
    )
    |> Repo.all()
  end

  @doc """
  Get a transcript with its segments (same as get_transcript since segments
  are stored inline as JSONB, but named explicitly for clarity in the API).
  """
  @spec get_transcript_with_segments(term()) :: Transcript.t() | nil
  def get_transcript_with_segments(id) do
    if Platform.UUID.valid?(id), do: Repo.get(Transcript, id), else: nil
  end

  @doc """
  Delete a transcript.

  Accepts either a `%Transcript{}` struct or a transcript UUID string.
  Returns `{:ok, transcript}` with the deleted struct on success and
  `{:error, :not_found}` when no transcript matches — including on
  malformed UUIDs and repeat deletes.

  Used by the `room_finished` cleanup path to drop empty transcripts
  that the webhook created optimistically but that never accumulated
  segments (phantom `RM_<random>` rooms, meetings that ended before
  any transcription arrived).
  """
  @spec delete_transcript(Transcript.t() | String.t()) ::
          {:ok, Transcript.t()} | {:error, :not_found}
  def delete_transcript(%Transcript{} = transcript) do
    case Repo.delete(transcript) do
      {:ok, deleted} -> {:ok, deleted}
      {:error, _changeset} -> {:error, :not_found}
    end
  rescue
    Ecto.StaleEntryError -> {:error, :not_found}
  end

  def delete_transcript(id) when is_binary(id) do
    case get_transcript(id) do
      nil -> {:error, :not_found}
      %Transcript{} = transcript -> delete_transcript(transcript)
    end
  rescue
    Ecto.Query.CastError -> {:error, :not_found}
  end

  @doc """
  Failed transcripts a human still needs to look at — `status == "failed"`
  AND `failure_reason` is set, ordered by `completed_at` descending.

  Exists because task 01a089b3's incident query — hand-writing
  `failure_reason like '%TransportError%timeout%'` with no `status` clause —
  counted 6 transcripts when the true answer was 5. `failure_reason` is a
  one-slot latch (see `Transcript.failure_reason`'s moduledoc): stage 2 made
  `complete_transcript/2` clear it on success, and stage 3 added a CHECK
  constraint making a non-nil value on a `complete` row unrepresentable. But
  **before** those two stages shipped, a row that failed and later recovered
  still carried a stale reason — the sixth row in the miscount. `not
  is_nil(failure_reason)` ALONE is NOT the currently-broken-transcript filter,
  even now: it is silent about status, so a future regression in the
  clear-on-success path (or a row inserted directly, bypassing
  `complete_transcript/2`) would again mix a recovered transcript into the
  count. **The `status == "failed"` conjunction is the load-bearing clause
  here** — it is what makes "currently failed" the actual predicate instead
  of "has ever failed since this column existed."

  Concretely, this is not only hypothetical. The three code paths that take
  a row out of `failed` now clear the column: `complete_transcript/2` (stage
  2, backed by the CHECK constraint), `reopen_transcript/1` (the rejoin
  path, task 01a08a25) and `finalize_transcript/1` (the `room_finished`
  recovery path, task 01a0de8f). But rows reopened before task 01a08a25, or
  finalized before task 01a0de8f, can still be sitting in `recording` /
  `processing` with their old reason. No backfill cleared them, and the
  CHECK constraint is deliberately scoped to `complete`, so it does not
  forbid them. Any raw write can produce the same shape. `not is_nil(failure_reason)` alone misreports those rows as
  unrecovered failures, which is exactly why this function filters on
  status rather than relying on the column alone.

  ## Options

    * `:reason_matching` — a binary; matched with `ilike` as `%pattern%`
      against `failure_reason`. Default: no reason filter (all failed rows
      with a reason are returned).
  """
  @spec unrecovered_failures(keyword()) :: [Transcript.t()]
  def unrecovered_failures(opts \\ []) do
    query =
      from(t in Transcript,
        where: t.status == "failed" and not is_nil(t.failure_reason),
        order_by: [desc: t.completed_at]
      )

    query
    |> apply_reason_matching(Keyword.get(opts, :reason_matching))
    |> Repo.all()
  end

  defp apply_reason_matching(query, nil), do: query

  defp apply_reason_matching(query, pattern) when is_binary(pattern) do
    where(query, [t], ilike(t.failure_reason, ^"%#{pattern}%"))
  end

  @doc """
  Count of rows where the incident's naive filter (`failure_reason IS NOT
  NULL`) and the correct one (`unrecovered_failures/1`'s `status == "failed"`
  conjunction) disagree in the dangerous direction: `status = "complete"` AND
  `failure_reason` is still set.

  Post stage-3 this is permanently `0` — the CHECK constraint
  `meeting_transcripts_no_reason_when_complete` makes the state it counts
  unrepresentable. It stays as the monitor a human can run without
  reconstructing the incident's SQL by hand: a nonzero result means the
  constraint (or its migration) regressed, not that a new stale row is
  merely possible.
  """
  @spec stale_failure_reason_count() :: non_neg_integer()
  def stale_failure_reason_count do
    Repo.aggregate(
      from(t in Transcript, where: t.status == "complete" and not is_nil(t.failure_reason)),
      :count
    )
  end

  @doc """
  Returns completed transcripts whose `completed_at` falls within the window.

  Used by the Historian's activity digest. Only status="complete" transcripts
  are returned; in-progress or failed transcripts are skipped.

  **Returns `[]` by default.** Meeting transcripts are excluded from the
  digest unless the caller passes `meeting_transcripts: :included` — see
  `digest_eligible_transcripts_query/1`. Opts pass through to that seam
  unchanged, so this accessor inherits its default.

  ## Options

    * `:window_end` — upper bound (exclusive); default `DateTime.utc_now/0`
    * `:scope` — see `digest_eligible_transcripts_query/1`
    * `:meeting_transcripts` — see `digest_eligible_transcripts_query/1`
  """
  @spec list_transcripts_since(DateTime.t(), keyword()) :: [Transcript.t()]
  def list_transcripts_since(%DateTime{} = window_start, opts \\ []) do
    window_end = Keyword.get(opts, :window_end, DateTime.utc_now())

    opts
    |> digest_eligible_transcripts_query()
    |> where([t], t.completed_at >= ^window_start and t.completed_at < ^window_end)
    |> order_by([t], asc: t.completed_at)
    |> Repo.all()
  end

  @doc """
  The unbounded digest-eligibility predicate for the `transcripts` corpus —
  every filter that decides whether a `meeting_transcripts` row can ever
  reach a Historian digest, and nothing else. No time bound, no ordering.

  Mirror of `Platform.Chat.digest_eligible_messages_query/1`, and the same
  single seam on the transcript half: `list_transcripts_since/2` is this
  query plus `[window_start, window_end)` on `completed_at`, and the
  Historian's transcript byte-sizing (`sum_corpus_bytes("transcripts", …)`
  and `per_day_bytes_query("transcripts", …)`) is this query plus the same
  range and a `sum(octet_length(summary) + octet_length(segments::text))`.

  **The invariant:** any filter added here is inherited by the byte signal
  automatically. Adding one to only one side is a bug of the exact class
  task `019fa1cc` fixed on the `messages` corpus.

  Note `completed_at` — not `updated_at` — is the corpus clock on **both**
  sides. `completed_at <= updated_at` always (segments accumulate during a
  recording), so keying the byte signal on `updated_at` counted bytes into
  windows where the renderer would produce nothing: the same
  bytes-without-content shape that made the `messages` corpus fire spurious
  oversize windows.

  ## Meeting transcripts are excluded by default (task 01a0a12e)

  `:meeting_transcripts` — `:excluded` (the default) or `:included`. Any
  other value, including a missing opt, is treated as `:excluded`: the
  query matches zero rows. It fails closed.

  A call's summary is derived from the whole conversation, including
  positions a participant stated to the people in the room and nobody
  else. Indexing it into an org-wide digest is a disclosure, and the harm
  is uncorrelated with byte volume: the 2026-09-14 one-to-one was kept out
  only by `take_within_budget/2` and the 120000-byte window, a volume cap
  that a short call passes. The budget is not a control, so the exclusion
  lives here, where the renderer (`list_transcripts_since/2` →
  `ActivityDigest`) and the byte signal (`Historian.sum_corpus_bytes/3`,
  `per_day_bytes_query/4`) both inherit it.

  No production call site passes `:included`
  (`Platform.Meetings.TranscriptDigestExclusionTest` scans `lib/` for it).
  A future per-meeting conversation-kind signal is the intended gate for
  `:included`; until then the `transcripts` corpus stays registered and is
  empty by default.
  """
  @spec digest_eligible_transcripts_query(keyword()) :: Ecto.Query.t()
  def digest_eligible_transcripts_query(opts \\ []) do
    scope = Keyword.get(opts, :scope, :internal)

    from(t in Transcript,
      where: t.status == "complete" and not is_nil(t.completed_at)
    )
    |> apply_meeting_transcripts(Keyword.get(opts, :meeting_transcripts, :excluded))
    |> apply_digest_scope(scope)
  end

  # Fail closed: only the literal `:included` admits rows. See the
  # "excluded by default" section of `digest_eligible_transcripts_query/1`.
  defp apply_meeting_transcripts(query, :included), do: query
  defp apply_meeting_transcripts(query, _excluded), do: where(query, [t], false)

  # External-space digest partition (stack member 12, rbac-external-users).
  # Mirrors `Chat.list_messages_since/2`'s `:scope` opt on the transcript
  # corpus: `:internal` (default) excludes external-user spaces from the
  # internal digest; `{:external_spaces, ids}` restricts to an external
  # user's allowlisted spaces. See `Chat.external_space_ids/0`.
  defp apply_digest_scope(query, :internal) do
    exclude = Chat.external_space_ids()
    where(query, [t], t.space_id not in ^exclude)
  end

  defp apply_digest_scope(query, {:external_spaces, space_ids}) do
    where(query, [t], t.space_id in ^space_ids)
  end

  # ── People reads (task 01a1aa47 stage 3) ───────────────────────────────────
  #
  # Participant-first accessors the HR responsibility consumes. None of them
  # touch `digest_eligible_transcripts_query/1`: attendance and a subject's own
  # spoken words are not the Historian digest, and the summary is never read.

  @doc """
  Participant rows whose `joined_at` falls in `[window_start, window_end)`,
  joined to their room and (when the room's space backs a meeting) the
  meeting. Internal scope by default, through the same `:scope` partition as
  `list_transcripts_since/2`.

  Returns `%{display_name, user_id, agent_id, meeting_id, meeting_name,
  project_id, space_id, joined_at}` ordered by `joined_at`.
  """
  @spec list_participants_between(DateTime.t(), DateTime.t(), keyword()) :: [map()]
  def list_participants_between(%DateTime{} = window_start, %DateTime{} = window_end, opts \\ []) do
    scope = Keyword.get(opts, :scope, :internal)

    from(p in Participant,
      join: r in Room,
      on: r.id == p.room_id,
      left_join: m in Meeting,
      on: m.chat_space_id == r.space_id and m.kind == "meeting",
      where: p.joined_at >= ^window_start and p.joined_at < ^window_end,
      order_by: [asc: p.joined_at],
      select: %{
        display_name: p.display_name,
        user_id: p.user_id,
        agent_id: p.agent_id,
        meeting_id: m.id,
        meeting_name: m.name,
        project_id: m.project_id,
        space_id: r.space_id,
        joined_at: p.joined_at
      }
    )
    |> apply_room_digest_scope(scope)
    |> Repo.all()
  end

  defp apply_room_digest_scope(query, :internal) do
    exclude = Chat.external_space_ids()
    where(query, [p, r], r.space_id not in ^exclude)
  end

  defp apply_room_digest_scope(query, {:external_spaces, space_ids}) do
    where(query, [p, r], r.space_id in ^space_ids)
  end

  @doc """
  The participants of the room a transcript was recorded in, in the same
  shape as `list_participants_between/3`. The transcript's `room_id` is the
  LiveKit room name; a transcript whose room is gone resolves through the
  room on its `space_id`. `[]` when neither resolves.
  """
  @spec participants_for_transcript(String.t() | nil) :: [map()]
  def participants_for_transcript(transcript_id) when is_binary(transcript_id) do
    case get_transcript(transcript_id) do
      nil ->
        []

      transcript ->
        from(p in Participant,
          join: r in Room,
          on: r.id == p.room_id,
          left_join: m in Meeting,
          on: m.chat_space_id == r.space_id and m.kind == "meeting",
          where: ^transcript_room_filter(transcript),
          order_by: [asc: p.joined_at],
          select: %{
            display_name: p.display_name,
            user_id: p.user_id,
            agent_id: p.agent_id,
            meeting_id: m.id,
            meeting_name: m.name,
            project_id: m.project_id,
            space_id: r.space_id,
            joined_at: p.joined_at
          }
        )
        |> Repo.all()
    end
  end

  def participants_for_transcript(_), do: []

  @doc """
  Ids of transcripts whose `completed_at` falls in `[window_start,
  window_end)`, under the same `:scope` partition as `list_transcripts_since/2`.
  Ids only — no summary, no segments. Pair with `segments_spoken_by/2`.
  """
  @spec completed_transcript_ids_between(DateTime.t(), DateTime.t(), keyword()) :: [String.t()]
  def completed_transcript_ids_between(
        %DateTime{} = window_start,
        %DateTime{} = window_end,
        opts \\ []
      ) do
    scope = Keyword.get(opts, :scope, :internal)

    from(t in Transcript,
      where:
        t.status == "complete" and not is_nil(t.completed_at) and
          t.completed_at >= ^window_start and t.completed_at < ^window_end,
      order_by: [asc: t.completed_at],
      select: t.id
    )
    |> apply_digest_scope(scope)
    |> Repo.all()
  end

  @doc """
  ONLY the segments of `transcript_id` spoken by one of `identities`: a
  segment is kept when its `participant_identity` or `speaker_name`, after
  `Platform.People.Identity.normalize_key/1`, equals one of the normalised
  identities. Never the summary, never another speaker's segment.

  Returns `%{text, spoken_at, segment_id}` in transcript order.
  """
  @spec segments_spoken_by(String.t() | nil, [String.t()]) :: [map()]
  def segments_spoken_by(transcript_id, identities)
      when is_binary(transcript_id) and is_list(identities) do
    keys =
      identities
      |> Enum.map(&Platform.People.Identity.normalize_key/1)
      |> Enum.reject(&(&1 == ""))
      |> MapSet.new()

    case {MapSet.size(keys), get_transcript(transcript_id)} do
      {0, _} ->
        []

      {_, nil} ->
        []

      {_, %Transcript{segments: segments}} ->
        (segments || [])
        |> Enum.filter(&segment_spoken_by?(&1, keys))
        |> Enum.map(fn segment ->
          %{
            text: segment_field(segment, "text"),
            spoken_at: segment_field(segment, "spoken_at"),
            segment_id: segment_field(segment, "id")
          }
        end)
    end
  end

  def segments_spoken_by(_, _), do: []

  defp segment_spoken_by?(segment, keys) do
    [segment_field(segment, "participant_identity"), segment_field(segment, "speaker_name")]
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&Platform.People.Identity.normalize_key/1)
    |> Enum.any?(&MapSet.member?(keys, &1))
  end

  defp segment_field(segment, key) when is_map(segment) do
    Map.get(segment, key) || Map.get(segment, String.to_existing_atom(key))
  end

  # The room name is the primary link; a transcript whose room row is gone
  # falls back to the room on its space. Built as a dynamic so a nil
  # `space_id` is never pinned into a comparison.
  defp transcript_room_filter(%Transcript{room_id: room_name, space_id: nil}),
    do: dynamic([p, r], r.livekit_room_name == ^room_name)

  defp transcript_room_filter(%Transcript{room_id: room_name, space_id: space_id}),
    do: dynamic([p, r], r.livekit_room_name == ^room_name or r.space_id == ^space_id)

  @doc """
  Reattach to the room's existing transcript, or create one if the room has
  no reusable row.

  Returns `{:ok, transcript}` in both cases.

  Reattachment, not "find the active row": a late rejoin or a reconnect
  after the call ended makes LiveKit re-emit `room_started` /
  `transcription` for the SAME room name. The previous implementation
  asked `get_transcript_for_room/1`, which only answers with rows still in
  `"recording"`, so once the real row moved to `processing`/`failed` the
  rejoin opened a fresh row that SHADOWED it — and every later consumer
  saw only the empty shadow. Rejoining after the end is legitimate;
  shadowing the row that holds the content is not.

  Reuse is bounded to the meeting owning the capture start. A failed or
  processing row from a prior meeting must never absorb a new meeting's speech.
  Legacy rows without ownership match only when their start is within the
  current meeting, never by their eventual summary completion time.

  So: reuse an eligible row for the room that is not `complete`, preferring the
  one with the most segments (ties toward the oldest), and reopen it to
  `recording` when it had already left that state. Only a room with no
  reusable row gets an insert.

  Rejected alternative — a database uniqueness constraint on `room_id`.
  It cannot be created while duplicates already exist (the existing
  population is real: rooms holding more than one row are enumerable via
  `list_rooms_with_multiple_transcripts/0`), and a legitimately separate
  second session for one room may be a shape we want later. The absence
  of that index is a decision, not an oversight.
  """
  @spec ensure_transcript(map()) :: {:ok, Transcript.t()} | {:error, Ecto.Changeset.t()}
  def ensure_transcript(%{room_id: _room_id} = attrs) do
    Repo.transaction(fn ->
      lock_transcript_space(Map.get(attrs, :space_id))

      case do_ensure_transcript(attrs) do
        {:ok, transcript} -> transcript
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  defp do_ensure_transcript(%{room_id: room_id} = attrs) do
    started_at = Map.get(attrs, :started_at) || DateTime.utc_now()
    owner = transcript_meeting_at(Map.get(attrs, :space_id), started_at)

    capture_started? = Map.get(attrs, :capture_started, true)

    transcript =
      room_id
      |> list_transcripts_for_room()
      |> Enum.reject(&(capture_started? and &1.status == "complete"))
      |> Enum.filter(&transcript_owned_by?(&1, owner))
      |> Enum.min_by(
        fn t -> {-length(t.segments), DateTime.to_unix(t.inserted_at, :microsecond)} end,
        fn -> nil end
      )

    case transcript do
      nil -> create_transcript(attrs)
      %Transcript{} = transcript when not capture_started? -> {:ok, transcript}
      %Transcript{status: "recording"} = transcript -> {:ok, transcript}
      %Transcript{} = transcript -> reopen_transcript(transcript)
    end
  end

  defp transcript_meeting_at(nil, _started_at), do: nil

  defp transcript_meeting_at(space_id, started_at) do
    with true <- Platform.UUID.valid?(space_id),
         {:ok, capture_start} <- Ecto.Type.cast(:utc_datetime_usec, started_at) do
      from(m in Meeting,
        where:
          m.chat_space_id == ^space_id and m.status in ["live", "ended"] and
            m.started_at <= ^capture_start and
            (is_nil(m.ended_at) or m.ended_at >= ^capture_start),
        order_by: [desc: m.started_at],
        limit: 1
      )
      |> Meeting.only_meetings()
      |> Repo.one()
    else
      _ -> nil
    end
  end

  defp transcript_owned_by?(%Transcript{meeting_id: id}, %Meeting{id: id})
       when not is_nil(id),
       do: true

  defp transcript_owned_by?(%Transcript{meeting_id: nil} = transcript, %Meeting{} = meeting) do
    started_at = transcript.started_at || transcript.inserted_at

    DateTime.compare(started_at, meeting.started_at) != :lt and
      (is_nil(meeting.ended_at) or DateTime.compare(started_at, meeting.ended_at) != :gt)
  end

  defp transcript_owned_by?(%Transcript{meeting_id: nil}, nil), do: true
  defp transcript_owned_by?(_, _), do: false

  @doc """
  The row a rejoin should attach to: the room's non-`complete` row holding
  the most segments, ties toward the oldest `inserted_at`. `nil` when the
  room has no reusable row.

  Filters in Elixir over `list_transcripts_for_room/1` rather than issuing
  its own ordered `Repo.one` — a room holds a handful of rows at most, and
  the reuse decision is then expressed once, in one place.
  """
  @spec get_reattachable_transcript_for_room(String.t()) :: Transcript.t() | nil
  def get_reattachable_transcript_for_room(room_id) when is_binary(room_id) do
    room_id
    |> list_transcripts_for_room()
    |> Enum.reject(&(&1.status == "complete"))
    |> Enum.min_by(
      fn t -> {-length(t.segments), DateTime.to_unix(t.inserted_at, :microsecond)} end,
      fn -> nil end
    )
  end

  @doc """
  Reopen a transcript for recording after a rejoin. Clears `completed_at`
  so the reopened row is not read as terminal, AND clears `failure_reason`
  (task 01a08a25).

  `failure_reason` says why the row is CURRENTLY failed (see the field
  comment in `Platform.Meetings.Transcript`). A reopened row is not failed,
  so a reason left on it is false. It is also misleading on a later
  failure: `fail_transcript/1` and `/2` pass `reason = nil`, which does not
  overwrite the column, so a kept reason would be read as the explanation of
  a DIFFERENT run. Failure history is not lost by the clear. Every failure
  is recorded durably in `audit_events`
  (`event_type = "platform.meetings.transcription_failed"`).
  """
  @spec reopen_transcript(Transcript.t()) :: {:ok, Transcript.t()} | {:error, Ecto.Changeset.t()}
  def reopen_transcript(%Transcript{id: id}) do
    Repo.transaction(fn ->
      lock_transcript_space(get_transcript(id))
      transcript = Repo.one!(from(t in Transcript, where: t.id == ^id, lock: "FOR UPDATE"))

      if transcript.status == "recording" do
        transcript
      else
        updated =
          transcript
          |> Ecto.Changeset.change(
            status: "recording",
            completed_at: nil,
            summary_input_hash: nil,
            summary_epoch: transcript.summary_epoch + 1,
            router_dispatched_at: nil,
            failure_reason: nil
          )
          |> Repo.update!()

        Platform.Meetings.Completion.input_changed(updated, capture_started: true)
        updated
      end
    end)
  end

  @doc """
  Stamp `router_dispatched_at` on a transcript row with the current UTC
  time. Returns the result of `Repo.update_all/3` — `{updated_count,
  nil}` on success, `{0, nil}` when no row matches the given id.

  Task 019f2566 stage 1 — foundation for the responsibility-router
  heartbeat + fallback path. `Summarizer.run_summary/1` (wired in
  stage 2) calls this at the exact point it fires the router so the
  SummarizerSweeper GenServer can identify dispatches that stalled
  without their agent ever picking the job up.

  Uses `update_all` (not `Repo.update`) so the caller doesn't need to
  hold a fresh struct — the Summarizer only knows the transcript id
  at the fire-and-forget dispatch site.
  """
  @spec stamp_router_dispatched(String.t()) :: {non_neg_integer(), nil}
  def stamp_router_dispatched(transcript_id) when is_binary(transcript_id) do
    from(t in Transcript, where: t.id == ^transcript_id)
    |> Repo.update_all(set: [router_dispatched_at: DateTime.utc_now()])
  end

  @doc """
  Atomically **claim** the `meeting:finished` router dispatch for a
  transcript. Task 019fa56b-c81f stage 2.

  One conditional statement — `UPDATE meeting_transcripts SET
  router_dispatched_at = now() WHERE id = $1 AND router_dispatched_at IS
  NULL` — so exactly one caller can ever observe the NULL → timestamp
  transition for a given row.

  ## Why this exists

  A meeting end produces TWO independent dispatch decisions for
  `meetings.summarize`: `PlatformWeb.LivekitWebhookController`
  `maybe_trigger_summary/1` calls `Summarizer.summarize_async/1` (whose
  `run_summary/1` fires the responsibility directly) *and* broadcasts
  `meeting:finished`, which — since task 019fa56b-c81f stage 1 repaired
  the Router's event_topic adapter — also fires it. Left alone that is
  two external dispatches, two LLM round-trips, and two
  `complete_transcript/2` writes racing on one row.

  ## Why a conditional UPDATE and not read-then-write

  The two dispatch paths run in different processes (the webhook's
  `Task.Supervisor` child vs the Router GenServer), so a
  `get_transcript/1` + `if is_nil(...)` + `stamp_router_dispatched/1`
  sequence would interleave and both callers would see NULL. A single
  guarded statement is already atomic under the row lock Postgres takes
  for the UPDATE — no advisory lock, no GenServer serialization point,
  and no change to the semantics
  `Platform.Meetings.SummarizerSweeper` reads off the same column.

  ## Return contract

    * `{:ok, :claimed}` — this caller won; it owns the dispatch.
    * `{:error, :already_dispatched}` — the row exists and somebody
      else already claimed it. The caller must NOT dispatch, and must
      not substitute a fallback either: the winner is handling it.
    * `{:error, :no_such_transcript}` — no row with that id, or the id
      is not even a UUID.

  The third value is deliberately distinct from the second even though
  `update_all` answers `0` for both. Collapsing them would make a
  deleted or typo'd transcript id look like a healthy dedupe and
  silently suppress a dispatch nobody is actually handling — the same
  "two situations, one value" defect class `Platform.Responsibilities.Providers`
  was written to kill.

  Note this is the FIRST production writer of `router_dispatched_at`:
  `stamp_router_dispatched/1` has no `lib/` call site, so the column has
  been NULL for every row and `SummarizerSweeper`'s stall-recovery
  branch has never been reachable. Taking the claim finally arms it.

  Unlike `stamp_router_dispatched/1`, this never re-stamps — the losing
  racer must not reset the sweeper's stall clock.
  """
  @spec claim_router_dispatch(term()) ::
          {:ok, :claimed} | {:error, :already_dispatched | :no_such_transcript}
  def claim_router_dispatch(transcript_id) when is_binary(transcript_id) do
    # `meeting_transcripts.id` is a UUIDv7 custom type: querying it with
    # a free-form string raises Ecto.Query.CastError. This function sits
    # on a dispatch path that must never raise, so a malformed id is
    # answered, not thrown. `Platform.UUID.valid?/1` and NOT a bare
    # `Ecto.UUID.cast/1` — the transcript_id arrives inside a PubSub
    # trigger payload an operator or a future publisher can shape, and
    # any 16-character binary clears a cast-only guard and still raises
    # inside Repo (see Platform.UUID's moduledoc).
    if Platform.UUID.valid?(transcript_id) do
      do_claim_router_dispatch(transcript_id)
    else
      {:error, :no_such_transcript}
    end
  end

  def claim_router_dispatch(_), do: {:error, :no_such_transcript}

  defp do_claim_router_dispatch(transcript_id) do
    {count, _} =
      from(t in Transcript,
        where: t.id == ^transcript_id and is_nil(t.router_dispatched_at)
      )
      |> Repo.update_all(set: [router_dispatched_at: DateTime.utc_now()])

    case count do
      1 ->
        {:ok, :claimed}

      0 ->
        # Disambiguate the two zero-row causes. Not racy in a way that
        # matters: an id that has no row now never will (ids are minted
        # at insert), so this read can only turn "no row" into "no row".
        if Repo.exists?(from(t in Transcript, where: t.id == ^transcript_id)) do
          {:error, :already_dispatched}
        else
          {:error, :no_such_transcript}
        end
    end
  end

  @doc """
  Return every `%Transcript{}` whose status is `"processing"` and whose
  `router_dispatched_at` is older than `stall_window_ms` milliseconds
  ago. Used by `Platform.Meetings.SummarizerSweeper` to identify router
  dispatches whose downstream agent never produced a summary.

  Task 019f2566 stage 2. Leans on the partial index shipped in stage 1
  (`meeting_transcripts_processing_router_dispatched_at_idx`) so the
  sweep is cheap even under a large historical transcripts table.

  A dispatch with `router_dispatched_at IS NULL` is intentionally NOT
  returned — the plan's stage-1 note says the belt-and-braces "router
  never fired" path is a stage 2+ decision; for now we only cover the
  "router fired but stalled" branch, matching the plan's stage 2 scope.
  """
  @spec list_stalled_router_dispatches(non_neg_integer()) :: [Transcript.t()]
  def list_stalled_router_dispatches(stall_window_ms) when is_integer(stall_window_ms) do
    cutoff = DateTime.add(DateTime.utc_now(), -stall_window_ms, :millisecond)

    from(t in Transcript,
      where:
        t.status == "processing" and
          not is_nil(t.router_dispatched_at) and
          t.router_dispatched_at < ^cutoff,
      order_by: [asc: t.router_dispatched_at]
    )
    |> Repo.all()
  end

  # ── Segment Accumulation ───────────────────────────────────────────────────

  @doc """
  The meeting a chat space is currently holding, as an id, or nil.

  A space accumulates meetings over its lifetime, so "the" meeting is
  ambiguous in general. It is not ambiguous for the caller that needs
  it — a transcript chunk arriving now belongs to whatever meeting is
  live now — so a `live` row wins, and we fall back to the most
  recently started (then most recently created) row for a space whose
  meeting has already been marked ended but whose transcript is still
  draining.

  Non-fatal by construction: a space with no meeting answers nil, and
  the caller decides what that means.
  """
  @spec meeting_id_for_space(binary() | nil, DateTime.t() | nil) :: binary() | nil
  def meeting_id_for_space(space_id, not_ended_before \\ nil)

  def meeting_id_for_space(nil, _not_ended_before), do: nil

  def meeting_id_for_space(space_id, not_ended_before) when is_binary(space_id) do
    # A DM call (ADR 0067) is not "the meeting" a transcript belongs to: a DM
    # transcript keeps `meeting_id` nil, so no candidate cards, intents or
    # summaries change.
    from(m in Meeting,
      where: m.chat_space_id == ^space_id,
      order_by: [
        asc: fragment("case when ? = 'live' then 0 else 1 end", m.status),
        desc_nulls_last: m.started_at,
        desc: m.inserted_at
      ],
      limit: 1,
      select: m.id
    )
    |> Meeting.only_meetings()
    |> exclude_meetings_ended_before(not_ended_before)
    |> Repo.one()
  end

  # The bound on the "still draining" fallback (task 01a04e9e).
  #
  # The fallback above is deliberate and stays: a chunk can legitimately
  # arrive after its meeting was marked ended, because the transcript is
  # still draining. What it lacked was any limit, so a space whose only
  # meeting ended HOURS ago handed its id to a brand-new call.
  #
  # Measured on prod 2026-08-29, space `01a04e11-…`: a transcript that
  # started at 22:34:49Z inherited a meeting that ended at 15:12:13Z, and
  # four `brief_worthy` intents were dispatched carrying "the meeting is
  # waiting on you" about a call that had been over since the afternoon.
  # Every one was rejected, and each occupied a serial slot a real
  # utterance had to queue behind.
  #
  # So the discriminator is not "is the meeting ended" but "did it end
  # before this transcript began". A meeting that ended DURING the
  # transcript is the drain case and still matches; one that ended before
  # the transcript existed cannot possibly be what is being said now.
  #
  # `is_nil(m.ended_at)` is kept in the match on purpose: a live meeting
  # has no `ended_at` and must not be filtered out by a comparison
  # against NULL, which in SQL is neither true nor false.
  #
  # Passing nil for `not_ended_before` restores the old unbounded
  # behaviour verbatim, so every existing caller that has no transcript
  # start to offer is unchanged rather than silently tightened.
  defp exclude_meetings_ended_before(query, nil), do: query

  defp exclude_meetings_ended_before(query, %DateTime{} = started_at) do
    from(m in query, where: is_nil(m.ended_at) or m.ended_at >= ^started_at)
  end

  defp exclude_meetings_ended_before(query, _other), do: query

  @doc """
  Append a segment map to the transcript's JSONB segments array.

  Each segment should contain at minimum:
  - `participant_identity` — the speaker's identity string
  - `text` — the transcribed text
  - `start_time` — segment start timestamp in milliseconds
  - `end_time` — segment end timestamp in milliseconds

  Optional:
  - `language` — ISO language code
  - `speaker_name` — display name of the speaker
  """
  @spec append_segment(String.t(), map()) :: {:ok, Transcript.t()} | {:error, term()}
  def append_segment(transcript_id, segment) when is_map(segment) do
    if Platform.UUID.valid?(transcript_id),
      do: do_append_segment(transcript_id, segment),
      else: {:error, :not_found}
  end

  defp do_append_segment(transcript_id, segment) do
    segment =
      segment
      |> Map.put_new("id", Platform.Types.UUIDv7.generate())
      |> Map.put_new("spoken_at", DateTime.to_iso8601(DateTime.utc_now()))

    # Serialize appends with summary completion: neither an append nor a stale
    # producer may overwrite the other's snapshot between read and write.
    result =
      Repo.transaction(fn ->
        lock_transcript_space(get_transcript(transcript_id))

        case Repo.one(from(t in Transcript, where: t.id == ^transcript_id, lock: "FOR UPDATE")) do
          nil ->
            Repo.rollback(:not_found)

          transcript ->
            segment = maybe_enrich_speaker_name(segment, transcript)
            segments = transcript.segments || []
            index = Enum.find_index(segments, &(&1["id"] == segment["id"]))
            previous = if index, do: Enum.at(segments, index)

            if previous &&
                 Map.drop(previous, ["spoken_at"]) == Map.drop(segment, ["spoken_at"]) do
              {transcript, segment, :duplicate}
            else
              # LiveKit may revise an interim segment under the same source ID.
              # Preserve its position/time and accept changed speech, rather than
              # mistaking a final transcription update for delivery replay.
              segment =
                if previous,
                  do: Map.put(segment, "spoken_at", previous["spoken_at"]),
                  else: segment

              segments =
                if index,
                  do: List.replace_at(segments, index, segment),
                  else: segments ++ [segment]

              owner =
                if is_nil(transcript.meeting_id) and (transcript.segments || []) == [],
                  do: transcript_meeting_at(transcript.space_id, segment["spoken_at"])

              refresh? = transcript.status in ["complete", "processing", "failed"]
              changes = %{segments: segments}
              changes = if owner, do: Map.put(changes, :meeting_id, owner.id), else: changes

              changes =
                if refresh?,
                  do:
                    Map.merge(changes, %{
                      status: "processing",
                      summary_input_hash: nil,
                      completed_at: nil,
                      router_dispatched_at: nil,
                      failure_reason: nil
                    }),
                  else: changes

              updated = transcript |> Ecto.Changeset.change(changes) |> Repo.update!()
              Platform.Meetings.Completion.input_changed(updated)
              {updated, segment, refresh?}
            end
        end
      end)

    case result do
      {:ok, {updated, _segment, :duplicate}} ->
        {:ok, updated}

      {:ok, {updated, segment, refresh?}} ->
        chunk = %{
          room_id: updated.room_id,
          transcript_id: updated.id,
          space_id: updated.space_id,
          segment: segment,
          meeting_id: meeting_id_for_space(updated.space_id, updated.started_at)
        }

        if Transcript.entry_kind(segment) == "gap" do
          # A gap marker (task 01a223a2 stage 3) is nobody's speech: it goes
          # to the room's own feed (the transcript pane) only, never to the
          # global classifier topic or to the agents' segment delivery.
          Platform.Meetings.PubSub.broadcast_transcript_gap(updated.room_id, chunk)
        else
          Platform.Meetings.PubSub.broadcast_transcript_chunk(updated.room_id, chunk)
          _ = deliver_transcript_segment(updated, segment)
        end

        Platform.Meetings.Completion.transcript_changed(updated)
        if refresh?, do: Platform.Meetings.Summarizer.summarize_async(updated)
        {:ok, updated}

      error ->
        error
    end
  end

  # Task 01a1117f stage 1: resolve an agent speaker's display name at the one
  # persist point, so the transcript pane, captions and the summary
  # (`SummaryPrompt.format/1` reads `speaker_name || participant_identity`)
  # all say "Burrow" rather than `agent-AJ_…` or `agent:<uuid>`.
  #
  # Only when the transcriber gave no real name: `speaker_name` blank, or
  # equal to the identity string (the transcriber falls back to the LiveKit
  # participant name, and a worker that joins with no name has its identity
  # there). A real name is never overwritten.
  #
  # Two resolutions, in order: an `agent:<uuid>` identity names the agent
  # directly; otherwise the room's participant row stamped with this exact
  # identity and carrying an agent FK (an `agent-AJ_…` worker folded onto
  # its invite row by `voice_worker_row/4`, or an `agent:<slug>` joiner).
  # A gap marker carries no speaker by design (`Platform.Meetings.TranscriptGap`).
  defp maybe_enrich_speaker_name(segment, transcript) do
    if Transcript.entry_kind(segment) == "gap",
      do: segment,
      else: enrich_speaker_name(segment, transcript)
  end

  defp enrich_speaker_name(segment, %Transcript{} = transcript) do
    identity = segment["participant_identity"]
    speaker_name = segment["speaker_name"]

    if is_binary(identity) and identity != "" and speaker_name_missing?(speaker_name, identity) do
      case agent_name_for_identity(identity, transcript.room_id) do
        name when is_binary(name) and name != "" -> Map.put(segment, "speaker_name", name)
        _ -> segment
      end
    else
      segment
    end
  end

  defp speaker_name_missing?(nil, _identity), do: true

  defp speaker_name_missing?(name, identity) when is_binary(name),
    do: String.trim(name) == "" or name == identity

  defp speaker_name_missing?(_name, _identity), do: false

  defp agent_name_for_identity(identity, room_name) do
    case parse_identity(identity) do
      {:agent, agent_id} ->
        case resolve_agent(agent_id) do
          %Agent{} = agent -> agent.name || agent.slug
          nil -> nil
        end

      # A companion is a person's video connection, never an agent.
      {:companion, _user_id} ->
        nil

      _other ->
        agent_name_from_participant_row(identity, room_name)
    end
  end

  defp agent_name_from_participant_row(identity, room_name) when is_binary(room_name) do
    with %Room{id: room_id} <- get_room_by_name(room_name),
         %Participant{agent: %Agent{} = agent} <-
           Repo.one(
             from(p in Participant,
               where:
                 p.room_id == ^room_id and not is_nil(p.agent_id) and
                   fragment("(?->>'identity') = ?", p.metadata, ^identity),
               order_by: [desc: p.joined_at],
               limit: 1,
               preload: [:agent]
             )
           ) do
      agent.name || agent.slug
    else
      _ -> nil
    end
  end

  defp agent_name_from_participant_row(_identity, _room_name), do: nil

  # ── Transcript Status Transitions ─────────────────────────────────────────

  @doc """
  Transition a transcript to 'processing' status and return it, clearing
  `failure_reason` (task 01a0de8f).

  Called when a meeting ends to prepare the transcript for summary generation.

  The clear is unconditional, from any source status, mirroring
  `reopen_transcript/1`. `room_finished` re-runs a `failed` row through here
  on purpose, as recovery: the webhook controller does not absorb `failed`.
  A row in `processing` is not currently failed, so a reason left on it is
  false (see the field comment in `Platform.Meetings.Transcript`). It is also
  misleading on a later failure: `fail_transcript/1` and `/2` pass
  `reason = nil`, which does not overwrite the column, so a kept reason would
  be read as the explanation of a DIFFERENT run. Failure history is not lost
  by the clear. Every failure is recorded durably in `audit_events`
  (`event_type = "platform.meetings.transcription_failed"`).
  """
  @spec finalize_transcript(String.t()) :: {:ok, Transcript.t()} | {:error, term()}
  def finalize_transcript(transcript_id) do
    case get_transcript(transcript_id) do
      nil ->
        {:error, :not_found}

      transcript ->
        transcript
        |> Transcript.changeset(%{status: "processing"})
        # `put_change/3` rather than a `failure_reason: nil` key in the attrs
        # map above, mirroring `reopen_transcript/1` and
        # `complete_transcript/2`: the clearing is the point, and a nil value
        # threaded through `cast/3` is exactly the sort of thing that silently
        # no-ops. Stated here, it also survives a later refactor of the attrs.
        |> Ecto.Changeset.put_change(:failure_reason, nil)
        |> Repo.update()
    end
  end

  @doc """
  Mark a transcript as complete with the generated summary text.

  On success, refreshes the persisted completion run. The scribe is dispatched
  only after the meeting ends, capture has finished, and the full transcript
  is ready. Delivery failures remain on that run for retry.

  ## The success path CLEARS `failure_reason`

  `failure_reason` is a one-slot latch describing why the row is CURRENTLY
  failed, not a history: every `fail_transcript/3` call overwrites it, so a
  transcript that failed three times only ever retained the third reason.
  Leaving it populated on a row that has since succeeded makes
  `where: not is_nil(t.failure_reason)` report healthy transcripts as broken.
  The column's own migration already defines it as "why a FAILED row failed";
  not clearing it was the code failing to uphold a contract the schema states.
  Failure HISTORY is durable elsewhere — `audit_events` with
  `event_type = "platform.meetings.transcription_failed"` (task 01a089b3
  stage 1) records every failure, multi-valued, so nothing is lost here.
  """
  @spec complete_transcript(String.t(), String.t()) ::
          {:ok, Transcript.t()} | {:error, term()}
  def complete_transcript(transcript_id, summary),
    do: complete_transcript(transcript_id, summary, nil)

  @doc "Complete only the input fingerprint captured by the summary producer before dispatch."
  def complete_transcript(transcript_id, summary, input_hash) when is_binary(summary) do
    if Platform.UUID.valid?(transcript_id),
      do: do_complete_transcript(transcript_id, summary, input_hash),
      else: {:error, :not_found}
  end

  defp do_complete_transcript(transcript_id, summary, input_hash) do
    result =
      Repo.transaction(fn ->
        lock_transcript_space(get_transcript(transcript_id))

        case Repo.one(from(t in Transcript, where: t.id == ^transcript_id, lock: "FOR UPDATE")) do
          nil ->
            Repo.rollback(:not_found)

          transcript ->
            cond do
              is_binary(input_hash) and input_hash != Transcript.summary_fingerprint(transcript) ->
                Repo.rollback(:stale_summary)

              is_nil(input_hash) and not is_nil(transcript.summary_input_hash) ->
                Repo.rollback(:summary_provenance_required)

              true ->
                transcript
                |> Ecto.Changeset.change(
                  status: "complete",
                  summary: summary,
                  summary_input_hash: input_hash,
                  completed_at: DateTime.utc_now(),
                  failure_reason: nil
                )
                |> Repo.update!()
            end
        end
      end)

    case result do
      {:ok, updated} ->
        Platform.Meetings.Completion.transcript_changed(updated)
        refresh_meeting_briefing(updated)
        {:ok, updated}

      error ->
        error
    end
  end

  @doc "Fence summary failure callbacks against newer input or an already completed summary."
  def fail_summary_input(id, input_hash, reason) do
    if Platform.UUID.valid?(id),
      do: do_fail_summary_input(id, input_hash, reason),
      else: {:error, :not_found}
  end

  defp do_fail_summary_input(id, input_hash, reason) do
    Repo.transaction(fn ->
      lock_transcript_space(get_transcript(id))
      transcript = Repo.one(from(t in Transcript, where: t.id == ^id, lock: "FOR UPDATE"))

      cond do
        is_nil(transcript) ->
          Repo.rollback(:not_found)

        not is_binary(input_hash) or input_hash != Transcript.summary_fingerprint(transcript) or
            Transcript.summary_current?(transcript) ->
          Repo.rollback(:stale_summary)

        true ->
          case fail_transcript(id, nil, reason) do
            {:ok, failed} -> failed
            {:error, error} -> Repo.rollback(error)
          end
      end
    end)
  end

  @doc false
  def lock_transcript_space(%Meeting{chat_space_id: space_id}),
    do: lock_transcript_space(space_id)

  def lock_transcript_space(%{space_id: space_id}), do: lock_transcript_space(space_id)

  def lock_transcript_space(space_id) when is_binary(space_id) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtext($1))", ["meeting-summary:" <> space_id])
    :ok
  end

  def lock_transcript_space(_), do: :ok

  # A completed transcript carries the summary the meeting's briefing shows
  # (task 01a1694a stage 2). Rescued: the transcript is complete either way.
  defp refresh_meeting_briefing(%Transcript{} = transcript) do
    Platform.Meetings.MeetingBriefings.refresh_for_transcript(transcript)
  rescue
    error ->
      Logger.warning(
        "[Meetings] meeting briefing refresh for transcript #{transcript.id} failed: " <>
          Exception.message(error)
      )

      :error
  end

  @doc """
  Hook invoked by the scribe runtime handler after it creates a completion
  canvas for a meeting transcript. Resolves the `triage_officer` role and
  dispatches a `meeting_triage_dispatch` attention signal so the triage agent
  can pick up the canvas and convert action items into tasks.

  Dispatch errors are returned to the persisted completion run for retry;
  a successful delivery does not mark triage filing complete.
  """
  @spec on_scribe_canvas_created(Transcript.t(), Platform.Chat.Canvas.t()) ::
          :ok | {:error, term()}
  def on_scribe_canvas_created(%Transcript{} = transcript, %Platform.Chat.Canvas{} = canvas) do
    case safe_agent_id_for_role("triage_officer") do
      nil ->
        {:error, :role_unassigned}

      agent_id when is_binary(agent_id) ->
        {base, meeting} =
          Platform.Meetings.Completion.dispatch_payload_with_meeting(transcript.id)

        payload =
          Map.merge(base, %{
            reason: "meeting_triage_dispatch",
            space_id: transcript.space_id,
            room_id: transcript.room_id,
            transcript_id: transcript.id,
            canvas_id: canvas.id
          })

        # The body every channel plugin reads (`signal.prompt`), rendered
        # after the merge so it names this canvas (task 01a18ab4 stage 2).
        {:ok, prompt} = Platform.Meetings.CompletionPrompt.render(:triage, payload, meeting)

        # "Delivery N of 5 …" (task 01a28658 stage 1): the attempt comes from
        # `dispatch_payload_with_meeting/1`; no run means no line.
        prompt = Platform.Meetings.CompletionPrompt.prepend_delivery(prompt, :triage, payload)

        Platform.Federation.dispatch_triage_attention(
          agent_id,
          Map.put(payload, :prompt, prompt)
        )
    end
  end

  # Same rescue shape as `Meetings.IntentDispatcher.safe_agent_id_for_role/1`
  # (line 698) — swallows sandbox-teardown race errors so the hook stays
  # best-effort. Nil return short-circuits the dispatch above.
  defp safe_agent_id_for_role(role_key) do
    Platform.Roles.agent_id_for_role(role_key)
  rescue
    DBConnection.OwnershipError -> nil
    Ecto.NoResultsError -> nil
  end

  @doc """
  Update the transcript summary text.
  """
  @spec update_transcript_summary(String.t(), String.t()) ::
          {:ok, Transcript.t()} | {:error, term()}
  def update_transcript_summary(transcript_id, summary) when is_binary(summary) do
    case get_transcript(transcript_id) do
      nil ->
        {:error, :not_found}

      transcript ->
        transcript
        |> Transcript.changeset(%{summary: summary})
        |> Repo.update()
    end
  end

  @doc """
  Mark a transcript as failed, optionally recording a human-readable
  reason in the summary column.

  Uses the existing terminal `"failed"` status — `Transcript` already
  declares it and every consumer that switches on status already has a
  non-success branch, so no new state and no migration are needed. What
  was missing is not a state but a REASON: the arity-1 clause writes
  status + `completed_at` and no summary at all, leaving a failed row as
  mute as a cheerful one.

  Emits `[:platform, :meetings, :transcription_failed]` telemetry so a
  delivery outage shows up on a dashboard instead of in a log nobody
  greps. The arity-1 clause is preserved verbatim in behaviour for the
  existing error paths that call it.
  """
  @spec fail_transcript(String.t()) :: {:ok, Transcript.t()} | {:error, term()}
  def fail_transcript(transcript_id), do: fail_transcript(transcript_id, nil, nil)

  @spec fail_transcript(String.t(), String.t() | nil) ::
          {:ok, Transcript.t()} | {:error, term()}
  def fail_transcript(transcript_id, summary), do: fail_transcript(transcript_id, summary, nil)

  @doc """
  Mark a transcript failed, recording BOTH a human-readable summary and
  a machine-shaped `failure_reason`. Task 019ff6f3 stage 3.

  ## Why a third argument and not a second

  The arity-2 clause above already means "summary" and has call sites
  (`Summarizer.handle_undelivered_transcript/1` passes user-facing prose
  through it). Overloading that same position with a reason term would
  have silently reclassified those strings, so the reason gets its own
  position and the two older arities delegate here unchanged.

  ## The invariant this exists to protect

  A transcript that HOLDS SEGMENTS must never end at `status: "failed"`
  with a NULL summary AND a NULL failure_reason. Before this column, the
  `{:llm_failed, _}` / `{:complete_failed, _}` / rescue branches all
  landed exactly there: a row with real content, a terminal failure
  status, and not one byte anywhere a human could find saying why. The
  reason is stored, not logged, because a log line is not a surface.

  `reason` is any term; it is `inspect/1`ed to fit the column. Truncated
  at 500 bytes — a reason is a lead, not a payload, and an unbounded
  `inspect` of an exception struct can carry the whole transcript.
  """
  @spec fail_transcript(String.t(), String.t() | nil, term()) ::
          {:ok, Transcript.t()} | {:error, term()}
  def fail_transcript(transcript_id, summary, reason) do
    case get_transcript(transcript_id) do
      nil ->
        {:error, :not_found}

      transcript ->
        attrs = %{status: "failed", completed_at: DateTime.utc_now()}
        attrs = if is_binary(summary), do: Map.put(attrs, :summary, summary), else: attrs

        attrs =
          if is_nil(reason),
            do: attrs,
            else: Map.put(attrs, :failure_reason, format_failure_reason(reason))

        # Release the router claim in the SAME statement that marks the row
        # failed (task 01a0826f). `claim_router_dispatch/1` is a once-only
        # claim under `router_dispatched_at IS NULL`, and nothing else ever
        # cleared it — so a transcript whose dispatch failed stayed claimed
        # forever and every retry answered `{:error, :already_dispatched}`.
        # The stall sweep cannot rescue it either: it is hard-filtered to
        # `status = "processing"` (and its partial index matches), so a
        # `failed` row is unreachable to it. A sweep is a timeout anyway,
        # and the failure is already KNOWN at this instant.
        #
        # One `Repo.update/1`, not two: there must be no window in which the
        # row is terminally failed and still holding the claim.
        #
        # `put_change/3` rather than an `attrs` key, because `cast/3` on a
        # nil value is exactly the sort of thing that silently no-ops.
        changeset =
          transcript
          |> Transcript.changeset(attrs)
          |> Ecto.Changeset.put_change(:router_dispatched_at, nil)

        case Repo.update(changeset) do
          {:ok, failed} ->
            Logger.error(
              "[Meetings] Transcript #{failed.id} marked failed " <>
                "reason=#{Platform.LogShape.of(reason)}"
            )

            :telemetry.execute(
              [:platform, :meetings, :transcription_failed],
              %{presence_seconds: transcriber_presence_seconds(failed)},
              # Task 01a089b3-7f84 stage 1 — enriched so the audit row this
              # now produces is self-describing. `Audit.TelemetryHandler`'s
              # `build_attrs/3` reads resource_type/resource_id/action off
              # the metadata and DEFAULTS `action` to "execute", so an
              # unenriched map lands a useless `action: "execute"` row.
              # `failure_reason` rides into the JSONB metadata column and is
              # the durable record once later stages clear the column.
              %{
                transcript_id: failed.id,
                room_id: failed.room_id,
                resource_type: "meeting_transcript",
                resource_id: failed.id,
                action: "failed",
                failure_reason: failed.failure_reason
              }
            )

            {:ok, failed}

          {:error, reason} ->
            {:error, reason}
        end
    end
  end

  # A reason is a lead for a human, not a payload. `inspect/1` so any term
  # (tuple, exception struct, atom) lands as something readable, then a hard
  # byte cap so an exception carrying a whole transcript can't blow the
  # column. Binary slice, not String.slice/3, so a multibyte cut can't
  # produce invalid UTF-8 the DB rejects — hence the `valid?` trim.
  @failure_reason_max_bytes 500
  defp format_failure_reason(reason) when is_binary(reason), do: truncate_reason(reason)
  defp format_failure_reason(reason), do: reason |> inspect() |> truncate_reason()

  defp truncate_reason(text) when byte_size(text) <= @failure_reason_max_bytes, do: text

  defp truncate_reason(text) do
    text
    |> binary_part(0, @failure_reason_max_bytes)
    |> trim_to_valid_utf8()
  end

  defp trim_to_valid_utf8(text) do
    if String.valid?(text),
      do: text,
      else: trim_to_valid_utf8(binary_part(text, 0, byte_size(text) - 1))
  end

  # ── Summary Posting ────────────────────────────────────────────────────────

  @doc """
  Post a meeting summary as a system message to the space.

  The message includes the formatted summary and a download link
  for the full transcript.
  """
  @spec post_summary_to_space(String.t(), String.t(), String.t()) :: :ok | {:error, term()}
  def post_summary_to_space(space_id, transcript_id, summary)
      when is_binary(space_id) and is_binary(transcript_id) and is_binary(summary) do
    content = """
    📝 **Meeting Summary**

    #{summary}

    [📄 Full transcript](/api/transcripts/#{transcript_id}/download)
    """

    with {:ok, participant} <-
           Platform.Orchestration.ExecutionSpace.ensure_system_participant(space_id) do
      attrs = %{
        space_id: space_id,
        participant_id: participant.id,
        content_type: "system",
        content: String.trim(content),
        metadata: %{"source" => "meeting_summarizer", "transcript_id" => transcript_id}
      }

      case Platform.Chat.post_message(attrs) do
        {:ok, _message} -> :ok
        {:error, reason} -> {:error, {:post_failed, reason}}
      end
    end
  end

  @doc """
  Post a transcription-failure notice as a system message to the space.

  Mirrors `post_summary_to_space/3` — same system-participant
  resolution, same `content_type: "system"` message shape — so the
  notice renders through the existing message renderer with no markup
  change. Without it a failed transcription is invisible: the only
  human-reachable signal is a status column nobody reads.
  """
  @spec post_transcription_failure_to_space(String.t(), String.t()) :: :ok | {:error, term()}
  def post_transcription_failure_to_space(space_id, transcript_id)
      when is_binary(space_id) and is_binary(transcript_id) do
    content = """
    **Meeting transcript unavailable**

    This meeting was recorded, but no transcript content arrived. No summary could be produced.
    """

    with {:ok, participant} <-
           Platform.Orchestration.ExecutionSpace.ensure_system_participant(space_id) do
      attrs = %{
        space_id: space_id,
        participant_id: participant.id,
        content_type: "system",
        content: String.trim(content),
        metadata: %{
          "source" => "meeting_transcription_failure",
          "transcript_id" => transcript_id
        }
      }

      case Platform.Chat.post_message(attrs) do
        {:ok, _message} -> :ok
        {:error, reason} -> {:error, {:post_failed, reason}}
      end
    end
  end

  @doc """
  Post a meeting's extracted action items as a system message to the space
  (task 019fa56b-c81f stage 3).

  Modelled on `post_summary_to_space/3` — same space resolution
  (`ExecutionSpace.ensure_system_participant/1`), same message-insert path
  (`Platform.Chat.post_message/1`), same `{:error, reason}` shape.

  The items render as a markdown checklist under a short header.

  ## This is the POST-MEETING surface, not the live one

  It used to be described here as "the delivery surface for
  `meetings.action_items`". That stopped being true in task
  019fb90f-36e3, which retargeted that key to fire per utterance DURING
  the meeting. It now lands on a canvas the RECIPIENT maintains with its
  own `canvas_create` / `canvas_patch` tools — the platform-side
  reconciler that briefly sat behind that key is gone, and nothing in
  `Platform.Responsibilities.Handlers.MeetingActionItems` writes to a
  space any more. This
  function renders the WHOLE list every time it is called, so calling it
  per utterance would repost the entire list once per action item
  mentioned — each message superseding the last, none of them the
  current state.

  Nothing here changed and nothing about it is deprecated. A
  once-per-meeting caller wanting a flat, quotable checklist in the
  transcript of the space is exactly what it is for. There is still no
  `meeting_transcripts.action_items` column and this function does not
  add one.

  An empty list is a caller error rather than a no-op here — a meeting with
  no action items is a legitimate outcome, but the decision not to post is
  the caller's to make, so this function refuses rather than silently
  inserting an empty checklist.
  """
  @doc since: "task 019fa56b-c81f stage 3"
  @spec post_action_items_to_space(String.t(), String.t(), [String.t()]) ::
          :ok | {:error, term()}
  def post_action_items_to_space(space_id, transcript_id, [])
      when is_binary(space_id) and is_binary(transcript_id),
      do: {:error, :no_items}

  def post_action_items_to_space(space_id, transcript_id, items)
      when is_binary(space_id) and is_binary(transcript_id) and is_list(items) do
    checklist = Enum.map_join(items, "\n", fn item -> "- [ ] #{String.trim(item)}" end)

    content = """
    **Action Items**

    #{checklist}

    [Full transcript](/api/transcripts/#{transcript_id}/download)
    """

    with {:ok, participant} <-
           Platform.Orchestration.ExecutionSpace.ensure_system_participant(space_id) do
      attrs = %{
        space_id: space_id,
        participant_id: participant.id,
        content_type: "system",
        content: String.trim(content),
        metadata: %{"source" => "meeting_action_items", "transcript_id" => transcript_id}
      }

      case Platform.Chat.post_message(attrs) do
        {:ok, _message} -> :ok
        {:error, reason} -> {:error, {:post_failed, reason}}
      end
    end
  end

  @doc """
  Post a "summary fallback fired" notice as a system message to the space.

  Called by `Platform.Meetings.SummarizerSweeper` after the legacy summary
  path completes (successfully or otherwise) for a stalled router dispatch.
  Names the previously-assigned summarizer agent (best-effort `@slug`
  mention) so an operator can jump straight to Control Center → Roles and
  reassign the responsibility away from the dead runtime.

  The `mode` argument is either `:completed` (legacy finished the summary)
  or `:also_failed` (legacy path also errored — human attention required).
  Both shapes are backend-only system messages; no @broadcast, no email.

  `previously_assigned_agent` may be `nil` — the notice degrades to
  "The assigned summarizer" rather than crashing. Agent → user_id mention
  resolution is skipped because `Platform.Agents.Agent` does not carry a
  `user_id` foreign key (agents belong to a workspace, not a user). Any
  legacy-format `@<slug>` still gets highlighted by
  `Platform.Chat.ContentRenderer.decorate_legacy_mentions/1`.

  ## Options

    * `:previously_assigned_agent` — agent slug string or `nil`
    * `:stalled_for_ms` — non-negative integer milliseconds; formatted to
      human-readable ("47 seconds", "12 minutes", "1 hour", "2 hours")
    * `:mode` — `:completed` (default), `:also_failed`, or `:timed_out`
      (the agent never answered and no fallback summarizer is configured)

  Task 019f2566 stage 5.
  """
  @doc since: "task 019f2566 stage 5"
  @spec post_fallback_notice(String.t(), String.t(), map()) :: :ok | {:error, term()}
  def post_fallback_notice(space_id, transcript_id, opts)
      when is_binary(space_id) and is_binary(transcript_id) and is_map(opts) do
    previously_assigned_agent = Map.get(opts, :previously_assigned_agent)
    stalled_for_ms = Map.get(opts, :stalled_for_ms, 0)
    mode = Map.get(opts, :mode, :completed)

    content = fallback_notice_content(mode, previously_assigned_agent, stalled_for_ms)

    metadata = %{
      "source" => "meeting_summarizer_fallback",
      "transcript_id" => transcript_id,
      "mode" => Atom.to_string(mode),
      "previously_assigned_agent" => previously_assigned_agent,
      "stalled_for_ms" => stalled_for_ms
    }

    with {:ok, participant} <-
           Platform.Orchestration.ExecutionSpace.ensure_system_participant(space_id) do
      attrs = %{
        space_id: space_id,
        participant_id: participant.id,
        content_type: "system",
        content: String.trim(content),
        metadata: metadata
      }

      case Platform.Chat.post_message(attrs) do
        {:ok, _message} -> :ok
        {:error, reason} -> {:error, {:post_failed, reason}}
      end
    end
  rescue
    # `Chat.add_participant/2` raises `Ecto.ConstraintError` on a missing
    # `spaces.id` FK rather than returning a changeset error. Coerce so
    # SummarizerSweeper can pattern-match `{:error, _}` without a
    # try/rescue of its own.
    error in Ecto.ConstraintError ->
      {:error, {:space_not_found, error.constraint}}
  end

  defp fallback_notice_content(:completed, previously_assigned_agent, stalled_for_ms) do
    assignee_phrase = fallback_notice_assignee_phrase(previously_assigned_agent)
    window = humanize_ms(stalled_for_ms)

    """
    ⚠️ **Summary fallback**

    #{assignee_phrase} did not respond within #{window}. This summary was generated by the legacy LLM path instead. To reassign the `meetings.summarize` responsibility, visit [Agents → Roles](/control-center/roles).
    """
  end

  defp fallback_notice_content(:also_failed, previously_assigned_agent, stalled_for_ms) do
    assignee_phrase = fallback_notice_assignee_phrase(previously_assigned_agent)
    window = humanize_ms(stalled_for_ms)

    """
    ⚠️ **Summary fallback also failed**

    #{assignee_phrase} did not respond within #{window}, and the legacy LLM path also errored. Manual attention needed — visit [Agents → Roles](/control-center/roles) to reassign `meetings.summarize`.
    """
  end

  defp fallback_notice_content(:timed_out, previously_assigned_agent, stalled_for_ms) do
    assignee_phrase = fallback_notice_assignee_phrase(previously_assigned_agent)
    window = humanize_ms(stalled_for_ms)

    """
    ⚠️ **Summary timed out**

    #{assignee_phrase} did not return a summary within #{window}, and no fallback summarizer is configured, so this transcript was marked failed. The transcript is kept and the summary can be requested again. To reassign the `meetings.summarize` responsibility, visit [Agents → Roles](/control-center/roles).
    """
  end

  defp fallback_notice_assignee_phrase(nil), do: "The assigned summarizer"

  defp fallback_notice_assignee_phrase(slug) when is_binary(slug) and slug != "" do
    "The assigned summarizer (`@#{slug}`)"
  end

  defp fallback_notice_assignee_phrase(_), do: "The assigned summarizer"

  # Human-readable "how long did we wait" formatter for the fallback
  # notice. Deliberately coarse — the reader only cares about the
  # order of magnitude, and the exact millisecond count lives in
  # message metadata for anyone who does.
  defp humanize_ms(ms) when is_integer(ms) and ms >= 0 do
    cond do
      ms < 1_000 -> "#{ms} ms"
      ms < 60_000 -> "#{div(ms, 1_000)} seconds"
      ms < 3_600_000 -> pluralize(div(ms, 60_000), "minute")
      true -> pluralize(div(ms, 3_600_000), "hour")
    end
  end

  defp humanize_ms(_), do: "the expected window"

  defp pluralize(1, unit), do: "1 #{unit}"
  defp pluralize(n, unit), do: "#{n} #{unit}s"

  # ── Agent Token Generation ────────────────────────────────────────

  @doc """
  Generate a LiveKit access token for an agent to join a room.

  Accepts either an `%Agent{}` struct or an agent ID string.
  Uses the agent's slug as identity and name for the token.

  ## Options

    * `:ttl` — Token TTL in seconds (default: 3600)
    * `:can_publish` — Whether the agent can publish (default: true)
    * `:can_subscribe` — Whether the agent can subscribe (default: true)
    * `:can_publish_data` — Whether the agent can publish data (default: true)
  """
  @spec generate_agent_token(Agent.t() | binary(), String.t(), keyword()) ::
          {:ok, String.t()} | {:error, atom()}
  def generate_agent_token(agent_or_id, room_name, opts \\ [])

  def generate_agent_token(%Agent{} = agent, room_name, opts) do
    identity = "agent:#{agent.slug}"
    name = agent.name || agent.slug
    config = livekit_config()
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(api_key) or api_key == "" or is_nil(api_secret) or api_secret == "" do
      {:error, :livekit_not_configured}
    else
      ttl = Keyword.get(opts, :ttl, 3600)
      now = System.system_time(:second)

      claims = %{
        "iss" => api_key,
        "sub" => identity,
        "name" => name,
        "nbf" => now,
        "exp" => now + ttl,
        "jti" => Ecto.UUID.generate(),
        "video" => %{
          "room" => room_name,
          "roomJoin" => true,
          "canPublish" => Keyword.get(opts, :can_publish, true),
          "canSubscribe" => Keyword.get(opts, :can_subscribe, true),
          "canPublishData" => Keyword.get(opts, :can_publish_data, true)
        }
      }

      {:ok, encode_jwt(claims, api_secret)}
    end
  end

  def generate_agent_token(agent_id, room_name, opts) when is_binary(agent_id) do
    case resolve_agent(agent_id) do
      %Agent{} = agent -> generate_agent_token(agent, room_name, opts)
      nil -> {:error, :agent_not_found}
    end
  end

  # Resolve an agent by UUID *or* slug. `agent_id` reaches the three call sites
  # below from meeting-invite payloads and LiveView events, where an agent slug
  # is at least as likely as a UUID — so an unguarded `Repo.get(Agent, id)`
  # both raises on a slug and misses the agent the caller meant.
  #
  # Platform.UUID.valid?/1, NOT `Ecto.UUID.cast/1`: a bare cast hex-encodes any
  # 16-byte binary and returns {:ok, _}, so a 16-character slug would clear it,
  # skip the slug fallback, and raise inside Repo anyway. Branch structure
  # mirrors Platform.Agents.Orchestration.fetch_agent/1; the predicate does not.
  #
  # A slug shared across workspaces resolves to nil (task 01a0e77c): callers
  # already treat nil as :agent_not_found, and SlugLookup logs the ambiguity.
  defp resolve_agent(agent_id) when is_binary(agent_id) do
    if Platform.UUID.valid?(agent_id) do
      Repo.get(Agent, agent_id)
    else
      case Platform.Agents.SlugLookup.resolve(agent_id) do
        {:ok, agent} -> agent
        {:error, _} -> nil
      end
    end
  end

  defp resolve_agent(_other), do: nil

  # ── Meeting Join Dispatch ─────────────────────────────────────────

  @doc """
  Dispatch a `meeting_join` signal to an agent's runtime, instructing it
  to connect to a LiveKit room.

  Generates a LiveKit token for the agent, then broadcasts the signal
  via PubSub. The runtime is expected to use the token to connect
  its voice worker to the room.

  ## The topic is `runtime:<runtime_id>`, never `runtime:agent:<agent.id>`

  Until task 01a04f31 this function broadcast on `"runtime:agent:\#{agent.id}"`.
  No client can ever join that topic: `PlatformWeb.RuntimeChannel.join/3`
  matches `"runtime:" <> runtime_id` and requires it to equal
  `socket.assigns.runtime_id`, which `PlatformWeb.RuntimeSocket.connect/3`
  assigns from `AgentRuntime.runtime_id` — the external, human-readable
  STRING (`"agent-runtime-1"`), not an agent UUID. Because
  `Phoenix.Endpoint.broadcast/3` returns `:ok` whether or not anyone is
  subscribed, the old code logged "dispatched" and delivered to nobody.

  `Platform.Meetings.IntentRuntimeAdapter`'s moduledoc names this exact
  hazard — "Using the agent UUID would publish into a topic with no
  subscribers: a silent, green-tests, zero-delivery failure." This
  function was the one place in `lib/` that still did it. It now resolves
  through `IntentRuntimeAdapter.resolve_target/1`, the module that
  already owns agent -> runtime -> topic resolution, rather than growing
  a second resolver alongside it.

  ## `persona` and `voice` (01a03f4f)

  `persona` shipped in this payload with no producer and no reader — a key
  that was always `nil` because nothing ever put `:persona` in `context`.
  Task 01a04cbc-e904 was opened to ask whether to drop it. It now has a
  producer: the agent's `VOICE.md` workspace file, via
  `Platform.Agents.Voice.personality_for/1`. An explicit `context[:persona]`
  still wins, so a caller that knows better than the stored file can override
  it; absent that, the agent's own spoken-register markdown is sent.

  `voice` is a SEPARATE key rather than more fields inside `persona`. A voice
  id is a provider selection, not a personality, and collapsing the two would
  leave a key named `persona` carrying a vendor's voice UUID. It is `nil` for
  an agent with no voice configured, which a worker reads as "stay muted" —
  distinct from a `%{}` that could be a half-written selection.

  ## No runtime is an error, not a silent success

  An agent with no linked `AgentRuntime` has nothing listening for it
  anywhere, so `{:error, :no_runtime}` is returned and logged at
  `error`. The previous behaviour — return `:ok` after a broadcast into
  the void — is precisely the failure mode this change exists to remove,
  so it is not preserved for compatibility.

  ## LiveKit Agent Dispatch fallback (task 01a0d4a0)

  When `resolve_meeting_join_target/1` answers `:voice_runtime_offline`,
  this checks for a runtime that opted in to a different routing path —
  see `livekit_dispatch_target/1` — before giving up. A livekit-agents
  worker (`services/meeting-voice-agent`, for example) never opens the
  `RuntimeChannel` socket `resolve_voice_target/1`'s presence check
  requires, so without this fallback such a runtime is permanently
  `:voice_runtime_offline` even while its process is up and reachable by
  LiveKit itself. Every runtime that has not declared the opt-in key is
  unaffected: `livekit_dispatch_target/1` finds nothing for it and the
  original `:voice_runtime_offline` is returned unchanged.
  """
  @spec dispatch_meeting_join(Agent.t() | binary(), String.t(), map()) ::
          :ok | {:error, term()}
  def dispatch_meeting_join(agent_or_id, room_name, context \\ %{})

  def dispatch_meeting_join(%Agent{} = agent, room_name, context) do
    case resolve_meeting_join_target(agent) do
      {:ok, target} ->
        dispatch_meeting_join_over_channel(agent, target, room_name, context)

      {:error, :voice_runtime_offline} = offline_error ->
        case livekit_dispatch_target(agent) do
          {:ok, target} ->
            dispatch_meeting_join_via_livekit(agent, target, room_name, context)

          {:error, :no_livekit_dispatch_target} ->
            offline_error
        end

      {:error, :no_runtime} = error ->
        Logger.error(
          "[Meetings] meeting dispatch NOT possible: agent=#{agent.slug} id=#{agent.id} " <>
            "has no linked AgentRuntime, so no runtime can receive it"
        )

        error
    end
  end

  def dispatch_meeting_join(agent_id, room_name, context) when is_binary(agent_id) do
    case resolve_agent(agent_id) do
      %Agent{} = agent -> dispatch_meeting_join(agent, room_name, context)
      nil -> {:error, :agent_not_found}
    end
  end

  # The path every runtime used before task 01a0d4a0, byte-for-byte:
  # resolve a `RuntimeChannel` topic and broadcast onto it. Any runtime that
  # does not declare `livekit_dispatch_target/1`'s opt-in key reaches ONLY
  # this function, exactly as it did before this task existed.
  defp dispatch_meeting_join_over_channel(agent, target, room_name, context) do
    with {:ok, token} <- generate_agent_token(agent, room_name) do
      payload = %{
        room_name: room_name,
        token: token,
        agent_identity: "agent:#{agent.slug}",
        agent_name: agent.name || agent.slug,
        space_id: Map.get(context, :space_id),
        meeting_id: Map.get(context, :meeting_id),
        persona: Map.get(context, :persona) || Voice.personality_for(agent),
        voice: Voice.config_for(agent),
        livekit_url: livekit_url()
      }

      topic = target.topic

      case PlatformWeb.Endpoint.broadcast(topic, "meeting_join", payload) do
        :ok ->
          Logger.info(
            "[Meetings] dispatched meeting_join to agent=#{agent.slug} " <>
              "runtime=#{target.runtime_id} room=#{room_name}"
          )

          :ok

        {:error, reason} ->
          Logger.error("[Meetings] broadcast meeting_join failed to #{topic}: #{inspect(reason)}")

          {:error, :broadcast_failed}
      end
    end
  end

  # The task 01a0d4a0 path: a livekit-agents worker never opens a
  # `RuntimeChannel`, so instead of a Phoenix broadcast this calls LiveKit's
  # own `AgentDispatchService/CreateDispatch` Twirp RPC, naming the worker's
  # registered `agent_name` directly — LiveKit itself already knows how to
  # route a job to that worker. No token is minted for the worker: unlike
  # the channel path, nothing here sends the worker a Core-issued JWT over a
  # socket it never opens.
  defp dispatch_meeting_join_via_livekit(agent, target, room_name, context) do
    metadata =
      %{
        "space_id" => Map.get(context, :space_id),
        "meeting_id" => Map.get(context, :meeting_id),
        # Task 01a0d4a0 stage 5: the worker's own participant-linking (which
        # LiveKit participant is "the human" this session should listen to)
        # has no reliable local signal to pick from when two agents are
        # invited within milliseconds of each other — see
        # `human_identity_from_actor/1`. This is `nil` (encodes as JSON
        # `null`) whenever `inviting_user` isn't a resolvable human actor
        # (e.g. one agent inviting another), in which case the worker falls
        # back to its old default-participant behavior rather than crashing
        # on a missing key.
        "human_identity" => Map.get(context, :human_identity),
        # Task 01a0f8f5: a bounded, human-readable roster of the OTHER
        # agents active in this room at dispatch time — fetched once here,
        # the same way `space_id`/`human_identity` are, not re-fetched per
        # turn. See `agent_roster_for_room/2`. `[]` when the caller (e.g.
        # the channel-runtime dispatch path, which never sets this key)
        # didn't supply one.
        "agent_roster" => Map.get(context, :agent_roster, []),
        # Task 01a1117f stage 1: who the worker IS. Without these the worker
        # joins under the livekit-agents default identity `agent-<job id>`,
        # which no Burrow surface resolves, so Burrow rendered as "Unknown
        # participant" and its speech was attributed to `agent-AJ_…`.
        # `agent_identity` is the `agent:<uuid>` shape `parse_identity/1`
        # already casts to an agent FK and that MeetingLive keys agent tiles
        # by (`agent_gallery_identity/1`); joining under it lands on the
        # invite row by `agent_id` with no new resolver.
        "agent_id" => agent.id,
        "agent_identity" => "agent:" <> agent.id,
        "agent_name" => agent.name || agent.slug
      }
      |> Map.merge(voice_dispatch_metadata(context))
      |> Jason.encode!()

    case create_livekit_agent_dispatch(room_name, target.livekit_agent_name, metadata) do
      :ok ->
        Logger.info(
          "[Meetings] dispatched meeting_join to agent=#{agent.slug} " <>
            "runtime=#{target.runtime_id} room=#{room_name} via LiveKit Agent Dispatch " <>
            "(agent_name=#{target.livekit_agent_name})"
        )

        :ok

      {:error, reason} ->
        Logger.error(
          "[Meetings] LiveKit Agent Dispatch failed for agent=#{agent.slug} room=#{room_name} " <>
            "agent_name=#{target.livekit_agent_name}: #{inspect(reason)}"
        )

        {:error, :livekit_dispatch_failed}
    end
  end

  # Task 01a1557a-eab7: the Voice tab's two job-metadata keys. Present ONLY
  # when the caller is `invite_agent/4` (its context map carries `:mode`);
  # every `/3` caller's context has no such key, so its metadata encodes to
  # exactly the bytes it did before.
  defp voice_dispatch_metadata(%{mode: "show_cohost", cohost_profile: profile})
       when is_map(profile) do
    %{"mode" => "show_cohost", "cohost_profile" => profile}
  end

  defp voice_dispatch_metadata(%{mode: mode} = context) do
    %{"mode" => mode, "voice_context" => Map.get(context, :voice_context)}
  end

  defp voice_dispatch_metadata(_context), do: %{}

  @doc """
  The runtime topic a `meeting_join` for this agent would be broadcast on.

  Exposed so a caller — and a test — can name the topic without rebuilding
  the string, and so `invite_agent/3` can pre-flight the resolution before
  it writes a roster row. Delegates to
  `IntentRuntimeAdapter.resolve_target/1`; see this module's
  `dispatch_meeting_join/3` docs for why it is not a local reimplementation.
  """
  @spec meeting_join_topic(Agent.t()) ::
          {:ok, binary()} | {:error, :no_runtime | :voice_runtime_offline}
  def meeting_join_topic(%Agent{} = agent) do
    with {:ok, target} <- resolve_meeting_join_target(agent), do: {:ok, target.topic}
  end

  # Every meeting dispatch (`meeting_join`, `meeting_say`) routes through the
  # voice resolver below, so the brain/mouth split of task 01a06686 is
  # decided in exactly one place.
  defp resolve_meeting_join_target(%Agent{} = agent), do: resolve_voice_target(agent)

  @doc """
  The runtime a voice-shaped dispatch (`meeting_join`, `meeting_say`) for
  this agent should be broadcast to (task 01a06686 stage 2).

  Returns the same `%{agent, runtime, runtime_id, topic}` shape as
  `IntentRuntimeAdapter.resolve_target/1`, with the topic built by the same
  `runtime_topic/1` helper, so a caller can swap one resolver for the other
  without learning a new map.

  ## Why a second resolver exists at all

  `IntentRuntimeAdapter.resolve_target/1` answers *where does this agent's
  WORK go* — it reads `agent.runtime_id`, the brain. Since
  `Federation.register_voice_runtime/3` the voice worker that actually joins
  a LiveKit room is a separate `agent_runtimes` row bound only by
  `agent_id`, and a `meeting_join` pushed to the brain's socket is received
  by a process that cannot join a room. This function answers the different
  question — *where does this agent's VOICE go* — over
  `Federation.runtimes_for_agent/1`.

  ## Order of decision

  1. Among the agent's rows, keep those whose persisted `client_info.features`
     declares `meeting_voice` (`capability_from_metadata/1`, the same reading
     `join_capability/1` uses). A legacy single row that declares voice
     qualifies exactly as a dedicated voice row does.
  2. Prefer a capable row that `Platform.Federation.RuntimePresence.online?/1`
     reports connected. Rows come brain-first from `runtimes_for_agent/1`, so
     a legacy row that carries both roles keeps winning when it is online.
  3. Capable rows exist but none is connected → `{:error, :voice_runtime_offline}`.
     This is the honest answer the old path could not give: the brain may be
     online, `Phoenix.Endpoint.broadcast/3` would return `:ok` into the voice
     row's empty topic, and the invite would be lost in silence.
  4. NO capable row → fall back to `IntentRuntimeAdapter.resolve_target/1`
     unchanged. A legacy single-socket deployment, or a client that has never
     declared features, keeps today's behaviour; the resolver's own errors
     are normalised to `{:error, :no_runtime}` because, from an `%Agent{}`
     in hand, "no linked runtime" is the only one that can occur.

  Presence, not the row's `status`, is what step 2 reads: the row stays
  `"active"` while its socket is gone, and a socket is the only thing a
  broadcast can reach.
  """
  @spec resolve_voice_target(Agent.t()) ::
          {:ok,
           %{
             agent: Agent.t(),
             runtime: AgentRuntime.t(),
             runtime_id: String.t(),
             topic: String.t()
           }}
          | {:error, :voice_runtime_offline | :no_runtime}
  def resolve_voice_target(%Agent{} = agent) do
    capable =
      agent
      |> Federation.runtimes_for_agent()
      |> Enum.filter(fn %AgentRuntime{runtime_id: runtime_id, metadata: metadata} ->
        is_binary(runtime_id) and capability_from_metadata(metadata) == :capable
      end)

    case capable do
      [] ->
        resolve_legacy_voice_target(agent)

      rows ->
        case Enum.find(rows, &RuntimePresence.online?(&1.runtime_id)) do
          %AgentRuntime{runtime_id: runtime_id} = runtime ->
            Logger.info(
              "[Meetings] voice target for agent=#{agent.slug}: " <>
                "voice-capable runtime=#{runtime_id} is online"
            )

            {:ok,
             %{
               agent: agent,
               runtime: runtime,
               runtime_id: runtime_id,
               topic: IntentRuntimeAdapter.runtime_topic(runtime_id)
             }}

          nil ->
            Logger.info(
              "[Meetings] voice target for agent=#{agent.slug}: " <>
                "#{length(rows)} voice-capable runtime(s) " <>
                "[#{Enum.map_join(rows, ", ", & &1.runtime_id)}] but none is connected"
            )

            {:error, :voice_runtime_offline}
        end
    end
  end

  # Step 4 above. `resolve_target/1` distinguishes :no_target_agent /
  # :agent_not_found / :no_runtime; reaching it from an `%Agent{}` struct in
  # hand, only the last is possible, so the error is normalised to that one
  # fact.
  defp resolve_legacy_voice_target(%Agent{} = agent) do
    case IntentRuntimeAdapter.resolve_target(agent) do
      {:ok, target} ->
        Logger.info(
          "[Meetings] voice target for agent=#{agent.slug}: no runtime declares " <>
            "#{voice_feature()}; legacy route to brain runtime=#{target.runtime_id}"
        )

        {:ok, target}

      {:error, _reason} ->
        # Info, not error: this resolver is also a READ (`voice_reachable?/1`,
        # `VoiceSeatCache`, and `Meetings.Readiness` behind `/health` once a
        # minute). The error belongs to a dispatch that was actually refused,
        # so `dispatch_meeting_join/3` logs it.
        Logger.info("[Meetings] voice target for agent=#{agent.slug}: no linked AgentRuntime")

        {:error, :no_runtime}
    end
  end

  # ── Agent speech (01a06672) ──────────────────────────────────────

  # Hard cap on one utterance. A `meeting_say` is a sentence or a paragraph
  # spoken into a room, not a document read aloud; 2,000 characters is
  # roughly two minutes of speech, and anything longer should be posted as
  # text. Checked before any DB read so an oversized call costs nothing.
  @meeting_say_max_chars 2_000

  @doc "Maximum characters accepted by `say/4`."
  @spec meeting_say_max_chars() :: pos_integer()
  def meeting_say_max_chars, do: @meeting_say_max_chars

  # ── The ack window (task 01a066af stage 3) ───────────────────────────
  #
  # The worker acks a `meeting_say` only AFTER playback finishes, so ack
  # latency tracks the duration of the audio. A FIXED window is therefore a
  # ceiling on how long an agent may speak before the tool lies to it: at
  # 15 s it sat at roughly 190 characters. Live, 2026-09-08: five short
  # utterances all returned `spoken` (5.1-8.4 s), and two ~700-character
  # utterances — about 45 s of speech each — both returned `no_ack` while
  # playing perfectly. So the window is derived from the text instead.
  #
  #   window = min(@say_ack_max_timeout_ms,
  #                max(floor, chars * ms_per_char))
  #
  # The floor is kept at the old constant so every utterance short enough
  # to have worked before waits exactly as long as it did before — this is
  # a `max`, not a sum, precisely so short-say behaviour is bit-for-bit
  # unchanged rather than merely similar.
  @say_ack_timeout_ms 15_000

  # Per character of text. Speech runs about 15.5 characters a second by
  # two independent measures that agree: `@meeting_say_max_chars`' own
  # note that 2,000 characters is "roughly two minutes of speech"
  # (16.7 chars/s), and the live 2026-09-08 data above (~700 chars in ~45 s,
  # 15.6 chars/s). That is ~65 ms of audio per character; 80 ms carries it
  # plus ~23% headroom for TTS synthesis and the round trip, because the
  # ack cannot start until playback ENDS.
  @say_ack_ms_per_char 80

  # A hard ceiling, so a misconfigured seam cannot park a caller forever.
  # 2.5 minutes comfortably covers a full 2,000-character utterance
  # (~130 s of speech) with room for synthesis on top; the ceiling has not
  # merely moved, it now sits above the longest utterance `say/4` accepts.
  @say_ack_max_timeout_ms 150_000

  @doc """
  How long `say/4` will wait for the runtime's receipt for `text`.

  Pure and public so the arithmetic can be asserted directly, without a
  test ever waiting on a real window.

      max(floor, String.length(text) * ms_per_char), capped at
      #{@say_ack_max_timeout_ms} ms

  Floor #{@say_ack_timeout_ms} ms, rate #{@say_ack_ms_per_char} ms per
  character. Because it is a `max` and not a sum, anything short enough to
  have acked under the old fixed window gets exactly the old fixed window:
  the floor covers the first #{div(@say_ack_timeout_ms, @say_ack_ms_per_char)}
  characters. Past that the window tracks how long the audio will take,
  which is what the ack actually waits on — the worker acks after playback
  ENDS, not when it starts.

  ## The two app-env seams

    * `:meeting_say_ack_timeout_ms` — the floor. **Setting this alone
      pins the window to that value for every length**, which is exactly
      how it behaved before this function existed, and is what the tests
      that use it to avoid a real 15-second `no_ack` wait rely on. A test
      that shortened the wait must not start waiting again because the
      text got longer.
    * `:meeting_say_ack_ms_per_char` — the rate. Setting it beside the
      floor turns scaling back on at that rate, so an integration test can
      prove the wiring in milliseconds instead of minutes.

  Both are unset in every config file; production always gets the module
  defaults, and therefore always scales.

  An explicit `:ack_timeout_ms` option to `say/4` bypasses this function
  entirely and is never scaled.
  """
  @spec say_ack_timeout_for(String.t()) :: pos_integer()
  def say_ack_timeout_for(text) when is_binary(text) do
    chars = String.length(text)

    case {Application.fetch_env(:platform, :meeting_say_ack_timeout_ms),
          Application.fetch_env(:platform, :meeting_say_ack_ms_per_char)} do
      {{:ok, fixed}, :error} ->
        fixed

      {floor_env, rate_env} ->
        floor_ms = unwrap_env(floor_env, @say_ack_timeout_ms)
        ms_per_char = unwrap_env(rate_env, @say_ack_ms_per_char)

        min(@say_ack_max_timeout_ms, max(floor_ms, chars * ms_per_char))
    end
  end

  defp unwrap_env({:ok, value}, _default), do: value
  defp unwrap_env(:error, default), do: default

  # The reply budget (task 01a06672 stage 2). Deterministic, no LLM call,
  # and checked inside `say/4` so every caller — the tool surface, the
  # intent pipeline, anything written later — is covered.
  #
  # R1, rate: at most this many ACCEPTED says per (room, agent) in any
  # trailing window. Six a minute is one every ten seconds, which is
  # already a monologue; more is a runaway loop.
  @meeting_say_budget_per_minute 6
  @meeting_say_window_ms 60_000

  # R2, chain: no agent-to-agent chain deeper than this without a human
  # segment between. Three agents answering each other with no human
  # anywhere in the last three turns is a conversation the humans have
  # stopped being part of.
  @meeting_say_max_agent_chain 3

  @doc "Accepted `say/4` calls allowed per (room, agent) per minute."
  @spec meeting_say_budget_per_minute() :: pos_integer()
  def meeting_say_budget_per_minute, do: @meeting_say_budget_per_minute

  @doc "Longest agent-only run of utterances `say/4` will extend."
  @spec meeting_say_max_agent_chain() :: pos_integer()
  def meeting_say_max_agent_chain, do: @meeting_say_max_agent_chain

  @doc """
  Speak `text` into `room_name` in `agent`'s own configured voice, and wait
  for the runtime's receipt.

  The shape is `dispatch_meeting_join/3`'s — same token minting, same topic
  resolution through `meeting_join_topic/1`, same payload keys the voice
  worker already knows — with three things the join does not have.

  ## The participant guard is the security boundary

  A join is dispatched by a human on the meeting page, through
  `invite_agent/3`, which authorizes the INVITER as a space writer. A `say`
  is initiated by the agent itself, from its tool surface, so the question
  is not "may this actor write to the space" but "is this agent actually in
  this call". The answer is the active `meeting_participants` row that
  `invite_agent/3` wrote: `room_id` + `agent_id` + `left_at IS NULL`. An
  agent that was never invited, or that was dismissed, has no such row and
  is refused with `{:error, :not_in_room}` before any token is minted or
  anything is broadcast.

  This is deliberately NOT "the agent is a participant of the space". Space
  membership is what lets an agent read and post chat; being in the call is
  a separate grant a human makes per meeting, and it is the only thing that
  should let an agent's voice come out of the room's speakers.

  ## Subscribe, then send

  The caller subscribes to `"meetings:say:<utterance_id>"` BEFORE the
  broadcast goes out. The runtime can answer inside a millisecond on a warm
  worker, and a subscribe placed after the broadcast would lose that ack
  and report `no_ack` for an utterance that was in fact spoken. There is no
  test that reliably catches the inverted order (it is a race), so the
  order is asserted here in prose instead.

  ## `no_ack` is a successful return, not an error

  `Phoenix.Endpoint.broadcast/3` returns `:ok` into an empty topic. That is
  the 01a0554f lesson: a green broadcast is not a delivery, and this
  function has no way to tell a worker that is mid-utterance from a worker
  that is not connected. So when nothing answers within `:ack_timeout_ms`,
  the return is `{:ok, %{status: "no_ack"}}` — the dispatch itself did
  succeed, and the honest thing to say about what happened next is that
  core does not know. The tool description tells the agent what to do with
  that.

  `no_ack` is a statement about what the CALLER knows, not about what the
  room received. The words may already have been spoken aloud. Nothing has
  been posted to chat YET, and that is not the same as nothing ever being
  posted: `await_say_ack/4` deliberately leaves the `SayRegistry` entry in
  place on timeout, so a late `"spoken"` ack landing any time inside the
  registry's 5-minute ttl still runs `post_spoken_utterance/2` and writes
  the chat row, back-dated to the dispatch time. Callers must not conclude
  from `no_ack` that the utterance was lost, and must not repeat it out
  loud on that basis. See `record_agent_say_ack/2`.

  ## How long the wait is

  Not a constant. The worker acks only after playback FINISHES, so ack
  latency tracks the duration of the audio, and a fixed window is a ceiling
  on how long an agent may speak before this function reports `no_ack` for
  something the room heard perfectly. `say_ack_timeout_for/1` derives the
  window from the text, keeping the old #{@say_ack_timeout_ms} ms as a
  floor so short utterances behave exactly as they always have.

  That makes `no_ack` rarer; it does not change what `no_ack` MEANS. A
  worker that is disconnected, wedged, or slower than the derived window
  still produces one, and everything the section above says about it still
  holds.

  ## Why the text is parked in `SayRegistry` and not sent back in the ack

  See `Platform.Meetings.SayRegistry`'s moduledoc. Short version: the chat
  row must be written from what core sent, never from what a runtime echoed.

  ## The reply budget

  Two deterministic rules, checked by `check_reply_budget/2` AFTER the
  participant guard (an uninvited agent is still `:not_in_room`) and BEFORE
  any token is minted or runtime resolved (a refused agent costs nothing
  and learns nothing about its runtime). In order, so a test can target
  each:

    * **Rate** — at most #{@meeting_say_budget_per_minute} accepted says per
      (room, agent) in any trailing #{@meeting_say_window_ms} ms:
      `{:error, :reply_budget_exhausted}`.
    * **Chain** — no agent-to-agent chain deeper than
      #{@meeting_say_max_agent_chain} without a human segment between:
      `{:error, :agent_chain_too_deep}`. Refused when EITHER the room's
      recording transcript ends in that many final agent segments, OR the
      say ledger holds that many accepted says (by any agent) since the
      room's last final human segment. The second side exists because agent
      audio IS transcribed but lands seconds after the say went out; two
      agents firing `say/4` at each other would otherwise outrun the
      transcript. Both are counted from `Platform.Meetings.SayRegistry`'s
      ledger, which records every ACCEPTED say regardless of what the ack
      later said.

  ## Options

    * `:ack_timeout_ms` — how long to wait for the runtime's receipt.
      Passed explicitly it wins outright and is NEVER scaled. Omitted, the
      window comes from `say_ack_timeout_for/1`, which derives it from the
      text: a #{@say_ack_timeout_ms} ms floor, #{@say_ack_ms_per_char} ms
      per character past what the floor covers, capped at
      #{@say_ack_max_timeout_ms} ms. See the "How long the wait is"
      section.

  ## Returns

    * `{:ok, %{utterance_id, status: "spoken" | "failed", duration_s, error, room_name}}`
      when the runtime answered.
    * `{:ok, %{utterance_id, status: "no_ack", room_name}}` when it did not.
    * `{:error, :empty_text | {:text_too_long, max} | :room_not_found |
      :not_in_room | :reply_budget_exhausted | :agent_chain_too_deep |
      :no_runtime | :voice_runtime_offline | :livekit_not_configured |
      :broadcast_failed}`. `:voice_runtime_offline` is `resolve_voice_target/1`'s:
      a runtime declared voice but none of those is connected.
  """
  @spec say(Agent.t(), String.t(), String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def say(%Agent{} = agent, room_name, text, opts \\ [])
      when is_binary(room_name) and is_binary(text) do
    text = String.trim(text)

    with :ok <- validate_say_text(text),
         {:ok, %Room{} = room} <- fetch_say_room(room_name),
         :ok <- ensure_agent_in_room(room, agent),
         :ok <- check_reply_budget(room, agent),
         {:ok, token} <- generate_agent_token(agent, room_name),
         {:ok, topic} <- meeting_join_topic(agent) do
      utterance_id = Platform.Types.UUIDv7.generate()
      ack_topic = say_ack_topic(utterance_id)
      # An explicitly passed window wins outright and is never scaled; every
      # existing test that shortens the wait depends on that. Otherwise the
      # window is derived from the text. See `say_ack_timeout_for/1`.
      timeout =
        case Keyword.fetch(opts, :ack_timeout_ms) do
          {:ok, ms} -> ms
          :error -> say_ack_timeout_for(text)
        end

      # Registered before the broadcast, for the same reason the subscribe
      # is: an ack that beats the registration would find no text to post.
      SayRegistry.put(utterance_id, %{
        text: text,
        room_id: room.id,
        room_name: room_name,
        space_id: room.space_id,
        agent_id: agent.id
      })

      # The budget ledger. Written once the budget has passed and before
      # the broadcast; removed only if the broadcast itself fails, never on
      # ack, so a `no_ack` say still spends budget.
      SayRegistry.ledger_put(utterance_id, %{
        room_id: room.id,
        room_name: room_name,
        agent_id: agent.id,
        at_ms: System.monotonic_time(:millisecond)
      })

      # Subscribe-then-send. See the "Subscribe, then send" note above.
      :ok = Phoenix.PubSub.subscribe(Platform.PubSub, ack_topic)

      # Observation only (task 01a07400 stage 1). Deliberately BELOW the
      # subscribe: see `Platform.Meetings.SayTelemetry`. Never move it above.
      SayTelemetry.dispatch(utterance_id, agent.id, room_name)

      # Task 01a07400 stage 2. Emits only if this agent had a transcript
      # frame outstanding in THIS room; an unprompted say is not a response
      # and gets no number. See `Platform.Meetings.TranscriptTelemetry`.
      TranscriptTelemetry.responded(agent.id, room_name, utterance_id)

      payload = %{
        utterance_id: utterance_id,
        room_name: room_name,
        text: text,
        token: token,
        livekit_url: livekit_url(),
        agent_identity: "agent:#{agent.slug}",
        agent_name: agent.name || agent.slug,
        voice: Voice.config_for(agent),
        persona: Voice.personality_for(agent),
        space_id: room.space_id
      }

      case PlatformWeb.Endpoint.broadcast(topic, "meeting_say", payload) do
        :ok ->
          Logger.info(
            "[Meetings] dispatched meeting_say to agent=#{agent.slug} " <>
              "room=#{room_name} utterance=#{utterance_id} chars=#{String.length(text)}"
          )

          SpeakingWindow.dispatched(room, agent, utterance_id, text)

          await_say_ack(utterance_id, ack_topic, room_name, timeout)

        {:error, reason} ->
          Phoenix.PubSub.unsubscribe(Platform.PubSub, ack_topic)
          SayRegistry.delete(utterance_id)
          SayRegistry.ledger_delete(utterance_id)
          Logger.error("[Meetings] broadcast meeting_say failed to #{topic}: #{inspect(reason)}")

          {:error, :broadcast_failed}
      end
    end
  end

  defp fetch_say_room(room_name) do
    case get_room_by_name(room_name) do
      %Room{} = room -> {:ok, room}
      nil -> {:error, :room_not_found}
    end
  end

  # Blank and oversized text are refused before the room is even looked up.
  defp validate_say_text(""), do: {:error, :empty_text}

  defp validate_say_text(text) do
    if String.length(text) > @meeting_say_max_chars do
      {:error, {:text_too_long, @meeting_say_max_chars}}
    else
      :ok
    end
  end

  # The participant guard. `find_active_participant/3` is the same lookup
  # `invite_participant_row/2` uses to decide whether a roster row already
  # exists, so "invited and not yet dismissed" means the same thing on the
  # way in and on the way out.
  defp ensure_agent_in_room(%Room{} = room, %Agent{} = agent) do
    case find_active_participant(room.id, %{agent_id: agent.id}, nil) do
      %Participant{} -> :ok
      nil -> {:error, :not_in_room}
    end
  end

  # The reply budget. Rate first, then chain, so each refusal is reachable
  # on its own. See the "The reply budget" section of `say/4`'s @doc.
  defp check_reply_budget(%Room{} = room, %Agent{} = agent) do
    with :ok <- check_say_rate(room, agent) do
      check_agent_chain(room)
    end
  end

  defp check_say_rate(%Room{} = room, %Agent{} = agent) do
    since = System.monotonic_time(:millisecond) - @meeting_say_window_ms

    if SayRegistry.ledger_count_since(room.id, agent.id, since) >= @meeting_say_budget_per_minute do
      {:error, :reply_budget_exhausted}
    else
      :ok
    end
  end

  defp check_agent_chain(%Room{livekit_room_name: room_name}) do
    if transcript_tail_all_agents?(room_name) or ledger_chain_too_deep?(room_name) do
      {:error, :agent_chain_too_deep}
    else
      :ok
    end
  end

  # R2(a): the recording transcript's last N FINAL segments are all agents.
  # Fewer than N final segments is never a chain.
  defp transcript_tail_all_agents?(room_name) do
    case get_transcript_for_room(room_name) do
      nil ->
        false

      %Transcript{segments: segments} ->
        tail =
          (segments || [])
          |> Enum.filter(&(&1["final"] == true))
          |> Enum.take(-@meeting_say_max_agent_chain)

        length(tail) == @meeting_say_max_agent_chain and
          Enum.all?(tail, &agent_identity?(&1["participant_identity"]))
    end
  end

  # R2(b): N accepted says in the room, by any agent, since the last final
  # human segment. No human segment on record (`nil`) means every ledger say
  # counts — NOT "the human spoke just now".
  defp ledger_chain_too_deep?(room_name) do
    since = SayRegistry.last_human_at(room_name)
    SayRegistry.ledger_count_room_since(room_name, since) >= @meeting_say_max_agent_chain
  end

  # ── Reading the reply-budget refusals back (task 01a06e07 stage 2) ────────
  #
  # `say/4`'s `:reply_budget_exhausted` and `:agent_chain_too_deep` are
  # returned to the AGENT'S OWN tool call and broadcast nowhere — nothing
  # else in the system is ever told a `say/4` was refused. So a caller
  # that wants to explain a stalled agent ("reply budget resets in Ns")
  # cannot listen for that refusal; it has to read the same persisted
  # ledger `check_say_rate/2` and `check_agent_chain/1` already consult
  # and ask the identical question read-only, which is what these three
  # functions do — they call the exact same private checks `say/4` gates
  # on, so the two paths cannot drift apart. `Platform.Meetings.SayRegistry`
  # is ETS, so every one of these is a synchronous, in-memory read: no
  # DB call, safe to call from a render loop.

  @doc """
  Whether `agent`'s reply-rate budget in `room` is exhausted RIGHT NOW —
  the same rule `say/4` enforces via `check_say_rate/2`, exposed
  read-only. See the section above for why this has to re-derive the
  answer rather than read a `say/4` refusal back: there is no refusal
  to read, only the ledger both paths share.
  """
  @spec reply_budget_exhausted?(Room.t(), Agent.t()) :: boolean()
  def reply_budget_exhausted?(%Room{} = room, %Agent{} = agent) do
    match?({:error, :reply_budget_exhausted}, check_say_rate(room, agent))
  end

  @doc """
  Seconds until `agent`'s reply budget in `room` next has room for one
  more say — when the oldest say still counted in the trailing window
  falls out of it. `0` when the budget is not exhausted right now, so a
  caller does not need a separate `reply_budget_exhausted?/2` check
  before reading this.
  """
  @spec reply_budget_reset_in_s(Room.t(), Agent.t()) :: non_neg_integer()
  def reply_budget_reset_in_s(%Room{} = room, %Agent{} = agent) do
    since = System.monotonic_time(:millisecond) - @meeting_say_window_ms

    if SayRegistry.ledger_count_since(room.id, agent.id, since) >= @meeting_say_budget_per_minute do
      case SayRegistry.ledger_oldest_since(room.id, agent.id, since) do
        nil ->
          0

        oldest_ms ->
          resets_at_ms = oldest_ms + @meeting_say_window_ms
          remaining_ms = resets_at_ms - System.monotonic_time(:millisecond)
          max(ceil(remaining_ms / 1000), 0)
      end
    else
      0
    end
  end

  @doc """
  Whether the agent-chain rule (`say/4`'s `check_agent_chain/1`) would
  refuse a say in `room` right now. Same "re-derive from the shared
  ledger" reasoning as `reply_budget_exhausted?/2`.
  """
  @spec agent_chain_too_deep?(Room.t()) :: boolean()
  def agent_chain_too_deep?(%Room{} = room) do
    match?({:error, :agent_chain_too_deep}, check_agent_chain(room))
  end

  @doc """
  Whether `agent`'s BRAIN runtime — the one
  `IntentRuntimeAdapter.resolve_target/1` dispatches to, not the voice
  worker `resolve_voice_target/1` resolves — is offline right now.

  For the `AgentDelayReason` "agent went offline" cause. `true` for an
  agent with no linked runtime at all: either way nothing is listening
  for it. One `Repo.get/2` by primary key
  (`Federation.get_runtime_for_agent/1`) plus an in-memory
  `RuntimePresence.online?/1` check — the same shape of cost
  `AgentActivity.hydrate/1` already pays at mount, and NOT the unbounded
  cost `VoiceSeatCache` exists to bound.
  """
  @spec runtime_offline?(Agent.t()) :: boolean()
  def runtime_offline?(%Agent{} = agent) do
    case Federation.get_runtime_for_agent(agent) do
      %AgentRuntime{runtime_id: runtime_id} when is_binary(runtime_id) ->
        not RuntimePresence.online?(runtime_id)

      _ ->
        true
    end
  end

  defp say_ack_topic(utterance_id), do: "meetings:say:#{utterance_id}"

  # The rendezvous. Whichever branch fires, the subscription is dropped so a
  # late ack does not land in the caller's mailbox as an unexpected message
  # (the tool surface runs inside a channel process that would otherwise
  # log it as unhandled). The registry entry is NOT deleted on `no_ack`: a
  # late `"spoken"` inside the registry ttl can still post the text, which
  # is more truthful than dropping a thing that was in fact said.
  defp await_say_ack(utterance_id, ack_topic, room_name, timeout) do
    receive do
      {:meeting_say_ack, ^utterance_id, ack} ->
        Phoenix.PubSub.unsubscribe(Platform.PubSub, ack_topic)
        {:ok, Map.put(ack, :utterance_id, utterance_id)}
    after
      timeout ->
        Phoenix.PubSub.unsubscribe(Platform.PubSub, ack_topic)

        Logger.info(
          "[Meetings] meeting_say no_ack after #{timeout}ms utterance=#{utterance_id} room=#{room_name}"
        )

        {:ok, %{utterance_id: utterance_id, status: "no_ack", room_name: room_name}}
    end
  end

  @doc """
  Does this raw say-ack payload report that audio actually PLAYED?

  The one place the success token is compared, so every reader of a say-ack
  agrees on what "it worked" means. Two callers today:
  `record_agent_say_ack/2`, which posts the utterance to chat only when this
  is true, and `PlatformWeb.RuntimeChannel.handle_in("meeting_say_ack", ...)`,
  which stamps the `meeting_voice` capability proof only when this is true
  (task 01a06f53).

  `true` for the literal `"spoken"` and nothing else. There is deliberately
  no default to it: a bare receipt carrying no `status` at all reads as
  `"unknown"` and is NOT spoken, because both callers' true-branches assert
  something to a human — one posts text into the meeting, the other turns a
  capability cell green — and an absent field is not evidence for either.

  A `"failed"` ack is still evidence the worker is alive and running this
  code path. That is what `Platform.Federation.RuntimePresence.touch/1` and
  the unconditional audit emits in `record_agent_say_ack/2` are for; it is
  not evidence that the room heard anything.
  """
  @spec say_ack_spoken?(map()) :: boolean()
  def say_ack_spoken?(payload) when is_map(payload), do: say_ack_status(payload) == "spoken"

  # Normalised exactly once. `to_string/1` because a runtime may send a
  # non-binary, and `trim/1` because `"spoken "` is a worker typo and not a
  # different outcome.
  defp say_ack_status(payload) do
    payload |> Map.get("status", "unknown") |> to_string() |> String.trim()
  end

  @doc """
  Record a runtime's receipt for a `meeting_say` dispatch.

  Called from `PlatformWeb.RuntimeChannel.handle_in("meeting_say_ack", ...)`
  with the raw string-keyed payload. `status` is `"spoken"` or `"failed"`
  from a well-behaved worker; an absent or unrecognised status is relayed
  verbatim (absent as `"unknown"`) and is treated as not-spoken.

  ## The ownership gate runs first

  Both audit emits — `[:platform, :meetings, :agent_say_ack]` and
  `Platform.Meetings.SayTelemetry.ack/5`'s `[:platform, :meetings, :say,
  :ack]` — fire for EVERY ack, including a refused one, and are emitted
  before anything is decided: they are the audit trail for exactly the
  forgery described below, and an event that only fired on the accepted path
  could not evidence one.

  Then the `SayRegistry` entry is resolved, and that resolution gates
  everything after it:

    * **The acking agent owns the utterance, or the id is a registry MISS.**
      The ack is relayed to whoever is waiting in `say/4`, on
      `"meetings:say:<utterance_id>"` — a `"failed"` receipt is exactly what
      the waiting caller needs to hear, and a miss (an id this node never
      dispatched, or one past the registry ttl) has no owner to check
      against, so it keeps relaying. That carve-out is load-bearing: it is
      the path the `no_ack` and late-ack cases run through. On `"spoken"`
      ONLY, the text core dispatched is posted into the room's chat space as
      the agent, so the transcript shows what was said. That row's
      `metadata["spoken_at"]` is the utterance's DISPATCH time, not its
      insert time, so a late ack does not reorder the meeting (task 01a07401
      stage 1); `metadata["spoken_at_source"]` records that it is dispatch
      time and not a worker-reported playback start.

    * **The entry EXISTS and was dispatched for a DIFFERENT agent.** Nothing
      is relayed and nothing is posted; the refusal is logged at `info`
      naming both agent ids and the utterance id, and `:ok` comes back. This
      is the honesty half of the guard (task 01a066af stage 2). The check on
      the posting path below already refused to WRITE such an ack, but the
      relay above it used to be unconditional, so a runtime authenticated as
      agent B holding agent A's `utterance_id` could make A's in-flight
      `say/4` return `status: "spoken"` while nothing was spoken and nothing
      posted, with no way for A to tell. A waiter must never be told a thing
      the registry is about to refuse.

  ## What does NOT post

  `"failed"` — nothing was said. A registry miss — the id was never
  dispatched by this node, or has expired; a forged or replayed ack finds no
  text and writes nothing (it is still relayed, see above). An `agent_id`
  mismatch — the acking runtime is not the agent that spoke; another runtime
  cannot cause a post under a different agent's name, and as of this stage
  cannot satisfy that agent's waiter either. And an agent that is in the
  call but is not a chat participant of the space (`authorize_writer/2`
  refuses) — the voice went out, but there is no participant row to post as,
  so the miss is logged rather than forged. Each of those is logged at
  `info` with the id, and none of them raises: an ack is a receipt, not a
  command.

  Returns `:ok` always.
  """
  @spec record_agent_say_ack(binary() | nil, map()) :: :ok
  def record_agent_say_ack(agent_id, %{"utterance_id" => utterance_id} = payload)
      when is_binary(utterance_id) do
    room_name = Map.get(payload, "room_name")

    # No default to "spoken". The join ack defaults an absent status to its
    # success token because the failure there is visible and retryable; here
    # the success branch POSTS TEXT TO CHAT, so an ack that does not say
    # "spoken" must not be read as one. Anything but the literal token is
    # relayed to the caller as-is and posts nothing.
    status = say_ack_status(payload)

    ack = %{
      status: status,
      duration_s: Map.get(payload, "duration_s"),
      error: Map.get(payload, "error"),
      room_name: room_name
    }

    # BOTH audit emits are unconditional and deliberately sit above the
    # ownership gate: a refused ack is the one an audit most wants to see,
    # and an event that only fired on the accepted path could not evidence
    # a forgery. `status` is handed to `SayTelemetry` verbatim (task
    # 01a07400 stage 1) — the row records what the runtime said, not what
    # this function concluded about it.
    :telemetry.execute(
      [:platform, :meetings, :agent_say_ack],
      %{system_time: System.system_time()},
      %{agent_id: agent_id, room_name: room_name, status: status}
    )

    SayTelemetry.ack(utterance_id, agent_id, room_name, status, ack.duration_s)

    # Resolved BEFORE the relay, not after it. See the "ownership gate"
    # note above: a nil entry is a MISS and still relays.
    case SayRegistry.get(utterance_id) do
      %{agent_id: owner} when owner != agent_id ->
        Logger.info(
          "[Meetings] meeting_say_ack status=#{status} utterance=#{utterance_id} " <>
            "acked by agent=#{inspect(agent_id)} but dispatched for agent=#{owner} " <>
            "— refused, not relayed to the caller and not posted"
        )

        :ok

      _owned_or_unknown ->
        Phoenix.PubSub.broadcast(
          Platform.PubSub,
          say_ack_topic(utterance_id),
          {:meeting_say_ack, utterance_id, ack}
        )

        SpeakingWindow.acked(agent_id, utterance_id)

        if say_ack_spoken?(payload) do
          # The ownership check inside is now unreachable for a registered
          # id — the gate above caught it. It stays as the guard on the
          # WRITE, so a future caller of this function cannot post under
          # another agent's name by skipping the gate.
          post_spoken_utterance(agent_id, utterance_id)
        else
          Logger.info(
            "[Meetings] meeting_say_ack status=#{status} utterance=#{utterance_id} " <>
              "agent=#{inspect(agent_id)} error=#{inspect(ack.error)} — not posted"
          )
        end

        :ok
    end
  end

  def record_agent_say_ack(_agent_id, _payload), do: :ok

  defp post_spoken_utterance(agent_id, utterance_id) do
    case SayRegistry.get(utterance_id) do
      nil ->
        Logger.info(
          "[Meetings] meeting_say_ack spoken for unknown utterance=#{utterance_id} " <>
            "agent=#{inspect(agent_id)} — not posted"
        )

      %{agent_id: owner} when owner != agent_id ->
        Logger.info(
          "[Meetings] meeting_say_ack spoken utterance=#{utterance_id} acked by " <>
            "agent=#{inspect(agent_id)} but dispatched for agent=#{owner} — not posted"
        )

      %{text: text, space_id: space_id, room_name: room_name, dispatched_at: dispatched_at} ->
        # Consumed on the first matching ack so a replay cannot post twice.
        SayRegistry.delete(utterance_id)

        # ── The ordering key ────────────────────────────────────────────
        #
        # `inserted_at` on this row is when the ACK came back, which can be
        # seconds or (via the registry's 5-minute back-fill window) minutes
        # after the line was actually said. Sorting a meeting's chat by it
        # puts a slowly-acked agent line after everything that was said
        # while it was in flight. So the row also carries `spoken_at`, and
        # that is what a reader should order agent speech by.
        #
        # `spoken_at` HERE IS AN APPROXIMATION, DELIBERATELY CHOSEN:
        # it is `SayRegistry`'s `dispatched_at`, the wall clock at which
        # core handed the utterance to the agent's runtime — NOT when the
        # runtime began playing it. The truthful value is playback start,
        # and only the voice worker knows it; today the worker does not
        # report one, and teaching it to is out of scope for this task.
        # Dispatch time is available with no worker change and is wrong in
        # one direction only, by the runtime's TTS latency (well under a
        # second), which is far smaller than the ack skew it fixes.
        #
        # `spoken_at_source` says which of the two this is, so the day the
        # worker starts reporting playback start the key keeps its name and
        # only the source flips — and until then nothing downstream can
        # mistake an estimate for a measurement.
        with {:ok, participant} <- SpaceAccess.authorize_writer(space_id, {:agent, agent_id}),
             {:ok, _msg} <-
               Chat.post_message(%{
                 space_id: space_id,
                 participant_id: participant.id,
                 content_type: "text",
                 content: text,
                 metadata: %{
                   "source" => "meetings.say",
                   "utterance_id" => utterance_id,
                   "room_name" => room_name,
                   "spoken_at" => DateTime.to_iso8601(dispatched_at),
                   "spoken_at_source" => "dispatch"
                 }
               }) do
          # Task 01a07400 stage 1. Emitted here, not at the function head,
          # so `:posted` means the chat row committed — the four ways a
          # "spoken" ack posts nothing must not look like a post.
          SayTelemetry.posted(utterance_id, agent_id, room_name)
          :ok
        else
          {:error, reason} ->
            Logger.info(
              "[Meetings] meeting_say spoken but not posted utterance=#{utterance_id} " <>
                "agent=#{agent_id} space=#{space_id}: #{inspect(reason)}"
            )
        end
    end

    :ok
  end

  @doc """
  Deliver one persisted transcript segment to the BRAIN runtime of every
  agent currently seated in the transcript's room (task 01a06672 stage 1).

  Called from `append_segment/2`'s success branch — the single persist
  point, so both the meeting-agent controller and the LiveKit webhook are
  covered without either knowing about it. Only segments with
  `segment["final"] == true` are delivered; interim segments are persisted
  as before and never leave the database. The frame is an
  `Endpoint.broadcast/3` of event `"meeting_transcript"` on the agent's
  runtime topic, the same channel `meeting_join` and intents ride, so a
  brain that is connected receives it with nothing new to subscribe to.

  ## Which runtime

  `IntentRuntimeAdapter.resolve_target/1` — `agent.runtime_id`, the brain.
  Deliberately NOT `resolve_voice_target/1` / `meeting_join_topic/1`: those
  pick the voice worker row, which speaks and must receive nothing here.
  A hearing brain and a speaking mouth are different rows since 01a06686.

  ## Who is excluded

    * The speaker itself: a segment whose `participant_identity` is
      `"agent:<slug>"` (the identity `generate_agent_token/3` mints) or
      `"agent:<uuid>"` (the identity a LiveKit-dispatched worker is told to
      join under, task 01a1117f) for the agent in question, or equals the
      LiveKit identity stamped on that agent's own participant row (a
      legacy `agent-AJ_…` worker folded onto it). String compare on
      purpose — `parse_identity/1` casts the suffix as a UUID and answers
      `:unknown` for a slug.
    * Participants with `left_at` set (`active_participants/1`).
    * Human participants — only rows with an `agent_id` are recipients.

  ## Never fails the append

  Returns `{:ok, %{delivered: [agent_id], skipped: [{agent_id, reason}]}}`
  in every case. An agent without a linked runtime is
  `{agent_id, :no_runtime}` in `skipped` and logged at `:info`; a room the
  transcript's `room_id` no longer names yields empty lists. Any exception
  is caught, logged, and reported as empty lists: the segment is already
  on disk and an unreachable brain must not turn that into a 500 for the
  transcriber.

  Payload keys (all present; string or nil): `room_name`, `meeting_id`,
  `segment_id`, `text`, `participant_identity`, `speaker_name`,
  `speaker_kind` (`"agent"` | `"human"`, guests are human), `spoken_at`
  (ISO8601 UTC of the append). See docs/contracts/meeting-transcript-frame.md.
  """
  @spec deliver_transcript_segment(Transcript.t(), map()) ::
          {:ok, %{delivered: [binary()], skipped: [{binary(), atom()}]}}
  def deliver_transcript_segment(%Transcript{} = transcript, segment) when is_map(segment) do
    if segment["final"] == true do
      # Stage 2: a final human segment is the room's `last_human_segment_at`
      # for `say/4`'s agent-chain rule. Noted before the fan-out and
      # regardless of whether the room row still resolves, so a human
      # speaking always re-opens the floor.
      unless agent_identity?(segment["participant_identity"]) do
        SayRegistry.note_human_segment(transcript.room_id, System.monotonic_time(:millisecond))
      end

      do_deliver_transcript_segment(transcript, segment)
    else
      {:ok, %{delivered: [], skipped: []}}
    end
  rescue
    error ->
      Logger.error(
        "[Meetings] meeting_transcript delivery crashed room=#{transcript.room_id} " <>
          "segment=#{inspect(segment["id"])}: #{Exception.message(error)}"
      )

      {:ok, %{delivered: [], skipped: []}}
  end

  # Every identity an agent's own speech can arrive under. See the
  # "Who is excluded" section of `deliver_transcript_segment/2`'s @doc.
  defp own_speech?(speaker_identity, %Agent{} = agent, %Participant{} = participant)
       when is_binary(speaker_identity) do
    speaker_identity == "agent:#{agent.slug}" or
      speaker_identity == "agent:#{agent.id}" or
      speaker_identity == participant_identity(participant)
  end

  defp own_speech?(_speaker_identity, _agent, _participant), do: false

  defp do_deliver_transcript_segment(%Transcript{} = transcript, segment) do
    # `Transcript.room_id` is the LiveKit room NAME; `Participant.room_id`
    # is the Room UUID. Resolve the row first, then read its roster.
    case get_room_by_name(transcript.room_id) do
      nil ->
        {:ok, %{delivered: [], skipped: []}}

      %Room{} = room ->
        payload = transcript_frame_payload(transcript, segment)
        speaker_identity = segment["participant_identity"]

        {delivered, skipped} =
          room.id
          |> active_participants()
          |> Enum.filter(&(not is_nil(&1.agent_id) and match?(%Agent{}, &1.agent)))
          |> Enum.uniq_by(& &1.agent_id)
          |> Enum.reduce({[], []}, fn %Participant{agent: %Agent{} = agent} = participant,
                                      {ok, skip} ->
            cond do
              # Self-exclusion (string compare, see the @doc).
              own_speech?(speaker_identity, agent, participant) ->
                {ok, [{agent.id, :own_speech} | skip]}

              true ->
                case IntentRuntimeAdapter.resolve_target(agent) do
                  {:ok, %{topic: topic, runtime_id: runtime_id}} ->
                    # NO `RuntimePresence.prove(_, "meeting_transcript")` here,
                    # and that omission is load-bearing. This is a frame core
                    # SENT. Whether the plugin on the far end has the
                    # `meeting_transcript` listener at all (it was added in
                    # `63229eb`; a build one commit earlier drops the frame in
                    # silence) is precisely the unknown, and a broadcast core
                    # made cannot answer it. Recording a proof here would
                    # report every runtime as able to hear meetings — the
                    # inversion this whole mechanism exists to remove.
                    #
                    # There is no inbound transcript ack frame today, so the
                    # `meeting_transcript` cell honestly reads `never`. That is
                    # not a stub: it is the literal record of what core has
                    # observed. Adding a plugin-side ack is a
                    # `claude-code-suite-channel` change.
                    :ok = PlatformWeb.Endpoint.broadcast(topic, "meeting_transcript", payload)
                    # Task 01a07400 stage 2, one emit per RECIPIENT. Means
                    # core sent the frame, not that anything heard it — the
                    # same limit the paragraph above draws.
                    TranscriptTelemetry.delivered(payload, agent.id)
                    maybe_mark_heard(payload.meeting_id, agent.id, runtime_id)
                    {[agent.id | ok], skip}

                  {:error, reason} ->
                    Logger.info(
                      "[Meetings] meeting_transcript skipped agent=#{agent.slug} " <>
                        "room=#{transcript.room_id}: #{inspect(reason)}"
                    )

                    {ok, [{agent.id, reason} | skip]}
                end
            end
          end)

        {:ok, %{delivered: Enum.reverse(delivered), skipped: Enum.reverse(skipped)}}
    end
  end

  # `:heard` (task 01a06e07 stage 2), broadcast from the exact point that
  # already knows a segment reached this agent's brain runtime — see
  # `AgentActivity`'s moduledoc for the decay and honesty-limit contract.
  #
  # Gated on presence, not merely on the resolve above succeeding:
  # `resolve_target/1` names a topic whether or not anything is listening
  # on it, and `Phoenix.Endpoint.broadcast/3` returns `:ok` into an empty
  # one. `RuntimePresence.online?/1` is the same in-memory check
  # `resolve_voice_target/1` uses for its own presence gate — no DB call,
  # no `prove/2`, no write to any runtime's `proven` map.
  #
  # `meeting_id` is `nil` whenever the space has no live `meetings` row
  # (a bare LiveKit room with a transcript but no meeting entity). There
  # is no shell topic to broadcast on in that case, so this is a silent
  # no-op rather than a call `AgentActivity.broadcast/4` would reject —
  # `deliver_transcript_segment/2` must never fail the append over a
  # signal that is, at most, a UI nicety.
  defp maybe_mark_heard(meeting_id, agent_id, runtime_id) when is_binary(meeting_id) do
    if RuntimePresence.online?(runtime_id) do
      AgentActivity.broadcast(meeting_id, :heard, agent_id, true)
    end

    :ok
  end

  defp maybe_mark_heard(_meeting_id, _agent_id, _runtime_id), do: :ok

  defp transcript_frame_payload(%Transcript{} = transcript, segment) do
    identity = segment["participant_identity"]

    %{
      room_name: transcript.room_id,
      meeting_id: meeting_id_for_space(transcript.space_id, transcript.started_at),
      segment_id: segment["id"],
      text: segment["text"],
      participant_identity: identity,
      speaker_name: segment["speaker_name"],
      speaker_kind: if(agent_identity?(identity), do: "agent", else: "human"),
      spoken_at: segment["spoken_at"] || DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  # ── Agent Meeting Participation ──────────────────────────────────

  @doc """
  Invite an agent to join a meeting room.

  Authorizes `inviting_user` as a writer of the room's space, records the
  agent as a participant, and dispatches a `meeting_join` signal to the
  agent's runtime.

  ## Authorization

  `Platform.Chat.SpaceAccess.authorize_writer/2` — the repo's single
  space-write choke point, composed HERE rather than in the LiveView for the
  reason that module's moduledoc gives: a guard in the handler protects one
  caller, a guard in the context protects every caller not yet written. This
  function had no caller at all until task 01a04c2f, so the check and the
  first call site arrive together and no caller predates it.

  `inviting_user` accepts anything `SpaceAccess` normalises — a
  `%Platform.Accounts.User{}` (what a LiveView holds), `{:user, id}` or
  `{:agent, id}`. Anything else, `nil` included, is no principal and DENIES;
  the parameter was previously ignored outright.

  The pre-flight `generate_agent_token/2` whose result is discarded is
  deliberate and predates this change: it fails the invite BEFORE a
  participant row is written when LiveKit is unconfigured, so a meeting
  cannot acquire a roster entry for an agent that could never be dispatched.
  `dispatch_meeting_join/3` mints the token actually sent.

  ## An agent with no runtime is refused, for that same reason

  `meeting_join_topic/1` is pre-flighted alongside the token, and for the
  identical argument: an agent with no linked `AgentRuntime` has nothing
  listening on any topic, so it "could never be dispatched" in exactly the
  sense the LiveKit pre-flight already guards against. Writing a
  `meeting_participants` row for it would put a name on the roster that can
  never speak, and — because the row makes the agent no longer *invitable*
  — would remove the control that is the only way to try again. So
  `{:error, :no_runtime}` is returned before any row is written.

  Since task 01a06686 the pre-flight goes through `resolve_voice_target/1`,
  which can also answer `{:error, :voice_runtime_offline}` — a runtime
  declared voice, but none of those is connected. That is returned AS IS,
  not folded into `:no_runtime`: the two call for different remedies (start
  the voice worker vs. link a runtime at all), and
  `PlatformWeb.MeetingLive` shows a different sentence for each.

  The double resolution (here and again inside `dispatch_meeting_join/3`)
  is deliberate and follows the precedent
  `IntentRuntimeAdapter`'s moduledoc sets for the same shape of problem: it
  is one extra `Repo.get/2` on a human-speed path, and it keeps
  `dispatch_meeting_join/3` a self-contained function that every other
  caller can use without knowing to pre-resolve.

  ## A second invite reuses the first invite's row (01a04e0f)

  The guard above stops short of the case that actually hurt: an agent
  whose runtime resolves but whose voice worker is not connected. Nothing
  is listening on the topic, `Phoenix.Endpoint.broadcast/3` returns `:ok`
  anyway, and the invite is lost — a failure that is not detectable here,
  at broadcast time, or anywhere else on this path. Retrying is therefore
  the only recovery, and `PlatformWeb.MeetingLive` now keeps offering the
  control until the agent actually publishes into the room.

  So this function must be safe to call twice. `participant_joined/2` is a
  plain insert, so it is called only when no active row exists for this
  room + agent; a retry reuses the row it already wrote and re-dispatches.
  Same find-or-reuse shape, and the same reason, as
  `upsert_live_participant/2`: one stable row per participant, not one per
  delivery attempt.
  """
  @spec invite_agent(Room.t(), Agent.t(), SpaceAccess.actor()) ::
          {:ok, Participant.t()} | {:error, term()}
  def invite_agent(%Room{} = room, %Agent{} = agent, inviting_user) do
    do_invite_agent(room, agent, inviting_user, %{})
  end

  @doc """
  `invite_agent/3` with dispatch options (task 01a1557a-eab7, the Voice tab).

    * `:mode` — a string the worker reads from the job metadata as
      `"mode"`; `Platform.Meetings.VoiceSession` passes `"voice_1to1"`.
    * `:voice_context` — `%{"kind" => "space", "id" => _, "name" => _}` or
      `nil`, read by the worker as `"voice_context"`.

  Both keys are written into the dispatch metadata ONLY by this arity, so a
  `/3` caller's metadata is byte-identical to what it was before this
  function existed. Everything else (writer gate, reachability, roster row)
  is the same path as `/3`.
  """
  @spec invite_agent(Room.t(), Agent.t(), SpaceAccess.actor(), keyword()) ::
          {:ok, Participant.t()} | {:error, term()}
  def invite_agent(%Room{} = room, %Agent{} = agent, inviting_user, opts) when is_list(opts) do
    extra = %{
      mode: Keyword.get(opts, :mode),
      voice_context: Keyword.get(opts, :voice_context),
      cohost_profile: Keyword.get(opts, :cohost_profile)
    }

    do_invite_agent(room, agent, inviting_user, extra)
  end

  defp do_invite_agent(room, agent, inviting_user, extra) do
    # `can_join_call/2` (task 01a23353): a chat-only agent or the meetings
    # sender agent is refused here, before any roster row or dispatch; every
    # other agent gets `voice_reachable?/1`'s answer unchanged.
    with {:ok, _writer} <- SpaceAccess.authorize_writer(room.space_id, inviting_user),
         :ok <- Platform.Meetings.AgentCapabilities.can_join_call(agent),
         {:ok, _token} <-
           generate_agent_token(agent, room.livekit_room_name),
         {:ok, participant} <- invite_participant_row(room, agent) do
      # Dispatch to agent runtime
      dispatch_meeting_join(
        agent,
        room.livekit_room_name,
        Map.merge(
          %{
            space_id: room.space_id,
            human_identity: human_identity_from_actor(inviting_user),
            agent_roster: agent_roster_for_room(room.id, agent.id)
          },
          extra
        )
      )

      {:ok, participant}
    end
  end

  # The LiveKit participant identity `invite_agent/3`'s human inviter would
  # hold in this room, in the same `"user:<uuid>"` shape `parse_identity/1`
  # reads back (`press_identity/1` in `PlatformWeb.MeetingLive` mints the
  # exact same string for the socket's own owner). Threaded through
  # `dispatch_meeting_join/3`'s metadata so the livekit-agents worker can
  # pin its `AgentSession` to THIS participant instead of accepting
  # whichever remote participant it happens to observe first — the failure
  # mode a live test run hit when two agents were invited
  # within milliseconds of each other and the second worker linked to the
  # first agent's own room participant instead of the human.
  #
  # `nil` (never raises) for an actor this can't resolve to a human — e.g.
  # `{:agent, id}` when one agent invites another on a human's behalf. The
  # worker's default behavior (link to the first accepted participant) is
  # the correct fallback there: there may be no single human to pin to.
  @spec human_identity_from_actor(SpaceAccess.actor()) :: String.t() | nil
  defp human_identity_from_actor({:user, id}) when is_binary(id), do: "user:#{id}"
  defp human_identity_from_actor(%{id: id}) when is_binary(id), do: "user:#{id}"
  defp human_identity_from_actor(_), do: nil

  # `meeting_join_topic/1`'s pre-flight, widened to also accept the task
  # 01a0d4a0 LiveKit Agent Dispatch fallback `dispatch_meeting_join/3` uses
  # — otherwise `invite_agent/3` would refuse with `:voice_runtime_offline`
  # before ever reaching the dispatch that would have worked. Deliberately
  # NOT folded into `meeting_join_topic/1` itself: that function is also
  # `say/4`'s pre-flight, and `say/4` broadcasts on a `RuntimeChannel` topic
  # with no LiveKit-Agent-Dispatch equivalent — a livekit-agents job process
  # cannot receive it either way, so widening `meeting_join_topic/1` would
  # let `say/4` report success into a void. Every runtime that has not
  # declared the opt-in key is unaffected: `livekit_dispatch_target/1` finds
  # nothing for it and the original `:voice_runtime_offline` is returned.
  #
  # Public as `voice_reachable?/1` (task 01a1557a-eab7) so the Voice tab's
  # partner list asks the SAME question `invite_agent/3` refuses on.
  @doc false
  @spec voice_reachable?(Agent.t()) :: :ok | {:error, :no_runtime | :voice_runtime_offline}
  def voice_reachable?(agent) do
    case meeting_join_topic(agent) do
      {:ok, _topic} ->
        :ok

      {:error, :voice_runtime_offline} = offline_error ->
        case livekit_dispatch_target(agent) do
          {:ok, _target} -> :ok
          {:error, :no_livekit_dispatch_target} -> offline_error
        end

      {:error, _reason} = error ->
        error
    end
  end

  # Find-or-insert the invited agent's roster row. Deliberately writes no
  # `metadata` — `metadata["identity"]` is what `upsert_live_participant/2`
  # stamps when a worker really publishes into the LiveKit room, and
  # `PlatformWeb.MeetingLive` reads its absence as "invited, never arrived".
  # Putting anything identity-shaped here would make a dispatch nobody
  # received look exactly like a join, which is the defect 01a04e0f is about.
  defp invite_participant_row(%Room{} = room, %Agent{} = agent) do
    case find_active_participant(room.id, %{agent_id: agent.id}, agent.name) do
      %Participant{} = existing -> {:ok, existing}
      nil -> participant_joined(room, %{display_name: agent.name, agent_id: agent.id})
    end
  end

  @doc """
  The capability a client must declare to be offered a seat in a call.

  Matches the string `Platform.Meetings.IntentRuntimeAdapter` dispatches
  against and that `burrow-voice-worker` sends in its join payload. It is a
  plain string on purpose: `RuntimeChannel` deliberately keeps `features` an
  open set rather than a server-side allowlist, so a new client capability
  must not need a core deploy before it can be reported.
  """
  @voice_feature "meeting_voice"
  def voice_feature, do: @voice_feature

  @doc """
  Whether this agent's runtime can join a LiveKit room: `:capable`,
  `:incapable`, or `:unknown`.

  ## Three values, because two would throw away the distinction core paid for

  `PlatformWeb.RuntimeChannel.persist_client_info/2` writes `features` on
  every declared join, INCLUDING as `[]`, and its `declared?` gate skips the
  write entirely for a client that sends no `client_info` at all. Its own
  comment says why: so *"never told us"* stays distinguishable from *"told us
  it lacks the feature"*. Collapsing this to a boolean would discard that at
  the first consumer.

  The two answers differ in what they license:

  - `:incapable` is **positive evidence**. The client declared its features
    and voice was not among them. Excluding it from the invite list removes a
    control that could only ever have failed.
  - `:unknown` is **absence of evidence** — a legacy bridge, or a client that
    has not reconnected since the field existed. It is still offered. Hiding a
    client we have never heard from would be the same defect as task 01a0554f
    in a new place: a thing the user cannot see, cannot try, and gets no
    reason for. Since that task the failing ack reports itself, so an
    optimistic offer here is recoverable rather than a dead end.

  ## An agent with no linked runtime is `:unknown`, not `:incapable`

  Tempting to call it incapable — `dispatch_meeting_join/3` refuses it with
  `{:error, :no_runtime}`, so a join cannot land. But this function answers
  *what has this client declared about itself*, and an agent with no runtime
  has declared nothing. The two failures also differ in kind, which is the
  part that matters to whoever is looking at the screen:

  - **no runtime** is transient and actionable. The runtime can reconnect a
    second later, and `PlatformWeb.MeetingLive` already flashes *"That agent
    has no connected runtime, so it cannot join the meeting."* — added by task
    01a04f31 precisely because it is the one failure a human can do something
    about. Hiding the control would take that message away.
  - **declared without voice** is a property of the build that is running. No
    amount of waiting changes it, and there is nothing to tell the user
    except that the control was never real.

  So this returns `:unknown` and the no-runtime path keeps its own, better
  error.

  ## Why this is computed over a SET of runtimes (task 01a06686)

  An agent's brain and its mouth are separate rows now. The bridge that
  answers dispatches (`agent.runtime_id`) and the voice worker that joins a
  LiveKit room are different processes, so `Federation.register_voice_runtime/3`
  gives the voice worker its own `agent_runtimes` row. Each process declares
  only its own `client_info.features`, which means the brain row honestly says
  `[]` and the voice row honestly says `["meeting_voice"]`. Reading only the
  brain row — which is what `Federation.get_runtime_for_agent/1` returns —
  would report `:incapable` for an agent that can in fact join, and it would
  do so precisely when the brain reconnected AFTER the voice worker. So the
  answer is folded over `Federation.runtimes_for_agent/1`: `:capable` if any
  row declares voice; else `:incapable` if any row declared a feature list
  without it; else `:unknown`. A single legacy row that carries both roles
  still reads exactly as before.
  """
  @spec join_capability(Agent.t()) :: :capable | :incapable | :unknown
  def join_capability(%Agent{} = agent) do
    agent
    |> Federation.runtimes_for_agent()
    |> Enum.map(fn %AgentRuntime{metadata: metadata} -> capability_from_metadata(metadata) end)
    |> fold_capabilities()
  end

  def join_capability(_other), do: :unknown

  # Read through `metadata["client_info"]["features"]`, the shape
  # `persist_client_info/2` writes. A `client_info` that exists but carries no
  # `features` key is treated as undeclared rather than empty: only a list
  # that is actually present is evidence about what the client can do.
  #
  # The read itself is `Federation.declared_features/1` (task 01a0db5f), the
  # one reader the play module's host discovery shares.
  defp capability_from_metadata(metadata) do
    case Federation.declared_features(metadata) do
      features when is_list(features) ->
        if @voice_feature in features, do: :capable, else: :incapable

      :undeclared ->
        :unknown
    end
  end

  # Positive evidence beats negative evidence beats no evidence: one row that
  # can do it is enough, one row that declared it cannot outranks silence.
  defp fold_capabilities(capabilities) do
    cond do
      :capable in capabilities -> :capable
      :incapable in capabilities -> :incapable
      true -> :unknown
    end
  end

  # ── LiveKit Agent Dispatch capability (task 01a0d4a0) ────────────────────
  #
  # A livekit-agents worker (`services/meeting-voice-agent`, for example)
  # never opens a `RuntimeChannel` socket: LiveKit's own Agent Dispatch API
  # pushes a job TO a registered worker by `agent_name` rather than waiting
  # for the worker to dial Core, so `RuntimePresence.online?/1` can never
  # observe one and `resolve_voice_target/1` (left entirely unchanged by
  # this section) answers `:voice_runtime_offline` for it forever.
  #
  # A runtime opts in to a DIFFERENT routing path by declaring a non-empty
  # `metadata["client_info"]["livekit_agent_name"]` string — explicit data
  # on the row, sibling to the `"meeting_voice"` feature flag
  # `capability_from_metadata/1` already reads. This is consulted ONLY as a
  # fallback, from `dispatch_meeting_join/3` and `voice_reachable?/1`,
  # after `resolve_voice_target/1` has already answered
  # `:voice_runtime_offline` — a runtime that never declares this key never
  # reaches this code, so its behaviour is unchanged by this task.

  # The first voice-capable row (per `capability_from_metadata/1`) that also
  # declares a LiveKit `agent_name`. Rows come brain-first from
  # `runtimes_for_agent/1`, matching `resolve_voice_target/1`'s own order of
  # preference.
  #
  # Public (not `defp`) since task 01a0e47c stage 2: `ask_floor_window_signal/3`
  # uses this exact resolution to decide whether a claimed/released agent is
  # the ONE Python service that listens for an ask-floor LiveKit signal at
  # all — every other roster agent (text-only, or RuntimeChannel-based
  # voice) has no target here and the signal call is a no-op for it.
  @spec livekit_dispatch_target(Agent.t()) ::
          {:ok,
           %{
             agent: Agent.t(),
             runtime: AgentRuntime.t(),
             runtime_id: String.t(),
             livekit_agent_name: String.t()
           }}
          | {:error, :no_livekit_dispatch_target}
  def livekit_dispatch_target(%Agent{} = agent) do
    agent
    |> Federation.runtimes_for_agent()
    |> Enum.find_value(fn %AgentRuntime{runtime_id: runtime_id, metadata: metadata} = runtime ->
      with true <- is_binary(runtime_id),
           :capable <- capability_from_metadata(metadata),
           agent_name when is_binary(agent_name) <- livekit_dispatch_agent_name(metadata) do
        %{agent: agent, runtime: runtime, runtime_id: runtime_id, livekit_agent_name: agent_name}
      else
        _ -> nil
      end
    end)
    |> case do
      nil -> {:error, :no_livekit_dispatch_target}
      %{} = target -> {:ok, target}
    end
  end

  # Read through the same `metadata["client_info"]` shape
  # `capability_from_metadata/1` reads `features` from. `nil` unless the
  # value is a genuinely non-empty string — an empty string could never be a
  # real LiveKit `agent_name` and is treated as "not declared".
  defp livekit_dispatch_agent_name(metadata) when is_map(metadata) do
    with %{} = client_info <- Map.get(metadata, "client_info"),
         name when is_binary(name) and name != "" <- Map.get(client_info, "livekit_agent_name") do
      name
    else
      _ -> nil
    end
  end

  defp livekit_dispatch_agent_name(_), do: nil

  @doc """
  Record a runtime's answer to a `meeting_join` dispatch.

  ## Why this exists: the ack already came back and nothing read it

  `PlatformWeb.RuntimeChannel.handle_in("meeting_join_ack", ...)` logged the
  ack, emitted `[:platform, :meetings, :agent_join_ack]`, and returned
  `{:noreply, socket}`. So when a runtime answered `status: "error"` — as a
  text-only agent with no voice worker does — core *knew* the join had failed
  and the meeting screen went on saying "… is joining the meeting."
  indefinitely. Five test meetings were sat through on the strength of that
  flash (task 01a0554f).

  This is a different defect from the silent ones around it. The corrective
  signal was not missing, it was **unconsumed**. So the fix is not another
  detector: it is reading the receipt that already arrives.

  ## Only a FAILING ack is surfaced

  A `"joined"` ack means the worker accepted the dispatch, NOT that it
  published into the LiveKit room — those come apart exactly the way
  `invite_participant_row/2` documents. Arrival is already evidenced by
  `upsert_live_participant/2` stamping `metadata["identity"]`, which is what
  `PlatformWeb.MeetingLive.pending_invite_agent_ids/1` reads. Broadcasting a
  success here would let an accepted-but-never-arrived join render as arrival
  and re-open 01a04e0f from the other side.

  So: failure is news, success is not.

  ## The roster row is deliberately left in place

  A failed join does not remove the participant row `invite_agent/3` wrote.
  Retrying is the documented recovery for a lost dispatch, `invite_agent/3`
  is safe to call twice, and `MeetingLive` keeps offering the control until
  the agent actually publishes. Clearing the row here would take the retry
  away at the moment it is most wanted.

  Returns `:ok` in every case, including an unknown room: an ack for a room
  that has ended is a late receipt, not a caller error.
  """
  @spec record_agent_join_ack(binary() | nil, String.t(), String.t()) :: :ok
  def record_agent_join_ack(agent_id, room_name, status)
      when is_binary(room_name) and is_binary(status) do
    if join_ack_success?(status) do
      :ok
    else
      broadcast_agent_join_failure(agent_id, room_name, status)
    end
  end

  def record_agent_join_ack(_agent_id, _room_name, _status), do: :ok

  # "joined" is the documented success token and the default RuntimeChannel
  # applies when a client omits `status` entirely. Anything else — "error",
  # a client's own spelling of failure, a token added by a future worker — is
  # treated as a failure and shown.
  #
  # That default direction is the deliberate one. An unrecognised token
  # rendering as "could not join" is a visible, retryable wrong answer; the
  # same token silently rendering as success is the defect this function
  # exists to remove.
  defp join_ack_success?(status), do: String.downcase(String.trim(status)) == "joined"

  defp broadcast_agent_join_failure(agent_id, room_name, status) do
    case get_room_by_name(room_name) do
      %Room{} = room ->
        agent = if is_binary(agent_id), do: resolve_agent(agent_id), else: nil

        MeetingsPubSub.broadcast_room(
          room.id,
          {:agent_join_failed,
           %{
             agent_id: agent_id,
             agent_name: (agent && agent.name) || "That agent",
             room_name: room_name,
             status: status
           }}
        )

      nil ->
        Logger.info("[Meetings] meeting_join_ack status=#{status} for unknown room #{room_name}")

        :ok
    end
  end

  @doc """
  Dismiss an agent from a meeting room.

  Records the agent's participant as having left.
  """
  @spec dismiss_agent(Room.t(), binary()) :: {:ok, Participant.t()} | {:error, :not_found}
  def dismiss_agent(%Room{} = room, agent_id) do
    agent = resolve_agent(agent_id)
    name = if agent, do: agent.name, else: "Agent"
    participant_left(room, name)
  end

  # ── Presence Broadcasting (private) ──────────────────────────────────────

  @doc """
  Create an instant room (Meet now, "Start a room now") and seat its
  creator in the room's chat. The one instant-room create path: Calendar's
  Meet now and the meetings list's "Start a room now" (both through
  `PlatformWeb.MeetingLive.start_instant_room/3`) and the app's Meet now
  (`Platform.Mobile.AppEntities.create_meeting/2`) all call it, and each
  keeps only its own success and error display.

  `attrs` are `create_meeting/1`'s and must carry `:created_by_user_id`.
  The create's error is returned unchanged (e.g. `{:error, :project_archived}`
  for a project that is not writable). A seating failure never fails the
  room: the creator can still join, which seats them
  (`Platform.Meetings.Membership.seat_creator/1`).
  """
  @spec create_instant_room(map()) :: {:ok, Meeting.t()} | {:error, term()}
  def create_instant_room(attrs) when is_map(attrs) do
    with {:ok, meeting} <- create_meeting(attrs) do
      _ = Platform.Meetings.Membership.seat_creator(meeting)
      {:ok, meeting}
    end
  end

  @doc """
  Broadcast a presence change for a room.

  Sends `{:meeting_presence, %{room_id, event}}` on the room topic AND
  `{:meeting_presence_summary, %{space_id}}` on the summary topic.
  Also sends a `{:meeting_presence_update, %{space_id, active, count}}`
  on the per-space presence topic.
  """
  @spec broadcast_presence_change(binary(), binary() | nil) :: :ok
  def broadcast_presence_change(_room_id, nil), do: :ok

  def broadcast_presence_change(room_id, space_id) when is_binary(space_id) do
    count = active_participant_count_for_room(room_id)
    active = count > 0

    # Per-space presence topic (ChatLive header)
    MeetingsPubSub.broadcast_presence(
      space_id,
      {:meeting_presence_update, %{space_id: space_id, active: active, count: count}}
    )

    # Global summary topic (sidebar)
    MeetingsPubSub.broadcast_presence_summary(space_id)

    :ok
  end

  def broadcast_presence_change(_room_id, _space_id), do: :ok

  # ── Private helpers ──────────────────────────────────────────────────────

  defp guard_enabled do
    if enabled?(), do: :ok, else: {:error, :meetings_disabled}
  end

  @doc false
  def room_name_for_space(space_id) do
    "space-#{space_id}"
  end

  @doc """
  The inverse of `room_name_for_space/1`: the id of the existing chat space a
  room name was derived from, or `nil` when the name has the wrong shape or
  names no space. Never raises on client-supplied input.
  """
  @spec space_id_for_room_name(term()) :: binary() | nil
  def space_id_for_room_name(name) when is_binary(name) do
    with true <- Regex.match?(@app_room_name_regex, name),
         "space-" <> uuid <- name,
         %Platform.Chat.Space{id: id} <- Platform.Chat.get_space(uuid) do
      id
    else
      _ -> nil
    end
  end

  def space_id_for_room_name(_), do: nil

  # ── What LiveKit itself sees (task 01a06925 stage 3) ─────────────────────
  #
  # The roster is the truth about INTENT: `MeetingHooks.do_join/1` writes the
  # joiner's participant row server-side before the browser has connected,
  # so the page can list a human who is not in the media room at all. The
  # SFU is the truth about MEDIA. Nothing on the page could tell the two
  # apart on 2026-09-03 21:16Z, when an invited agent published into a room
  # LiveKit reported empty while the page showed the inviter present. These
  # two functions let the invite flash say which one holds.

  @doc """
  The participant identities LiveKit reports in `room_name` right now, via
  `RoomService/ListParticipants`. `{:error, :livekit_not_configured}` without
  credentials; any HTTP or transport failure is `{:error, reason}` — this is
  a diagnostic and must never raise into its caller.

  The token carries `roomAdmin` scoped to the room: `ListParticipants`
  refuses the `roomCreate`-only grant `ensure_livekit_room/1` uses, so
  reusing that token would make every answer `:unavailable` on a real
  server. The Req client is injectable through `:livekit_req_client` (a
  `Req.Test` plug in tests), the way `Platform.ExternalAgents` does it.
  """
  @spec list_livekit_participants(String.t()) ::
          {:ok, [String.t()]} | {:error, :livekit_not_configured | term()}
  def list_livekit_participants(room_name) when is_binary(room_name) do
    config = livekit_config()
    url = config[:url]
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(url) or is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      token = room_admin_token(api_key, api_secret, room_name)

      twirp_url =
        url
        |> String.replace_prefix("wss://", "https://")
        |> String.replace_prefix("ws://", "http://")

      case Req.post(livekit_req_client(),
             url: "#{twirp_url}/twirp/livekit.RoomService/ListParticipants",
             json: %{"room" => room_name},
             headers: [{"authorization", "Bearer #{token}"}],
             receive_timeout: 2_000,
             retry: false
           ) do
        {:ok, %{status: 200, body: body}} -> {:ok, participant_identities(body)}
        {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Force `identity` off the LiveKit media room `room_name`, via LiveKit's own
  `RoomService/RemoveParticipant` Twirp RPC (task 01a0e906).

  This is the LOW-LEVEL WIRE CALL and does NO authorization: it will remove
  any identity, human or agent, from any room the configured credentials can
  administer. It has two sanctioned callers. `remove_agent_from_call/3`
  enforces host-only and agent-only before it gets here. The native app's
  move-over (`Platform.Mobile.NativeCall.join/2`, task 01a2ba9f) removes the
  SIGNED-IN person's own identity (`"user:" <> user.id` of the
  authenticated user, never a client-supplied value) from the call they
  just left by answering a ring elsewhere. Do not call this from a
  LiveView, a tool, or anything reachable by a client-supplied identity.

  Built exactly as `list_livekit_participants/1` is: the `roomAdmin` token
  scoped to the room, the injectable `:livekit_req_client`, the ws->http
  scheme rewrite. `:ok` on 200. `{:error, :not_found}` on a 404 or a Twirp
  `not_found` body, which is how LiveKit answers for an identity that is not
  (or no longer) in the room. `{:error, :livekit_not_configured}` without
  credentials; any other HTTP or transport failure is `{:error, reason}`. It
  must never raise into its caller.
  """
  @spec remove_livekit_participant(String.t(), String.t()) ::
          :ok | {:error, :livekit_not_configured | :not_found | term()}
  def remove_livekit_participant(room_name, identity)
      when is_binary(room_name) and is_binary(identity) do
    config = livekit_config()
    url = config[:url]
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(url) or is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      token = room_admin_token(api_key, api_secret, room_name)

      twirp_url =
        url
        |> String.replace_prefix("wss://", "https://")
        |> String.replace_prefix("ws://", "http://")

      case Req.post(livekit_req_client(),
             url: "#{twirp_url}/twirp/livekit.RoomService/RemoveParticipant",
             json: %{"room" => room_name, "identity" => identity},
             headers: [{"authorization", "Bearer #{token}"}],
             receive_timeout: 2_000,
             retry: false
           ) do
        {:ok, %{status: 200}} ->
          :ok

        {:ok, %{status: status, body: body}} ->
          if status == 404 or twirp_not_found?(body),
            do: {:error, :not_found},
            else: {:error, {:http_error, status, body}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  # Twirp reports errors as `{"code": "...", "msg": "..."}`. Req decodes it
  # when LiveKit sends `application/json`; a raw binary body is decoded here.
  defp twirp_not_found?(%{"code" => "not_found"}), do: true

  defp twirp_not_found?(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"code" => "not_found"}} -> true
      _ -> false
    end
  end

  defp twirp_not_found?(_), do: false

  @doc """
  Mute or unmute AGENT's published audio track on the LiveKit media room
  `room_name`, via LiveKit's own `RoomService/MutePublishedTrack` Twirp RPC
  (task 01a0f842 stage 5, canvas 01a0f846-cfb1).

  This is the LOW-LEVEL WIRE CALL and does NO authorization, mirroring
  `remove_livekit_participant/2`'s own contract exactly. Its only sanctioned
  caller is `mute_agent_in_call/4`, which enforces host-only and agent-only
  before it gets here; do not call this from a LiveView, a tool, or
  anything reachable by a client-supplied identity.

  `MutePublishedTrack` addresses a TRACK, not a participant — unlike
  `RemoveParticipant`, it needs the published track's `sid`. This function
  resolves that first via the same `RoomService/ListParticipants` call
  `list_livekit_participants/1` makes (walked one level deeper, into each
  participant's `"tracks"`), then mutes it. `{:error, :no_audio_track}`
  when `identity` has published no audio track at all — nothing to mute,
  most often an agent whose runtime never opened a mic, or one that
  unpublished instead of muting. `{:error, :not_found}` when the identity
  itself is gone from the room. `{:error, :livekit_not_configured}` without
  credentials; any other HTTP or transport failure is `{:error, reason}`.
  Must never raise into its caller.
  """
  @spec mute_livekit_published_track(String.t(), String.t(), boolean()) ::
          :ok | {:error, :livekit_not_configured | :not_found | :no_audio_track | term()}
  def mute_livekit_published_track(room_name, identity, muted?)
      when is_binary(room_name) and is_binary(identity) and is_boolean(muted?) do
    config = livekit_config()
    url = config[:url]
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(url) or is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      token = room_admin_token(api_key, api_secret, room_name)

      twirp_url =
        url
        |> String.replace_prefix("wss://", "https://")
        |> String.replace_prefix("ws://", "http://")

      with {:ok, track_sid} <-
             find_published_audio_track(twirp_url, token, room_name, identity) do
        case Req.post(livekit_req_client(),
               url: "#{twirp_url}/twirp/livekit.RoomService/MutePublishedTrack",
               json: %{
                 "room" => room_name,
                 "identity" => identity,
                 "track_sid" => track_sid,
                 "muted" => muted?
               },
               headers: [{"authorization", "Bearer #{token}"}],
               receive_timeout: 2_000,
               retry: false
             ) do
          {:ok, %{status: 200}} ->
            :ok

          {:ok, %{status: status, body: body}} ->
            if status == 404 or twirp_not_found?(body),
              do: {:error, :not_found},
              else: {:error, {:http_error, status, body}}

          {:error, reason} ->
            {:error, reason}
        end
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  # The `ListParticipants` round trip `mute_livekit_published_track/3` needs
  # before it can call `MutePublishedTrack` — see that function's @doc for
  # why a track sid, not just an identity, is required here.
  defp find_published_audio_track(twirp_url, token, room_name, identity) do
    case Req.post(livekit_req_client(),
           url: "#{twirp_url}/twirp/livekit.RoomService/ListParticipants",
           json: %{"room" => room_name},
           headers: [{"authorization", "Bearer #{token}"}],
           receive_timeout: 2_000,
           retry: false
         ) do
      {:ok, %{status: 200, body: body}} ->
        case audio_track_sid(body, identity) do
          sid when is_binary(sid) -> {:ok, sid}
          nil -> {:error, :no_audio_track}
        end

      {:ok, %{status: status, body: body}} ->
        if status == 404 or twirp_not_found?(body),
          do: {:error, :not_found},
          else: {:error, {:http_error, status, body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # LiveKit reports each participant's published tracks under "tracks",
  # keyed by "type" ("AUDIO" | "VIDEO"). `participant_identities/1` only
  # ever needed the bare identity string; this walks the same decoded body
  # one level deeper to find ONE participant's audio track sid.
  defp audio_track_sid(body, identity) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> audio_track_sid(decoded, identity)
      _ -> nil
    end
  end

  defp audio_track_sid(%{"participants" => list}, identity) when is_list(list) do
    list
    |> Enum.find(fn p -> Map.get(p, "identity") == identity end)
    |> case do
      %{"tracks" => tracks} when is_list(tracks) ->
        tracks
        |> Enum.find(fn t -> Map.get(t, "type") == "AUDIO" end)
        |> case do
          %{"sid" => sid} when is_binary(sid) -> sid
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp audio_track_sid(_body, _identity), do: nil

  @doc """
  Kick an AGENT out of a live meeting (task 01a0e906 stage 2).

  `row_id` is a `meeting_participants` row id (the rail's row id, never a
  client-supplied LiveKit identity). `actor` is the viewer's own
  `Platform.Chat.Participant`, and only the meeting's host may act.

  Every refusal happens before any LiveKit call, in this order:

    1. `{:error, :forbidden}` unless `actor` is a `"user"` chat participant
       whose id is the meeting's `host_participant_id` (re-read from the DB).
       A nil host, a nil actor (a guest) and a non-host are all refused.
    2. `{:error, :not_found}` for a malformed id, a missing row, a row from
       another room, or a row that has already left. `{:error, :not_an_agent}`
       for a human, guest or nil-FK row.
    3. The identity is the one LiveKit reported (`metadata["identity"]`),
       falling back to `"agent:<slug>"`; a `user:`/`guest:` identity is
       `:not_an_agent`.

  Then `remove_livekit_participant/2` runs. `:ok` is outcome `:removed`; a
  LiveKit `:not_found` is outcome `:already_gone` and the row is still
  closed. Any other error is returned and NOTHING is written, so the row
  stays active and the host can retry.

  Closing the row sets `left_at`, which is also the re-entry gate:
  `say/4`'s `ensure_agent_in_room/2` then answers `:not_in_room`. Chat
  space membership is deliberately left alone — this is not
  `Chat.remove_participant/1`, which is durable dismissal. A later
  `invite_agent/3` inserts a fresh active row. A one-line system message
  tells the room; a failed post is logged and never fails the removal.
  """
  @spec remove_agent_from_call(Meeting.t(), binary(), Platform.Chat.Participant.t() | nil) ::
          {:ok, %{participant: Participant.t(), outcome: :removed | :already_gone}}
          | {:error, :forbidden | :not_an_agent | :not_found | :livekit_not_configured | term()}
  def remove_agent_from_call(%Meeting{} = meeting, row_id, actor) do
    with {:ok, meeting} <- reload_meeting(meeting),
         :ok <- authorize_meeting_host(meeting, actor),
         {:ok, room, row} <- resolve_removable_agent_row(meeting, row_id),
         {:ok, identity} <- removable_agent_identity(row),
         {:ok, outcome} <- kick_from_livekit(room, identity) do
      {:ok, updated} =
        row
        |> Participant.changeset(%{left_at: DateTime.utc_now()})
        |> Repo.update()

      MeetingsPubSub.broadcast_room(room.id, {:participant_left, updated})
      broadcast_presence_change(room.id, room.space_id)

      post_agent_removed_to_space(meeting, actor, row)

      {:ok, %{participant: updated, outcome: outcome}}
    end
  end

  defp reload_meeting(%Meeting{id: id}) do
    case Repo.get(Meeting, id) do
      %Meeting{} = meeting -> {:ok, meeting}
      nil -> {:error, :not_found}
    end
  end

  defp authorize_meeting_host(
         %Meeting{host_participant_id: host_id},
         %Platform.Chat.Participant{participant_type: "user", id: actor_id}
       )
       when is_binary(host_id) and actor_id == host_id,
       do: :ok

  defp authorize_meeting_host(_meeting, _actor), do: {:error, :forbidden}

  defp resolve_removable_agent_row(%Meeting{} = meeting, row_id) do
    with true <- Platform.UUID.valid?(row_id),
         %Room{id: room_id} = room <- get_active_room(meeting.chat_space_id),
         %Participant{room_id: ^room_id, left_at: nil} = row <-
           Participant |> Repo.get(row_id) |> Repo.preload(:agent) do
      case row do
        %Participant{agent_id: agent_id, user_id: nil, agent: %Agent{}}
        when is_binary(agent_id) ->
          {:ok, room, row}

        _ ->
          {:error, :not_an_agent}
      end
    else
      _ -> {:error, :not_found}
    end
  end

  defp removable_agent_identity(%Participant{agent: %Agent{} = agent} = row) do
    identity =
      case row.metadata do
        %{"identity" => identity} when is_binary(identity) and identity != "" -> identity
        _ -> "agent:#{agent.slug}"
      end

    case parse_identity(identity) do
      {:user, _} -> {:error, :not_an_agent}
      {:guest, _} -> {:error, :not_an_agent}
      {:companion, _} -> {:error, :not_an_agent}
      _ -> {:ok, identity}
    end
  end

  defp kick_from_livekit(%Room{} = room, identity) do
    case remove_livekit_participant(room.livekit_room_name, identity) do
      :ok -> {:ok, :removed}
      {:error, :not_found} -> {:ok, :already_gone}
      {:error, _reason} = error -> error
    end
  end

  defp post_agent_removed_to_space(%Meeting{} = meeting, actor, %Participant{} = row) do
    host_name = actor.display_name || "The host"
    agent_name = row.agent.name || row.display_name || row.agent.slug

    with {:ok, participant} <-
           Platform.Orchestration.ExecutionSpace.ensure_system_participant(meeting.chat_space_id),
         {:ok, _message} <-
           Chat.post_message(%{
             space_id: meeting.chat_space_id,
             participant_id: participant.id,
             content_type: "system",
             content: "#{host_name} removed #{agent_name}",
             metadata: %{
               "source" => "meeting_agent_removed",
               "agent_id" => row.agent_id,
               "meeting_id" => meeting.id
             }
           }) do
      :ok
    else
      error ->
        Logger.warning(
          "[Meetings] agent removed from meeting=#{meeting.id} but the system message " <>
            "failed to post: #{inspect(error)}"
        )

        :ok
    end
  rescue
    e ->
      Logger.warning(
        "[Meetings] agent removed from meeting=#{meeting.id} but the system message " <>
          "raised: #{Exception.message(e)}"
      )

      :ok
  end

  @doc """
  Mute or unmute an AGENT's published audio in a live meeting (task
  01a0f842 stage 5, canvas 01a0f846-cfb1, item 5 mute half).

  NET-NEW: mirrors `remove_agent_from_call/3`'s shape exactly — same
  refusal order, same row resolution, same identity resolution — but ends
  in `mute_livekit_published_track/3` (`MutePublishedTrack`) rather than
  `remove_livekit_participant/2` (`RemoveParticipant`), and writes no
  `left_at`: muting never removes the row, it only flips `muted_at`.

  Every refusal happens before any LiveKit call, in the same order
  `remove_agent_from_call/3` uses:

    1. `{:error, :forbidden}` unless `actor` is a `"user"` chat participant
       whose id is the meeting's `host_participant_id` (re-read from the DB).
    2. `{:error, :not_found}` for a malformed id, a missing row, a row from
       another room, or a row that has already left. `{:error, :not_an_agent}`
       for a human, guest or nil-FK row.
    3. The identity is the one LiveKit reported (`metadata["identity"]`),
       falling back to `"agent:<slug>"`.

  Then `mute_livekit_published_track/3` runs the real wire call. `muted?`
  is the TARGET state: `true` mutes, `false` unmutes — one function for
  both directions, the same way the row's own toggle button fires a single
  event either way and the caller decides which way to ask. `:ok` outcome
  is `:muted` or `:unmuted` to match.

  `{:error, :no_audio_track}` (nothing published to mute) is NOT given an
  "already gone" reading the way removal's LiveKit `:not_found` is — there
  is no success state for a track that never existed, so this reaches the
  caller as a real failure and the row's button reverts to unmuted. Any
  other error is returned and `muted_at` is left exactly as it was, so the
  host can retry.
  """
  @spec mute_agent_in_call(Meeting.t(), binary(), Platform.Chat.Participant.t() | nil, boolean()) ::
          {:ok, %{participant: Participant.t(), outcome: :muted | :unmuted}}
          | {:error,
             :forbidden
             | :not_an_agent
             | :not_found
             | :livekit_not_configured
             | :no_audio_track
             | term()}
  def mute_agent_in_call(%Meeting{} = meeting, row_id, actor, muted?) when is_boolean(muted?) do
    with {:ok, meeting} <- reload_meeting(meeting),
         :ok <- authorize_meeting_host(meeting, actor),
         {:ok, room, row} <- resolve_removable_agent_row(meeting, row_id),
         {:ok, identity} <- removable_agent_identity(row),
         :ok <- mute_livekit_published_track(room.livekit_room_name, identity, muted?) do
      {:ok, updated} =
        row
        |> Participant.changeset(%{muted_at: if(muted?, do: DateTime.utc_now(), else: nil)})
        |> Repo.update()

      {:ok, %{participant: updated, outcome: if(muted?, do: :muted, else: :unmuted)}}
    end
  end

  @doc """
  Create an explicit LiveKit Agent Dispatch: ask LiveKit's own
  `AgentDispatchService/CreateDispatch` Twirp RPC to route a job for
  `room_name` to the worker registered under `livekit_agent_name` (task
  01a0d4a0).

  This is the routing path `dispatch_meeting_join/3` (via
  `livekit_dispatch_target/1`) falls to for a runtime that declares a
  LiveKit `agent_name` instead of opening a `RuntimeChannel` socket.
  LiveKit already knows how to reach a worker registered under this name
  — via `WorkerOptions(agent_name: ...)` on the worker side, e.g.
  `services/meeting-voice-agent`'s — so this replaces the
  `Phoenix.Endpoint.broadcast/3` a `RuntimeChannel`-shaped runtime gets.

  Uses the same `roomAdmin`-scoped grant `list_livekit_participants/1`
  does — LiveKit's dispatch API refuses a `roomCreate`-only token the way
  `ListParticipants` does. `{:error, :livekit_not_configured}` without
  credentials; any HTTP or transport failure is `{:error, reason}` — this
  must never raise into its caller.
  """
  @spec create_livekit_agent_dispatch(String.t(), String.t(), String.t()) ::
          :ok | {:error, :livekit_not_configured | term()}
  def create_livekit_agent_dispatch(room_name, livekit_agent_name, metadata \\ "{}")
      when is_binary(room_name) and is_binary(livekit_agent_name) and is_binary(metadata) do
    config = livekit_config()
    url = config[:url]
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(url) or is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      token = room_admin_token(api_key, api_secret, room_name)

      twirp_url =
        url
        |> String.replace_prefix("wss://", "https://")
        |> String.replace_prefix("ws://", "http://")

      body = %{"room" => room_name, "agent_name" => livekit_agent_name, "metadata" => metadata}

      case Req.post(livekit_req_client(),
             url: "#{twirp_url}/twirp/livekit.AgentDispatchService/CreateDispatch",
             json: body,
             headers: [{"authorization", "Bearer #{token}"}],
             receive_timeout: 5_000,
             retry: false
           ) do
        {:ok, %{status: status}} when status in [200, 201] -> :ok
        {:ok, %{status: status, body: resp_body}} -> {:error, {:http_error, status, resp_body}}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  # Task 01a0e47c stage 2's data-channel topic. Documented (and MUST stay in
  # sync — no shared constant crosses the Elixir/Python boundary) in
  # `services/meeting-voice-agent/src/meeting_voice_agent/ask_floor_gate.py`'s
  # `ASK_FLOOR_TOPIC`.
  @ask_floor_data_topic "mva.ask_floor"

  @doc """
  Send `"listening window open"` / `"listening window closed"` into a
  meeting's LiveKit room over the data channel, for the meeting-assistant
  voice agent ONLY (task 01a0e47c stage 2 — the actual gap: the hold-to-ask
  UI/lock existed, but the voice backend never heard about it).

  ## Why this is a no-op for every other roster agent

  `AskFloor.claim/5`/`release/3` are agent-id-agnostic — they know nothing
  about voice at all, by design (see `AskFloor`'s moduledoc). This function
  is the one place that DOES care: it resolves `agent_id` and asks
  `livekit_dispatch_target/1` whether it is the one kind of runtime that
  actually listens on a LiveKit data channel (a `services/meeting-voice-agent`
  worker, dispatched via LiveKit Agent Dispatch rather than `RuntimeChannel`).
  Every text-only agent, and every OTHER voice worker that never declared a
  LiveKit `agent_name`, resolves to `{:error, :no_livekit_dispatch_target}`
  here and this is a silent, total no-op for it — `AskFloor`'s existing
  behavior for any agent but this one Python service is unchanged.

  ## Best-effort, by design

  Any resolution failure (unknown agent, no space_id, LiveKit unreachable
  or unconfigured) returns `:ok` — this rides alongside `AskFloor.claim/5`/
  `release/3`, which must keep working (and the floor lock itself must stay
  correct) even when LiveKit is completely unreachable. A real LiveKit
  failure is logged at `warning`, never raised into the caller.

  `event` is `:open` (claim succeeded) or `:closed` (release, or the
  stuck-claim timeout — see `PlatformWeb.MeetingLive`'s shared
  `handle_info({:ask_floor_released, ...})` clause, which the moduledoc
  there already notes fires identically for both cases). `space_id` is
  the meeting's chat space id; the room name is derived from it via
  `room_name_for_space/1`, the SAME convention every other LiveKit room-name
  caller in this module uses, so this reaches the exact room the worker is
  already connected to.
  """
  @spec ask_floor_window_signal(binary(), binary() | nil, :open | :closed) :: :ok
  def ask_floor_window_signal(agent_id, space_id, event)
      when is_binary(agent_id) and event in [:open, :closed] do
    with true <- is_binary(space_id),
         %Agent{} = agent <- resolve_agent(agent_id),
         {:ok, target} <- livekit_dispatch_target(agent) do
      room_name = room_name_for_space(space_id)
      payload = Jason.encode!(%{"event" => Atom.to_string(event), "agent_id" => agent_id})

      case send_livekit_room_data(room_name, @ask_floor_data_topic, payload) do
        :ok ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[Meetings] ask-floor LiveKit signal failed agent=#{agent_id} " <>
              "runtime=#{target.runtime_id} event=#{event} room=#{room_name}: #{inspect(reason)}"
          )

          :ok
      end
    else
      _ -> :ok
    end
  end

  def ask_floor_window_signal(_agent_id, _space_id, _event), do: :ok

  @doc """
  Send an application data message into a LiveKit room over
  `RoomService/SendData` (task 01a0e47c stage 2). `topic` and `payload` are
  opaque to this function — `ask_floor_window_signal/3` is the only caller
  today and documents the wire shape both sides agree on. Uses the same
  `roomAdmin`-scoped token `create_livekit_agent_dispatch/3` and
  `list_livekit_participants/1` do; RoomService refuses anything narrower.
  Sent `RELIABLE` (not `LOSSY`) — a dropped open/close signal would either
  strand the worker listening past its window or never let it listen at
  all, so this is exactly the kind of message worth the extra delivery
  guarantee.
  """
  @spec send_livekit_room_data(String.t(), String.t(), String.t()) ::
          :ok | {:error, :livekit_not_configured | term()}
  def send_livekit_room_data(room_name, topic, payload)
      when is_binary(room_name) and is_binary(topic) and is_binary(payload) do
    config = livekit_config()
    url = config[:url]
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(url) or is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      token = room_admin_token(api_key, api_secret, room_name)

      twirp_url =
        url
        |> String.replace_prefix("wss://", "https://")
        |> String.replace_prefix("ws://", "http://")

      body = %{
        "room" => room_name,
        "data" => Base.encode64(payload),
        "kind" => "RELIABLE",
        "topic" => topic
      }

      case Req.post(livekit_req_client(),
             url: "#{twirp_url}/twirp/livekit.RoomService/SendData",
             json: body,
             headers: [{"authorization", "Bearer #{token}"}],
             receive_timeout: 5_000,
             retry: false
           ) do
        {:ok, %{status: status}} when status in [200, 201] -> :ok
        {:ok, %{status: status, body: resp_body}} -> {:error, {:http_error, status, resp_body}}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  @doc """
  Whether LiveKit sees `viewer_identity` in `room_name`, and who else it
  sees. `:unavailable` when LiveKit cannot be asked, so a caller can keep
  its existing copy rather than guess. The shape is
  `%{viewer_present?: boolean, others: [identity]}`; the viewer is never
  counted among `others`.
  """
  @spec media_room_presence(String.t(), String.t()) ::
          %{viewer_present?: boolean(), others: [String.t()]} | :unavailable
  def media_room_presence(room_name, viewer_identity)
      when is_binary(room_name) and is_binary(viewer_identity) do
    case list_livekit_participants(room_name) do
      {:ok, identities} -> presence_from_identities(identities, viewer_identity)
      {:error, _reason} -> :unavailable
    end
  end

  @doc """
  The pure half of `media_room_presence/2`: fold a list of identities into
  the presence map for one viewer. Exposed so it can be tested without HTTP.
  """
  @spec presence_from_identities([String.t()], String.t()) ::
          %{viewer_present?: boolean(), others: [String.t()]}
  def presence_from_identities(identities, viewer_identity) when is_list(identities) do
    # Count PEOPLE, not connections: a companion (`video:user:<uuid>`) folds
    # onto its person, and one person with two connections counts once. The
    # viewer's own companion is therefore never "someone else in the room".
    persons = identities |> Enum.map(&person_identity/1) |> Enum.uniq()
    viewer = person_identity(viewer_identity)

    %{
      viewer_present?: viewer in persons,
      others: Enum.reject(persons, &(&1 == viewer))
    }
  end

  # LiveKit's protobuf-JSON omits an empty repeated field, so a 200 with no
  # `participants` key is an EMPTY room, not a malformed answer.
  defp participant_identities(%{"participants" => list}) when is_list(list) do
    list
    |> Enum.map(fn
      %{"identity" => identity} when is_binary(identity) -> identity
      _ -> nil
    end)
    |> Enum.reject(&is_nil/1)
  end

  defp participant_identities(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> participant_identities(decoded)
      _ -> []
    end
  end

  defp participant_identities(_), do: []

  defp room_admin_token(api_key, api_secret, room_name) do
    now = System.system_time(:second)

    encode_jwt(
      %{
        "iss" => api_key,
        "nbf" => now,
        "exp" => now + 600,
        "video" => %{"roomAdmin" => true, "room" => room_name}
      },
      api_secret
    )
  end

  defp livekit_req_client do
    case Application.get_env(:platform, :livekit_req_client) do
      nil ->
        # The Application env key is momentarily absent when an async test's
        # `on_exit` hook restores it globally. Falling back to a bare
        # `Req.new()` here would resolve a fixture URL like `wss://livekit.test`
        # against the REAL network (task 01a0d265 stage 4: the residual
        # :nxdomain flood). `test/test_helper.exs` arms a stub mirror;
        # if it is armed we use it, otherwise (non-test runtime) a bare
        # client as before.
        :persistent_term.get({:platform, :livekit_req_client_fallback}, Req.new())

      client ->
        client
    end
  end

  defp livekit_config do
    app_config = Application.get_env(:platform, :livekit)

    if is_list(app_config) and app_config != [] do
      app_config
    else
      # Fall back to System env vars for backward compatibility
      url = System.get_env("LIVEKIT_URL")
      key = System.get_env("LIVEKIT_API_KEY")
      secret = System.get_env("LIVEKIT_API_SECRET")

      if url || key || secret do
        [url: url, api_key: key, api_secret: secret]
      else
        []
      end
    end
  end

  @doc false
  # Public so test helpers (`Platform.LivekitTestHelpers`) can mint fixture
  # JWTs without duplicating the HS256 machinery. Not part of the stable
  # API — treat as test-support only.
  def encode_jwt(claims, secret) do
    header = %{"alg" => "HS256", "typ" => "JWT"}

    header_b64 = header |> Jason.encode!() |> Base.url_encode64(padding: false)
    payload_b64 = claims |> Jason.encode!() |> Base.url_encode64(padding: false)

    signing_input = "#{header_b64}.#{payload_b64}"
    signature = :crypto.mac(:hmac, :sha256, secret, signing_input)
    sig_b64 = Base.url_encode64(signature, padding: false)

    "#{signing_input}.#{sig_b64}"
  end

  defp sign_jwt(claims, secret) do
    encode_jwt(claims, secret)
  end

  @doc """
  Verify a LiveKit webhook JWT against the raw request body.

  LiveKit signs webhooks with HS256 under the configured API secret and
  embeds a `sha256` claim that is the **base64-standard-encoded SHA256
  hash of the raw request body**. Verification therefore requires three
  things: signature validity, body-hash match, and unexpired `exp`.

  ## Return values

    * `:ok` — signature valid, hash matches, unexpired.
    * `{:error, :missing_secret}` — `LIVEKIT_API_SECRET` unset.
    * `{:error, :malformed}` — token missing, not three segments, or
      claim payload undecodable.
    * `{:error, :bad_signature}` — HS256 signature mismatch.
    * `{:error, :body_hash_mismatch}` — `sha256` claim doesn't match the
      body's SHA256.
    * `{:error, :expired}` — `exp` claim in the past.

  Timing-safe compares (`Plug.Crypto.secure_compare/2`) are used for
  both signature and body-hash checks so remote callers can't distinguish
  "bad sig" vs "bad hash" by response latency.
  """
  @doc since: "fix: LiveKit webhook signature verification (task 019f3312 stage 2)"
  @spec verify_livekit_jwt(String.t() | nil, binary()) ::
          :ok
          | {:error,
             :missing_secret | :malformed | :bad_signature | :body_hash_mismatch | :expired}
  def verify_livekit_jwt(token, raw_body) when is_binary(raw_body) do
    config = livekit_config()
    secret = config[:api_secret]

    cond do
      is_nil(secret) or secret == "" ->
        {:error, :missing_secret}

      not is_binary(token) or token == "" ->
        {:error, :malformed}

      true ->
        do_verify_livekit_jwt(token, raw_body, secret)
    end
  end

  defp do_verify_livekit_jwt(token, raw_body, secret) do
    # Compare signatures TEXTUALLY against our canonical `Base.url_encode64`
    # output rather than decoding `sig_b64` to bytes and byte-comparing.
    #
    # Why: HMAC-SHA256 emits 32 bytes → 43 base64url chars, and the last char
    # holds 4 data bits + 2 unused padding bits. `Base.url_decode64/2` (non-
    # strict) accepts any of the four textual encodings that only differ in
    # those unused bits (e.g. "…A", "…B", "…C", "…D" all decode identically
    # when the trailing data nibble is 0000). Decoding-then-byte-comparing
    # would therefore accept ~4 textually-distinct JWT strings per valid
    # signature and let an attacker replay any intercepted webhook N times
    # under textually-different tokens. Comparing the canonical encoding
    # keeps the JWT one-canonical-string-per-signature invariant intact.
    with [header_b64, payload_b64, sig_b64] <- String.split(token, ".", parts: 3),
         signing_input = "#{header_b64}.#{payload_b64}",
         expected_b64 =
           :crypto.mac(:hmac, :sha256, secret, signing_input)
           |> Base.url_encode64(padding: false),
         true <- Plug.Crypto.secure_compare(expected_b64, sig_b64) || :bad_signature,
         {:ok, payload_json} <- Base.url_decode64(payload_b64, padding: false),
         {:ok, claims} <- Jason.decode(payload_json) do
      check_claims(claims, raw_body)
    else
      :bad_signature -> {:error, :bad_signature}
      _ -> {:error, :malformed}
    end
  end

  defp check_claims(%{} = claims, raw_body) do
    with :ok <- check_exp(claims["exp"]),
         :ok <- check_body_hash(claims["sha256"], raw_body) do
      :ok
    end
  end

  defp check_claims(_, _), do: {:error, :malformed}

  defp check_exp(exp) when is_integer(exp) do
    if exp < System.system_time(:second), do: {:error, :expired}, else: :ok
  end

  # LiveKit historically always includes `exp`; be strict — a token
  # without `exp` is malformed for our purposes.
  defp check_exp(_), do: {:error, :malformed}

  defp check_body_hash(claim_hash, raw_body) when is_binary(claim_hash) do
    computed = :crypto.hash(:sha256, raw_body) |> Base.encode64()

    if Plug.Crypto.secure_compare(computed, claim_hash) do
      :ok
    else
      {:error, :body_hash_mismatch}
    end
  end

  defp check_body_hash(_, _), do: {:error, :malformed}

  defp build_jwt(identity, name, grants) do
    config = livekit_config()
    now = System.system_time(:second)
    ttl = 6 * 60 * 60

    claims =
      Map.merge(grants, %{
        "iss" => config[:api_key],
        "sub" => identity,
        "nbf" => now,
        "exp" => now + ttl,
        "jti" => Ecto.UUID.generate(),
        "name" => name
      })

    encode_jwt(claims, config[:api_secret])
  end

  @doc """
  Build the JSON body sent to LiveKit's `RoomService/CreateRoom` Twirp endpoint.

  Includes the `agents` field so LiveKit dispatches the `meeting-transcriber`
  worker at room-creation time. The agent dispatch MUST live on the CreateRoom
  call because `ensure_livekit_room/1` runs server-side before any participant
  joins — the JWT `roomConfig.agents` path silently no-ops on an existing room.

  Note: LiveKit's REST/Twirp CreateRoom uses snake_case `agent_name`; the JWT
  `roomConfig.agents` path uses camelCase `agentName`. Two different LiveKit
  serialization conventions — do not normalize.
  """
  @doc since: "fix: transcriber dispatch (task 019ee053)"
  def build_create_room_body(room_name) when is_binary(room_name) do
    Jason.encode!(%{
      "name" => room_name,
      "empty_timeout" => 300,
      # Grace before LiveKit closes a room after its last participant leaves.
      # LiveKit's default (about 20 s) fires room_finished mid-reconnect on a
      # flaky wifi/cell handover and ends the meeting.
      "departure_timeout" => 90,
      "agents" => [%{"agent_name" => transcriber_agent_name()}]
    })
  end

  defp ensure_livekit_room(room_name) do
    config = livekit_config()
    url = config[:url]
    api_key = config[:api_key]
    api_secret = config[:api_secret]

    if is_nil(url) or is_nil(api_key) or is_nil(api_secret) do
      {:error, :livekit_not_configured}
    else
      token =
        service_token(api_key, api_secret)

      body = build_create_room_body(room_name)

      twirp_url =
        url
        |> String.replace_prefix("wss://", "https://")
        |> String.replace_prefix("ws://", "http://")

      case Req.post(livekit_req_client(),
             url: "#{twirp_url}/twirp/livekit.RoomService/CreateRoom",
             body: body,
             headers: [
               {"content-type", "application/json"},
               {"authorization", "Bearer #{token}"}
             ],
             retry: false,
             receive_timeout: 10_000
           ) do
        {:ok, %{status: status}} when status in [200, 201] ->
          :ok

        {:ok, %{status: status, body: resp_body}} ->
          {:error, {:http_error, status, resp_body}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e -> {:error, {:exception, Exception.message(e)}}
  end

  defp service_token(api_key, api_secret) do
    now = System.system_time(:second)

    claims = %{
      "iss" => api_key,
      "nbf" => now,
      "exp" => now + 600,
      "video" => %{"roomCreate" => true}
    }

    encode_jwt(claims, api_secret)
  end

  defp active_participant_count_for_room(room_id) do
    from(p in Participant,
      where: p.room_id == ^room_id and is_nil(p.left_at)
    )
    |> Repo.aggregate(:count)
  end
end
