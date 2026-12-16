defmodule Platform.Chat.DmAgentCandidatesTest do
  @moduledoc """
  `Platform.Chat.dm_agent_candidates/3` lists only agents that can answer a
  turn, or could again (task 01a23353 stage 2): it drops `:sender_only`,
  `:no_brain` and `:no_relay_target` agents (permanent: nothing the user can
  pick will answer) and keeps `:runtime_offline` ones (temporary).

  Fixtures come from `Platform.AgentCapabilityFixtures`.
  """

  use Platform.DataCase, async: false

  import Platform.AgentCapabilityFixtures

  alias Platform.Chat

  @moduletag :tmp_dir

  setup do
    ensure_presence!()
    {:ok, user: capability_user!()}
  end

  defp candidate_ids(user, opts \\ []),
    do: user |> Chat.dm_agent_candidates("", opts) |> Enum.map(& &1.id)

  test "candidate list omits the sender agent", %{user: user, tmp_dir: dir} do
    put_credentials!(dir, :present)
    sender = sender_agent!()
    built_in = built_in_agent!()

    ids = candidate_ids(user)
    refute sender.id in ids
    assert built_in.id in ids
  end

  test "front door listed only when it can relay", %{user: user, tmp_dir: dir} do
    put_credentials!(dir, :absent)
    front_door = front_door_agent!()
    sender_agent!()
    built_in_agent!()

    refute front_door.id in candidate_ids(user)

    external_agent!()
    assert front_door.id in candidate_ids(user)
  end

  test "offline-runtime agent still listed", %{user: user, tmp_dir: dir} do
    put_credentials!(dir, :absent)
    offline = external_agent!(online: false)

    assert offline.id in candidate_ids(user)
    assert offline.id in candidate_ids(user, ids: [offline.id])
  end

  test "a built-in agent is listed only while model credentials exist",
       %{user: user, tmp_dir: dir} do
    put_credentials!(dir, :absent)
    built_in = built_in_agent!()
    refute built_in.id in candidate_ids(user)

    # Precomputed credentials stand in for the file read.
    assert built_in.id in candidate_ids(user, credentials: {:ok, %{}})
  end
end
