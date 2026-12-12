defmodule Platform.Plugins.JobRun do
  @moduledoc """
  One run of a runtime plugin's scheduled job (task 01a25b38 stage 2).
  Written and read only through `Platform.Plugins.Jobs`. The unique index on
  `(plugin, job, scheduled_for)` is what makes a scheduled time run once per
  install.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}

  @statuses ~w(running ok failed timed_out)

  @type t :: %__MODULE__{}

  schema "plugin_job_runs" do
    field(:plugin, :string)
    field(:job, :string)
    field(:scheduled_for, :utc_datetime_usec)
    field(:status, :string)
    field(:error, :string)
    field(:node, :string)
    field(:started_at, :utc_datetime_usec)
    field(:finished_at, :utc_datetime_usec)
    field(:late, :boolean, default: false)
    field(:inserted_at, :utc_datetime_usec, read_after_writes: true)
  end

  @doc "The statuses a run can have."
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses
end
