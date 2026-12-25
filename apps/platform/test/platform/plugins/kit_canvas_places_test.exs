defmodule Platform.Plugins.Kit.CanvasPlacesTest do
  @moduledoc """
  `Platform.Plugins.Kit.CanvasPlaces` (task 01a2abf4 stage 3): a plugin page
  shows at most 200 canvas blocks live, counted for the whole page in the
  process that renders it; a place is free again once its view has ended.

  The test process is the page. A block's view is a process that registers
  itself the way `Platform.Plugins.Kit.CanvasLive` does on its connected
  mount. Time is passed in, so nothing here waits.

  The same rules through a real plugin page are in
  `Platform.Plugins.KitCanvasLimitTest`.
  """
  use ExUnit.Case, async: true

  alias Phoenix.LiveView.Socket
  alias Platform.Plugins.Kit.CanvasPlaces

  @page %Socket{view: Plugins.Wall.Page}

  defp ids(prefix, range), do: Enum.map(range, &"#{prefix}#{&1}")

  # One render of the page at `now`: every block asks, in order.
  defp render_page(ids, now), do: Map.new(ids, &{&1, CanvasPlaces.request(@page, &1, now: now)})

  defp live(answers), do: for({id, :live} <- answers, do: id)
  defp cards(answers), do: for({id, :card} <- answers, do: id)

  defp start_view(id, page \\ self()) do
    test = self()

    pid =
      spawn(fn ->
        :ok = CanvasPlaces.started(%Socket{parent_pid: page, id: "pk-canvas-" <> id})
        send(test, {:started, id})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:started, ^id}
    pid
  end

  defp end_view(pid, how \\ :stop) do
    ref = Process.monitor(pid)
    if how == :crash, do: Process.exit(pid, :kill), else: send(pid, :stop)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
  end

  test "the number is 200" do
    assert CanvasPlaces.limit() == 200
  end

  test "200 blocks are all live" do
    answers = render_page(ids("w", 1..200), 0)
    assert length(live(answers)) == 200
    assert cards(answers) == []
  end

  for n <- [201, 300] do
    test "#{n} blocks: the first 200 are live, the rest are cards, and stay so" do
      all = ids("w", 1..unquote(n))
      answers = render_page(all, 0)
      assert Enum.sort(live(answers)) == Enum.sort(ids("w", 1..200))
      assert length(cards(answers)) == unquote(n) - 200

      views = Enum.map(live(answers), &start_view/1)
      # Later renders, with the views running: the same blocks, the same answers.
      assert render_page(all, 1_000) == answers
      assert render_page(Enum.reverse(all), 60_000) == answers
      Enum.each(views, &end_view/1)
    end
  end

  test "counted for the whole page: two sections of 150 give 200 live, not 300" do
    answers = render_page(ids("first-", 1..150) ++ ids("second-", 1..150), 0)
    assert length(live(answers)) == 200
    assert length(cards(answers)) == 100
  end

  test "paging through 15 pages of 20: every page is all live" do
    Enum.reduce(1..15, [], fn page, previous_views ->
      now = page * 5_000
      answers = render_page(ids("p#{page}-", 1..20), now)
      assert cards(answers) == [], "page #{page} shows cards"
      # The browser ends the views of the page just left after this render.
      Enum.each(previous_views, &end_view/1)
      Enum.map(live(answers), &start_view/1)
    end)
  end

  test "one removed, another added later: the new block is live" do
    all = ids("w", 1..200)
    assert cards(render_page(all, 0)) == []
    views = Map.new(all, &{&1, start_view(&1)})

    # Still full: one more would be a card.
    assert CanvasPlaces.request(@page, "extra", now: 500) == :card

    remaining = all -- ["w5"]
    assert cards(render_page(remaining, 1_000)) == []
    end_view(views["w5"])

    assert render_page(remaining ++ ["new"], 2_000)["new"] == :live
    # And it took the one place: the next one is a card again.
    assert CanvasPlaces.request(@page, "another", now: 2_500) == :card
  end

  describe "a view that crashes" do
    setup do
      all = ids("w", 1..202)
      answers = render_page(all, 0)
      assert Enum.sort(cards(answers)) == ["w201", "w202"]
      views = Map.new(live(answers), &{&1, start_view(&1)})
      assert render_page(all, 1_000) == answers
      %{all: all, views: views}
    end

    test "its place is given back, to exactly one waiting block", %{all: all, views: views} do
      end_view(views["w7"], :crash)

      # The page no longer shows the crashed block.
      answers = render_page(all -- ["w7"], 2_000)
      assert length(live(answers)) == 200
      assert [_one_card] = cards(answers)
      assert [got_it] = live(answers) -- ids("w", 1..200)
      start_view(got_it)

      # Nothing more is given out for the same crash on later renders.
      assert render_page(all -- ["w7"], 3_000) == answers
      assert render_page(all -- ["w7"], 60_000) == answers
    end

    test "while its block is still on the page it keeps the place it had",
         %{all: all, views: views} do
      end_view(views["w7"], :crash)

      # The browser starts a crashed view again. The block is rendered before
      # the two cards, so it still has its place and they stay cards.
      answers = render_page(all, 2_000)
      assert answers["w7"] == :live
      assert length(live(answers)) == 200
      assert Enum.sort(cards(answers)) == ["w201", "w202"]
    end
  end

  test "a view that never starts gives its place back after ten seconds, not before" do
    assert cards(render_page(ids("w", 1..200), 0)) == []
    assert CanvasPlaces.request(@page, "late", now: 9_000) == :card
    assert CanvasPlaces.request(@page, "late", now: 10_001) == :live
  end

  test "two people on the same page do not count towards each other" do
    test = self()

    pages =
      for person <- 1..2 do
        spawn_link(fn ->
          # Different blocks for each person: 300 in all.
          answers = render_page(ids("person#{person}-", 1..150), 0)
          send(test, {:page, person, length(live(answers)), length(cards(answers))})
        end)
      end

    for {_pid, person} <- Enum.with_index(pages, 1) do
      assert_receive {:page, ^person, 150, 0}
    end
  end

  test "a first render counts per request: the web server reuses its process" do
    Logger.metadata(request_id: "request-one")
    assert cards(render_page(ids("a", 1..200), 0)) == []
    assert CanvasPlaces.request(@page, "a201", now: 1) == :card

    Logger.metadata(request_id: "request-two")
    assert cards(render_page(ids("b", 1..200), 2)) == []
  end
end
