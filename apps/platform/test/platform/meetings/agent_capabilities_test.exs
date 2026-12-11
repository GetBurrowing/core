defmodule Platform.Meetings.AgentCapabilitiesTest do
  @moduledoc """
  The one agent-capability predicate (task 01a23353 stage 1): two answers
  per agent, `can_answer_turns` and `can_join_call`. One row per kind of
  agent; every row asserts BOTH keys as literals.

  Fixtures come from `Platform.AgentCapabilityFixtures`, which the
  predicate's callers share.
  """

  use Platform.DataCase, async: false

  import Platform.AgentCapabilityFixtures

  alias Platform.Meetings.AgentCapabilities
  alias Platform.Meetings.OnDeviceVoice

  @moduletag :tmp_dir

  setup do
    ensure_presence!()
  end

  test "row 1: a working brain answers turns and joins calls", %{tmp_dir: dir} do
    put_credentials!(dir, :absent)
    agent = external_agent!(features: voice_features())

    assert AgentCapabilities.capabilities(agent) == %{
             can_answer_turns: :ok,
             can_join_call: :ok
           }
  end

  test "row 2: the front door answers turns when it has an answerable agent to relay to",
       %{tmp_dir: dir} do
    put_credentials!(dir, :absent)
    sender_agent!()
    _relay = external_agent!()
    front_door = front_door_agent!()

    assert AgentCapabilities.capabilities(front_door) == %{
             can_answer_turns: :ok,
             can_join_call: {:error, :no_runtime}
           }
  end

  test "row 3: the front door with nothing to relay to cannot answer turns", %{tmp_dir: dir} do
    put_credentials!(dir, :absent)
    sender_agent!()
    built_in_agent!()
    front_door = front_door_agent!()

    assert AgentCapabilities.capabilities(front_door) == %{
             can_answer_turns: {:error, :no_relay_target},
             can_join_call: {:error, :no_runtime}
           }
  end

  test "row 4: the sender-only Meetings agent answers nothing, even with credentials present",
       %{tmp_dir: dir} do
    put_credentials!(dir, :present)
    sender = sender_agent!()

    assert AgentCapabilities.capabilities(sender) == %{
             can_answer_turns: {:error, :sender_only},
             can_join_call: {:error, :sender_only}
           }
  end

  test "row 5: a runtime that exists but is offline", %{tmp_dir: dir} do
    put_credentials!(dir, :present)
    agent = external_agent!(features: voice_features(), online: false)

    assert AgentCapabilities.capabilities(agent) == %{
             can_answer_turns: {:error, :runtime_offline},
             can_join_call: {:error, :voice_runtime_offline}
           }
  end

  test "row 5b: a runtime provisioned but never connected answers nothing yet", %{tmp_dir: dir} do
    put_credentials!(dir, :present)
    agent = external_agent!(features: voice_features(), online: false, never_connected: true)

    assert AgentCapabilities.capabilities(agent) == %{
             can_answer_turns: {:error, :not_connected},
             can_join_call: {:error, :voice_runtime_offline}
           }
  end

  test "row 6: a chat-only openai_compatible agent answers turns but cannot join calls",
       %{tmp_dir: dir} do
    put_credentials!(dir, :absent)
    agent = external_agent!(harness: "openai_compatible")

    assert AgentCapabilities.capabilities(agent) == %{
             can_answer_turns: :ok,
             can_join_call: {:error, :chat_only}
           }
  end

  describe "single-key readers and the delegate" do
    test "can_answer_turns/2 and can_join_call/2 return the same per-key value",
         %{tmp_dir: dir} do
      put_credentials!(dir, :present)
      sender = sender_agent!()
      chat_only = external_agent!(harness: "openai_compatible")

      for agent <- [sender, chat_only] do
        caps = AgentCapabilities.capabilities(agent)
        assert AgentCapabilities.can_answer_turns(agent) == caps.can_answer_turns
        assert AgentCapabilities.can_join_call(agent) == caps.can_join_call
        assert OnDeviceVoice.answerable?(agent) == caps.can_answer_turns
      end
    end

    test "precomputed credentials are used instead of reading the file", %{tmp_dir: dir} do
      put_credentials!(dir, :absent)
      agent = built_in_agent!()

      assert AgentCapabilities.can_answer_turns(agent) == {:error, :no_brain}

      assert AgentCapabilities.can_answer_turns(agent, credentials: {:ok, %{}}) == :ok
    end

    test "nil has no brain and no call seat" do
      assert AgentCapabilities.capabilities(nil) == %{
               can_answer_turns: {:error, :no_brain},
               can_join_call: {:error, :no_runtime}
             }
    end
  end
end
