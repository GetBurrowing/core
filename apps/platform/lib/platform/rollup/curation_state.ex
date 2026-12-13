defmodule Platform.Rollup.CurationState do
  @moduledoc """
  Headquarters' curation status (ADR 0062, task 01a23287 stage 4), one row
  named `"curation"`: when curation paused and why (`lapsed`,
  `unreachable`, `unauthorized`, `refused`, `error`, `no_token`), how many
  attempts in a row failed, and when it last succeeded. Written only by
  `Platform.Rollup.Curation`.
  """

  use Ecto.Schema

  @primary_key {:name, :string, autogenerate: false}

  @type t :: %__MODULE__{}

  schema "rollup_curation_state" do
    field(:paused_since, :utc_datetime_usec)
    field(:paused_reason, :string)
    field(:failures, :integer, default: 0)
    field(:last_success_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end
end
