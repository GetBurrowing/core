defmodule Platform.Updates.HoldWatcherTest do
  @moduledoc """
  `Platform.Updates.HoldWatcher` (task 01a24683 stage 1): the sweep reads the
  status (or the `:status` seam) and writes holds through `Holds.observe/2`.
  """

  # async: false: setup_updater_dirs mutates the Platform.Updates app env.
  use Platform.DataCase, async: false

  import Platform.UpdaterFixtures

  alias Platform.Repo
  alias Platform.Updates.Hold
  alias Platform.Updates.Holds
  alias Platform.Updates.HoldWatcher

  @digest "ghcr.io/example/core@sha256:" <> String.duplicate("c", 64)
  @now ~U[2026-12-05 12:00:00.000000Z]

  setup :setup_updater_dirs

  defp held_json do
    %{
      "last_result" => "held_irreversible",
      "available" => %{"digest" => @digest},
      "pending_irreversible" => ["20261201000000_drop_a.exs"]
    }
  end

  test "sweep/1 with the :status and :now seams writes without reading the file" do
    status = %{
      channel: "stable",
      auto_update: false,
      last_result: "held_irreversible",
      last_checked_at: nil,
      deferred_since: nil,
      current: nil,
      available: %{digest: @digest},
      last_rollback: nil,
      pending_irreversible: ["20261201000000_drop_a.exs"],
      last_request: nil,
      error: nil
    }

    assert {:opened, hold} = HoldWatcher.sweep(status: status, now: @now)
    assert hold.held_since == @now
    assert hold.auto_update == false
  end

  test "sweep/1 reads status.json when no :status is given; the same file three times is one row",
       ctx do
    write_status!(ctx.status_path, held_json())

    assert {:opened, _} = HoldWatcher.sweep(now: @now)
    assert :unchanged = HoldWatcher.sweep(now: @now)
    assert :unchanged = HoldWatcher.sweep(now: @now)
    assert Repo.aggregate(Hold, :count) == 1
  end

  test "sweep/1 with no updater installed writes nothing" do
    assert :unchanged = HoldWatcher.sweep(now: @now)
    assert Repo.aggregate(Hold, :count) == 0
  end

  test "the GenServer sweeps after first_sweep_ms", ctx do
    write_status!(ctx.status_path, held_json())

    pid =
      start_supervised!(
        {HoldWatcher,
         name: :"hold_watcher_#{System.unique_integer([:positive])}",
         first_sweep_ms: 0,
         interval_ms: 60_000}
      )

    # The first :sweep goes through a timer even at 0 ms, so wait for its
    # effect. Shared sandbox (async: false) lets the watcher reach the Repo.
    assert Process.alive?(pid)
    assert %Hold{release_digest: @digest} = await_hold(50)
  end

  defp await_hold(0), do: Holds.current()

  defp await_hold(tries) do
    case Holds.current() do
      nil ->
        Process.sleep(20)
        await_hold(tries - 1)

      hold ->
        hold
    end
  end
end
