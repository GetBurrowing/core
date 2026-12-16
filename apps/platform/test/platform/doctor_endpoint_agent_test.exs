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
      endpoint is unreachable is unwell".
  """
  use Platform.DataCase, async: false

  alias Platform.AgentHost.Reconciler
  alias Platform.Agents.NativeAgents
  alias Platform.Doctor
  alias Platform.ExternalUserFixtures, as: World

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
end
