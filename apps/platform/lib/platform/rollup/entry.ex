defmodule Platform.Rollup.Entry do
  @moduledoc """
  One rolled-up knowledge-base entry on a headquarters install (ADR 0062,
  task 01a23287 stage 4), exactly as the curator returned it: its key, its
  title and the `curator_version` that wrote it. Its sections are
  `Platform.Rollup.EntrySection` rows. Written only by
  `Platform.Rollup.Entries`.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "rollup_entries" do
    field(:key, :string)
    field(:title, :string)
    field(:curator_version, :string)

    timestamps(type: :utc_datetime_usec)
  end
end
