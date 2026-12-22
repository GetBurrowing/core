defmodule Platform.AgentHost.DeletedAgentsTest do
  @moduledoc """
  Task 01a29e24 stage 1: deleting an agent records it and tells the agent
  host to stop it, once the delete has committed.

  The host is a real `PlatformWeb.AgentHostSocket` connection joined from the
  test, so a stop is asserted as the push the daemon would receive. What a
  delete whose COMMIT fails does needs a real transaction, which the sandbox
  has not: see `deleted_agents_commit_test.exs`.
  """
  use PlatformWeb.ChannelCase, async: false

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.AgentHost
  alias Platform.AgentHost.{DeletedAgents, Reconciler}
  alias Platform.Agents.{Agent, AgentRuntime, NativeAgents}
  alias Platform.Agents.Burrow.Starter
  alias Platform.ExternalAgents
  alias Platform.Federation
  alias Platform.Repo
  alias PlatformWeb.ControlCenter.AgentData

  @token "agent-host-token-01a29e24-deleted"

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, @token)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "deleted-agents-#{n}@example.com",
        name: "Deleted agents #{n}",
        oidc_sub: "oidc-deleted-agents-#{n}"
      })

    %{owner: owner}
  end

  defp native!(owner, harness \\ "claude_code") do
    n = System.unique_integer([:positive])

    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: "Hosted #{n}", harness: harness})

    {agent, runtime}
  end

  # A federated agent: its runtime runs on someone else's machine.
  defp federated! do
    n = System.unique_integer([:positive])

    {:ok, agent, runtime, _token} =
      Federation.provision_agent_runtime(
        Platform.TenancyFixtures.root_admin!().id,
        %{slug: "deleted-fed-#{n}", name: "Federated #{n}", status: "active"},
        %{runtime_id: "deleted-fed-rt-#{n}", tool_profile: AgentRuntime.default_tool_profile()}
      )

    {agent, runtime}
  end

  defp join_host!(agents) do
    {:ok, socket} =
      connect(PlatformWeb.AgentHostSocket, %{},
        connect_info: %{x_headers: [{"x-agent-host-token", @token}]}
      )

    {:ok, _reply, channel} = subscribe_and_join(socket, "agent_host:control", %{})
    ref = push(channel, "host.inventory", %{"profile" => "contained", "agents" => agents})
    assert_reply ref, :ok
    channel
  end

  defp reported(%Agent{id: id}, state), do: %{"agent_id" => id, "state" => state}

  # An agent that should run and that the host reports as `state`.
  defp hosted!(owner, state, harness \\ "claude_code") do
    {agent, runtime} = native!(owner, harness)
    {:ok, _} = NativeAgents.set_desired_state(agent, "running")
    join_host!([reported(agent, state)])
    {agent, runtime}
  end

  defp records, do: Repo.all(from(d in "deleted_agents", select: type(d.agent_id, Ecto.UUID)))

  describe "deleting an agent this install runs" do
    for harness <- ["claude_code", "codex", "openai_compatible"],
        state <- ["running", "starting", "crashed", "stopped"] do
      test "a delete sends agent.stop for a #{state} #{harness} agent", %{owner: owner} do
        {agent, _runtime} = native!(owner, unquote(harness))
        join_host!([reported(agent, unquote(state))])
        # The join itself stops an agent that is up and should not be.
        if unquote(state) != "stopped", do: assert_push("agent.stop", _, 1_000)

        assert :ok = AgentData.delete_agent(agent)

        assert_push "agent.stop", %{"agent_id" => stopped}, 1_000
        assert stopped == agent.id
        refute_push "agent.stop", _
        assert Repo.get(Agent, agent.id) == nil
      end
    end

    test "the delete is recorded, with a time", %{owner: owner} do
      {agent, _runtime} = hosted!(owner, "running")
      before = DateTime.utc_now()

      assert :ok = AgentData.delete_agent(agent)

      assert [%DeletedAgents{agent_id: id, deleted_at: at}] = Repo.all(DeletedAgents)
      assert id == agent.id
      assert DateTime.compare(at, before) in [:gt, :eq]
      assert DeletedAgents.recorded?(agent.id)
    end

    test "another agent on the same host gets no stop and no record", %{owner: owner} do
      {agent, _} = native!(owner)
      {other, _} = native!(owner)
      for a <- [agent, other], do: {:ok, _} = NativeAgents.set_desired_state(a, "running")
      join_host!([reported(agent, "running"), reported(other, "running")])

      assert :ok = AgentData.delete_agent(agent)

      assert_push "agent.stop", %{"agent_id" => stopped}, 1_000
      assert stopped == agent.id
      refute_push "agent.stop", _
      refute DeletedAgents.recorded?(other.id)
      assert Repo.get(Agent, other.id)
    end

    test "a failed delete leaves the agent running", %{owner: owner} do
      {agent, runtime} = hosted!(owner, "running")
      # Rolled back with the test, like the rows.
      Repo.query!("""
      CREATE FUNCTION test_01a29e24_block_agent_delete() RETURNS trigger AS $$
      BEGIN RAISE EXCEPTION 'forced agent delete failure'; END;
      $$ LANGUAGE plpgsql
      """)

      Repo.query!("""
      CREATE TRIGGER test_01a29e24_block_agent_delete BEFORE DELETE ON agents
      FOR EACH ROW EXECUTE FUNCTION test_01a29e24_block_agent_delete()
      """)

      assert_raise Postgrex.Error, ~r/forced agent delete failure/, fn ->
        AgentData.delete_agent(agent)
      end

      refute_push "agent.stop", _, 300
      assert records() == []
      assert Repo.get(Agent, agent.id)

      row = Repo.get!(AgentRuntime, runtime.id)
      assert row.status == "active"
      assert row.agent_id == agent.id
      assert row.desired_state == "running"
      assert %{state: :running} = AgentHost.status(agent)
    end

    test "a delete returns while the reconciler is suspended", %{owner: owner} do
      {agent, _runtime} = hosted!(owner, "running")
      reconciler = Process.whereis(Reconciler)
      :ok = :sys.suspend(reconciler)

      result =
        try do
          task = Task.async(fn -> AgentData.delete_agent(agent) end)
          Task.yield(task, 3_000) || Task.shutdown(task, :brutal_kill)
        after
          :sys.resume(reconciler)
        end

      assert result == {:ok, :ok}
      assert DeletedAgents.recorded?(agent.id)
      # The stop waited for the reconciler, not the delete.
      assert_push "agent.stop", %{"agent_id" => stopped}, 1_000
      assert stopped == agent.id
    end

    test "a delete with no host connected succeeds and records", %{owner: owner} do
      {agent, _runtime} = native!(owner)
      refute AgentHost.connected?()
      reconciler = Process.whereis(Reconciler)

      assert :ok = AgentData.delete_agent(agent)

      assert records() == [agent.id]
      # The stop had nowhere to go and did not hurt the reconciler.
      assert Reconciler.host_pid() == nil
      assert Process.whereis(Reconciler) == reconciler
    end

    test "the same delete twice with a stale struct gives :ok and one record", %{owner: owner} do
      {agent, _runtime} = hosted!(owner, "running")

      assert :ok = AgentData.delete_agent(agent)
      assert_push "agent.stop", _, 1_000
      assert :ok = AgentData.delete_agent(agent)

      assert records() == [agent.id]
      refute_push "agent.stop", _
    end

    test "an agent whose row went without a record is not found, and gets no record", %{
      owner: owner
    } do
      {agent, _runtime} = hosted!(owner, "running")
      Repo.delete_all(from(a in Agent, where: a.id == ^agent.id))

      assert {:error, :not_found} = AgentData.delete_agent(agent)

      assert records() == []
      refute_push "agent.stop", _
    end

    test "deleting an agent that has an older record renews its time", %{owner: owner} do
      {agent, _runtime} = native!(owner)
      old = ~U[2020-01-01 00:00:00.000000Z]
      Repo.insert!(%DeletedAgents{agent_id: agent.id, deleted_at: old})

      assert :ok = AgentData.delete_agent(agent)

      assert [%DeletedAgents{deleted_at: at}] = Repo.all(DeletedAgents)
      assert DateTime.compare(at, old) == :gt
    end
  end

  describe "deleting an agent this install does not run" do
    test "an agent with an external runtime is deleted without any push to the host" do
      {agent, _runtime} = federated!()
      join_host!([])

      assert :ok = AgentData.delete_agent(agent)

      refute_push "agent.stop", _, 300
      assert records() == [agent.id]
    end

    test "an HTTP agent is recorded, sends nothing, and a second delete is not found" do
      n = System.unique_integer([:positive])

      {:ok, agent} =
        ExternalAgents.create_external_agent(%{
          slug: "deleted-http-#{n}",
          name: "HTTP #{n}",
          status: "active",
          endpoint_kind: "openai_compat",
          base_url: "https://api.example.com/v1",
          model: "test-model"
        })

      join_host!([])

      assert {:ok, %Agent{}} = ExternalAgents.delete_external_agent(agent)
      assert {:error, :not_found} = ExternalAgents.delete_external_agent(agent)

      assert records() == [agent.id]
      refute_push "agent.stop", _, 300
    end
  end

  test "retiring the starter and archiving an agent record nothing", %{owner: owner} do
    {agent, _runtime} = hosted!(owner, "running")

    {:ok, _} = Starter.activate(agent)
    {:ok, retired} = Starter.retire(agent)
    {:ok, _} = retired |> Agent.changeset(%{status: "archived"}) |> Repo.update()

    assert records() == []
    refute_push "agent.stop", _
  end

  describe "the migration" do
    @version 20_261_222_150_000
    @migration Platform.Repo.Migrations.CreateDeletedAgents
    @opts [log: false, log_migrations_sql: false, migration_lock: false]

    defp columns do
      Repo.query!("""
      SELECT column_name, data_type, is_nullable FROM information_schema.columns
      WHERE table_name = 'deleted_agents' ORDER BY column_name
      """).rows
    end

    test "goes up, down and up, and the table holds an id and a time only" do
      [path] =
        Path.wildcard(Path.join(:code.priv_dir(:platform), "repo/migrations/#{@version}_*.exs"))

      unless Code.ensure_loaded?(@migration), do: Code.require_file(path)

      expected = [
        ["agent_id", "uuid", "NO"],
        ["deleted_at", "timestamp without time zone", "NO"]
      ]

      assert columns() == expected
      assert :ok = Ecto.Migrator.down(Repo, @version, @migration, @opts)
      assert columns() == []
      assert :ok = Ecto.Migrator.up(Repo, @version, @migration, @opts)
      assert columns() == expected

      # No foreign key: an id with no agent behind it is the normal case.
      id = Ecto.UUID.generate()
      Repo.insert!(%DeletedAgents{agent_id: id, deleted_at: DateTime.utc_now()})
      assert DeletedAgents.recorded?(id)
    end
  end
end
