defmodule Platform.Meetings.Transcript do
  @moduledoc """
  Schema for meeting transcripts.

  Each transcript belongs to a meeting room and accumulates segments
  (speaker-attributed text chunks) as JSONB. A summary is generated
  after the meeting ends.

  Status lifecycle: recording → processing → complete | failed
  """

  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @statuses ~w(recording processing complete failed)

  schema "meeting_transcripts" do
    field(:room_id, :string)
    field(:space_id, :binary_id)
    field(:meeting_id, :binary_id)
    field(:segments, {:array, :map}, default: [])
    field(:summary, :string)
    field(:summary_input_hash, :string)
    field(:summary_epoch, :integer, default: 0)
    field(:status, :string, default: "recording")
    field(:started_at, :utc_datetime_usec)
    field(:completed_at, :utc_datetime_usec)
    field(:router_dispatched_at, :utc_datetime_usec)
    # Why this row is CURRENTLY failed — task 019ff6f3 stage 3. Single-valued
    # and overwritten by every `fail_transcript/3` call that carries a reason,
    # so it is a latch, not a history. A non-nil value on a row that is not
    # `failed` is a bug. It is cleared at all THREE points where a row leaves
    # `failed`:
    #   * `Meetings.complete_transcript/2`, on success (task 01a089b3 stage 2);
    #   * `Meetings.reopen_transcript/1`, on rejoin (task 01a08a25);
    #   * `Meetings.finalize_transcript/1`, on `room_finished` recovery of a
    #     failed row (task 01a0de8f).
    # Decision (task 01a08a25): CLEAR on reopen rather than keep. A reopened
    # row is not currently failed, and a kept reason would be misattributed to
    # a later reason-less `fail_transcript/1`/`/2`.
    # Decision (task 01a0de8f): CLEAR on finalize, for the same reason.
    # `room_finished` re-runs a `failed` row on purpose, and the row it leaves
    # in `processing` is not currently failed.
    # The DB enforces the invariant ONLY for `complete`, via the
    # `meeting_transcripts_no_reason_when_complete` CHECK constraint. That scope
    # is deliberate: rows reopened before task 01a08a25, or finalized before
    # task 01a0de8f, can still sit in `recording`/`processing` holding a reason. Extending the constraint would
    # need a backfill that nulls the ONLY record of failures that predate the
    # audit bridge, and that is a separate decision.
    # Failure HISTORY lives in `audit_events`
    # (`event_type = "platform.meetings.transcription_failed"`), not here.
    # Nullable because every row written before the column existed has no
    # reason to record.
    field(:failure_reason, :string)
    # Weighted full-text vector over `summary` (weight `C`) concatenated with
    # the text of `segments` (weight `D`) — task 019fb954-c848. Generated
    # speech ranks below a human-chosen meeting name or canvas title, and raw
    # segment text ranks below the summary. A STORED GENERATED column, so it
    # is `read_after_writes` and appears in no cast list: Postgres rejects any
    # value supplied for it.
    field(:search_vector, Platform.Types.TSVector, read_after_writes: true)

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  The kind of one `segments` entry (task 01a223a2 stage 3): `"gap"` iff the
  entry says `"kind" => "gap"` (`Platform.Meetings.TranscriptGap`), and
  `"segment"` for everything else, including every entry written before
  gap markers existed (no `"kind"` key). Every reader of `segments` that
  formats speech asks this first.
  """
  @spec entry_kind(map() | term()) :: String.t()
  def entry_kind(%{"kind" => "gap"}), do: "gap"
  def entry_kind(%{kind: "gap"}), do: "gap"
  def entry_kind(_entry), do: "segment"

  @doc "Fingerprint the producer input, including the reopen generation. Capture before dispatch."
  def summary_fingerprint(transcript, segments \\ nil) do
    captured_segments = segments || Map.get(transcript, :segments) || []
    normalized = captured_segments |> Jason.encode!() |> Jason.decode!()

    input =
      {transcript.id, Map.get(transcript, :meeting_id), Map.get(transcript, :summary_epoch, 0),
       normalized}

    :crypto.hash(:sha256, :erlang.term_to_binary(input)) |> Base.encode16()
  end

  def summary_current?(transcript) do
    transcript.status == "complete" and is_binary(transcript.summary_input_hash) and
      transcript.summary_input_hash == summary_fingerprint(transcript)
  end

  @required_fields ~w(room_id)a
  @optional_fields ~w(space_id meeting_id segments summary status started_at completed_at router_dispatched_at failure_reason)a

  @doc "Changeset for creating or updating a transcript."
  def changeset(transcript, attrs) do
    transcript
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_change(:space_id, fn :space_id, id ->
      if Platform.UUID.valid?(id), do: [], else: [space_id: "is invalid"]
    end)
    |> foreign_key_constraint(:meeting_id)
    |> validate_inclusion(:status, @statuses)
    # Surfaces the DB-level invariant as `{:error, changeset}` instead of a
    # raised `Postgrex.Error` mid-success-path — task 01a089b3-7f84 stage 3.
    |> check_constraint(:failure_reason,
      name: :meeting_transcripts_no_reason_when_complete,
      message: "cannot be set on a complete transcript"
    )
  end

  @doc "Returns the list of valid status values."
  def statuses, do: @statuses
end
