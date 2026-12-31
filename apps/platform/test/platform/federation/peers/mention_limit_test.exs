defmodule Platform.Federation.Peers.MentionLimitTest do
  # async: false — uses the named table of the application's MentionLimit.
  use ExUnit.Case, async: false

  alias Platform.Federation.Peers.MentionLimit

  # Far ahead, so the running sweep never takes these windows for past ones.
  @now 4_000_000_000_000
  @window 600_000

  setup do
    MentionLimit.reset()
    on_exit(&MentionLimit.reset/0)
  end

  test "an author gets author_limit/0 targets per window, then the next window is fresh" do
    for _ <- 1..MentionLimit.author_limit() do
      assert MentionLimit.take("peer-a", "author", 1, @now) == :ok
    end

    assert MentionLimit.take("peer-a", "author", 1, @now) == {:error, :author_limit}
    assert MentionLimit.take("peer-a", "other", 1, @now) == :ok
    assert MentionLimit.take("peer-b", "author", 1, @now) == :ok
    assert MentionLimit.take("peer-a", "author", 1, @now + @window) == :ok
  end

  test "a message that does not fit is refused whole and counts nothing" do
    assert MentionLimit.take("peer-a", "author", 8, @now) == :ok
    assert MentionLimit.take("peer-a", "author", 3, @now) == {:error, :author_limit}
    assert MentionLimit.take("peer-a", "author", 2, @now) == :ok

    # The refused 3 were given back to the peer too: 10 used, 50 left.
    for n <- 1..10, do: assert(MentionLimit.take("peer-a", "author-#{n}", 5, @now) == :ok)
    assert MentionLimit.take("peer-a", "last", 1, @now) == {:error, :peer_limit}
  end

  test "agent wakes have their own bucket per channel" do
    assert MentionLimit.take_wakes("space-a", 4, @now) == :ok
    assert MentionLimit.take_wakes("space-a", 3, @now) == {:error, :wake_limit}
    assert MentionLimit.take_wakes("space-a", 2, @now) == :ok
    assert MentionLimit.take_wakes("space-a", 1, @now) == {:error, :wake_limit}

    assert MentionLimit.take_wakes("space-b", 6, @now) == :ok
    assert MentionLimit.take_wakes("space-a", 6, @now + @window) == :ok
    assert MentionLimit.take("peer-a", "author", 10, @now) == :ok

    assert MentionLimit.return_wakes("space-a", 2, @now) == :ok
    assert MentionLimit.take_wakes("space-a", 2, @now) == :ok
  end

  test "rotating author keys does not get past the peer's limit" do
    results =
      for n <- 1..(MentionLimit.peer_limit() + 1),
          do: MentionLimit.take("peer-a", "author-#{n}", 1, @now)

    assert Enum.count(results, &(&1 == :ok)) == MentionLimit.peer_limit()
    assert List.last(results) == {:error, :peer_limit}
  end
end
