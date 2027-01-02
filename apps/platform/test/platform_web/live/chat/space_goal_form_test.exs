defmodule PlatformWeb.ChatLive.SpaceGoalFormTest do
  @moduledoc """
  The pure half of a space's Goal page (task 01a2cdeb-95e6 stage 4): the slider
  tracks, the draft and the lines that depend on the clock.
  """
  use ExUnit.Case, async: true

  alias Platform.SpaceGoals.Cadence
  alias PlatformWeb.ChatLive.SpaceGoalForm, as: Form

  @now ~U[2026-06-15 14:10:00.000000Z]
  @leader "leader-1"
  @leaders %{
    locked?: false,
    options: [
      %{agent_id: @leader, name: "Leader", unavailable: nil},
      %{agent_id: "leader-2", name: "Other", unavailable: nil}
    ]
  }

  defp goal(attrs \\ %{}) do
    Map.merge(
      %{
        text: "Find three dinner recipes",
        leader: %{agent_id: @leader, name: "Leader"},
        mode: :every,
        every_minutes: 240,
        at_hour_utc: nil,
        priority: 50,
        project_id: nil,
        next_check_at: ~U[2026-06-15 16:00:00.000000Z],
        last_check_at: ~U[2026-06-15 12:00:00.000000Z]
      },
      attrs
    )
  end

  defp line(draft_attrs, goal, leader \\ "Leader", zone \\ nil) do
    draft = Map.merge(Form.draft(goal, @leaders, now: @now), draft_attrs)
    Form.next_line(draft, goal, leader, zone, @now)
  end

  describe "snapping" do
    # The client's test holds the same numbers (assets/test/hooks/goal_slider.test.js).
    test "the track is logarithmic, from one minute to two days" do
      assert Enum.map(Cadence.stops(), &Form.position/1) ==
               [0, 87, 202, 289, 340, 427, 514, 601, 652, 688, 739, 775, 826, 913, 964, 1000]
    end

    test "every position snaps to the nearest stop, and every stop to itself" do
      for minutes <- Cadence.stops(), do: assert(Form.stop_at(Form.position(minutes)) == minutes)

      assert Form.stop_at(43) == 1
      assert Form.stop_at(44) == 2
      assert Form.stop_at(500) == 60
      assert Form.stop_at(700) == 240
      assert Form.stop_at(1000) == 2880
    end

    test "what the client gets says the server's words" do
      stops = Form.cadence_stops()
      assert length(stops) == 16
      assert %{at: 0, words: "Every minute", hint: "About 1,440 check-ins a day"} = hd(stops)

      assert Enum.map(stops, & &1.hint) |> Enum.take(-4) == [
               "About 2 check-ins a day",
               "About 1 check-in a day",
               "About 2 check-ins every 3 days",
               "About 1 check-in every 2 days"
             ]

      assert Form.priority_bands() == [
               %{to: 20, words: "Very low"},
               %{to: 40, words: "Low"},
               %{to: 60, words: "Normal"},
               %{to: 80, words: "High"},
               %{to: 100, words: "Very high"}
             ]
    end
  end

  describe "the draft" do
    test "a new goal starts at every day, normal priority and no leader" do
      assert %{text: "", leader: "", mode: :every, minutes: 1440, priority: 50, project: ""} =
               Form.draft(nil, @leaders, now: @now)
    end

    test "the only agent of a one-to-one DM is filled in" do
      locked = %{locked?: true, options: [hd(@leaders.options)]}
      assert Form.draft(nil, locked).leader == @leader
      assert Form.draft(goal(%{leader: nil}), locked).leader == @leader
    end

    test "a leader who is not listed any more is not pre-selected" do
      gone = goal(%{leader: %{agent_id: "gone", name: "Gone"}})
      assert Form.draft(gone, @leaders).leader == ""
      assert Form.draft(goal(), @leaders).leader == @leader
    end

    test "a position becomes its stop, and what no control can send changes nothing" do
      form = Form.new(Form.draft(goal(), @leaders))

      assert Form.change(form, %{"cadence" => "500"}).draft.minutes == 60
      assert Form.change(form, %{"mode" => "daily", "hour" => "16"}).draft.hour_utc == 16

      for params <- [
            %{"cadence" => "1001"},
            %{"cadence" => "soon"},
            %{"mode" => "often"},
            %{"hour" => "24"},
            %{"priority" => "0"},
            %{"priority" => "101"},
            %{"text" => %{"a" => "b"}},
            %{}
          ] do
        assert Form.change(form, params) == form
      end
    end

    test "only the chosen way to check in is sent, and the leader always" do
      draft = Form.draft(goal(%{leader: nil}), @leaders)
      attrs = Form.attrs(draft, true)

      assert attrs == %{
               text: draft.text,
               leader_agent_id: "",
               mode: :every,
               every_minutes: 240,
               priority: 50,
               project_id: ""
             }

      assert %{at_hour_utc: 9} = daily = Form.attrs(%{draft | mode: :daily, hour_utc: 9}, false)
      refute Map.has_key?(daily, :every_minutes)
      refute Map.has_key?(daily, :project_id)
      off = Form.attrs(%{draft | mode: :off}, false)
      refute Map.has_key?(off, :every_minutes) or Map.has_key?(off, :at_hour_utc)
    end

    test "a change from elsewhere moves every field this person did not touch" do
      form = Form.new(Form.draft(goal(), @leaders))
      refute Form.dirty?(form)
      typed = Form.change(form, %{"text" => "Find four"})
      assert Form.dirty?(typed)

      elsewhere = Form.draft(goal(%{text: "Find five", priority: 90}), @leaders)
      rebased = Form.rebase(typed, elsewhere)
      assert %{text: "Find four", priority: 90} = rebased.draft
      assert rebased.base == elsewhere
      assert Form.dirty?(rebased)

      # Nothing typed: the form simply follows.
      assert Form.rebase(form, elsewhere) == Form.new(elsewhere)
    end
  end

  describe "the next check-in" do
    test "is read from the goal while its schedule is untouched" do
      assert line(%{}, goal()) == "Next check: today at 4:00 PM"

      assert line(%{}, goal(%{next_check_at: ~U[2026-06-16 01:30:00Z]})) ==
               "Next check: tomorrow at 1:30 AM"

      assert line(%{}, goal(%{next_check_at: ~U[2026-06-17 09:00:00Z]})) ==
               "Next check: in 2 days at 9:00 AM"
    end

    test "is in the viewer's zone, day included" do
      assert line(%{}, goal(), "Leader", "America/Chicago") == "Next check: today at 11:00 AM"
      assert line(%{}, goal(), "Leader", "Asia/Tokyo") == "Next check: tomorrow at 1:00 AM"
    end

    test "a changed rhythm counts from the last check-in, a new goal's from now" do
      assert line(%{minutes: 360}, goal()) == "Next check: today at 6:00 PM"
      assert line(%{mode: :daily, hour_utc: 9}, goal()) == "Next check: tomorrow at 9:00 AM"
      assert line(%{minutes: 60}, nil) == "Next check: today at 3:10 PM"
    end

    test "says when it is due and waits, when it is off, and when nobody leads" do
      due = goal(%{next_check_at: ~U[2026-06-15 14:09:00Z]})
      assert line(%{}, due) == "Due now, waiting for Leader"
      assert line(%{minutes: 60}, goal()) == "Due now, waiting for Leader"
      assert line(%{}, goal(), nil) == "Paused until a leader is chosen."

      for leader <- ["Leader", nil] do
        assert line(%{mode: :off}, goal(), leader) ==
                 "Agents will not check progress on this goal until you turn it back on."
      end
    end
  end

  test "the rhythm after the goal's sentence" do
    tails =
      for minutes <- [1, 15, 60, 240, 720, 1440, 2880],
          do: Form.tail(%{mode: :every, every_minutes: minutes})

    assert tails == [
             "· checked every minute",
             "· checked every 15 min",
             nil,
             "· checked every 4 h",
             "· checked twice a day",
             "· checked daily",
             "· checked every 2 days"
           ]

    assert Form.tail(%{mode: :daily}) == "· checked daily"
    assert Form.tail(%{mode: :off}) == "· not checked automatically"
  end

  test "past moments, in the viewer's zone" do
    assert Form.moment(~U[2026-06-15 08:00:00Z], nil, @now) == "Today, 8:00 AM"
    assert Form.moment(~U[2026-06-14 17:00:00Z], nil, @now) == "Yesterday, 5:00 PM"
    assert Form.moment(~U[2026-06-15 02:00:00Z], "America/Chicago", @now) == "Yesterday, 9:00 PM"
    assert Form.moment(~U[2026-05-02 17:00:00Z], nil, @now) == "2 May"
    assert Form.moment(~U[2025-12-20 17:00:00Z], nil, @now) == "20 Dec 2025"
  end

  test "a daily hour is offered and written in the viewer's time" do
    options = Form.hour_options("America/Chicago", @now)
    assert length(options) == 24
    assert hd(options) == {"12:00 AM", 5}
    assert {"11:00 AM", 16} in options
    assert {"4:00 PM", 16} in Form.hour_options(nil, @now)

    daily = %{mode: :daily, at_hour_utc: 16, every_minutes: nil}
    assert Form.cadence_words(daily, "America/Chicago", @now) == "Once a day at 11:00 AM"
    assert Form.cadence_words(%{goal() | mode: :every}, nil, @now) == "Every 4 hours"
  end

  test "a refused changeset is answered by field name, never with the goal" do
    changeset =
      {%{goal: nil}, %{goal: :string}}
      |> Ecto.Changeset.cast(%{goal: "secret plans"}, [:goal])
      |> Ecto.Changeset.add_error(:goal, "too long")

    assert Form.refusal(changeset, "channel") ==
             {:text, "Write the goal in at most 500 characters."}
  end
end
