defmodule Platform.Rollup.FeedItem do
  @moduledoc """
  One raw feed item a location pushed to this headquarters install (ADR
  0062, task 01a23287 stage 3). Written only by `Platform.Rollup.Intake`;
  unique per (child, item) and replaced only when the item's `updated_at`
  moves forward.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @type t :: %__MODULE__{}

  schema "rollup_feed_items" do
    field(:child_install_id, :string)
    field(:item_id, :string)
    field(:kind, :string)
    field(:source_path, :string)
    field(:space_id, :string)
    field(:title, :string)
    field(:body, :string)
    field(:author_name, :string)
    field(:url, :string)
    field(:item_created_at, :utc_datetime_usec)
    field(:updated_at, :utc_datetime_usec)
    field(:received_at, :utc_datetime_usec)
    # Stage 4: the `received_at` of the version the curator last accepted;
    # queued for curation while nil or older than `received_at`.
    field(:curated_at, :utc_datetime_usec)
  end
end
