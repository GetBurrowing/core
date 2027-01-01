defmodule Platform.SpaceGoals.Cadence do
  @moduledoc """
  The pure half of `Platform.SpaceGoals`: the check-in stops, their words, the
  priority bands and when the next check-in falls. No database.
  """

  @stops [1, 2, 5, 10, 15, 30, 60, 120, 180, 240, 360, 480, 720, 1440, 2160, 2880]
  @max_minutes 2880
  @default_minutes 1440

  # The shortest rhythm an agent may ask for by itself. Everything reads it from
  # here: the refusal, and the text the agent's tool shows. People may always go
  # down to the first stop. Must be a stop.
  @agent_min_minutes 60

  @type mode :: :every | :daily | :off
  @type t :: %{
          required(:mode) => mode(),
          required(:every_minutes) => pos_integer() | nil,
          required(:at_hour_utc) => 0..23 | nil,
          optional(atom()) => term()
        }

  @doc "The cadence stops, in minutes, shortest first."
  @spec stops() :: [pos_integer()]
  def stops, do: @stops

  @doc "The longest cadence, in minutes."
  @spec max_minutes() :: pos_integer()
  def max_minutes, do: @max_minutes

  @doc "The cadence a new goal starts with: once a day."
  @spec default_minutes() :: pos_integer()
  def default_minutes, do: @default_minutes

  @doc "The shortest cadence an agent may set, in minutes. A person's is the first stop."
  @spec agent_min_minutes() :: pos_integer()
  def agent_min_minutes, do: @agent_min_minutes

  @doc "The stop nearest to `minutes` on a log scale."
  @spec snap(pos_integer()) :: pos_integer()
  def snap(minutes) when is_integer(minutes) and minutes >= 1 do
    Enum.min_by(@stops, &abs(:math.log(&1) - :math.log(minutes)))
  end

  @doc """
  A cadence in words. A daily hour is in UTC; a screen that knows the
  viewer's time zone renders its own.
  """
  @spec words(t()) :: String.t()
  def words(%{mode: :off}), do: "Off"

  def words(%{mode: :daily, at_hour_utc: hour}) do
    "Once a day at #{hour |> Integer.to_string() |> String.pad_leading(2, "0")}:00 UTC"
  end

  def words(%{mode: :every, every_minutes: minutes}), do: every_words(minutes)

  defp every_words(1), do: "Every minute"
  defp every_words(60), do: "Every hour"
  defp every_words(1440), do: "Every day"
  defp every_words(2880), do: "Every 2 days"
  defp every_words(minutes) when rem(minutes, 60) == 0, do: "Every #{div(minutes, 60)} hours"
  defp every_words(minutes), do: "Every #{minutes} minutes"

  @doc "The band of a priority number."
  @spec priority_label(1..100) :: String.t()
  def priority_label(n) when n in 1..20, do: "Very low"
  def priority_label(n) when n in 21..40, do: "Low"
  def priority_label(n) when n in 41..60, do: "Normal"
  def priority_label(n) when n in 61..80, do: "High"
  def priority_label(n) when n in 81..100, do: "Very high"

  @doc "Whether two settings check in at the same rhythm, whatever unused fields hold."
  @spec same?(t(), t()) :: boolean()
  def same?(a, b), do: rhythm(a) == rhythm(b)

  defp rhythm(%{mode: :every, every_minutes: minutes}), do: {:every, minutes}
  defp rhythm(%{mode: :daily, at_hour_utc: hour}), do: {:daily, hour}
  defp rhythm(%{mode: mode}), do: mode

  @doc """
  When the next check-in falls: the interval counted from `last_check_at` (from
  `now` when there was none, and possibly already past), the next occurrence of
  a daily hour strictly after `now`, or nil when off.
  """
  @spec next_check_at(t(), DateTime.t() | nil, DateTime.t()) :: DateTime.t() | nil
  def next_check_at(%{mode: :off}, _last_check_at, _now), do: nil

  def next_check_at(%{mode: :every, every_minutes: minutes}, last_check_at, now),
    do: DateTime.add(last_check_at || now, minutes, :minute)

  def next_check_at(%{mode: :daily, at_hour_utc: hour}, _last_check_at, now) do
    today = DateTime.new!(DateTime.to_date(now), Time.new!(hour, 0, 0, {0, 6}))
    if DateTime.after?(today, now), do: today, else: DateTime.add(today, 1, :day)
  end
end
