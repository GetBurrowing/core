defmodule Platform.SpaceGoals.CadenceTest do
  use ExUnit.Case, async: true

  alias Platform.SpaceGoals

  test "snap picks the nearest stop on a log scale" do
    for stop <- SpaceGoals.stops(), do: assert(SpaceGoals.snap(stop) == stop)

    # 84 is nearer to 60 by difference and by ratio; 88 is nearer to 60 by
    # difference (28 against 32) but to 120 by ratio.
    for {minutes, stop} <- [{3, 2}, {4, 5}, {7, 5}, {84, 60}, {88, 120}, {2000, 2160}] do
      assert {minutes, SpaceGoals.snap(minutes)} == {minutes, stop}
    end
  end

  test "every stop has its words" do
    assert Enum.map(SpaceGoals.stops(), &words(:every, &1)) == [
             "Every minute",
             "Every 2 minutes",
             "Every 5 minutes",
             "Every 10 minutes",
             "Every 15 minutes",
             "Every 30 minutes",
             "Every hour",
             "Every 2 hours",
             "Every 3 hours",
             "Every 4 hours",
             "Every 6 hours",
             "Every 8 hours",
             "Every 12 hours",
             "Every day",
             "Every 36 hours",
             "Every 2 days"
           ]

    assert words(:off, 60) == "Off"

    assert SpaceGoals.cadence_words(%{mode: :daily, every_minutes: nil, at_hour_utc: 9}) ==
             "Once a day at 09:00 UTC"
  end

  test "the priority bands change at 20/21, 40/41, 60/61 and 80/81" do
    bands = [
      {1, "Very low"},
      {20, "Very low"},
      {21, "Low"},
      {40, "Low"},
      {41, "Normal"},
      {60, "Normal"},
      {61, "High"},
      {80, "High"},
      {81, "Very high"},
      {100, "Very high"}
    ]

    for {n, label} <- bands, do: assert({n, SpaceGoals.priority_label(n)} == {n, label})
  end

  defp words(mode, minutes),
    do: SpaceGoals.cadence_words(%{mode: mode, every_minutes: minutes, at_hour_utc: nil})
end
