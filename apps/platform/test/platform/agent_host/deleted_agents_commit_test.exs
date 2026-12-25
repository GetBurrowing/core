defmodule Platform.AgentHost.DeletedAgentsCommitTest do
  @moduledoc """
  Task 01a29e24 stage 1: the stop goes out AFTER the delete has committed.

  Under the sandbox nothing really commits, so a stop sent as the last step
  inside the transaction would look the same as one sent after it. These tests
  delete a committed agent on a real connection and read the message the
  reconciler got. The reconciler is suspended meanwhile, so the message stays
  in its mailbox: `Process.info/2` from the process that sent it always sees
  it, with no waiting.

  A trigger that is checked at COMMIT makes the commit itself fail. It names
  one agent id, and every row and the trigger are removed again.
  """
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.AgentHost.{DeletedAgents, Reconciler}
  alias Platform.Agents.{Agent, AgentRuntime}
  alias Platform.Repo
  alias PlatformWeb.ControlCenter.AgentData

  @block "test_01a29e24_block_agent_commit"

  setup do
    n = System.unique_integer([:positive])

    {owner, agent, runtime} =
      unboxed(fn ->
        owner =
          Repo.insert!(%User{
            email: "deleted-commit-#{n}@example.com",
            name: "Deleted commit #{n}",
            oidc_sub: "oidc-deleted-commit-#{n}"
          })

        agent =
          %Agent{}
          |> Agent.changeset(%{
            slug: "deleted-commit-#{n}",
            name: "Commit #{n}",
            status: "active"
          })
          |> Repo.insert!()

        runtime =
          %AgentRuntime{}
          |> AgentRuntime.changeset(%{
            runtime_id: "deleted-commit-rt-#{n}",
            owner_user_id: owner.id,
            agent_id: agent.id,
            status: "active",
            managed_by: "install",
            harness: "claude_code",
            desired_state: "running"
          })
          |> Repo.insert!()

        {owner, agent, runtime}
      end)

    reconciler = Process.whereis(Reconciler)
    :ok = :sys.suspend(reconciler)

    on_exit(fn ->
      :sys.resume(reconciler)

      unboxed(fn ->
        Repo.query!("DROP TRIGGER IF EXISTS #{@block} ON agents")
        Repo.query!("DROP FUNCTION IF EXISTS #{@block}()")
        Repo.delete_all(from(d in DeletedAgents, where: d.agent_id == ^agent.id))
        Repo.delete_all(from(r in AgentRuntime, where: r.id == ^runtime.id))
        Repo.delete_all(from(a in Agent, where: a.id == ^agent.id))
        Repo.delete_all(from(u in User, where: u.id == ^owner.id))
      end)
    end)

    %{agent: agent, runtime: runtime, reconciler: reconciler}
  end

  # A fresh process, so that it is not on any sandbox connection.
  defp unboxed(fun),
    do: Task.async(fn -> Sandbox.unboxed_run(Repo, fun) end) |> Task.await(60_000)

  # Called by the process that ran the delete.
  defp stops(reconciler, agent_id) do
    {:messages, messages} = Process.info(reconciler, :messages)
    Enum.count(messages, &(&1 == {:stop_requested, agent_id}))
  end

  test "a delete whose commit fails sends nothing and keeps the agent", %{
    agent: agent,
    runtime: runtime,
    reconciler: reconciler
  } do
    unboxed(fn ->
      Repo.query!("""
      CREATE FUNCTION #{@block}() RETURNS trigger AS $$
      BEGIN RAISE EXCEPTION 'forced commit failure'; END;
      $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE CONSTRAINT TRIGGER #{@block} AFTER DELETE ON agents
      DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (OLD.id = '#{agent.id}')
      EXECUTE FUNCTION #{@block}()
      """)
    end)

    sent =
      unboxed(fn ->
        assert_raise Postgrex.Error, ~r/forced commit failure/, fn ->
          AgentData.delete_agent(agent)
        end

        stops(reconciler, agent.id)
      end)

    assert sent == 0

    unboxed(fn ->
      assert Repo.get(Agent, agent.id)
      refute DeletedAgents.recorded?(agent.id)
      assert %{status: "active", desired_state: "running"} = Repo.get!(AgentRuntime, runtime.id)
    end)
  end

  test "once the delete has committed, one stop is sent", %{agent: agent, reconciler: reconciler} do
    sent =
      unboxed(fn ->
        assert :ok = AgentData.delete_agent(agent)
        stops(reconciler, agent.id)
      end)

    assert sent == 1

    # From another connection.
    unboxed(fn ->
      assert Repo.get(Agent, agent.id) == nil
      assert DeletedAgents.recorded?(agent.id)
    end)
  end
end
