defmodule Platform.AgentHost.FakeHostMeteredTest do
  @moduledoc """
  Task 01a22e24 stage 5 (review gate case 1): a metered Claude Code agent
  starts with `ANTHROPIC_AUTH_TOKEN` + `ANTHROPIC_BASE_URL` (core's LLM
  relay) and no API key, and needs no Claude login. The FakeHost read only
  `ANTHROPIC_API_KEY`, so it reported every metered agent `needs_login`.

  Mutant: drop the relay credential from the FakeHost's check -> "a metered
  start reads running" goes red.
  """
  use ExUnit.Case, async: true

  alias Platform.AgentHost.FakeHost

  @id "01a22e24-0000-7000-8000-000000000005"

  defp state do
    %{
      agents: %{},
      completed: MapSet.new(),
      claude_logged_in: MapSet.new(),
      claude_login: :ok,
      report_after_ms: 60_000,
      endpoint: nil,
      features: ["claude_login"],
      reconciler: nil
    }
  end

  defp start(env) do
    payload = %{"agent_id" => @id, "harness" => "claude_code", "env" => env}
    {:noreply, state} = FakeHost.handle_info({:agent_host_push, "agent.start", payload}, state())
    FakeHost.observation(@id, state.agents[@id], state)
  end

  test "a metered start reads running, with no Claude login" do
    env = %{
      "ANTHROPIC_BASE_URL" => "http://core.test/api/agents/llm",
      "ANTHROPIC_AUTH_TOKEN" => "brk_" <> String.duplicate("x", 43),
      "ANTHROPIC_MODEL" => "fake-claude"
    }

    assert start(env) == %{"agent_id" => @id, "state" => "running"}
  end

  test "an API key still reads running; no credential still reads needs_login" do
    assert start(%{"ANTHROPIC_API_KEY" => "sk-ant-api03-k"})["state"] == "running"
    assert start(%{})["state"] == "needs_login"
    # A token with no relay URL is not a gateway credential.
    assert start(%{"ANTHROPIC_AUTH_TOKEN" => "brk_x"})["state"] == "needs_login"
  end
end
