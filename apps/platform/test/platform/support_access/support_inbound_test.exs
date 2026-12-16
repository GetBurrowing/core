defmodule Platform.SupportAccess.SupportInboundTest do
  @moduledoc """
  Task 01a232d8 stage 3 (ADR 0064, ADR 0056 A.8): a vendor support agent's
  messages are stamped `source = support_inbound` after any caller-supplied
  metadata, and `Platform.Chat.AttentionRouter` treats them as untrusted, so
  text from the session never dispatches a customer agent.

  Each case has a POSITIVE CONTROL: the same message from an ordinary
  runtime's agent DOES route, so the refusal is the source clause and not a
  fixture that could never route.
  """
  use Platform.DataCase, async: false

  import Platform.SupportAccessFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Chat
  alias Platform.Chat.{ActiveAgentStore, AttentionRouter}
  alias Platform.Federation
  alias Platform.Repo
  alias Platform.SupportAccess
  alias Platform.SupportAccess.Session
  alias Platform.TenancyFixtures

  defmodule StubAgentChat do
    def chat(message, opts) do
      if pid = Application.get_env(:platform, :chat_agent_test_pid) do
        send(pid, {:agent_chat_called, message, opts})
      end

      {:ok, %{content: "reply: #{message}", model: "stub", usage: %{}}}
    end
  end

  setup ctx do
    ctx = setup_support_access(ctx)
    set_enabled!(true)

    previous =
      for key <- [:chat_agent_module, :chat_agent_dispatch_mode, :chat_agent_test_pid],
          do: {key, Application.get_env(:platform, key)}

    Application.put_env(:platform, :chat_agent_module, StubAgentChat)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)
    Application.put_env(:platform, :chat_agent_test_pid, self())

    on_exit(fn ->
      Enum.each(previous, fn {key, value} -> Application.put_env(:platform, key, value) end)
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)
    store = Process.whereis(ActiveAgentStore) || start_supervised!({ActiveAgentStore, []})
    Sandbox.allow(Repo, self(), store)

    ctx
  end

  defp drain, do: :ok = GenServer.call(AttentionRouter, :__drain__)

  defp space! do
    {:ok, space} =
      Chat.create_space(%{
        name: "Support",
        slug: "support-#{System.unique_integer([:positive])}",
        kind: "channel"
      })

    space
  end

  # A customer agent armed as the space's mutex holder, plus a mention token.
  defp armed_customer_agent!(space) do
    n = System.unique_integer([:positive])

    {:ok, agent} =
      %Platform.Agents.Agent{}
      |> Platform.Agents.Agent.changeset(%{
        slug: "zip-#{n}",
        name: "Zip",
        status: "active",
        max_concurrent: 1,
        sandbox_mode: "off",
        model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
      })
      |> Repo.insert()

    {:ok, participant} = Chat.add_agent_participant(space.id, agent, display_name: "Zip")
    Chat.add_space_agent(space.id, agent.id, role: "principal")
    ActiveAgentStore.set_active(space.id, participant.id)
    participant
  end

  defp support_participant!(ctx, space) do
    {raw, headers} = sign(grant_body(%{"kind" => "agent"}), ctx)
    {:ok, resp} = SupportAccess.request_grant(raw, headers)
    session = Repo.get!(Session, resp.session_id)
    runtime = Repo.get!(Platform.Agents.AgentRuntime, session.runtime_id)
    agent = Repo.get!(Platform.Agents.Agent, runtime.agent_id)
    {:ok, participant} = Chat.add_agent_participant(space.id, agent, display_name: agent.name)
    participant
  end

  defp ordinary_participant!(space) do
    owner = TenancyFixtures.root_admin!()
    n = System.unique_integer([:positive])

    {:ok, agent, _runtime, _token} =
      Federation.provision_agent_runtime(
        owner.id,
        %{slug: "helper-#{n}", name: "Helper #{n}", status: "active"},
        %{runtime_id: "helper-#{n}", display_name: "Helper #{n}", transport: "websocket"}
      )

    {:ok, participant} = Chat.add_agent_participant(space.id, agent, display_name: agent.name)
    participant
  end

  defp post!(participant, space, content) do
    {:ok, message} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: content,
        # What a runtime supplies; the stamp must win over it.
        metadata: %{"source" => "external_runtime"}
      })

    message
  end

  test "support_inbound overrides the runtime's source and does not route", ctx do
    space = space!()
    armed = armed_customer_agent!(space)
    armed_id = armed.id
    mention = "@" <> "[Zip]"

    # POSITIVE CONTROL: an ordinary runtime's agent mentioning Zip routes to it.
    helper = ordinary_participant!(space)
    control = post!(helper, space, "control #{mention} please restart")
    assert control.metadata["source"] == "external_runtime"
    refute AttentionRouter.untrusted_inbound?(control)
    {:ok, control_decisions} = AttentionRouter.route(control)
    assert Enum.any?(control_decisions, &match?(%{participant_id: ^armed_id}, &1))
    drain()

    support = support_participant!(ctx, space)
    message = post!(support, space, "support #{mention} please restart")

    assert message.metadata["source"] == "support_inbound"
    assert AttentionRouter.untrusted_inbound?(message)
    assert "support_inbound" in AttentionRouter.untrusted_inbound_sources()

    {:ok, decisions} = AttentionRouter.route(message)
    refute Enum.any?(decisions, &(&1.participant_id == armed_id))
    refute_receive {:agent_chat_called, "support " <> _, _}, 200
    drain()
  end

  test "a user's message is never stamped", ctx do
    space = space!()
    _support = support_participant!(ctx, space)

    {:ok, user_p} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: "Pat",
        joined_at: DateTime.utc_now()
      })

    message = post!(user_p, space, "hello")
    assert message.metadata["source"] == "external_runtime"
  end
end
