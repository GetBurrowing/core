defmodule Platform.AgentJobs.Schedule do
  @moduledoc """
  When a timed job is due (task 01a2a5fc). Pure.

  The five fields are parsed by `Platform.Responsibilities.Cron.parse/1` and
  mean what they mean there. Finding the times is done here, because `Cron`
  walks real minutes and compares them with the wall clock, which goes wrong
  for a person's schedule when the clocks change:

    * a time inside the spring gap never matches, so that day has no run;
    * a time in the repeated autumn hour matches twice;
    * `Cron.next_fire_after/3` jumps "24 minus hour" hours to reach the next
      day, which after a 23-hour day lands at 01:00 and passes over 00:xx.

  This module goes day by day in the job's own zone instead, and turns each
  wall-clock time of a day into real instants:

    * **the hour is fixed** (`30 2 * * *`, `0 9,17 * * 1-5`): a time that does
      not exist runs once, at the first minute after the gap; a time that
      occurs twice runs once, at the first;
    * **the hour is `*`, a range or a step** (`15 * * * *`, `0 8-18 * * *`):
      every real hour that matches runs, the repeated one included, and the
      missing one does not.

  A time zone has to be an IANA name the zone database knows. There is no
  fallback to UTC anywhere in this module: an unknown zone is an error.
  """

  alias Platform.Responsibilities.Cron

  # Four years and a day: `0 0 29 2 *` asked on 1 March of a leap year.
  @horizon_days 4 * 366 + 1

  @enforce_keys [:spec, :zone, :fixed_hour?]
  defstruct [:spec, :zone, :fixed_hour?]

  @type t :: %__MODULE__{spec: Cron.spec(), zone: String.t(), fixed_hour?: boolean()}
  @type error :: :bad_schedule | :unknown_time_zone

  @doc "Parses a 5-field cron `expression` read in the IANA zone `zone`."
  @spec parse(term(), term()) :: {:ok, t()} | {:error, error()}
  def parse(expression, zone) when is_binary(expression) do
    with {:ok, spec} <- parse_spec(expression),
         :ok <- known_zone(zone) do
      {:ok, %__MODULE__{spec: spec, zone: zone, fixed_hour?: fixed_hour?(expression)}}
    end
  end

  def parse(_expression, _zone), do: {:error, :bad_schedule}

  defp parse_spec(expression) do
    case Cron.parse(expression) do
      {:ok, spec} -> {:ok, spec}
      _ -> {:error, :bad_schedule}
    end
  end

  defp known_zone(zone) when is_binary(zone) and zone != "" do
    case DateTime.shift_zone(~U[2026-01-01 00:00:00Z], zone) do
      {:ok, _} -> :ok
      _ -> {:error, :unknown_time_zone}
    end
  end

  defp known_zone(_zone), do: {:error, :unknown_time_zone}

  defp fixed_hour?(expression) do
    [_minute, hour | _] = String.split(expression)
    not String.contains?(hour, ["*", "-", "/"])
  end

  @doc "The first due time strictly after `after_at`, in UTC."
  @spec next_after(t(), DateTime.t()) :: {:ok, DateTime.t()} | {:error, :never}
  def next_after(%__MODULE__{} = schedule, %DateTime{} = after_at) do
    after_at
    |> stream(schedule)
    |> Enum.at(0)
    |> case do
      nil -> {:error, :never}
      at -> {:ok, at}
    end
  end

  @doc "Every due time after `after_at` and at or before `until`, oldest first."
  @spec times(t(), DateTime.t(), DateTime.t()) :: [DateTime.t()]
  def times(%__MODULE__{} = schedule, %DateTime{} = after_at, %DateTime{} = until) do
    after_at
    |> stream(schedule, local_date(until, schedule.zone))
    |> Enum.take_while(&(DateTime.compare(&1, until) != :gt))
  end

  @doc """
  The smallest number of wall-clock minutes between two times of this
  schedule, or `:infinity` when it names one time on days that never follow
  each other. Read from the fields, so a rare schedule is judged like a
  frequent one. A clock change can move two times closer; that is not counted.
  """
  @spec shortest_gap_minutes(t()) :: non_neg_integer() | :infinity
  def shortest_gap_minutes(%__MODULE__{} = schedule) do
    minutes = for {hour, minute} <- wall_times(schedule), do: hour * 60 + minute
    within = minutes |> Enum.zip(Enum.drop(minutes, 1)) |> Enum.map(fn {a, b} -> b - a end)

    overnight =
      if consecutive_days?(schedule),
        do: [24 * 60 + List.first(minutes) - List.last(minutes)],
        else: []

    Enum.min(within ++ overnight, fn -> :infinity end)
  end

  defp consecutive_days?(schedule) do
    first = ~D[2028-01-01]

    first
    |> Date.range(Date.add(first, @horizon_days))
    |> Stream.map(&date_matches?(&1, schedule.spec))
    |> Stream.chunk_every(2, 1, :discard)
    |> Enum.any?(&(&1 == [true, true]))
  end

  # ── Days to instants ──────────────────────────────────────────────────

  defp stream(after_at, schedule, last_date \\ nil) do
    # The day before too: a time moved out of a gap at midnight belongs to the
    # day it was asked for and falls on the next one.
    first = Date.add(local_date(after_at, schedule.zone), -1)
    last = if last_date, do: Date.add(last_date, 1), else: Date.add(first, @horizon_days)

    first
    |> Date.range(last, 1)
    |> Stream.filter(&date_matches?(&1, schedule.spec))
    |> Stream.flat_map(&instants(&1, schedule))
    |> Stream.filter(&(DateTime.compare(&1, after_at) == :gt))
    |> Stream.dedup()
  end

  defp instants(date, schedule) do
    schedule
    |> wall_times()
    |> Enum.flat_map(fn {hour, minute} ->
      date
      |> NaiveDateTime.new!(Time.new!(hour, minute, 0, {0, 6}))
      |> DateTime.from_naive(schedule.zone)
      |> real_times(schedule.fixed_hour?)
    end)
    |> Enum.map(&%{DateTime.shift_zone!(&1, "Etc/UTC") | microsecond: {0, 6}})
    |> Enum.sort(DateTime)
    |> Enum.dedup()
  end

  defp real_times({:ok, at}, _fixed_hour?), do: [at]
  defp real_times({:ambiguous, first, _second}, true), do: [first]
  defp real_times({:ambiguous, first, second}, false), do: [first, second]
  defp real_times({:gap, _before, first_after}, true), do: [first_after]
  defp real_times({:gap, _before, _after}, false), do: []

  defp wall_times(%{spec: spec}) do
    for hour <- values(spec.hour, 0..23), minute <- values(spec.minute, 0..59), do: {hour, minute}
  end

  defp values(nil, all), do: Enum.to_list(all)
  defp values(%MapSet{} = set, _all), do: Enum.sort(set)

  defp date_matches?(date, spec) do
    member?(spec.day, date.day) and member?(spec.month, date.month) and
      member?(spec.dow, rem(Date.day_of_week(date), 7))
  end

  defp member?(nil, _value), do: true
  defp member?(%MapSet{} = set, value), do: MapSet.member?(set, value)

  defp local_date(at, zone), do: at |> DateTime.shift_zone!(zone) |> DateTime.to_date()
end
