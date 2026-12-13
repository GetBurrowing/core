defmodule Platform.Rollup.SentBatch do
  @moduledoc """
  One push attempt in a location's ledger (ADR 0062, task 01a23287 stage 3).
  Written only by `Platform.Rollup.Ledger`.

  `body_gz` is the exact feed bytes POSTed, gzipped; nil for a
  `not_sending` row. `outcome` is one of `outcomes/0`.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @outcomes ~w(accepted unauthorized unlinked refused unreachable error not_sending)

  @type t :: %__MODULE__{}

  schema "rollup_sent_batches" do
    field(:sent_at, :utc_datetime_usec)
    field(:cursor_from, :utc_datetime_usec)
    field(:cursor_to, :utc_datetime_usec)
    field(:item_count, :integer, default: 0)
    field(:outcome, :string)
    field(:body_gz, :binary)
  end

  @doc "Every outcome a ledger row may record."
  @spec outcomes() :: [String.t()]
  def outcomes, do: @outcomes
end
