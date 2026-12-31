defmodule Platform.SpaceGoals.LockTest do
  @moduledoc """
  The row lock of a goal write (task 01a2cdeb-95e6 stage 1), over two real
  connections. In the sandbox every process shares one connection, so no lock
  can block; these tests commit their fixtures and delete them again.
  """
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Chat.Message
  alias Platform.Chat.Participant
  alias Platform.Chat.Space
  alias Platform.Repo
  alias Platform.SpaceGoals
  alias Platform.Tenancy.OrgMembership

  setup do
    n = System.unique_integer([:positive])

    {admin, space, seat} =
      unboxed(fn ->
        admin = Platform.TenancyFixtures.root_admin!()

        space =
          Repo.insert!(%Space{
            kind: "channel",
            name: "Goal lock #{n}",
            slug: "goal-lock-#{n}",
            goal: "Old",
            metadata: %{"goal_project_id" => "stale"}
          })

        seat =
          Repo.insert!(%Participant{
            space_id: space.id,
            participant_type: "user",
            participant_id: admin.id,
            role: "member",
            joined_at: DateTime.utc_now()
          })

        {admin, space, seat}
      end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(m in Message, where: m.space_id == ^space.id))
        Repo.delete_all(from(p in Participant, where: p.space_id == ^space.id))
        Repo.delete_all(from(s in Space, where: s.id == ^space.id))
        Repo.delete_all(from(e in Platform.Audit.Event, where: e.resource_id == ^space.id))
        Repo.delete_all(from(m in OrgMembership, where: m.user_id == ^admin.id))
        Repo.delete_all(from(u in User, where: u.id == ^admin.id))
      end)
    end)

    %{by: {:user, admin.id}, space: space, seat: seat}
  end

  # A fresh process: the test process is allowed on the sandbox owner, so
  # `unboxed_run/2` from it would silently run inside the sandbox.
  defp unboxed(fun), do: fun |> unboxed_task() |> Task.await(30_000)
  defp unboxed_task(fun), do: Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end)

  # Runs `fun` in a transaction and keeps it open until released.
  defp hold(fun, finish) do
    parent = self()

    task =
      unboxed_task(fn ->
        Repo.transaction(fn ->
          fun.()
          send(parent, :holding)

          receive do
            :release -> :ok
          after
            15_000 -> :timeout
          end

          finish.()
        end)
      end)

    assert_receive :holding, 10_000
    task
  end

  defp post(ctx) do
    Repo.transaction(fn ->
      Repo.query!("SET LOCAL lock_timeout = '2s'")

      Repo.insert!(%Message{
        space_id: ctx.space.id,
        participant_id: ctx.seat.id,
        content: "hello"
      })
    end)
  rescue
    error in Postgrex.Error -> {:blocked, error.postgres.code}
  end

  test "a message can be posted in the space while a goal write holds its lock", ctx do
    holder =
      hold(
        fn -> {:ok, _} = SpaceGoals.set(ctx.by, ctx.space.id, %{text: "New", priority: 60}) end,
        fn -> Repo.rollback(:done) end
      )

    posted = unboxed(fn -> post(ctx) end)

    send(holder.pid, :release)
    assert Task.await(holder, 15_000) == {:error, :done}
    assert {:ok, %Message{}} = posted
  end

  test "a goal write waits for a check-in that is writing the metadata, and keeps it", ctx do
    beat = %{"beat_at" => "2026-06-15T10:30:00Z"}

    holder =
      hold(
        fn ->
          metadata = Map.put(ctx.space.metadata, "goal_heartbeat", beat)
          Repo.update!(Ecto.Changeset.change(ctx.space, metadata: metadata))
        end,
        fn -> :ok end
      )

    # Removing the project scope writes the whole metadata map.
    writer =
      unboxed_task(fn ->
        SpaceGoals.set(ctx.by, ctx.space.id, %{text: "New", project_id: ""})
      end)

    assert Task.yield(writer, 500) == nil, "the goal write did not wait for the check-in"

    send(holder.pid, :release)
    assert Task.await(holder, 15_000) == {:ok, :ok}
    assert {:ok, %{text: "New"}} = Task.await(writer, 15_000)

    assert unboxed(fn -> Repo.get!(Space, ctx.space.id).metadata end) ==
             %{"goal_heartbeat" => beat}
  end
end
