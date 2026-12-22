defmodule Platform.AgentHost.ConditionTest do
  @moduledoc """
  The openai_compatible agent's conditions, read from the host's detail
  (task 01a2337d stage 4), the words Control Center and the doctor show for
  them, and `AgentHost.auth_result/1`'s new answer.

  Mutants these name:

    * read the condition from the state alone (any crash is
      `sandbox_unavailable`) -> "a crash without the prefix is no condition";
    * tell an admin to loosen the container -> "the sandbox copy says why and
      what would change it, and never to loosen security";
    * drop the `endpoint_unreachable` clause of `auth_result/1` -> its test.
  """
  use ExUnit.Case, async: true

  alias Platform.AgentHost
  alias Platform.AgentHost.Condition
  alias PlatformWeb.ControlCenter.NativeStatus

  @proc_reason "bwrap: Can't mount proc on /newroot/proc: Permission denied"

  describe "of/1" do
    test "each prefix on the state the host reports it with" do
      assert Condition.of(%{state: :crashed, detail: "sandbox_unavailable: " <> @proc_reason}) ==
               {:sandbox_unavailable, @proc_reason}

      assert Condition.of(%{state: :crashed, detail: "config_invalid: no model"}) ==
               {:config_invalid, "no model"}

      assert Condition.of(%{
               state: :running,
               detail: "endpoint_unreachable: connect ECONNREFUSED"
             }) ==
               {:endpoint_unreachable, "connect ECONNREFUSED"}

      assert Condition.of(%{state: :running, detail: "endpoint_unreachable"}) ==
               {:endpoint_unreachable, nil}
    end

    test "a crash without the prefix is no condition, nor a prefix on another state" do
      assert Condition.of(%{state: :crashed, detail: "the agent kept exiting"}) == nil
      assert Condition.of(%{state: :crashed, detail: nil}) == nil
      assert Condition.of(%{state: :running, detail: nil}) == nil
      assert Condition.of(%{state: :running, detail: "sandbox_unavailable: x"}) == nil
      assert Condition.of(%{state: :starting, detail: "endpoint_unreachable: x"}) == nil
      assert Condition.of(%{state: :crashed, detail: "sandbox_unavailableish"}) == nil
      assert Condition.of(nil) == nil
    end

    test "the host's reason is redacted again on the way in" do
      {:endpoint_unreachable, reason} =
        Condition.of(%{
          state: :running,
          detail: "endpoint_unreachable: 401 from http://user:pw@h/v1 Bearer abcdefghijk"
        })

      refute reason =~ "pw@"
      refute reason =~ "abcdefghijk"
    end
  end

  describe "the words" do
    test "the sandbox copy says why and what would change it, and never to loosen security" do
      text =
        Condition.explanation(:sandbox_unavailable, @proc_reason, "Burrow") <>
          " " <> Condition.fix(:sandbox_unavailable)

      assert Condition.label(:sandbox_unavailable) == "Sandbox unavailable"
      assert text =~ "This install's agent host can't create the per-agent sandbox Burrow runs in"
      assert text =~ "Reason: " <> @proc_reason
      assert text =~ "This kind of agent runs on full-machine installs."
      assert text =~ "On this install the agent host doesn't allow the sandbox yet"

      for loosen <-
            ~w(security unmask label=disable privileged seccomp apparmor podman --security-opt) do
        refute String.downcase(text) =~ String.downcase(loosen),
               "the sandbox copy must not suggest #{loosen}"
      end
    end

    test "endpoint unreachable and refused settings name the fix" do
      assert Condition.label(:endpoint_unreachable) == "Endpoint unreachable"

      assert Condition.explanation(:endpoint_unreachable, "timeout", "Burrow") ==
               "Burrow is running but can't reach its model endpoint, so it answers that it " <>
                 "can't reach its model. Reason: timeout."

      assert Condition.fix(:endpoint_unreachable) =~ "Check that the endpoint is up"
      assert Condition.fix(:config_invalid) =~ "Connect your AI"

      assert Condition.explanation(:config_invalid, nil, "Burrow") =~
               "refused its endpoint settings"
    end
  end

  describe "Control Center's row for an openai_compatible agent" do
    defp entry(observed, extra \\ %{}) do
      Map.merge(
        %{managed?: true, desired_state: "running", host_connected?: true, observed: observed},
        extra
      )
    end

    test "a sandbox crash is tagged with its words, with Restart" do
      view =
        NativeStatus.row(
          entry(%{state: :crashed, detail: "sandbox_unavailable: " <> @proc_reason})
        )

      assert view.tag == {:error, "No sandbox"}
      assert view.action == :restart
      refute view.running?
    end

    test "an unreachable endpoint is running, with a warning tag that outranks restart-to-apply" do
      view =
        NativeStatus.row(
          entry(%{state: :running, detail: "endpoint_unreachable: timeout"}, %{
            restart_to_apply?: true
          })
        )

      assert view.state == :running
      assert view.running?
      assert view.tag == {:warning, "Endpoint unreachable"}
    end

    test "an ordinary crash still reads Crashed, an ordinary run has no tag" do
      assert NativeStatus.row(entry(%{state: :crashed, detail: "boom"})).tag ==
               {:error, "Crashed"}

      assert NativeStatus.row(entry(%{state: :running, detail: nil})).tag == nil
    end

    test "the harness is named for what runs, never Claude Code" do
      assert NativeStatus.harness_label("openai_compatible") == "OpenAI-compatible endpoint"

      assert NativeStatus.meta_line(%{managed?: true, harness: "openai_compatible"}) ==
               "OpenAI-compatible endpoint on this server"

      # Unchanged for the others.
      assert NativeStatus.harness_label("claude_code") == "Claude Code"
      assert NativeStatus.harness_label("codex") == "Codex CLI"
    end
  end

  describe "a refused token and missing tools, on every harness (task 01a29e5b)" do
    @harnesses ~w(claude_code codex openai_compatible)

    test "each on its own state only, with or without a reason" do
      assert Condition.of(%{state: :crashed, detail: "token_refused"}) == {:token_refused, nil}

      assert Condition.of(%{state: :running, detail: "burrow_tools_missing"}) ==
               {:burrow_tools_missing, nil}

      assert Condition.of(%{state: :running, detail: "burrow_tools_missing: twice"}) ==
               {:burrow_tools_missing, "twice"}

      assert Condition.of(%{state: :running, detail: "token_refused"}) == nil
      assert Condition.of(%{state: :crashed, detail: "burrow_tools_missing"}) == nil
      assert Condition.of(%{state: :crashed, detail: "token_refusedish"}) == nil
    end

    test "the words" do
      assert Condition.label(:token_refused) == "Burrow refused its token"

      assert Condition.explanation(:token_refused, nil, "Wren") ==
               "Wren was not started because Burrow refused its token."

      assert Condition.fix(:token_refused) == "Restart the agent. That gives it a new token."
      assert Condition.label(:burrow_tools_missing) == "No Burrow tools"

      assert Condition.explanation(:burrow_tools_missing, nil, "Wren") ==
               "Wren answers messages but could not load its Burrow tools, so it cannot work " <>
                 "with tasks, plans, memory or canvases."

      assert Condition.fix(:burrow_tools_missing) == "Restart the agent."
    end

    test "the row: Token refused is an error, No Burrow tools a warning; both offer Restart" do
      for harness <- @harnesses do
        refused =
          NativeStatus.row(
            entry(%{state: :crashed, detail: "token_refused"}, %{harness: harness})
          )

        assert refused.tag == {:error, "Token refused"}
        assert refused.action == :restart
        refute refused.running?

        missing =
          NativeStatus.row(
            entry(%{state: :running, detail: "burrow_tools_missing"}, %{
              harness: harness,
              restart_to_apply?: true
            })
          )

        assert missing.tag == {:warning, "No Burrow tools"}
        assert missing.action == :restart
        assert missing.running?
        assert NativeStatus.header_buttons(missing, true, false).restart
      end
    end

    test "waiting_for_burrow is Starting" do
      observed = %{state: :starting, detail: "waiting_for_burrow"}
      assert Condition.of(observed) == nil

      for harness <- @harnesses do
        assert NativeStatus.row(entry(observed, %{harness: harness})) ==
                 NativeStatus.row(entry(%{state: :starting, detail: nil}, %{harness: harness}))

        assert NativeStatus.row(entry(observed, %{harness: harness})).tag == {:muted, "Starting"}
      end
    end
  end

  test "auth_result/1 maps the bridge's endpoint_unreachable" do
    assert AgentHost.auth_result("endpoint_unreachable") == :endpoint_unreachable
    assert AgentHost.auth_result("ok") == :ok
    assert AgentHost.auth_result("rejected") == :rejected
    assert AgentHost.auth_result("something new") == :unknown
    assert AgentHost.auth_result(nil) == :unknown
  end
end
