defmodule Platform.Chat.AgentResponderRecentElsewhereTest do
  @moduledoc """
  Task 01a233b6 stage 3: the "Recently, elsewhere" block rides on both
  dispatch paths, ahead of the message, and is dropped before the space's
  own turns are.

  ## The claims this file pins

    1. Channel to DM: an agent taught in a channel the asker is in carries
       that excerpt into the DM dispatch. The federated `message.content`
       starts with the opening fence, holds the channel excerpt, closes the
       fence, then the asker's message. The STORED message is unchanged.
    2. Nothing elsewhere: `message.content` is exactly the trimmed body.
    3. Drop first: when the space's own history plus the block would pass
       `:history_total_max_bytes`, the block is dropped and history is
       exactly what it is with no block at all. History is never trimmed
       to make room.
    4. A TaskRouter post carries no block.
    5. The built-in path's body carries the block.
    6. A raise inside the builder never fails a dispatch: the payload still
       goes out, without a block, and the warning names no content.
  """
  use Platform.DataCase, async: false

  import ExUnit.CaptureLog

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat
  alias Platform.Chat.AgentResponder
  alias Platform.Chat.AttentionRouter
  alias Platform.Chat.RecentElsewhere
  alias Platform.Chat.RecentElsewhere.Index
  alias Platform.Federation.RuntimePresence
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.{Org, OrgMembership}

  @header RecentElsewhere.header()
  @footer RecentElsewhere.footer()
  @lesson "For iOS builds use scripts/ios-build.sh with --sim, never xcodebuild directly."

  defmodule CapturingChat do
    @moduledoc false
    def chat(message, _opts) do
      case Application.get_env(:platform, :recent_elsewhere_test_pid) do
        pid when is_pid(pid) -> send(pid, {:built_in_body, message})
        _ -> :ok
      end

      {:ok, %{content: "noted", model: "stub", usage: %{}}}
    end
  end

  defmodule RaisingBuilder do
    @moduledoc false
    def build(_agent, _agent_participant, _space, _message),
      do: raise("SECRET-IN-RAISE builder exploded")
  end

  defmodule NilBuilder do
    @moduledoc false
    def build(_agent, _agent_participant, _space, _message), do: nil
  end

  setup do
    keys = [
      :chat_agent_module,
      :chat_agent_dispatch_mode,
      :history_total_max_bytes,
      :recent_elsewhere_builder,
      :recent_elsewhere_test_pid
    ]

    previous = Map.new(keys, &{&1, Application.fetch_env(:platform, &1)})

    Application.put_env(:platform, :chat_agent_module, CapturingChat)
    Application.put_env(:platform, :chat_agent_dispatch_mode, :sync)
    Application.put_env(:platform, :recent_elsewhere_test_pid, self())

    on_exit(fn ->
      Enum.each(previous, fn
        {key, {:ok, value}} -> Application.put_env(:platform, key, value)
        {key, :error} -> Application.delete_env(:platform, key)
      end)
    end)

    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)

    runtime_pres = Process.whereis(RuntimePresence) || start_supervised!(RuntimePresence)
    Sandbox.allow(Repo, self(), runtime_pres)

    index = Process.whereis(Index)
    assert is_pid(index), "the recent-elsewhere index must run in the test env"
    Sandbox.allow(Repo, self(), index)

    :ok
  end

  # ── fixtures ──────────────────────────────────────────────────────────

  defp user!(label) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "re-#{label}-#{n}@example.com",
      name: "#{label} #{n}",
      oidc_sub: "oidc-re-#{label}-#{n}"
    })
  end

  defp external_agent! do
    n = System.unique_integer([:positive])
    owner = user!("owner")

    runtime =
      Repo.insert!(%AgentRuntime{
        owner_user_id: owner.id,
        status: "active",
        runtime_id: "rt-re-#{n}",
        display_name: "re-runtime-#{n}"
      })

    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "re-ext-#{n}",
        name: "Elsewhere Ext #{n}",
        status: "active",
        runtime_type: "external",
        runtime_id: runtime.id
      })
      |> Repo.insert!()

    RuntimePresence.track(runtime.runtime_id)
    on_exit(fn -> RuntimePresence.untrack(runtime.runtime_id) end)

    topic = "runtime:#{runtime.runtime_id}"
    :ok = PlatformWeb.Endpoint.subscribe(topic)
    on_exit(fn -> PlatformWeb.Endpoint.unsubscribe(topic) end)

    agent
  end

  defp built_in_agent! do
    n = System.unique_integer([:positive])

    %Agent{}
    |> Agent.changeset(%{
      slug: "re-builtin-#{n}",
      name: "Elsewhere Builtin #{n}",
      status: "active",
      max_concurrent: 1,
      sandbox_mode: "off",
      model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
    })
    |> Repo.insert!()
  end

  # A channel of the asker's org holding the agent, the asker and a
  # teacher; the teacher's lesson is the excerpt the block should carry. The
  # asker's DM (no org of its own) admits it because the asker belongs to
  # the channel's org.
  defp taught_channel!(agent, asker) do
    n = System.unique_integer([:positive])

    org =
      %Org{}
      |> Org.changeset(%{
        name: "re-team #{n}",
        slug: "re_team_#{n}",
        parent_org_id: Tenancy.get_org_by_slug!("acme").id
      })
      |> Repo.insert!()

    Repo.insert!(%OrgMembership{user_id: asker.id, org_id: org.id, role: "member"})

    {:ok, channel} =
      Chat.create_space(%{
        name: "ios-notes-#{n}",
        slug: "ios-notes-#{n}",
        kind: "channel",
        org_id: org.id
      })

    {:ok, _} = Chat.add_agent_participant(channel.id, agent, display_name: agent.name)
    _ = human!(channel, "Avery", asker.id)
    teacher = human!(channel, "Blake", Ecto.UUID.generate())
    _ = post!(channel, teacher, @lesson)
    settle()
    channel
  end

  defp dm!(agent, asker) do
    {:ok, dm} = Chat.find_or_create_dm(asker.id, "agent", agent.id)

    human =
      Repo.one!(
        from(p in Chat.Participant,
          where: p.space_id == ^dm.id and p.participant_type == "user"
        )
      )

    {dm, human}
  end

  defp human!(space, name, user_id) do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user_id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp post!(space, participant, content, attrs \\ %{}) do
    {:ok, message} =
      Chat.post_message(
        Map.merge(
          %{
            space_id: space.id,
            participant_id: participant.id,
            content_type: "text",
            content: content
          },
          attrs
        )
      )

    message
  end

  # The index and the router both run off telemetry; wait for both.
  defp settle do
    assert :ok = GenServer.call(Index, :__drain__)
    assert :ok = GenServer.call(AttentionRouter, :__drain__)
  end

  # Posts through the production path (post_message -> telemetry ->
  # AttentionRouter -> AgentResponder) and returns every federated payload
  # whose current message contains `marker`. Fails when none arrives, so no
  # assertion below can pass against an absent payload.
  defp post_and_capture(space, participant, content, attrs \\ %{}) do
    flush()
    message = post!(space, participant, content, attrs)
    settle()
    {message, capture!(String.trim(content))}
  end

  defp capture!(marker) do
    case Enum.filter(collect([]), &String.contains?(&1.message.content || "", marker)) do
      [] -> flunk("no federated payload arrived whose message.content holds #{inspect(marker)}")
      payloads -> payloads
    end
  end

  defp collect(acc) do
    receive do
      %Phoenix.Socket.Broadcast{event: "attention", payload: %{message: %{}} = payload} ->
        collect([payload | acc])

      %Phoenix.Socket.Broadcast{} ->
        collect(acc)
    after
      500 -> Enum.reverse(acc)
    end
  end

  defp flush do
    receive do
      %Phoenix.Socket.Broadcast{} -> flush()
      {:built_in_body, _} -> flush()
    after
      0 -> :ok
    end
  end

  defp signal(space, agent, message) do
    %{
      reason: :mention,
      space_id: space.id,
      participant_id: Chat.get_agent_participant(space.id, agent).id,
      message_id: message.id
    }
  end

  defp history_bytes(payload),
    do: payload.history |> Enum.map(&byte_size(&1.content || "")) |> Enum.sum()

  # ── (1) channel to DM ─────────────────────────────────────────────────

  test "(1) a DM dispatch carries the channel excerpt ahead of the message; the stored message is unchanged" do
    agent = external_agent!()
    asker = user!("asker")
    channel = taught_channel!(agent, asker)
    {dm, human} = dm!(agent, asker)

    question = "What did Blake tell you about iOS builds in ios-notes?"
    {message, [payload | _]} = post_and_capture(dm, human, question)

    content = payload.message.content
    assert String.starts_with?(content, @header <> "\n")
    assert content =~ "scripts/ios-build.sh"
    assert content =~ "More: space_get_messages space_id=#{channel.id}"
    assert String.ends_with?(content, @footer <> "\n\n" <> question)

    # The stored message is never changed.
    assert Chat.get_message(message.id).content == question
    refute Chat.get_message(message.id).content =~ @header
  end

  # ── a permission answer (task 01a2caea) ───────────────────────────────

  test "a permission answer reaches the runtime without the elsewhere block" do
    agent = external_agent!()
    asker = user!("asker")
    _channel = taught_channel!(agent, asker)
    {dm, human} = dm!(agent, asker)

    # The client takes an answer only when it is the whole text.
    for answer <- ["yes abcde", "  N  FGHJK "] do
      {_message, [payload | _]} = post_and_capture(dm, human, answer)
      assert payload.message.content == String.trim(answer)
    end

    # POSITIVE CONTROL: anything else still gets the block. `l` is in no
    # request id, and an answer with more text is no answer.
    for ordinary <- ["yes about iOS builds", "yes abcdl", "yes abcde please"] do
      {_message, [payload | _]} = post_and_capture(dm, human, ordinary)
      assert String.starts_with?(payload.message.content, @header <> "\n")
      assert String.ends_with?(payload.message.content, ordinary)
    end
  end

  # ── (2) nothing elsewhere ─────────────────────────────────────────────

  test "(2) with no activity elsewhere message.content is the plain trimmed body" do
    agent = external_agent!()
    asker = user!("asker")
    {dm, human} = dm!(agent, asker)

    {_message, payloads} = post_and_capture(dm, human, "  just checking in on nothing  ")

    for payload <- payloads do
      assert payload.message.content == "just checking in on nothing"
    end
  end

  # ── (3) drop first ────────────────────────────────────────────────────

  test "(3) a block that would push history past its cap is dropped; history is untouched" do
    agent = external_agent!()
    asker = user!("asker")
    _channel = taught_channel!(agent, asker)
    {dm, human} = dm!(agent, asker)

    turns = for i <- 1..3, do: "DM-TURN-#{i} " <> String.duplicate("z", 300)
    for turn <- turns, do: post!(dm, human, turn)
    settle()

    history_size = turns |> Enum.map(&byte_size/1) |> Enum.sum()
    # Room for the space's own turns (and the question), not for the block.
    Application.put_env(:platform, :history_total_max_bytes, history_size + 64)

    question = "drop-first question about ios builds"
    {message, payloads} = post_and_capture(dm, human, question)

    for payload <- payloads do
      refute payload.message.content =~ @header
      assert payload.message.content == question
      assert Enum.map(payload.history, & &1.content) == turns
      assert history_bytes(payload) == history_size
    end

    # The same dispatch with no block at all has the same history.
    Application.put_env(:platform, :recent_elsewhere_builder, NilBuilder)
    flush()
    assert :ok = AgentResponder.respond(signal(dm, agent, message))
    [without | _] = capture!(question)
    assert without.history == hd(payloads).history

    # Positive control: under the default cap the same dispatch carries it.
    Application.delete_env(:platform, :recent_elsewhere_builder)
    Application.delete_env(:platform, :history_total_max_bytes)
    flush()
    assert :ok = AgentResponder.respond(signal(dm, agent, message))
    [with_block | _] = capture!(question)
    assert String.starts_with?(with_block.message.content, @header)
    assert Enum.map(with_block.history, & &1.content) == turns
  end

  # ── (4) task_router post ──────────────────────────────────────────────

  test "(4) a TaskRouter post carries no block" do
    agent = external_agent!()
    asker = user!("asker")
    _channel = taught_channel!(agent, asker)
    {dm, human} = dm!(agent, asker)

    router_attrs = %{metadata: %{"source" => "task_router"}}
    routed = post!(dm, human, "ROUTER-POST please work the stage", router_attrs)

    settle()
    flush()
    assert :ok = AgentResponder.respond(signal(dm, agent, routed))

    for payload <- capture!("ROUTER-POST") do
      refute payload.message.content =~ @header
      assert payload.message.content == "ROUTER-POST please work the stage"
    end

    # Positive control: a person's message in the same DM carries it.
    {_message, [payload | _]} = post_and_capture(dm, human, "PERSON-POST about ios builds")
    assert String.starts_with?(payload.message.content, @header)
  end

  # ── a peer install's message (task 01a2b37e stage 2) ─────────────────

  test "a peer install's mention carries no block; a local one in the same channel does" do
    agent = external_agent!()
    asker = user!("asker")
    taught = taught_channel!(agent, asker)
    n = System.unique_integer([:positive])

    {:ok, shared} =
      Chat.create_space(%{
        name: "shared-#{n}",
        slug: "shared-#{n}",
        kind: "channel",
        org_id: taught.org_id
      })

    {:ok, agent_p} = Chat.add_agent_participant(shared.id, agent, display_name: "Helper")
    human = human!(shared, "Avery", asker.id)

    {:ok, remote} =
      Chat.add_participant(shared.id, %{
        participant_type: "system",
        participant_id: Ecto.UUID.generate(),
        display_name: "Pat (via Remote)",
        joined_at: DateTime.utc_now()
      })

    settle()
    flush()

    {:ok, _} =
      Chat.post_message(
        %{
          space_id: shared.id,
          participant_id: remote.id,
          content_type: "text",
          content: "PEER-POST about ios builds",
          metadata: %{"source" => "federation_inbound", "skip_mention_scan" => true}
        },
        peer_mentions: [agent_p.id]
      )

    settle()
    assert [payload] = capture!("PEER-POST")
    assert payload.message.content == "PEER-POST about ios builds"

    # Positive control: the same agent, channel and question from a member.
    local = "@" <> "[Helper] LOCAL-POST about ios builds"
    {_message, [payload | _]} = post_and_capture(shared, human, local)
    assert String.starts_with?(payload.message.content, @header)
    assert payload.message.content =~ "scripts/ios-build.sh"
  end

  # ── (5) built-in path ─────────────────────────────────────────────────

  test "(5) the built-in path's body carries the block ahead of the message" do
    agent = built_in_agent!()
    asker = user!("asker")
    _channel = taught_channel!(agent, asker)
    {dm, human} = dm!(agent, asker)
    flush()

    question = "BUILTIN what did Blake say about ios builds?"
    message = post!(dm, human, question)
    settle()

    assert_receive {:built_in_body, body}, 2_000
    assert String.starts_with?(body, @header <> "\n")
    assert body =~ "scripts/ios-build.sh"
    assert body =~ @footer <> "\n\n"
    assert String.ends_with?(body, question)
    assert Chat.get_message(message.id).content == question
  end

  # ── (6) a raising builder ─────────────────────────────────────────────

  test "(6) a builder that raises never fails the dispatch, and the warning names no content" do
    agent = external_agent!()
    asker = user!("asker")
    _channel = taught_channel!(agent, asker)
    {dm, human} = dm!(agent, asker)

    Application.put_env(:platform, :recent_elsewhere_builder, RaisingBuilder)
    question = "RAISE-CASE what about ios builds?"

    log =
      capture_log([level: :warning], fn ->
        {_message, payloads} = post_and_capture(dm, human, question)

        for payload <- payloads do
          assert payload.message.content == question
        end
      end)

    assert log =~ "recent_elsewhere"
    assert log =~ "RuntimeError"
    refute log =~ "SECRET-IN-RAISE"
    refute log =~ "RAISE-CASE"
    refute log =~ "ios-build"
  end
end
