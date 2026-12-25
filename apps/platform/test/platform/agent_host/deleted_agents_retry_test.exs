defmodule Platform.AgentHost.DeletedAgentsRetryTest do
  @moduledoc """
  Task 01a29e24 stage 2: a deleted agent the host still reports as up is
  stopped, however its first stop was lost, and an agent core has no record of
  deleting never is.

  The host is a real `PlatformWeb.AgentHostSocket` connection joined from the
  test. The 30 s timer's message is sent by hand; one test runs the real timer
  on a short interval.
  """
  use PlatformWeb.ChannelCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Platform.Accounts.User
  alias Platform.AgentHost
  alias Platform.AgentHost.{DeletedAgents, Reconciler, State}
  alias Platform.Agents.{Agent, AgentRuntime, NativeAgents}
  alias Platform.Repo
  alias PlatformWeb.ControlCenter.AgentData

  @token "agent-host-token-01a29e24-retry"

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
        email: "deleted-retry-#{n}@example.com",
        name: "Deleted retry #{n}",
        oidc_sub: "oidc-deleted-retry-#{n}"
      })

    %{owner: owner}
  end

  # An agent that should run.
  defp native!(owner) do
    n = System.unique_integer([:positive])

    {:ok, agent, _runtime} =
      NativeAgents.create(owner.id, %{name: "Retry #{n}", harness: "claude_code"})

    {:ok, _} = NativeAgents.set_desired_state(agent, "running")
    agent
  end

  # Deleted while no host was connected: recorded, and the stop went nowhere.
  defp deleted_offline!(owner) do
    agent = native!(owner)
    refute AgentHost.connected?()
    :ok = AgentData.delete_agent(agent)
    agent
  end

  # Recorded and gone, with a stop that never reached the connected host.
  defp lose_stop!(%Agent{id: id}) do
    Repo.delete_all(from(a in Agent, where: a.id == ^id))
    record!(id)
  end

  defp record!(id),
    do: Repo.insert!(%DeletedAgents{agent_id: id, deleted_at: DateTime.utc_now()})

  defp join_host! do
    {:ok, socket} =
      connect(PlatformWeb.AgentHostSocket, %{},
        connect_info: %{x_headers: [{"x-agent-host-token", @token}]}
      )

    {:ok, _reply, channel} = subscribe_and_join(socket, "agent_host:control", %{})
    channel
  end

  defp inventory!(channel, agents) do
    ref = push(channel, "host.inventory", %{"profile" => "contained", "agents" => agents})
    assert_reply ref, :ok, _, 1_000
    settled(channel)
  end

  defp report!(channel, id, state) do
    ref = push(channel, "agent.state", reported(id, state))
    assert_reply ref, :ok, _, 1_000
    settled(channel)
  end

  defp tick!(channel) do
    send(channel.channel_pid, :stop_deleted)
    settled(channel)
  end

  # Everything sent so far has been handled: by the channel, by the
  # reconciler, and what that pushed, by the channel again.
  defp settled(channel) do
    :sys.get_state(channel.channel_pid)
    :sys.get_state(Reconciler)
    :sys.get_state(channel.channel_pid)
    channel
  end

  defp reported(id, state), do: %{"agent_id" => id, "state" => state}

  # Every `agent.stop` pushed so far, by agent id. Call after `settled/1`.
  defp stops(acc \\ []) do
    receive do
      %Phoenix.Socket.Message{event: "agent.stop", payload: %{"agent_id" => id}} ->
        stops([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp leave!(channel) do
    Process.unlink(channel.channel_pid)
    ref = Process.monitor(channel.channel_pid)
    Process.exit(channel.channel_pid, :kill)
    assert_receive {:DOWN, ^ref, :process, _, _}, 1_000
  end

  describe "a deleted agent is stopped" do
    for state <- ["running", "starting", "crashed", "needs_login"] do
      test "deleted while the host was offline: the next inventory stops a #{state} agent", %{
        owner: owner
      } do
        agent = deleted_offline!(owner)
        channel = join_host!()
        assert stops() == []

        inventory!(channel, [reported(agent.id, unquote(state))])

        assert stops() == [agent.id]
      end
    end

    test "deleted, then core restarted: the next join still gets the stop", %{owner: owner} do
      agent = deleted_offline!(owner)
      old = Process.whereis(Reconciler)
      ref = Process.monitor(old)
      Process.exit(old, :kill)
      assert_receive {:DOWN, ^ref, :process, _, _}, 1_000
      assert_eventually(fn -> Process.whereis(Reconciler) not in [nil, old] end)

      join_host!() |> inventory!([reported(agent.id, "running")])

      assert stops() == [agent.id]
    end

    test "one that reports running later is stopped", %{owner: owner} do
      agent = deleted_offline!(owner)
      channel = join_host!() |> inventory!([])
      assert stops() == []

      report!(channel, agent.id, "running")

      assert stops() == [agent.id]
    end

    test "a start that lands just after the delete is stopped at its first report", %{
      owner: owner
    } do
      agent = native!(owner)
      channel = join_host!() |> inventory!([reported(agent.id, "running")])

      :ok = AgentData.delete_agent(agent)
      settled(channel)
      assert stops() == [agent.id]

      # The delete's own stop does not start the 10 s.
      report!(channel, agent.id, "running")
      assert stops() == [agent.id]
    end

    test "the timer stops one whose first stop was lost", %{owner: owner} do
      agent = native!(owner)
      channel = join_host!() |> inventory!([reported(agent.id, "running")])
      lose_stop!(agent)
      assert stops() == []

      tick!(channel)

      assert stops() == [agent.id]
    end

    test "the timer starts at the join and starts again after every tick", %{owner: owner} do
      Application.put_env(:platform, :agent_host_stop_deleted_ms, 50)
      on_exit(fn -> Application.delete_env(:platform, :agent_host_stop_deleted_ms) end)

      [first, second] = [native!(owner), native!(owner)]

      join_host!()
      |> inventory!([reported(first.id, "running"), reported(second.id, "running")])

      lose_stop!(first)
      assert_push "agent.stop", %{"agent_id" => stopped}, 2_000
      assert stopped == first.id

      lose_stop!(second)
      assert_push "agent.stop", %{"agent_id" => stopped}, 2_000
      assert stopped == second.id
    end

    test "a live agent beside it keeps running and is not restarted", %{owner: owner} do
      live = native!(owner)
      agent = deleted_offline!(owner)

      channel =
        join_host!()
        |> inventory!([reported(live.id, "running"), reported(agent.id, "running")])

      report!(channel, live.id, "running")
      tick!(channel)

      assert stops() == [agent.id]
      refute_push "agent.start", _
      refute_push "agent.restart", _
      assert %{state: :running} = AgentHost.status(live)
    end
  end

  describe "nothing is stopped" do
    test "a deleted agent reported stopped gets no stop", %{owner: owner} do
      agent = deleted_offline!(owner)
      channel = join_host!() |> inventory!([reported(agent.id, "stopped")])
      report!(channel, agent.id, "stopped")
      tick!(channel)

      assert stops() == []
    end

    test "an id core never knew is left alone, by inventory, by report and by the timer" do
      # An empty record table.
      assert Repo.aggregate(DeletedAgents, :count) == 0
      unknown = Platform.Types.UUIDv7.generate()

      channel = join_host!() |> inventory!([reported(unknown, "running")])
      report!(channel, unknown, "crashed")
      tick!(channel)

      assert stops() == []
      assert %{state: :crashed} = AgentHost.status(unknown)
    end

    test "a host with another install's agents is sent nothing, beside records of our own", %{
      owner: owner
    } do
      for _ <- 1..3, do: deleted_offline!(owner)
      assert Repo.aggregate(DeletedAgents, :count) == 3
      theirs = for _ <- 1..3, do: Platform.Types.UUIDv7.generate()

      channel = join_host!() |> inventory!(Enum.map(theirs, &reported(&1, "running")))
      for id <- theirs, do: report!(channel, id, "needs_login")
      tick!(channel)

      assert stops() == []
      refute_push "agent.stop", _
    end

    test "a record whose agent row exists again stops nothing", %{owner: owner} do
      agent = native!(owner)
      record!(agent.id)

      channel = join_host!() |> inventory!([reported(agent.id, "running")])
      report!(channel, agent.id, "needs_login")
      tick!(channel)

      assert stops() == []
    end

    test "a malformed id changes nothing and crashes nothing", %{owner: owner} do
      agent = deleted_offline!(owner)
      channel = join_host!()

      inventory!(channel, [
        reported("not-an-id", "running"),
        # 16 bytes: a raw UUID to a bare cast.
        reported("sixteen-bytes-id", "running"),
        reported(nil, "running"),
        %{"agent_id" => agent.id},
        "text",
        reported(agent.id, "running")
      ])

      report!(channel, "not-an-id", "running")
      tick!(channel)

      assert stops() == [agent.id]
      assert Process.alive?(channel.channel_pid)
    end

    test "a failed lookup stops nothing, and the next tick stops the agent", %{owner: owner} do
      agent = deleted_offline!(owner)
      unknown = Platform.Types.UUIDv7.generate()
      channel = join_host!()
      Repo.query!("ALTER TABLE deleted_agents RENAME TO deleted_agents_away")

      log =
        capture_log(fn ->
          inventory!(channel, [reported(agent.id, "running"), reported(unknown, "running")])
          report!(channel, unknown, "crashed")
          tick!(channel)
        end)

      assert stops() == []
      assert Process.alive?(channel.channel_pid)
      # The error's name, and nothing of the query or the ids.
      assert log =~ "could not look up deleted agents: Postgrex.Error"
      refute log =~ agent.id
      refute log =~ "relation"

      Repo.query!("ALTER TABLE deleted_agents_away RENAME TO deleted_agents")
      tick!(channel)
      assert stops() == [agent.id]
    end
  end

  describe "a unit the host cannot stop" do
    test "gets one retry per 10 s, not one per report", %{owner: owner} do
      agent = deleted_offline!(owner)
      channel = join_host!() |> inventory!([reported(agent.id, "running")])
      for state <- ["starting", "running", "crashed"], do: report!(channel, agent.id, state)
      tick!(channel)
      assert stops() == [agent.id]

      # Ten seconds later.
      :sys.replace_state(Reconciler, fn state ->
        %{state | stop_retries: Map.new(state.stop_retries, fn {id, at} -> {id, at - 10_000} end)}
      end)

      tick!(channel)
      tick!(channel)
      assert stops() == [agent.id]
    end

    test "is retried at once when the host joins again", %{owner: owner} do
      agent = deleted_offline!(owner)
      channel = join_host!() |> inventory!([reported(agent.id, "running")])
      assert stops() == [agent.id]
      leave!(channel)

      join_host!() |> inventory!([reported(agent.id, "running")])

      assert stops() == [agent.id]
    end
  end

  # The host's channel on a web node, the reconciler and its table on the full
  # node. This VM stands in for both: the peer is this node, and its answers
  # come through `:role_peer_rpc`, so what the peer observed is not in the
  # table here.
  describe "on a web node whose reconciler runs on the full node" do
    setup do
      previous =
        Map.new(
          [:role, :cluster_peer, :role_peer_rpc],
          &{&1, Application.fetch_env(:platform, &1)}
        )

      on_exit(fn ->
        for {key, value} <- previous do
          case value do
            {:ok, v} -> Application.put_env(:platform, key, v)
            :error -> Application.delete_env(:platform, key)
          end
        end
      end)
    end

    defp web_node!(peer, rpc) do
      Application.put_env(:platform, :role_peer_rpc, rpc)
      Application.put_env(:platform, :cluster_peer, peer)
      Application.put_env(:platform, :role, :web)
    end

    defp out_of_reach(_node, _module, _fun, _args, _timeout),
      do: :erlang.error({:erpc, :noconnection})

    # A running agent whose stop was lost, seen by the peer and not here.
    defp seen_by_the_peer!(owner) do
      agent = native!(owner)
      channel = join_host!() |> inventory!([reported(agent.id, "running")])
      observed = State.all()
      State.clear_agents()
      lose_stop!(agent)
      {agent, channel, observed}
    end

    test "the timer reads what the full node observed and stops the agent", %{owner: owner} do
      {agent, channel, observed} = seen_by_the_peer!(owner)
      assert State.all() == %{}
      web_node!(node(), fn _node, State, :all, [], _timeout -> observed end)

      tick!(channel)

      assert stops() == [agent.id]
    end

    test "with the full node out of reach the timer stops nothing, and the next tick does", %{
      owner: owner
    } do
      {agent, channel, observed} = seen_by_the_peer!(owner)
      web_node!(node(), &out_of_reach/5)

      log = capture_log(fn -> tick!(channel) end)

      assert log =~ "answering the default"
      assert stops() == []
      assert Process.alive?(channel.channel_pid)

      web_node!(node(), fn _node, State, :all, [], _timeout -> observed end)
      tick!(channel)
      assert stops() == [agent.id]
    end

    test "a delete there goes through and is recorded when the full node is out of reach", %{
      owner: owner
    } do
      agent = native!(owner)
      channel = join_host!() |> inventory!([reported(agent.id, "running")])
      web_node!(:unreachable@nowhere, &out_of_reach/5)

      assert :ok = AgentData.delete_agent(agent)

      assert DeletedAgents.recorded?(agent.id)
      settled(channel)
      assert stops() == []
    end
  end

  describe "a stop and a start of the same agent" do
    # The reconciler has read the agent's row and is about to start it when the
    # delete commits. A query handler holds it there.
    test "a start already under way goes out before the stop, never after it", %{owner: owner} do
      agent = native!(owner)
      runtime = Repo.get!(AgentRuntime, agent.runtime_id)
      channel = join_host!()
      reconciler = Process.whereis(Reconciler)
      test = self()
      handler = "deleted-agents-retry-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler,
          [:platform, :repo, :query],
          fn _event, _measure, meta, _config ->
            if self() == reconciler and meta.query =~ ~r/FROM "agents".*"agent_runtimes"/ do
              :telemetry.detach(handler)
              send(test, :row_read)

              receive do
                :go_on -> :ok
              after
                5_000 -> :ok
              end
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      ref = push(channel, "host.inventory", %{"profile" => "contained", "agents" => []})
      assert_receive :row_read, 2_000
      :ok = AgentData.delete_agent(agent)
      send(reconciler, :go_on)
      assert_reply ref, :ok, _, 2_000
      settled(channel)

      events =
        for %Phoenix.Socket.Message{event: "agent." <> _ = event, payload: payload} <- mailbox(),
            do: {event, payload["agent_id"]}

      assert events == [{"agent.start", agent.id}, {"agent.stop", agent.id}]
      # The late start did not bring the runtime back either.
      assert Repo.get!(AgentRuntime, runtime.id).status == "revoked"

      # Nothing starts it again, and what the start brought up is stopped.
      report!(channel, agent.id, "running")
      assert stops() == [agent.id]
      refute_push "agent.start", _
    end
  end

  defp mailbox(acc \\ []) do
    receive do
      message -> mailbox([message | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
