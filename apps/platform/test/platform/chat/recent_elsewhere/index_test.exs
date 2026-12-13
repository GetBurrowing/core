defmodule Platform.Chat.RecentElsewhere.IndexTest do
  @moduledoc """
  Task 01a233b6 stage 1: the per-agent recent-activity index behind the
  "Recently, elsewhere" dispatch block.

  ## The claims this file pins

    1. A post into a channel the agent is in creates the space's ring and the
       agent's `{:agent, agent_id, space_id}` row; a space without the agent
       gets a ring but no agent row.
    2. A ring holds at most 20 entries, newest first, and an entry's content
       is capped at 600 bytes on a grapheme boundary.
    3. TaskRouter posts and execution-space posts are never indexed.
    4. A fresh process rebuilds the index from stored messages (not from the
       memory of the previous process), inside the window only.
    5. Past the configured space cap, the rings with the oldest `last_at` are
       evicted together with their agent rows.

  Each test runs its own index process under its own name and table, so the
  application's instance and other tests' posts cannot satisfy an assertion.
  """
  use Platform.DataCase, async: false

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.RecentElsewhere.Index
  alias Platform.Repo

  # ── fixtures ──────────────────────────────────────────────────────────

  defp start_index(opts \\ []) do
    n = System.unique_integer([:positive])
    name = :"recent_elsewhere_index_test_#{n}"
    table = :"recent_elsewhere_index_test_table_#{n}"

    spec =
      Supervisor.child_spec({Index, Keyword.merge([name: name, table: table], opts)}, id: name)

    pid = start_supervised!(spec)
    sync(pid)
    %{pid: pid, name: name, table: table, spec: spec}
  end

  # The telemetry handler runs in the posting (test) process and only sends
  # to the index, so a synchronous call afterwards is ordered behind it.
  defp sync(pid), do: :sys.get_state(pid)

  defp agent! do
    n = System.unique_integer([:positive])

    %Agent{}
    |> Agent.changeset(%{slug: "recent-elsewhere-#{n}", name: "Recent #{n}", status: "active"})
    |> Repo.insert!()
  end

  defp space!(attrs \\ %{}) do
    n = System.unique_integer([:positive])
    defaults = %{name: "recent-#{n}", slug: "recent-elsewhere-#{n}", kind: "channel"}
    {:ok, space} = Chat.create_space(Map.merge(defaults, attrs))
    space
  end

  defp human!(space, name \\ "Alice") do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: Ecto.UUID.generate(),
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp join_agent!(space, agent) do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "agent",
        participant_id: agent.id,
        display_name: agent.name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp post!(space, participant, content, extra \\ %{}) do
    {:ok, message} =
      Chat.post_message(
        Map.merge(
          %{
            space_id: space.id,
            participant_id: participant.id,
            content_type: "text",
            content: content
          },
          extra
        )
      )

    message
  end

  defp agent_space_ids(agent, table) do
    agent.id |> Index.agent_spaces(table: table) |> Enum.map(& &1.space_id)
  end

  # ── (1) the update path ───────────────────────────────────────────────

  test "(1) a post where the agent participates creates the ring and the agent row; elsewhere only the ring" do
    %{pid: pid, table: table} = start_index()
    agent = agent!()

    with_agent = space!()
    join_agent!(with_agent, agent)
    alice = human!(with_agent)

    without_agent = space!()
    bob = human!(without_agent, "Bob")

    post!(with_agent, alice, "Use the release script for iOS builds")
    post!(without_agent, bob, "Nothing for the agent here")
    sync(pid)

    ring = Index.space(with_agent.id, table: table)
    assert %{kind: "channel", name: name, is_direct: false, entries: [entry]} = ring
    assert name == with_agent.name
    assert entry.content == "Use the release script for iOS builds"
    assert entry.author_name == "Alice"
    assert entry.author_type == "user"

    assert agent_space_ids(agent, table) == [with_agent.id]

    assert %{entries: [_]} = Index.space(without_agent.id, table: table)
    refute without_agent.id in agent_space_ids(agent, table)
  end

  # ── (2) the bounds ────────────────────────────────────────────────────

  test "(2) a ring keeps the newest 20 entries and caps content at 600 bytes on a grapheme boundary" do
    %{pid: pid, table: table} = start_index()
    agent = agent!()
    space = space!()
    join_agent!(space, agent)
    alice = human!(space)

    for i <- 1..25, do: post!(space, alice, "message #{i}")
    sync(pid)

    %{entries: entries} = Index.space(space.id, table: table)
    assert length(entries) == 20
    assert hd(entries).content == "message 25"
    assert List.last(entries).content == "message 6"

    long = String.duplicate("é", 1_500)
    assert byte_size(long) == 3_000
    post!(space, alice, long)
    sync(pid)

    %{entries: [newest | _] = entries} = Index.space(space.id, table: table)
    assert length(entries) == 20
    assert byte_size(newest.content) <= 600
    assert String.valid?(newest.content)
    assert newest.content =~ "[truncated"
    assert String.starts_with?(newest.content, "éé")
  end

  # ── (3) what is never indexed ─────────────────────────────────────────

  test "(3) task_router posts and execution-space posts are not indexed" do
    %{pid: pid, table: table} = start_index()
    agent = agent!()

    channel = space!()
    join_agent!(channel, agent)
    alice = human!(channel)

    post!(channel, alice, "engagement body", %{metadata: %{"source" => "task_router"}})

    execution = space!(%{kind: "execution", name: "exec", slug: nil})
    join_agent!(execution, agent)
    worker = human!(execution, "Worker")
    post!(execution, worker, "a log line in an execution space")
    sync(pid)

    assert Index.space(channel.id, table: table) == nil
    assert Index.space(execution.id, table: table) == nil
    assert agent_space_ids(agent, table) == []

    # Positive control: the same channel indexes an ordinary post.
    post!(channel, alice, "an ordinary post")
    sync(pid)

    assert %{entries: [%{content: "an ordinary post"}]} = Index.space(channel.id, table: table)
    assert agent_space_ids(agent, table) == [channel.id]
  end

  # ── (4) rebuild after restart ─────────────────────────────────────────

  test "(4) a fresh index process rebuilds the agent's spaces and rings from stored messages, inside the window" do
    agent = agent!()

    recent = space!()
    join_agent!(recent, agent)
    alice = human!(recent)
    stale_in_recent = post!(recent, alice, "older than the window")
    post!(recent, alice, "inside the window")

    stale_only = space!()
    join_agent!(stale_only, agent)
    bob = human!(stale_only, "Bob")
    stale_msg = post!(stale_only, bob, "only old news here")

    old = DateTime.add(DateTime.utc_now(), -25 * 3_600, :second)

    {2, _} =
      Repo.update_all(
        from(m in Chat.Message, where: m.id in ^[stale_in_recent.id, stale_msg.id]),
        set: [inserted_at: old]
      )

    %{name: name, table: table, spec: spec} = start_index()
    :ok = stop_supervised(name)
    assert :ets.whereis(table) == :undefined

    pid = start_supervised!(spec)
    sync(pid)

    assert %{entries: entries} = Index.space(recent.id, table: table)
    assert Enum.map(entries, & &1.content) == ["inside the window"]
    assert hd(entries).author_name == "Alice"

    assert Index.space(stale_only.id, table: table) == nil
    assert agent_space_ids(agent, table) == [recent.id]
  end

  # ── (5) the space cap ─────────────────────────────────────────────────

  test "(5) past the space cap the oldest rings are evicted with their agent rows" do
    %{pid: pid, table: table} = start_index(max_rings: 10)
    agent = agent!()

    spaces =
      for i <- 1..11 do
        space = space!()
        join_agent!(space, agent)
        post!(space, human!(space), "post #{i}")
        sync(pid)
        space
      end

    [oldest | kept] = spaces

    assert Index.space(oldest.id, table: table) == nil
    refute oldest.id in agent_space_ids(agent, table)

    for space <- kept, do: assert(%{entries: [_]} = Index.space(space.id, table: table))

    assert Enum.sort(agent_space_ids(agent, table)) == Enum.sort(Enum.map(kept, & &1.id))
  end
end
