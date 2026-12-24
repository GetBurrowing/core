defmodule Platform.AgentJobs.ScheduleTest do
  @moduledoc """
  Clock changes in 2027 (task 01a2a5fc stage 1).

    * Europe/Paris: 28 March, 02:00 becomes 03:00 (01:00Z); 31 October, 03:00
      becomes 02:00 (01:00Z).
    * Australia/Sydney: 3 October, 02:00 becomes 03:00 (2 October 16:00Z);
      4 April, 03:00 becomes 02:00 (3 April 16:00Z).

  Three tests also show what `Cron` does with the same schedule. If one of
  those halves fails, `Cron` has changed and `Schedule` may no longer need to
  find the times itself.
  """
  use ExUnit.Case, async: true

  alias Platform.AgentJobs.Schedule
  alias Platform.Responsibilities.Cron

  defp times(expression, zone, from, until) do
    {:ok, schedule} = Schedule.parse(expression, zone)
    listed = Schedule.times(schedule, from, until)

    # The two readers agree: stepping from one time to the next gives the list.
    stepped =
      from
      |> Stream.iterate(&elem(Schedule.next_after(schedule, &1), 1))
      |> Stream.drop(1)
      |> Enum.take_while(&(DateTime.compare(&1, until) != :gt))

    assert stepped == listed
    Enum.map(listed, &(&1 |> DateTime.truncate(:second) |> DateTime.to_iso8601()))
  end

  defp cron_times(expression, zone, from, until) do
    {:ok, spec} = Cron.parse(expression)

    from
    |> Stream.iterate(&elem(Cron.next_fire_after(&1, spec, timezone: zone), 1))
    |> Stream.drop(1)
    |> Enum.take_while(&(DateTime.compare(&1, until) != :gt))
    |> Enum.map(&(&1 |> DateTime.truncate(:second) |> DateTime.to_iso8601()))
  end

  describe "the hour is fixed" do
    test "a daily time in the spring gap runs once, right after the gap" do
      paris = ["30 2 * * *", "Europe/Paris", ~U[2027-03-26 12:00:00Z], ~U[2027-03-29 12:00:00Z]]

      assert apply(&times/4, paris) ==
               ["2027-03-27T01:30:00Z", "2027-03-28T01:00:00Z", "2027-03-29T00:30:00Z"]

      assert apply(&cron_times/4, paris) == ["2027-03-27T01:30:00Z", "2027-03-29T00:30:00Z"]

      assert times(
               "30 2 * * *",
               "Australia/Sydney",
               ~U[2027-10-01 12:00:00Z],
               ~U[2027-10-04 12:00:00Z]
             ) == ["2027-10-01T16:30:00Z", "2027-10-02T16:00:00Z", "2027-10-03T15:30:00Z"]
    end

    test "a daily time in the repeated hour runs once, at the first" do
      paris = ["30 2 * * *", "Europe/Paris", ~U[2027-10-30 12:00:00Z], ~U[2027-11-01 12:00:00Z]]
      assert apply(&times/4, paris) == ["2027-10-31T00:30:00Z", "2027-11-01T01:30:00Z"]

      assert apply(&cron_times/4, paris) ==
               ["2027-10-31T00:30:00Z", "2027-10-31T01:30:00Z", "2027-11-01T01:30:00Z"]

      assert times(
               "30 2 * * *",
               "Australia/Sydney",
               ~U[2027-04-03 12:00:00Z],
               ~U[2027-04-04 17:00:00Z]
             ) == ["2027-04-03T15:30:00Z", "2027-04-04T16:30:00Z"]
    end

    test "between the two occurrences of a repeated time, the next one is tomorrow's" do
      {:ok, schedule} = Schedule.parse("30 2 * * *", "Europe/Paris")

      assert {:ok, next} = Schedule.next_after(schedule, ~U[2027-10-31 00:45:00Z])
      assert DateTime.compare(next, ~U[2027-11-01 01:30:00Z]) == :eq
    end

    test "02:00 local stays 02:00 local across a change" do
      assert times(
               "0 2 * * *",
               "Europe/Paris",
               ~U[2027-03-26 12:00:00Z],
               ~U[2027-03-30 12:00:00Z]
             ) ==
               [
                 "2027-03-27T01:00:00Z",
                 "2027-03-28T01:00:00Z",
                 "2027-03-29T00:00:00Z",
                 "2027-03-30T00:00:00Z"
               ]

      assert times(
               "0 2 * * *",
               "Australia/Sydney",
               ~U[2027-04-02 12:00:00Z],
               ~U[2027-04-05 17:00:00Z]
             ) ==
               ["2027-04-02T15:00:00Z", "2027-04-03T15:00:00Z", "2027-04-04T16:00:00Z"] ++
                 ["2027-04-05T16:00:00Z"]
    end

    test "a 00:30 job on the day after a spring change is not skipped" do
      paris = ["30 0 * * 1", "Europe/Paris", ~U[2027-03-27 12:00:00Z], ~U[2027-04-05 12:00:00Z]]
      assert apply(&times/4, paris) == ["2027-03-28T22:30:00Z", "2027-04-04T22:30:00Z"]
      assert apply(&cron_times/4, paris) == ["2027-04-04T22:30:00Z"]

      assert times(
               "30 0 * * 1",
               "Australia/Sydney",
               ~U[2027-10-02 10:00:00Z],
               ~U[2027-10-10 12:00:00Z]
             ) == ["2027-10-03T13:30:00Z"]
    end

    test "several times moved out of one gap are one run" do
      assert times(
               "0,20,40 2 * * *",
               "Europe/Paris",
               ~U[2027-03-28 00:00:00Z],
               ~U[2027-03-28 12:00:00Z]
             ) == ["2027-03-28T01:00:00Z"]
    end
  end

  describe "the hour is *, a range or a step" do
    test "an hourly job runs in both repeated hours" do
      for hours <- ["*", "0-23", "*/1"] do
        assert times(
                 "15 #{hours} * * *",
                 "Europe/Paris",
                 ~U[2027-10-30 23:00:00Z],
                 ~U[2027-10-31 02:30:00Z]
               ) == [
                 "2027-10-30T23:15:00Z",
                 "2027-10-31T00:15:00Z",
                 "2027-10-31T01:15:00Z",
                 "2027-10-31T02:15:00Z"
               ]
      end

      assert times(
               "15 * * * *",
               "Australia/Sydney",
               ~U[2027-04-03 14:30:00Z],
               ~U[2027-04-03 17:30:00Z]
             ) == ["2027-04-03T15:15:00Z", "2027-04-03T16:15:00Z", "2027-04-03T17:15:00Z"]
    end

    test "an hourly job has no run for the missing hour, and none is moved" do
      assert times(
               "15 * * * *",
               "Europe/Paris",
               ~U[2027-03-28 00:00:00Z],
               ~U[2027-03-28 02:30:00Z]
             ) == ["2027-03-28T00:15:00Z", "2027-03-28T01:15:00Z", "2027-03-28T02:15:00Z"]

      assert times(
               "15 2-2 * * *",
               "Europe/Paris",
               ~U[2027-03-28 00:00:00Z],
               ~U[2027-03-28 12:00:00Z]
             ) ==
               []
    end
  end

  describe "parse/2" do
    test "an unknown zone is an error, never UTC" do
      for zone <- ["Mars/Olympus", "", nil, "+02:00"] do
        assert Schedule.parse("0 2 * * *", zone) == {:error, :unknown_time_zone}
      end
    end

    test "a schedule that is not five good fields is an error" do
      for expression <- ["", "0 2 * *", "61 2 * * *", "0 24 * * *", "0 2 * * 7", "@daily", nil] do
        assert Schedule.parse(expression, "Etc/UTC") == {:error, :bad_schedule}
      end
    end

    test "29 February is found, 30 February never comes" do
      {:ok, leap} = Schedule.parse("0 0 29 2 *", "Etc/UTC")
      assert {:ok, at} = Schedule.next_after(leap, ~U[2028-03-01 00:00:00Z])
      assert DateTime.to_date(at) == ~D[2032-02-29]

      {:ok, never} = Schedule.parse("0 0 30 2 *", "Etc/UTC")
      assert Schedule.next_after(never, ~U[2028-03-01 00:00:00Z]) == {:error, :never}
    end
  end

  test "the shortest gap is read from the fields, over midnight too" do
    gap = fn expression ->
      {:ok, schedule} = Schedule.parse(expression, "Etc/UTC")
      Schedule.shortest_gap_minutes(schedule)
    end

    assert gap.("*/15 * * * *") == 15
    assert gap.("*/10 * * * *") == 10
    assert gap.("0,5 0 1 1 *") == 5
    assert gap.("55 23,0 * * *") == 60
    assert gap.("0,50 0,23 * * *") == 10
    assert gap.("0,50 0,23 * * 1") == 50
    assert gap.("0 2 * * *") == 24 * 60
    assert gap.("0 2 * * 1") == :infinity
  end
end
