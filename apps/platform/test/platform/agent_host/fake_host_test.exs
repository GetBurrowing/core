defmodule Platform.AgentHost.FakeHostTest do
  @moduledoc """
  The dev fake agent host's `login_expired` condition (task 01a27560 stage 4):
  a `claude_code` agent that reads `running` while its sign-in has failed,
  exactly the field state. The FakeHost is started here and joins the real
  `Platform.AgentHost.Reconciler`, so `Platform.AgentHost.check_auth/2` and
  `Platform.AgentHost.status/1` are read as core reads them.

  Mutants this pins: answer every auth check (the no-condition control
  stops timing out); never report needs_login after the rejection; let `ok`
  or the fake login leave the condition set.
  """
  use Platform.DataCase, async: false

  alias Platform.Accounts.User
  alias Platform.AgentHost
  alias Platform.AgentHost.{FakeHost, LoginCode}
  alias Platform.Agents.NativeAgents
  alias Platform.Repo

  setup do
    n = System.unique_integer([:positive])

    owner =
      Repo.insert!(%User{
        email: "fake-host-#{n}@example.com",
        name: "Fake host #{n}",
        oidc_sub: "oidc-fake-host-#{n}"
      })

    {:ok, agent, _runtime} =
      NativeAgents.create(owner.id, %{name: "Clio#{n}", harness: "claude_code"})

    server = :"fake_host_test_#{n}"
    pid = start_supervised!({FakeHost, name: server, report_after_ms: 10})
    assert_eventually(fn -> AgentHost.Reconciler.host_pid() == pid end)

    # A started Claude Code agent with an API key reads running. The value
    # is a fake; the FakeHost never keeps it.
    send(
      pid,
      {:agent_host_push, "agent.start",
       %{
         "agent_id" => agent.id,
         "harness" => "claude_code",
         "env" => %{"ANTHROPIC_API_KEY" => "sk-ant-fake"}
       }}
    )

    assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)

    %{agent: agent, server: server, pid: pid}
  end

  test "login_expired: still running until asked, then check_auth is rejected and the agent reads needs_login/auth_error",
       %{agent: agent, server: server} do
    assert FakeHost.set_condition(agent.id, :login_expired, server) == :ok
    # Nothing changes until core asks, as on the real host.
    Process.sleep(50)
    assert %{state: :running} = AgentHost.status(agent)

    assert AgentHost.check_auth(agent, timeout: 2_000) == {:ok, :rejected}

    assert_eventually(fn ->
      match?(%{state: :needs_login, detail: "auth_error"}, AgentHost.status(agent))
    end)
  end

  test "ok returns it to running, and with no condition check_auth is still unanswered",
       %{agent: agent, server: server} do
    # POSITIVE CONTROL for the condition: with none set, no answer.
    assert AgentHost.check_auth(agent, timeout: 300) == {:error, :timeout}

    :ok = FakeHost.set_condition(agent.id, :login_expired, server)
    assert AgentHost.check_auth(agent, timeout: 2_000) == {:ok, :rejected}
    assert_eventually(fn -> match?(%{state: :needs_login}, AgentHost.status(agent)) end)

    assert FakeHost.set_condition(agent.id, :ok, server) == :ok
    assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)
    assert AgentHost.check_auth(agent, timeout: 300) == {:error, :timeout}
  end

  test "a successful fake Claude login returns it to running and ends the condition",
       %{agent: agent, server: server, pid: pid} do
    :ok = FakeHost.set_condition(agent.id, :login_expired, server)
    assert AgentHost.check_auth(agent, timeout: 2_000) == {:ok, :rejected}
    assert_eventually(fn -> match?(%{state: :needs_login}, AgentHost.status(agent)) end)

    {:ok, code} = LoginCode.new(FakeHost.claude_login_code())

    send(
      pid,
      {:agent_host_push, "agent.claude_login_code",
       %{"agent_id" => agent.id, "ref" => "fake-host-test-ref", "code" => code}}
    )

    assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(agent)) end)
    assert AgentHost.check_auth(agent, timeout: 300) == {:error, :timeout}
  end

  test "an unknown agent, a non-claude agent and an unknown condition are refused",
       %{agent: agent, server: server, pid: pid} do
    assert FakeHost.set_condition(Ecto.UUID.generate(), :login_expired, server) ==
             {:error, :unknown_agent}

    other = Ecto.UUID.generate()

    send(
      pid,
      {:agent_host_push, "agent.start",
       %{
         "agent_id" => other,
         "harness" => "openai_compatible",
         "endpoint" => %{"base_url" => "http://model.test/v1", "model" => "fake"}
       }}
    )

    assert_eventually(fn -> match?(%{state: :running}, AgentHost.status(other)) end)
    assert FakeHost.set_condition(other, :login_expired, server) == {:error, :not_claude_code}

    # The existing conditions keep their own refusal for a claude_code agent.
    assert FakeHost.set_condition(agent.id, :endpoint_unreachable, server) ==
             {:error, :not_openai_compatible}

    assert FakeHost.set_condition(agent.id, :nope, server) == {:error, :unknown_condition}
    assert :login_expired in FakeHost.conditions()
  end
end
