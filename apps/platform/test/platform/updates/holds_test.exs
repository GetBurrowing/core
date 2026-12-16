defmodule Platform.Updates.HoldsTest do
  @moduledoc """
  `Platform.Updates.Holds.observe/2` (task 01a24683 stage 1): one hold row per
  held release, derived from the updater's normalized status.
  """

  use Platform.DataCase, async: true

  alias Platform.Repo
  alias Platform.Updates.Hold
  alias Platform.Updates.Holds

  @digest_a "ghcr.io/example/core@sha256:" <> String.duplicate("a", 64)
  @digest_b "ghcr.io/example/core@sha256:" <> String.duplicate("b", 64)
  @t0 ~U[2026-12-05 10:00:00.000000Z]
  @t1 ~U[2026-12-05 10:05:00.000000Z]
  @t2 ~U[2026-12-05 10:10:00.000000Z]

  # The shape `Platform.Updates.status/0` returns.
  defp status(overrides) do
    Map.merge(
      %{
        channel: "stable",
        auto_update: true,
        last_result: "ok",
        last_checked_at: "2026-12-05T09:59:00Z",
        deferred_since: nil,
        current: %{digest: nil, commit: nil},
        available: nil,
        last_rollback: nil,
        pending_irreversible: nil,
        last_request: nil,
        error: nil
      },
      overrides
    )
  end

  defp held(digest, extra \\ %{}) do
    status(
      Map.merge(
        %{
          last_result: "held_irreversible",
          available: %{digest: digest},
          pending_irreversible: ["20261201000000_drop_a.exs", "20261202000000_drop_b.exs"]
        },
        extra
      )
    )
  end

  defp rows, do: Hold |> order_by([h], asc: h.inserted_at, asc: h.id) |> Repo.all()

  describe "observe/2" do
    test "the first held status opens one hold for the available digest" do
      assert {:opened, %Hold{} = hold} = Holds.observe(held(@digest_a), @t0)

      assert hold.release_digest == @digest_a
      assert hold.held_since == @t0
      assert hold.auto_update == true

      assert hold.pending_irreversible == [
               "20261201000000_drop_a.exs",
               "20261202000000_drop_b.exs"
             ]

      assert hold.resolution == nil
      assert hold.last_try == nil
      assert [%Hold{id: id}] = rows()
      assert id == hold.id
      assert Holds.current().id == hold.id
    end

    # Mutation M1 (drop the unique index / on_conflict so every sweep inserts)
    # must turn this red.
    test "the same held status observed three times leaves exactly one row" do
      assert {:opened, hold} = Holds.observe(held(@digest_a), @t0)
      assert :unchanged = Holds.observe(held(@digest_a), @t1)
      assert :unchanged = Holds.observe(held(@digest_a), @t2)

      assert [%Hold{} = only] = rows()
      assert only.id == hold.id
      # held_since is the FIRST observation.
      assert only.held_since == @t0
    end

    test "a held status for a new digest replaces the old hold" do
      assert {:opened, old} = Holds.observe(held(@digest_a), @t0)
      assert {:opened, new} = Holds.observe(held(@digest_b), @t1)

      old = Repo.get!(Hold, old.id)
      assert old.resolution == "replaced"
      assert old.resolved_at == @t1
      assert new.release_digest == @digest_b
      assert new.resolution == nil
      assert Holds.current().id == new.id
      assert length(rows()) == 2
    end

    test "ok resolves every open hold as applied" do
      assert {:opened, hold} = Holds.observe(held(@digest_a), @t0)
      assert {:changed, [changed]} = Holds.observe(status(%{last_result: "ok"}), @t1)

      assert changed.id == hold.id
      assert changed.resolution == "applied"
      assert changed.resolved_at == @t1
      assert Holds.current() == nil
      assert :unchanged = Holds.observe(status(%{last_result: "ok"}), @t2)
    end

    test "up_to_date resolves the open hold as applied" do
      assert {:opened, _} = Holds.observe(held(@digest_a), @t0)

      assert {:changed, [%Hold{resolution: "applied"}]} =
               Holds.observe(status(%{last_result: "up_to_date"}), @t1)
    end

    test "refused with reason dump_failed sets last_try backup_failed at last_checked_at" do
      assert {:opened, _} = Holds.observe(held(@digest_a), @t0)

      refused =
        held(@digest_a, %{
          last_result: "refused",
          last_checked_at: "2026-12-05T10:04:30Z",
          last_request: %{request_id: "r-1", result: "refused", reason: "dump_failed"}
        })

      assert {:changed, [hold]} = Holds.observe(refused, @t1)
      assert hold.last_try == "backup_failed"
      assert hold.last_try_at == ~U[2026-12-05 10:04:30.000000Z]
      assert hold.resolution == nil
      # The same refusal again changes nothing.
      assert :unchanged = Holds.observe(refused, @t2)
    end

    test "refused for another reason keeps the hold open without a last_try" do
      assert {:opened, _} = Holds.observe(held(@digest_a), @t0)

      refused =
        held(@digest_a, %{
          last_result: "refused",
          last_request: %{request_id: "r-1", result: "refused", reason: "rate_limited"}
        })

      assert :unchanged = Holds.observe(refused, @t1)
      assert %Hold{last_try: nil, resolution: nil} = Holds.current()
    end

    test "failed_rollback_blocked sets last_try update_failed" do
      assert {:opened, _} = Holds.observe(held(@digest_a), @t0)

      failed =
        held(@digest_a, %{
          last_result: "failed_rollback_blocked",
          last_checked_at: "2026-12-05T10:06:00Z"
        })

      assert {:changed, [hold]} = Holds.observe(failed, @t1)
      assert hold.last_try == "update_failed"
      assert hold.last_try_at == ~U[2026-12-05 10:06:00.000000Z]
      assert hold.resolution == nil
    end

    test "keep-open results leave the hold open and record an auto_update flip" do
      assert {:opened, _} = Holds.observe(held(@digest_a), @t0)

      for result <- ~w(checked deferred_meeting_live no_release_on_channel held_irreversible) do
        assert :unchanged = Holds.observe(held(@digest_a, %{last_result: result}), @t1)
      end

      assert {:changed, [hold]} =
               Holds.observe(held(@digest_a, %{last_result: "checked", auto_update: false}), @t2)

      assert hold.auto_update == false
      assert hold.resolution == nil
    end

    # Task 01a25c59 stage 3: a run that refused a pull below the free-disk
    # floor resolves nothing (holds.ex: any other result changes nothing).
    test "low_disk leaves an open hold open" do
      assert {:opened, hold} = Holds.observe(held(@digest_a), @t0)

      low =
        held(@digest_a, %{
          last_result: "low_disk",
          disk: %{free_bytes: 1_073_741_824, floor_bytes: 4_294_967_296, low: true}
        })

      assert :unchanged = Holds.observe(low, @t1)
      assert %Hold{resolution: nil, last_try: nil} = current = Holds.current()
      assert current.id == hold.id
      assert [_only] = rows()
    end

    test "not_installed and an unreadable status change nothing" do
      assert {:opened, hold} = Holds.observe(held(@digest_a), @t0)

      assert :unchanged = Holds.observe(:not_installed, @t1)
      assert :unchanged = Holds.observe({:error, :malformed}, @t1)

      assert [%Hold{} = only] = rows()
      assert only == Repo.get!(Hold, hold.id)
      assert only.resolution == nil
    end

    test "not_installed with no hold writes nothing" do
      assert :unchanged = Holds.observe(:not_installed, @t0)
      assert rows() == []
      assert Holds.current() == nil
    end

    test "a held status with no available digest opens nothing" do
      assert :unchanged = Holds.observe(held(nil, %{available: nil}), @t0)
      assert rows() == []
    end

    test "a release whose hold was applied is not held again" do
      assert {:opened, _} = Holds.observe(held(@digest_a), @t0)
      assert {:changed, _} = Holds.observe(status(%{last_result: "ok"}), @t1)
      assert :unchanged = Holds.observe(held(@digest_a), @t2)
      assert Holds.current() == nil
      assert length(rows()) == 1
    end
  end

  describe "states_for/1" do
    test "keys each hold's state by id and skips unknown ids" do
      {:opened, a} = Holds.observe(held(@digest_a), @t0)
      {:opened, b} = Holds.observe(held(@digest_b), @t1)

      {:changed, _} =
        Holds.observe(
          held(@digest_b, %{last_result: "refused", last_request: %{reason: "dump_failed"}}),
          @t2
        )

      missing = Ecto.UUID.generate()

      assert Holds.states_for([a.id, b.id, missing, a.id]) == %{
               a.id => %{open?: false, resolution: "replaced", last_try: nil},
               b.id => %{open?: true, resolution: nil, last_try: "backup_failed"}
             }

      assert Holds.states_for([]) == %{}
    end

    # Context boundary: HoldNotices calls into Inbox, so Inbox must reach
    # hold facts only through Holds and never name the schema.
    test "the Inbox context never names the Hold schema" do
      source = File.read!(Path.join(File.cwd!(), "lib/platform/inbox.ex"))
      refute source =~ ~r/Updates\.Hold\b/
      assert source =~ "Holds.states_for("
    end
  end
end
