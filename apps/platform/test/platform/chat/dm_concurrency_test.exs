defmodule Platform.Chat.DmConcurrencyTest do
  @moduledoc """
  Task 01a2627c-5d0b-7000-8a4a-39fc0b6932f2 stage 1: opening a DM is
  idempotent under concurrency.

  `Chat.find_or_create_dm/4` and `Chat.find_or_create_agent_dm/2` each run a
  SELECT for an existing DM and, on a miss, INSERT a new space. Nothing
  serializes the two, so callers released together on independent database
  connections (sandbox `:auto`) can each miss and each insert, leaving two
  live DMs for one pair. Every concurrency test below releases its callers
  with a `:go` barrier and then counts the live DMs holding both parties;
  a failure prints the iteration and the count as `dms=<n>`.

  The last test is sequential: opening a DM by agent slug must land on the
  same DM as opening it by agent id.

  Rows are committed (shared sandbox), so every test deletes what it created
  in `on_exit`, keyed on a per-test name prefix, including the audit rows the
  chat telemetry handler commits for each space and participant.
  """

  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{Participant, Space}
  alias Platform.Repo

  # 200 iterations of a barrier-released race can outlast ExUnit's default
  # 60 s per-test timeout on a loaded box.
  @moduletag timeout: 600_000

  @iterations 200
  @racers 4

  setup do
    Sandbox.mode(Repo, :auto)
    prefix = "dmrace#{System.unique_integer([:positive])}"

    on_exit(fn ->
      cleanup!(prefix)
      Sandbox.mode(Repo, :manual)
    end)

    {:ok, prefix: prefix}
  end

  defp cleanup!(prefix) do
    Sandbox.mode(Repo, :auto)
    like = prefix <> "%"
    user_ids = Repo.all(from(u in User, where: like(u.email, ^like), select: u.id))
    agent_ids = Repo.all(from(a in Agent, where: like(a.slug, ^like), select: a.id))

    space_ids =
      Repo.all(
        from(p in Participant,
          where:
            (p.participant_type == "user" and p.participant_id in ^user_ids) or
              (p.participant_type == "agent" and p.participant_id in ^agent_ids),
          distinct: true,
          select: p.space_id
        )
      )

    # The chat telemetry handler commits an audit row per space and
    # participant. Left behind, 200 iterations of them crowd the oldest-first
    # `Audit.list/1` window other suites read.
    resource_ids = Enum.map(space_ids ++ user_ids ++ agent_ids, &to_string/1)
    actor_ids = user_ids ++ agent_ids

    Repo.delete_all(
      from(e in Platform.Audit.Event,
        where: e.resource_id in ^resource_ids or e.actor_id in ^actor_ids
      )
    )

    Repo.delete_all(from(p in Participant, where: p.space_id in ^space_ids))
    Repo.delete_all(from(s in Space, where: s.id in ^space_ids))
    Repo.delete_all(from(a in Agent, where: a.id in ^agent_ids))
    Repo.delete_all(from(u in User, where: u.id in ^user_ids))
  end

  defp user!(prefix, tag) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      name: "Race #{tag} #{n}",
      email: "#{prefix}-#{tag}-#{n}@example.com",
      oidc_sub: "#{prefix}-#{tag}-#{n}"
    })
  end

  defp agent!(prefix) do
    n = System.unique_integer([:positive])

    {:ok, agent} =
      %Agent{}
      |> Agent.changeset(%{
        slug: "#{prefix}-agent-#{n}",
        name: "Race agent #{n}",
        status: "active"
      })
      |> Repo.insert()

    agent
  end

  # Live DMs holding both parties, whichever side opened them.
  defp dm_count({type_a, id_a}, {type_b, id_b}) do
    Repo.aggregate(
      from(s in Space,
        join: pa in Participant,
        on: pa.space_id == s.id,
        join: pb in Participant,
        on: pb.space_id == s.id,
        where:
          s.kind == "dm" and s.is_direct == true and is_nil(s.archived_at) and
            pa.participant_type == ^type_a and pa.participant_id == ^id_a and
            pb.participant_type == ^type_b and pb.participant_id == ^id_b,
        select: s.id,
        distinct: true
      ),
      :count
    )
  end

  # Starts one task per fun, waits until all are parked on the barrier, then
  # releases them together and collects the results in order.
  defp race(funs) do
    parent = self()

    tasks =
      for fun <- funs do
        Task.async(fn ->
          send(parent, {:ready, self()})

          receive do
            :go -> fun.()
          end
        end)
      end

    for _ <- tasks, do: assert_receive({:ready, _}, 5_000)
    Enum.each(tasks, &send(&1.pid, :go))
    Task.await_many(tasks, 30_000)
  end

  defp assert_one_dm!(i, results, party_a, party_b) do
    count = dm_count(party_a, party_b)

    assert count == 1,
           "iteration #{i}: dms=#{count} results=#{inspect(Enum.map(results, &result_id/1))}"

    ids = Enum.map(results, &result_id/1)

    assert Enum.all?(results, &match?({:ok, %Space{}}, &1)),
           "iteration #{i}: not every caller got {:ok, space}: #{inspect(results)}"

    assert length(Enum.uniq(ids)) == 1,
           "iteration #{i}: callers got different spaces #{inspect(ids)}"
  end

  defp result_id({:ok, %Space{id: id}}), do: id
  defp result_id(other), do: other

  test "concurrent find_or_create_dm for one user/agent pair yields one DM", %{prefix: prefix} do
    for i <- 1..@iterations do
      user = user!(prefix, "u")
      agent = agent!(prefix)

      results =
        race(
          for _ <- 1..@racers do
            fn -> Chat.find_or_create_dm(user.id, "agent", agent.id) end
          end
        )

      assert_one_dm!(i, results, {"user", user.id}, {"agent", agent.id})
    end
  end

  test "concurrent user-to-user opens from both ends yield one DM", %{prefix: prefix} do
    for i <- 1..@iterations do
      a = user!(prefix, "a")
      b = user!(prefix, "b")

      results =
        race([
          fn -> Chat.find_or_create_dm(a.id, "user", b.id) end,
          fn -> Chat.find_or_create_dm(b.id, "user", a.id) end
        ])

      assert_one_dm!(i, results, {"user", a.id}, {"user", b.id})
    end
  end

  test "concurrent agent-initiated and user-initiated opens yield one DM", %{prefix: prefix} do
    for i <- 1..@iterations do
      user = user!(prefix, "u")
      agent = agent!(prefix)

      results =
        race([
          fn -> Chat.find_or_create_agent_dm(agent.id, user.id) end,
          fn -> Chat.find_or_create_dm(user.id, "agent", agent.id) end
        ])

      assert_one_dm!(i, results, {"user", user.id}, {"agent", agent.id})
    end
  end

  test "an archived keyed DM is not reopened: a fresh open mints a new live DM", %{
    prefix: prefix
  } do
    user = user!(prefix, "u")
    agent = agent!(prefix)

    assert {:ok, %Space{id: first_id} = first} =
             Chat.find_or_create_dm(user.id, "agent", agent.id)

    assert first.dm_key == Chat.dm_pair_key({"user", user.id}, {"agent", agent.id})

    assert {:ok, _} = Chat.archive_space(first)

    assert {:ok, %Space{id: second_id} = second} =
             Chat.find_or_create_dm(user.id, "agent", agent.id)

    assert second_id != first_id
    assert second.dm_key == first.dm_key
    assert is_nil(Repo.get!(Space, second_id).archived_at)
    assert Repo.get!(Space, first_id).archived_at != nil
    assert dm_count({"user", user.id}, {"agent", agent.id}) == 1

    assert {:ok, %Space{id: ^second_id}} = Chat.find_or_create_agent_dm(agent.id, user.id)
  end

  test "find_or_create_dm by agent slug returns the same DM as by id", %{prefix: prefix} do
    user = user!(prefix, "u")
    agent = agent!(prefix)

    assert {:ok, %Space{id: by_id}} = Chat.find_or_create_dm(user.id, "agent", agent.id)
    assert {:ok, %Space{id: by_slug}} = Chat.find_or_create_dm(user.id, "agent", agent.slug)
    assert {:ok, %Space{id: by_slug_again}} = Chat.find_or_create_dm(user.id, "agent", agent.slug)

    count = dm_count({"user", user.id}, {"agent", agent.id})
    assert count == 1, "dms=#{count} by_id=#{by_id} by_slug=#{by_slug} again=#{by_slug_again}"
    assert by_slug == by_id
    assert by_slug_again == by_id
  end
end
