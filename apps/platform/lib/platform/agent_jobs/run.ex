defmodule Platform.AgentJobs.Run do
  @moduledoc """
  One due time of a timed job (task 01a2a5fc). Written only by
  `Platform.AgentJobs.Runs`.

  `status` goes `due` → `running` → `passed`, `failed` or `empty`; a run that
  nobody started goes `due` → `missed`. The last four are end states, and no
  run leaves one.

  `report_state` says what becomes of the report, and is nil until the run
  ends:

    * `due`: this run's own report is to be posted under `report_message_id`;
    * `posted`: it is in the space since `reported_at`;
    * `held`: a missed run whose report waits for the job's next one;
    * `carried`: another run's report counts this one, and
      `report_message_id` is that report;
    * `dropped`: nothing is posted, because the job was paused.

  `missed_before` is how many earlier missed due times this run stands for.
  On a run with its own report it is the number the report names. On the
  oldest recorded run of a long gap it is the due times before it that got no
  row of their own.
  """

  use Ecto.Schema

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @open ~w(due running)
  @ended ~w(passed failed empty missed)

  @type t :: %__MODULE__{}

  schema "agent_job_runs" do
    field(:job_id, :binary_id)
    field(:agent_id, :binary_id)
    field(:space_id, :binary_id)
    field(:job_name, :string)
    field(:due_at, :utc_datetime_usec)
    field(:start_by, :utc_datetime_usec)
    field(:sent_at, :utc_datetime_usec)
    field(:send_count, :integer, default: 0)
    field(:started_at, :utc_datetime_usec)
    field(:finish_by, :utc_datetime_usec)
    field(:finished_at, :utc_datetime_usec)
    field(:late, :boolean, default: false)
    field(:status, :string)
    field(:cause, :string)
    field(:summary, :string)
    field(:artifacts, {:array, :map})
    field(:agent_check, :map)
    field(:core_check, :map)
    field(:missed_before, :integer, default: 0)
    field(:report_state, :string)
    field(:report_message_id, :binary_id)
    field(:report_space_id, :binary_id)
    field(:reported_at, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @doc "The statuses of a run that has not ended."
  @spec open_statuses() :: [String.t()]
  def open_statuses, do: @open

  @doc "The end states."
  @spec ended_statuses() :: [String.t()]
  def ended_statuses, do: @ended
end
