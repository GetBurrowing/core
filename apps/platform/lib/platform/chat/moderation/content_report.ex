defmodule Platform.Chat.Moderation.ContentReport do
  @moduledoc """
  A report on a chat message (task 01a1934d stage 3, App Store guideline 1.2).
  Filed by `Platform.Chat.Moderation.report_message/3`, resolved by an install
  admin from `/admin/reports` (`Platform.Chat.Moderation.resolve_report/3`).

  `message_excerpt` is the message text when it was reported, so the report
  still says what was reported after the message is deleted.
  """
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @reasons ~w(spam harassment objectionable other)
  @statuses ~w(open resolved)
  @resolutions ~w(message_deleted removed_from_space removed_from_install dismissed)

  schema "content_reports" do
    field(:reporter_user_id, :binary_id)
    field(:reported_user_id, :binary_id)
    field(:reported_agent_id, :binary_id)
    field(:message_id, :binary_id)
    field(:space_id, :binary_id)
    field(:reason, :string, default: "other")
    field(:note, :string)
    field(:message_excerpt, :string)
    field(:status, :string, default: "open")
    field(:resolution, :string)
    field(:resolved_by_user_id, :binary_id)
    field(:resolved_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @type t :: %__MODULE__{}

  @doc "The reasons a person can pick, in picker order."
  @spec reasons() :: [String.t()]
  def reasons, do: @reasons

  @doc "How an admin can resolve a report."
  @spec resolutions() :: [String.t()]
  def resolutions, do: @resolutions

  @doc false
  def create_changeset(report, attrs) do
    report
    |> cast(attrs, [
      :reporter_user_id,
      :reported_user_id,
      :reported_agent_id,
      :message_id,
      :space_id,
      :reason,
      :note,
      :message_excerpt
    ])
    |> validate_required([:reporter_user_id, :reason])
    |> validate_inclusion(:reason, @reasons)
    |> validate_length(:note, max: 1000)
    |> check_constraint(:reason, name: :content_reports_reason)
  end

  @doc false
  def resolve_changeset(report, attrs) do
    report
    |> cast(attrs, [:status, :resolution, :resolved_by_user_id, :resolved_at])
    |> validate_inclusion(:status, @statuses)
    |> validate_inclusion(:resolution, @resolutions)
    |> check_constraint(:status, name: :content_reports_status)
    |> check_constraint(:resolution, name: :content_reports_resolution)
  end
end
