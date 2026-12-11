defmodule Platform.Plugins.Directory.PublisherTest do
  @moduledoc """
  The publisher's claim discipline (task 01a26674 stage 4), copied from
  `Platform.Mail.Outbox`.

  These tests run OUTSIDE the SQL sandbox (`Sandbox.unboxed_run/2`): inside
  it every process shares one connection, so no row lock can block or be
  skipped. They commit their own request rows and delete them in `on_exit`.
  The rows are rollbacks of plugins nobody published, so processing one
  writes nothing but its own status.

  Mutation probe: dropping `SKIP LOCKED` from `Publisher.claim/1` fails
  "a claim skips a row another connection holds instead of waiting for it"
  (the claim blocks on the held row).
  """

  use Platform.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Plugins.Directory.{Publish, Publisher}

  setup do
    prefix = "pubtest#{System.unique_integer([:positive])}"

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(p in Publish, where: like(p.name, ^"#{prefix}%")))
      end)
    end)

    %{prefix: prefix}
  end

  # A fresh process: the test process is already allowed on the sandbox
  # owner, so `unboxed_run/2` from it would silently run inside it.
  defp unboxed(fun) do
    Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)
    |> Task.await(30_000)
  end

  defp unboxed_task(fun), do: Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)

  defp queue!(prefix, count) do
    unboxed(fn ->
      for i <- 1..count do
        Repo.insert!(
          Publish.changeset(%{
            kind: "republish",
            name: "#{prefix}_#{i}",
            republish_version: "0.0.#{i}",
            status: "queued"
          })
        ).id
      end
    end)
  end

  defp statuses(ids) do
    unboxed(fn ->
      Repo.all(from(p in Publish, where: p.id in ^ids, select: {p.id, p.status}))
    end)
    |> Map.new()
  end

  test "two concurrent run_once calls never process the same row twice", %{prefix: prefix} do
    ids = queue!(prefix, 12)

    [a, b] =
      for _ <- 1..2 do
        unboxed_task(fn -> Publisher.run_once(batch: 12) end)
      end
      |> Task.await_many(30_000)

    mine = fn results -> results |> Enum.map(& &1.publish_id) |> Enum.filter(&(&1 in ids)) end
    a_ids = mine.(a)
    b_ids = mine.(b)

    assert MapSet.disjoint?(MapSet.new(a_ids), MapSet.new(b_ids))
    assert Enum.sort(a_ids ++ b_ids) == Enum.sort(ids)
    assert length(Enum.uniq(a_ids ++ b_ids)) == length(a_ids ++ b_ids)

    # Every row was processed exactly once and ended failed (nothing to roll
    # back to), none left queued or running.
    assert statuses(ids) |> Map.values() |> Enum.uniq() == ["failed"]
  end

  test "a claim skips a row another connection holds instead of waiting for it", %{
    prefix: prefix
  } do
    [held, free] = queue!(prefix, 2)
    parent = self()

    holder =
      unboxed_task(fn ->
        Repo.transaction(fn ->
          Repo.query!("SELECT id FROM plugin_directory_publishes WHERE id = $1 FOR UPDATE", [
            Ecto.UUID.dump!(held)
          ])

          send(parent, :locked)

          receive do
            :release -> :ok
          after
            10_000 -> :timeout
          end
        end)
      end)

    assert_receive :locked, 5_000

    claimer = unboxed_task(fn -> Publisher.claim(10) end)

    claimed =
      case Task.yield(claimer, 3_000) do
        {:ok, ids} -> ids
        nil -> :blocked
      end

    send(holder.pid, :release)
    Task.await(holder, 15_000)

    if claimed == :blocked, do: Task.shutdown(claimer, :brutal_kill)

    refute claimed == :blocked, "claim/1 waited on a row another connection holds"
    assert free in claimed
    refute held in claimed

    # The held row is still queued for the next tick.
    assert statuses([held])[held] == "queued"
  end

  test "the publisher is off by default and starts only when explicitly enabled" do
    default = fn _app, _key, default -> default end
    on = fn :platform, :plugin_publisher_enabled, _default -> true end

    assert Platform.Application.maybe_add_plugin_publisher([], default) == []
    assert Platform.Application.maybe_add_plugin_publisher([], on) == [Publisher]
  end

  test "runtime config leaves the publisher off unless PLUGIN_PUBLISHER_ENABLED is true" do
    runtime = File.read!(Path.expand("../../../../config/runtime.exs", __DIR__))
    assert runtime =~ ~s|System.get_env("PLUGIN_PUBLISHER_ENABLED") == "true"|
  end
end
