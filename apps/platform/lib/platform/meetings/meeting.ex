defmodule Platform.Meetings.Meeting do
  @moduledoc """
  Schema for the `meetings` table — the durable meeting entity (ADR 0042).

  A meeting is project-scoped, has a human-readable `slug` (unique per
  project), a status lifecycle (`scheduled → live → ended`, with `cancelled`
  reachable from the first two — see `status_changeset/3`), an embedded
  `chat_space` (the placeholder for what becomes the intent panel), and a
  globally-unique `livekit_room_name` for the voice/video room.

  This is distinct from `Platform.Meetings.Room`, which tracks ephemeral
  LiveKit call state keyed 1:1 to a chat space. A `Meeting` is the persistent
  record the Meeting LiveView reads from.

  SCAFFOLD CO-OWNERSHIP — task 019e2475-87a8 (embedded chat panel as
  intent-panel placeholder), sibling task 019e2475-4395 (left rail), and
  this task 019e2474-11c1 ("Meetings: schema, context, MCP create_meeting
  tool") all ship a `Platform.Meetings.Meeting` module bound to this table.
  The definitions are kept bit-for-bit in sync so the meeting-module-basic-v2
  stack rollup is a no-op merge. The fields stage 1 of the embedded-chat-panel
  task reads are: `name`, `slug`, `chat_space_id`, plus the preloaded
  `:chat_space` association (we need the space's `slug` to drive the embedded
  chat panel's live_render session). Anything else is owned by 019e2474-11c1.
  """
  use Ecto.Schema
  import Ecto.Changeset
  require Ecto.Query

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses ~w(scheduled live ended cancelled)

  schema "meetings" do
    belongs_to(:project, Platform.Tasks.Project)
    belongs_to(:host_participant, Platform.Chat.Participant)
    belongs_to(:chat_space, Platform.Chat.Space)
    # Who called the meeting off (task 019fb954-c848). Nilified rather than
    # cascaded if the participant row goes: the cancellation is the durable
    # fact, the attribution is the nice-to-have.
    belongs_to(:cancelled_by_participant, Platform.Chat.Participant)
    # Who started the meeting (task 01a10db7 stage 1): stamped by
    # `Platform.Meetings.start_meeting/2` from `:started_by_user_id`, so the
    # native ringing path can tell who to ring and whom not to. Nilified, not
    # cascaded, when the user goes: `started_at` stays the durable fact.
    # Nil for meetings started before this column existed, and for a start
    # with no authenticated user behind it.
    belongs_to(:started_by_user, Platform.Accounts.User)
    # Who scheduled the meeting (task 01a19e7f stage 1): the organizer, so
    # `Platform.Meetings.can_cancel_meeting?/2` can let them call it off even
    # though a sheet-created meeting has no host. Stamped by the creating
    # caller through `create_meeting/1`'s `:created_by_user_id`. Nilified, not
    # cascaded, when the user goes. Nil for meetings created before this
    # column existed and for agent/tool creates; those fall back to host or
    # admin.
    belongs_to(:created_by_user, Platform.Accounts.User)
    # Who soft-deleted the meeting (task 01a1b281 stage 2), stamped with
    # `deleted_at` by `Platform.Meetings.delete_meeting_for_user/2` only.
    # Nilified, not cascaded, when the user goes.
    belongs_to(:deleted_by_user, Platform.Accounts.User)

    field(:slug, :string)
    field(:name, :string)
    field(:status, :string, default: "scheduled")
    field(:livekit_room_name, :string)
    field(:started_at, :utc_datetime_usec)
    field(:ended_at, :utc_datetime_usec)
    # INTENDED time, as opposed to the actuals above (task 019fb953). Both
    # endpoints are stored rather than a start plus a duration, so the
    # calendar grid, the .ics renderer and the notification copy read one
    # source instead of each recomputing a duration. Both nil means "ad hoc
    # — started, never scheduled", which is a supported state.
    field(:scheduled_start_at, :utc_datetime_usec)
    field(:scheduled_end_at, :utc_datetime_usec)
    # Idempotency stamp for `:meeting_started` push fan-out (task 019edbc1
    # stage 3). `Platform.Meetings.mark_notified/1` uses an atomic
    # compare-and-swap on this column to guarantee exactly-one notification
    # even when two callers race `start_meeting/1` for the same row.
    field(:notified_at, :utc_datetime_usec)
    # Cancellation actuals (task 019fb954-c848). `cancelled_at` is the
    # ordering key the archive reads and the value a cancellation notice
    # quotes; `status == "cancelled"` stays authoritative for "is it off".
    field(:cancelled_at, :utc_datetime_usec)
    # Idempotency stamp for `:meeting_cancelled` fan-out, the exact analogue
    # of `notified_at` above. A SEPARATE column deliberately: a meeting can
    # be both started-and-notified and later cancelled-and-notified, and one
    # column cannot carry both stamps.
    field(:cancellation_notified_at, :utc_datetime_usec)
    # Weighted full-text vector over `name`, weight `A` — the strongest
    # signal the archive ranks on (task 019fb954-c848). A STORED GENERATED
    # column: Postgres owns the value, so it is `read_after_writes` and
    # deliberately absent from every cast list. Casting it would make Ecto
    # send the column on INSERT and Postgres would reject the write.
    field(:search_vector, Platform.Types.TSVector, read_after_writes: true)
    # Per-meeting hold on the intent classifier (task 019fbaac stage 1).
    # NULL means "not muted"; a timestamp records when the hold was
    # placed. Deliberately NOT in `@cast_fields` — mute is never set at
    # create time, only by `Platform.Meetings.set_intent_muted/2` via
    # `intent_mute_changeset/2`, so a stray attrs map cannot silently
    # create a meeting the agents are already ignoring.
    field(:intent_muted_at, :utc_datetime_usec)
    # iCalendar SEQUENCE of the current schedule (task 01a1a933 stage 2).
    # Read by `Platform.Meetings.CalendarFeed` and
    # `Platform.Meetings.InviteIcs`; a cancellation renders it plus one.
    # Deliberately NOT in `@cast_fields`: only the reschedule path bumps
    # it, so a stray attrs map can never move it backwards.
    field(:ical_sequence, :integer, default: 0)
    # The meeting's notes (task 01a1b281 stage 2). Cast only by
    # `edit_changeset/2`. Notes are not on anyone's calendar copy, so a
    # notes-only edit neither bumps `ical_sequence` nor sends mail.
    field(:description, :string)
    # Soft delete (task 01a1b281 stage 2). Set ONLY by
    # `Platform.Meetings.delete_meeting_for_user/2`'s guarded UPDATE and in
    # no cast list, so no attrs map can delete or undelete a meeting. Every
    # viewer-facing listing filters `is_nil(deleted_at)`; `get_meeting/1`
    # and the background sweepers deliberately do not.
    field(:deleted_at, :utc_datetime_usec)
    # Whether this record still offers a call (task 01a1b8a5 stage 1). An
    # event can keep its people, guests and notes with the call turned off:
    # the row, id, slug, chat space and invite links stay, only the call is
    # withdrawn. Default true, which is every meeting that existed before the
    # column. Cast only by `edit_changeset/2` and `put_event_fields/2`.
    field(:call_enabled, :boolean, default: true)
    # What this row is (task 01a2391c, ADR 0067). `"meeting"` is every row
    # that existed before the column: project-scoped, listed, scribed. A
    # `"dm_call"` is an ad-hoc call from a DM or group DM, bound to that DM's
    # existing chat space with `project_id` NULL. The database enforces both
    # directions (`meetings_project_required_for_meeting`,
    # `meetings_dm_call_has_no_project`). Every meeting surface reads through
    # `only_meetings/1`; only `dm_call_changeset/2` writes a `dm_call`.
    field(:kind, :string, default: "meeting")

    timestamps(type: :utc_datetime_usec)
  end

  @doc "Returns the list of valid status values."
  def statuses, do: @statuses

  @kinds ~w(meeting dm_call)

  @doc "Returns the list of valid kind values (ADR 0067)."
  def kinds, do: @kinds

  @doc """
  Narrow a query rooted on `Meeting` (binding `[m]`) to real meetings,
  leaving out `dm_call` rows (task 01a2391c, ADR 0067).

  THE one predicate every meeting surface composes: listings, the calendar,
  the archive, the space-to-meeting bridges, completion. A new
  `from(m in Meeting)` that feeds anything a person reads as a meeting pipes
  through this; ADR 0067's table lists every site and why it does or does not.
  """
  @spec only_meetings(Ecto.Queryable.t()) :: Ecto.Query.t()
  def only_meetings(queryable \\ __MODULE__) do
    Ecto.Query.where(queryable, [m], m.kind == "meeting")
  end

  @doc "Is this row a DM call (ADR 0067)?"
  @spec dm_call?(%__MODULE__{} | term()) :: boolean()
  def dm_call?(%__MODULE__{kind: "dm_call"}), do: true
  def dm_call?(_), do: false

  @cast_fields ~w(project_id host_participant_id chat_space_id slug name status
                  livekit_room_name started_at ended_at
                  scheduled_start_at scheduled_end_at created_by_user_id)a
  @required_fields ~w(project_id chat_space_id slug name livekit_room_name)a

  # Slugs that would collide with a guest-host route of their own. `g` is the
  # first segment of the short guest link `/g/<code>` (task 01a18d0a-ec37);
  # the router declares that route before `/:slug/:token`, so a meeting
  # slugged `g` would have unreachable guest links. Refused here instead.
  @reserved_slugs ~w(g)

  @doc "Slugs no meeting may take, because a guest-host route owns them."
  @spec reserved_slugs() :: [String.t()]
  def reserved_slugs, do: @reserved_slugs

  @doc """
  Changeset for creating a meeting.

  Validates required fields, the status enum, the intended-time window, and
  the per-project slug + global livekit_room_name unique constraints.

  The intended-time pair (`scheduled_start_at` / `scheduled_end_at`) is
  optional — deliberately absent from `@required_fields`, because the ad-hoc
  "start a meeting now" path creates a row with neither.
  """
  def changeset(meeting, attrs) do
    meeting
    |> cast(attrs, @cast_fields)
    |> validate_required(@required_fields)
    |> validate_inclusion(:status, @statuses)
    |> validate_exclusion(:slug, @reserved_slugs, message: "is reserved")
    |> validate_scheduled_window()
    |> unique_constraint([:project_id, :slug], name: :meetings_project_id_slug_index)
    |> unique_constraint(:livekit_room_name)
    |> foreign_key_constraint(:project_id)
    |> foreign_key_constraint(:host_participant_id)
    |> foreign_key_constraint(:chat_space_id)
  end

  @dm_call_cast_fields ~w(chat_space_id name status livekit_room_name started_at
                          started_by_user_id)a
  @dm_call_required_fields ~w(chat_space_id slug name livekit_room_name kind)a

  @doc """
  Changeset for creating a `dm_call` row (task 01a2391c, ADR 0067): an ad-hoc
  call bound to an existing DM or group-DM chat space, with no project.

  `kind` is forced to `"dm_call"` and `project_id` to nil; neither is cast,
  so no attrs map can turn this into a project meeting or the reverse. The
  slug is the row's own id, the rule `Platform.Meetings.create_meeting/1`
  follows for every new meeting (core #342): the id is minted here when the
  struct has none, and `slug` is never cast. `changeset/2` is untouched, so
  every other create path still requires a project.
  """
  @spec dm_call_changeset(%__MODULE__{}, map()) :: Ecto.Changeset.t()
  def dm_call_changeset(%__MODULE__{} = meeting, attrs) do
    id = meeting.id || Platform.Types.UUIDv7.generate()

    meeting
    |> cast(attrs, @dm_call_cast_fields)
    |> put_change(:id, id)
    |> put_change(:slug, id)
    |> put_change(:kind, "dm_call")
    |> put_change(:project_id, nil)
    |> validate_required(@dm_call_required_fields)
    |> validate_inclusion(:status, @statuses)
    |> unique_constraint(:chat_space_id, name: :meetings_live_dm_call_per_space_index)
    |> unique_constraint(:livekit_room_name)
    |> check_constraint(:project_id, name: :meetings_dm_call_has_no_project)
    |> foreign_key_constraint(:chat_space_id)
    |> foreign_key_constraint(:started_by_user_id)
  end

  # The intended-time pair is both-nil or both-present with the end strictly
  # after the start. Every failure keys on `:scheduled_end_at`, because in all
  # three cases it is the end that is wrong or missing.
  #
  # A start with no end is rejected rather than defaulted. A calendar block
  # and an iCal `VEVENT` both need an end, and with no `duration` column there
  # is nothing to synthesise one from — a schema-level default duration is the
  # duration column under another name, so a caller that only collects a start
  # must pick an explicit end at its own call site.
  defp validate_scheduled_window(changeset) do
    case {get_field(changeset, :scheduled_start_at), get_field(changeset, :scheduled_end_at)} do
      {nil, nil} ->
        changeset

      {nil, _end_at} ->
        add_error(changeset, :scheduled_end_at, "cannot be set without scheduled_start_at")

      {_start_at, nil} ->
        add_error(changeset, :scheduled_end_at, "is required when scheduled_start_at is set")

      {start_at, end_at} ->
        if DateTime.compare(end_at, start_at) == :gt do
          changeset
        else
          add_error(changeset, :scheduled_end_at, "must be after scheduled_start_at")
        end
    end
  end

  @edit_fields ~w(name description scheduled_start_at scheduled_end_at call_enabled)a

  @doc """
  Changeset for editing a meeting in place (task 01a1b281 stage 2): the
  name, the notes, the intended-time pair and (task 01a1b8a5 stage 1)
  whether the call is offered, nothing else.

  `slug` is NEVER cast, so `/meetings/<slug>` and every `/g/<short_code>`
  guest link stay the same across an edit. `status`, `ical_sequence` and
  `deleted_at` are not cast either: the caller,
  `Platform.Meetings.update_meeting_for_user/3`, owns those.
  """
  @spec edit_changeset(%__MODULE__{}, map()) :: Ecto.Changeset.t()
  def edit_changeset(%__MODULE__{} = meeting, attrs) do
    meeting
    |> cast(attrs, @edit_fields, empty_values: [])
    |> update_change(:name, &trim/1)
    |> update_change(:description, &blank_to_nil/1)
    |> validate_required([:name, :call_enabled])
    |> validate_length(:name, max: 255)
    |> validate_scheduled_window()
  end

  @doc """
  The event fields a create may carry beyond `changeset/2`'s whitelist
  (task 01a1b8a5 stage 1): the notes and whether the call is offered. Kept
  apart from `@cast_fields` so `changeset/2`, which `reschedule_meeting/3`
  also uses, still cannot touch either.
  """
  @spec put_event_fields(Ecto.Changeset.t(), map()) :: Ecto.Changeset.t()
  def put_event_fields(%Ecto.Changeset{} = changeset, attrs) do
    changeset
    |> cast(attrs, [:description, :call_enabled])
    |> update_change(:description, &blank_to_nil/1)
    |> validate_required([:call_enabled])
  end

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value

  defp blank_to_nil(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: value
  end

  defp blank_to_nil(value), do: value

  @doc """
  Changeset for transitioning a meeting's status.

  Only legal transitions are allowed:

    * `scheduled → live` (stamps `started_at`)
    * `live → ended` (stamps `ended_at`)
    * `scheduled → cancelled` (stamps `cancelled_at`)
    * `live → cancelled` (stamps `cancelled_at`)

  Any other transition adds an error on `:status` rather than silently
  flipping the value.

  `ended → cancelled` is deliberately NOT legal (task 019fb954-c848). A
  meeting that already happened cannot be un-happened: it has a transcript,
  possibly a recording, and attendees who were in it. Cancelling it would
  claim to every reader that it never took place, and would send a
  cancellation notice to people who already attended. Correcting an ended
  meeting is a different operation from calling one off, and this changeset
  refuses to conflate them.
  """
  def status_changeset(%__MODULE__{status: from} = meeting, to, attrs \\ %{}) do
    meeting
    |> cast(attrs, [
      :started_at,
      :ended_at,
      :cancelled_at,
      :cancelled_by_participant_id,
      :started_by_user_id
    ])
    |> put_change(:status, to)
    |> validate_inclusion(:status, @statuses)
    |> validate_transition(from, to)
    |> foreign_key_constraint(:cancelled_by_participant_id)
    |> foreign_key_constraint(:started_by_user_id)
  end

  @doc """
  Changeset for RESUMING an ended meeting: `ended → live` (task 01a1265f
  stage 2).

  This is deliberately NOT a transition in `status_changeset/3`, which keeps
  refusing `ended → live` ("no resurrection"). Resumption is a different
  operation with exactly one caller, `Platform.Meetings.resume_meeting/2`,
  which is reached only when someone joins the call from the meeting's OWN
  page. Keeping it out of the general transition table means every other
  path that writes a status (`start_meeting/2`, the LiveKit webhooks, the
  native app) still cannot bring an ended meeting back.

  Accepts only `status: "ended"`. Sets status `"live"`, clears `ended_at`
  (an ended_at on a live row would make `Platform.Meetings.meeting_id_for_space/2`
  apply the #902 bound against a meeting that is happening now), and keeps
  `started_at`: the meeting started when it first started. Any other status,
  `cancelled` included, gets an error on `:status`. A cancelled meeting never
  happened and is never resumable.
  """
  @spec resume_changeset(%__MODULE__{}) :: Ecto.Changeset.t()
  def resume_changeset(%__MODULE__{status: "ended"} = meeting) do
    meeting
    |> change()
    |> put_change(:status, "live")
    |> put_change(:ended_at, nil)
  end

  def resume_changeset(%__MODULE__{status: from} = meeting) do
    meeting
    |> change()
    |> add_error(
      :status,
      "cannot resume a meeting that is #{from}; only an ended meeting resumes"
    )
  end

  @doc """
  Changeset for placing or lifting the per-meeting intent mute
  (task 019fbaac stage 1).

  Only ever touches `:intent_muted_at`, and does so with `put_change/3`
  rather than `cast/3`: the caller is `Platform.Meetings.set_intent_muted/2`,
  which supplies the value itself (a `DateTime` to mute, `nil` to
  unmute). There is no attrs map to cast from, and routing this through
  `changeset/2` would drag the full `@required_fields` validation into a
  single-column toggle on an already-valid row.
  """
  @spec intent_mute_changeset(%__MODULE__{}, DateTime.t() | nil) :: Ecto.Changeset.t()
  def intent_mute_changeset(%__MODULE__{} = meeting, muted_at)
      when is_nil(muted_at) or is_struct(muted_at, DateTime) do
    meeting
    |> change()
    |> put_change(:intent_muted_at, muted_at)
  end

  defp validate_transition(changeset, "scheduled", "live"), do: changeset
  defp validate_transition(changeset, "live", "ended"), do: changeset
  defp validate_transition(changeset, "scheduled", "cancelled"), do: changeset
  defp validate_transition(changeset, "live", "cancelled"), do: changeset

  defp validate_transition(changeset, from, to) do
    add_error(changeset, :status, "illegal transition from #{from} to #{to}")
  end
end
