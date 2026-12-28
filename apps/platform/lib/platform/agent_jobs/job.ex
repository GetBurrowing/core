defmodule Platform.AgentJobs.Job do
  @moduledoc """
  A timed job an agent has (task 01a2a5fc): what to do, when, in which space
  it reports, and what makes a run count. Written through
  `Platform.AgentJobs`, and by `Platform.AgentJobs.Runs` for `next_due_at`,
  `held_since` and a pause that a run caused.

    * `status`: `on` or `paused`. A paused job has no `next_due_at`.
    * `paused_reason`: `requested` (the agent or a person paused it),
      `five_failures`, `space_unavailable`, `unknown_time_zone` or
      `bad_schedule`.
    * `paused_at`: the last pause. It stays when the job is turned on again,
      because failures from before it no longer count towards the next pause.
    * `held_since`: the agent itself is paused or archived since this due
      time; the job writes no more runs until the agent is active again.
    * `expects`: `%{"kind" => "report" | "canvas" | "file", "min" => n}`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, Platform.Types.UUIDv7, autogenerate: true}
  @foreign_key_type :binary_id

  @type t :: %__MODULE__{}

  @kinds ~w(report canvas file)
  @max_min 20
  @window 5..720

  schema "agent_jobs" do
    field(:agent_id, :binary_id)
    field(:space_id, :binary_id)
    field(:name, :string)
    field(:instructions, :string)
    field(:schedule, :string)
    field(:time_zone, :string)
    field(:check_text, :string)
    field(:expects, :map, default: %{"kind" => "report", "min" => 1})
    field(:start_within_min, :integer, default: 30)
    field(:finish_within_min, :integer, default: 60)
    field(:status, :string, default: "on")
    field(:paused_reason, :string)
    field(:paused_at, :utc_datetime_usec)
    field(:next_due_at, :utc_datetime_usec)
    field(:held_since, :utc_datetime_usec)

    timestamps(type: :utc_datetime_usec)
  end

  @doc """
  The fields a caller may set. The schedule itself, the space and the limits
  over all jobs are checked in `Platform.AgentJobs`, which knows the agent.
  """
  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(job, attrs) do
    job
    |> cast(attrs, [
      :space_id,
      :name,
      :instructions,
      :schedule,
      :time_zone,
      :check_text,
      :expects,
      :start_within_min,
      :finish_within_min
    ])
    |> update_change(:name, &trim/1)
    |> update_change(:schedule, &trim/1)
    |> validate_required([
      :space_id,
      :name,
      :instructions,
      :schedule,
      :time_zone,
      :check_text,
      :expects,
      :start_within_min,
      :finish_within_min
    ])
    |> validate_length(:name, max: 120)
    |> validate_length(:instructions, max: 20_000)
    |> validate_length(:check_text, max: 4_000)
    |> validate_window(:start_within_min)
    |> validate_window(:finish_within_min)
    |> validate_expects()
    |> foreign_key_constraint(:agent_id)
    |> foreign_key_constraint(:space_id)
    |> unique_constraint(:name,
      name: :agent_jobs_agent_id_name_index,
      message: "is already used by another timed job of this agent"
    )
  end

  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value), do: value

  defp validate_window(changeset, field) do
    first..last//_ = @window

    validate_inclusion(changeset, field, @window,
      message: "must be between #{first} and #{last} minutes"
    )
  end

  defp validate_expects(changeset) do
    case fetch_change(changeset, :expects) do
      {:ok, %{} = expects} ->
        case normalize_expects(expects) do
          {:ok, normal} -> put_change(changeset, :expects, normal)
          {:error, message} -> add_error(changeset, :expects, message)
        end

      _ ->
        changeset
    end
  end

  defp normalize_expects(expects) do
    expects = Map.new(expects, fn {key, value} -> {to_string(key), value} end)
    kind = to_string(expects["kind"] || "report")
    min = Map.get(expects, "min", 1)

    cond do
      Map.keys(expects) -- ["kind", "min"] != [] ->
        {:error, "takes only kind and min"}

      kind not in @kinds ->
        {:error, "kind must be one of #{Enum.join(@kinds, ", ")}"}

      not is_integer(min) or min not in 1..@max_min ->
        {:error, "min must be a whole number from 1 to #{@max_min}"}

      kind == "report" and min != 1 ->
        {:error, "min must be 1 for a report, because a run has one report"}

      true ->
        {:ok, %{"kind" => kind, "min" => min}}
    end
  end
end
