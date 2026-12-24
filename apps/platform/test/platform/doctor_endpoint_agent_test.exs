defmodule Platform.DoctorEndpointAgentTest do
  @moduledoc """
  The doctor's agents section for an `openai_compatible` agent (task 01a2337d
  stage 4): listed like the others, with its condition and the fix it can
  name, and never "healed" by a restart that cannot help.

  The agent host is THIS test process (`Reconciler.host_joined/2`), and each
  observation goes through `Reconciler.agent_state/2` as the real host's does.

  Mutants these name:

    * restart an agent whose sandbox is unavailable like any crash -> "a
      condition is escalated with its reason and fix, never restarted";
    * leave running agents out of the checkup -> "a running agent whose
      endpoint is unreachable is unwell";
    * let a refused token skip the restart bound -> "one restart in 6 hours,
      then a person is asked" (task 01a29e5b).
  """
  use Platform.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.NativeAgents
  alias Platform.Doctor
  alias Platform.ExternalUserFixtures, as: World
  alias Platform.Repo

  @proc "sandbox_unavailable: bwrap: Can't mount proc on /newroot/proc: Permission denied"

  setup do
    previous = Application.get_env(:platform, :agent_host_token)
    Application.put_env(:platform, :agent_host_token, "agent-host-token-01a2337d-s4-doctor")

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :agent_host_token, previous),
        else: Application.delete_env(:platform, :agent_host_token)
    end)

    :ok = Reconciler.host_joined(self(), %{"profile" => "contained"})
    owner = World.create_user!()

    {:ok, agent, runtime} =
      NativeAgents.create(owner.id, %{name: "Pi Agent", harness: "openai_compatible"})

    {:ok, _} = NativeAgents.set_desired_state(runtime, "running")
    %{agent: agent}
  end

  defp observe!(agent, state, detail),
    do:
      :ok =
        Reconciler.agent_state(self(), %{
          "agent_id" => agent.id,
          "state" => state,
          "detail" => detail
        })

  defp finding(checkup, agent), do: Enum.find(checkup.agents, &(&1.agent_id == agent.id))

  test "a running agent whose endpoint is unreachable is unwell, with the fix", %{agent: agent} do
    observe!(agent, "running", "endpoint_unreachable: connect ECONNREFUSED")
    checkup = Doctor.checkup()

    assert %{state: :running, condition: {:endpoint_unreachable, "connect ECONNREFUSED"}} =
             finding(checkup, agent)

    refute Doctor.healthy?(checkup)

    text = Doctor.render(checkup, %{healed: [], escalations: []})

    assert text =~
             "Pi Agent (#{agent.id}): Endpoint unreachable, running, meant to be running. " <>
               "Pi Agent is running but can't reach its model endpoint"

    assert text =~ "Reason: connect ECONNREFUSED"
    assert text =~ "Fix: Check that the endpoint is up and reachable from this install"
  end

  test "an agent running normally is not listed", %{agent: agent} do
    observe!(agent, "running", nil)
    assert finding(Doctor.checkup(), agent) == nil
  end

  test "a condition is escalated with its reason and fix, never restarted", %{agent: agent} do
    observe!(agent, "crashed", @proc)
    checkup = Doctor.checkup()
    assert %{condition: {:sandbox_unavailable, reason}} = finding(checkup, agent)
    assert reason =~ "Can't mount proc"

    test_pid = self()

    assert %{healed: [], escalations: escalations} =
             Doctor.heal(checkup, nil, restart: fn a -> send(test_pid, {:restarted, a.id}) end)

    refute_received {:restarted, _}

    escalation = Enum.find(escalations, &(&1.question =~ "Pi Agent"))
    assert escalation.question == "Pi Agent: sandbox unavailable"
    assert escalation.detail =~ "can't create the per-agent sandbox Pi Agent runs in"
    assert escalation.detail =~ "Reason: bwrap: Can't mount proc on /newroot/proc"
    assert escalation.detail =~ "This kind of agent runs on full-machine installs."
    refute escalation.detail =~ "security"

    text = Doctor.render(checkup, %{healed: [], escalations: escalations})
    assert text =~ "Pi Agent (#{agent.id}): Sandbox unavailable, crashed, meant to be running."
  end

  test "an ordinary crash of the same agent is still restarted", %{agent: agent} do
    observe!(agent, "crashed", "the agent kept exiting")
    checkup = Doctor.checkup()
    assert %{condition: nil} = finding(checkup, agent)

    test_pid = self()

    assert %{healed: [line]} =
             Doctor.heal(checkup, nil,
               restart: fn a ->
                 send(test_pid, {:restarted, a.id})
                 :ok
               end
             )

    assert line =~ "restarted Pi Agent"
    agent_id = agent.id
    assert_received {:restarted, ^agent_id}
  end

  describe "a refused token and missing tools, on every harness (task 01a29e5b)" do
    @harnesses ~w(claude_code codex openai_compatible)

    defp running!(harness) do
      {:ok, agent, runtime} =
        NativeAgents.create(World.create_user!().id, %{name: "Wren #{harness}", harness: harness})

      {:ok, runtime} = NativeAgents.set_desired_state(runtime, "running")
      {agent, runtime}
    end

    # A restart as the host performs it for a token Burrow refuses for good:
    # it is accepted, and the agent is back at the same condition.
    defp restart_in_vain(test_pid) do
      fn agent ->
        send(test_pid, {:restarted, agent.id})
        observe!(agent, "crashed", "token_refused")
        :ok
      end
    end

    defp restarts(agent_id, count \\ 0) do
      receive do
        {:restarted, ^agent_id} -> restarts(agent_id, count + 1)
      after
        0 -> count
      end
    end

    # The doctor's own runs over this agent alone, one every 10 minutes.
    defp runs(agent, range, now) do
      for n <- range do
        checkup = Doctor.checkup()
        only = %{checkup | agents: [finding(checkup, agent)]}
        at = DateTime.add(now, n * 10, :minute)
        Doctor.heal(only, nil, restart: restart_in_vain(self()), now: at)
      end
    end

    test "a refused token is healed by a restart, which mints a new token" do
      for harness <- @harnesses do
        {agent, runtime} = running!(harness)
        observe!(agent, "crashed", "token_refused")
        before = Repo.reload!(runtime).auth_token_hash
        checkup = Doctor.checkup()
        assert %{condition: {:token_refused, nil}} = finding(checkup, agent)

        # The real restart: the host gets agent.restart with the new token.
        only = %{checkup | agents: [finding(checkup, agent)]}
        assert %{healed: [line]} = Doctor.heal(only, nil)
        assert line =~ "restarted Wren #{harness}"
        assert line =~ "because Burrow refused its token"
        agent_id = agent.id
        assert_receive {:agent_host_push, "agent.restart", %{"agent_id" => ^agent_id} = push}
        # Not a person's Restart: systemd's start limit stays.
        refute is_map_key(push, "by_person")
        assert Repo.reload!(runtime).auth_token_hash != before
      end
    end

    test "a token refused again and again: one restart in 6 hours, then a person is asked" do
      {agent, _runtime} = running!("claude_code")
      observe!(agent, "crashed", "token_refused")
      now = DateTime.utc_now()
      assert Doctor.restart_backoff_hours() == 6

      # 35 runs in the 5 h 50 min after the first.
      [first | rest] = runs(agent, 0..35, now)
      assert %{healed: [_], escalations: []} = first
      assert restarts(agent.id) == 1

      for result <- rest do
        assert %{healed: [], escalations: [escalation]} = result
        assert escalation.question == "Burrow keeps refusing Wren claude_code's token"
        assert escalation.detail =~ "in the last 6 hours"
        assert escalation.detail =~ "It will not restart it again inside that window."
      end

      # Past the window it may try once more, and the bound holds again.
      Repo.update_all(
        from(e in Platform.Audit.Event, where: e.resource_id == ^agent.id),
        set: [inserted_at: DateTime.add(now, -361, :minute)]
      )

      assert [%{healed: [_]} | later] = runs(agent, 0..5, now)
      assert Enum.all?(later, &match?(%{healed: [], escalations: [_]}, &1))
      assert restarts(agent.id) == 1
    end

    test "missing tools are escalated with the fix, never restarted by the doctor" do
      for harness <- @harnesses do
        {agent, _runtime} = running!(harness)
        observe!(agent, "running", "burrow_tools_missing")
        checkup = Doctor.checkup()

        assert %{state: :running, condition: {:burrow_tools_missing, nil}} =
                 finding(checkup, agent)

        refute Doctor.healthy?(checkup)
        assert [%{healed: [], escalations: [escalation]}] = runs(agent, 0..0, DateTime.utc_now())
        assert restarts(agent.id) == 0
        assert escalation.question == "Wren #{harness}: no Burrow tools"
        assert escalation.detail =~ "could not load its Burrow tools"
        assert escalation.detail =~ "Restart the agent."
      end
    end

    test "an agent waiting for Burrow is not unwell, nor is a refused one meant to be stopped" do
      {agent, runtime} = running!("codex")
      observe!(agent, "starting", "waiting_for_burrow")
      assert finding(Doctor.checkup(), agent) == nil

      {:ok, _} = NativeAgents.set_desired_state(runtime, "stopped")
      observe!(agent, "crashed", "token_refused")
      assert [%{healed: [], escalations: []}] = runs(agent, 0..0, DateTime.utc_now())
      assert restarts(agent.id) == 0
    end
  end
end
