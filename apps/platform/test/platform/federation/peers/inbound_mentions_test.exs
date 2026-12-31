defmodule Platform.Federation.Peers.InboundMentionsTest do
  @moduledoc """
  Task 01a2b37e stage 1 (ADR 0054, "Mentions between installs"): a mention in
  a peer's message notifies a PERSON who is already in the shared channel,
  only when this install's own setting allows it.

  With `people_and_agents` a PERSON's mention also wakes an agent already on
  the channel's roster (stage 2); an agent's never does.

  Messages go through the real `Envelope.verify/3` and `Inbound.handle/1`.
  Mention tokens are built at runtime; none is written literally.
  """

  # async: false — flips global app env and uses the named NonceCache and
  # MentionLimit tables and the application's AttentionRouter.
  use Platform.DataCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog
  import Platform.FederationPeerFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{ActiveAgentStore, AttentionRouter, Message, Participant}
  alias Platform.ExternalUserFixtures
  alias Platform.Federation.Peers.Envelope
  alias Platform.Federation.Peers.Inbound
  alias Platform.Federation.Peers.InboundMentions
  alias Platform.Federation.Peers.InstallIdentity
  alias Platform.Federation.Peers.MentionLimit
  alias Platform.Federation.Peers.NonceCache
  alias Platform.Federation.Peers.Relay
  alias Platform.Federation.Peers.SharedSpace
  alias Platform.Federation.Peers.SharedSpaces

  @audit_event "federation.shared_space.inbound_mentions_changed"

  # Answers nothing, so no reply is posted and routed in turn.
  defmodule SilentAgentChat do
    def chat(message, opts) do
      if pid = Application.get_env(:platform, :chat_agent_test_pid) do
        send(pid, {:agent_called, opts[:participant_id], message})
      end

      {:error, :ignore}
    end
  end

  setup do
    enable_federation!()
    put_env_restored(:chat_agent_module, SilentAgentChat)
    put_env_restored(:chat_agent_dispatch_mode, :sync)
    put_env_restored(:chat_agent_test_pid, self())

    for reset <- [&NonceCache.reset/0, &MentionLimit.reset/0] do
      reset.()
      on_exit(reset)
    end

    InstallIdentity.ensure!()
    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)
    store = Process.whereis(ActiveAgentStore) || start_supervised!({ActiveAgentStore, []})
    Sandbox.allow(Repo, self(), store)

    remote = remote_install()
    peer = peer_for!(remote)
    %{remote: remote, peer: peer}
  end

  # ── fixtures ─────────────────────────────────────────────────────────────

  defp shared_channel!(peer, setting) do
    space = ExternalUserFixtures.channel!()

    %SharedSpace{}
    |> SharedSpace.create_changeset(%{
      peer_id: peer.id,
      local_space_id: space.id,
      remote_space_id: Ecto.UUID.generate(),
      role: "replica"
    })
    |> Ecto.Changeset.put_change(:inbound_mentions, setting)
    |> Repo.insert!()

    space
  end

  defp member!(space, name, attrs \\ %{}) do
    user = ExternalUserFixtures.create_user!(%{name: name})

    {:ok, participant} =
      Chat.add_participant(
        space.id,
        Map.merge(
          %{
            participant_type: "user",
            participant_id: user.id,
            display_name: name,
            joined_at: DateTime.utc_now()
          },
          attrs
        )
      )

    {user, participant}
  end

  defp agent_member!(space, name) do
    agent = agent!(name)
    {:ok, participant} = Chat.add_agent_participant(space.id, agent, display_name: name)
    Chat.add_space_agent(space.id, agent.id, role: "member")
    {agent, participant}
  end

  defp agent!(name) do
    slug = name |> String.downcase() |> String.replace(" ", "-")

    %Agent{}
    |> Agent.changeset(%{
      slug: "#{slug}-#{System.unique_integer([:positive])}",
      name: name,
      status: "active",
      max_concurrent: 1,
      sandbox_mode: "off",
      model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
    })
    |> Repo.insert!()
  end

  defp by(kind), do: %{"author" => %{"id" => "remote-author-1", "name" => "Pat", "kind" => kind}}

  # Every agent call so far, as participant ids. Routing is drained by
  # `ingest!/4` and dispatch is synchronous, so none can still be on its way.
  defp woken(acc \\ []) do
    receive do
      {:agent_called, id, _body} -> woken([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp token(name), do: "@" <> "[" <> name <> "]"
  # A member of THIS install as the peer's copy of the channel names them.
  defp ours(name, label \\ "Our Install"), do: token("#{name} (via #{label})")

  defp payload(space, content, overrides \\ %{}) do
    Map.merge(
      %{
        "space_id" => space.id,
        "message_id" => Platform.Types.UUIDv7.generate(),
        "author" => %{"id" => "remote-author-1", "name" => "Pat"},
        "content" => content,
        "sent_at" => DateTime.to_iso8601(DateTime.utc_now())
      },
      overrides
    )
  end

  defp deliver(ctx, payload) do
    {raw, headers} =
      envelope(ctx.remote, "message.replicate", payload, ts: System.system_time(:millisecond))

    {:ok, verified} = Envelope.verify(raw, headers, System.system_time(:millisecond))
    Inbound.handle(verified)
  end

  # Delivers, waits for routing, returns the stored message.
  defp ingest!(ctx, space, content, overrides \\ %{}) do
    {:ok, :message_ingested, %{"message_id" => id}} =
      deliver(ctx, payload(space, content, overrides))

    drain()
    Repo.get!(Message, id)
  end

  defp drain, do: :ok = GenServer.call(AttentionRouter, :__drain__)
  defp inbox(user), do: Platform.Inbox.list_unread_for_user(user.id)

  defp mention_decisions(message) do
    {:ok, decisions} = AttentionRouter.route(message)
    for %{reason: :mention, participant_id: id} <- decisions, do: id
  end

  defp participant_count(space), do: length(Chat.list_participants(space.id))

  defp post!(space, participant, content, metadata \\ %{}, opts \\ []) do
    {:ok, message} =
      Chat.post_message(
        %{
          space_id: space.id,
          participant_id: participant.id,
          content_type: "text",
          content: content,
          metadata: metadata
        },
        opts
      )

    drain()
    message
  end

  # ── the setting ──────────────────────────────────────────────────────────

  describe "the setting" do
    test "people: one inbox row and one mention decision; a redelivery adds none", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, kim_p} = member!(space, "Kim")
      p = payload(space, "ping " <> ours("Kim") <> " please look")

      {:ok, :message_ingested, %{"message_id" => id}} = deliver(ctx, p)
      drain()
      message = Repo.get!(Message, id)

      assert [row] = inbox(kim)
      assert row.kind == "chat_mention"
      assert row.source_id == id
      assert row.title =~ "Pat (via Remote)"
      assert mention_decisions(message) == [kim_p.id]

      # The text itself still mentions nobody.
      refute message.content =~ "@["
      assert message.metadata["skip_mention_scan"] == true
      assert message.metadata["peer_mentions"] == [kim_p.id]
      assert message.author_user_id == nil

      assert {:ok, :already_applied, _} = deliver(ctx, p)
      drain()
      assert [^row] = inbox(kim)
    end

    test "off: nobody is notified; a local author's mention still notifies", ctx do
      space = shared_channel!(ctx.peer, "off")
      {kim, _} = member!(space, "Kim")
      {_, local} = member!(space, "Lee")

      message = ingest!(ctx, space, "ping " <> ours("Kim"))
      assert inbox(kim) == []
      assert mention_decisions(message) == []
      refute Map.has_key?(message.metadata, "peer_mentions")

      # POSITIVE CONTROL
      post!(space, local, "ping " <> token("Kim"))
      assert [%{kind: "chat_mention"}] = inbox(kim)
    end

    test "people: an agent named beside a person is not woken", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, kim_p} = member!(space, "Kim")
      agent_member!(space, "Nova")

      message = ingest!(ctx, space, ours("Kim") <> " and " <> ours("Nova"))
      assert [_] = inbox(kim)
      assert message.metadata["peer_mentions"] == [kim_p.id]
      assert woken() == []
    end

    test "the setting in force is the row's, never the payload's", ctx do
      space = shared_channel!(ctx.peer, "off")
      {kim, kim_p} = member!(space, "Kim")

      message =
        ingest!(ctx, space, "ping " <> ours("Kim"), %{
          "inbound_mentions" => "people",
          "peer_mentions" => [kim_p.id],
          "metadata" => %{"peer_mentions" => [kim_p.id]}
        })

      assert inbox(kim) == []
      refute Map.has_key?(message.metadata, "peer_mentions")
      assert SharedSpaces.get_by_local_space(space.id).inbound_mentions == "off"
    end

    test "a payload's own peer_mentions names nobody when the setting is on", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, _} = member!(space, "Kim")
      {lee, lee_p} = member!(space, "Lee")

      ingest!(ctx, space, ours("Kim"), %{"peer_mentions" => [lee_p.id]})
      assert inbox(lee) == []
      # POSITIVE CONTROL: the name in the text does.
      assert [_] = inbox(kim)
    end
  end

  # ── who is meant ─────────────────────────────────────────────────────────

  describe "who is meant" do
    test "any label counts, also when both installs carry the same one", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, _} = member!(space, "Kim")

      # `peer_label/1` here is "Remote": the peer calls us "Remote" too.
      assert SharedSpaces.peer_label(ctx.peer) == "Remote"
      ingest!(ctx, space, ours("Kim", "Remote"))
      assert [_] = inbox(kim)

      ingest!(ctx, space, ours("KIM", "Something (else)"))
      assert [_, _] = inbox(kim)
    end

    test "the split is at the last (via, and a long name matches as it crossed", ctx do
      space = shared_channel!(ctx.peer, "people")
      {ann, _} = member!(space, "Ann (via Phone)")
      {long, _} = member!(space, String.duplicate("n", 100))

      ingest!(ctx, space, ours("Ann (via Phone)") <> ours(String.duplicate("n", 80)))
      assert [_] = inbox(ann)
      assert [_] = inbox(long)
    end

    test "a name two people share stays plain text", ctx do
      space = shared_channel!(ctx.peer, "people")
      {one, _} = member!(space, "Kim")
      {two, _} = member!(space, "kim")
      {lee, _} = member!(space, "Lee")

      ingest!(ctx, space, ours("Kim") <> ours("Lee"))
      assert inbox(one) == []
      assert inbox(two) == []
      # POSITIVE CONTROL: the unambiguous name in the same message.
      assert [_] = inbox(lee)
    end

    test "a name a person and an agent share stays plain text", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, _} = member!(space, "Kim")
      agent_member!(space, "Kim")

      ingest!(ctx, space, ours("Kim"))
      assert inbox(kim) == []
    end

    test "a bare name, the unbracketed form and a broadcast name nobody here", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, _} = member!(space, "Kim")
      {here, _} = member!(space, "here")

      for content <- [token("Kim"), "@" <> "Kim (via Our Install)", token("here")] do
        message = ingest!(ctx, space, content)
        refute Map.has_key?(message.metadata, "peer_mentions")
      end

      assert inbox(kim) == []
      assert inbox(here) == []
    end

    test "somebody outside the channel gets no row and is not added", ctx do
      space = shared_channel!(ctx.peer, "people")
      member!(space, "Lee")
      outsider = ExternalUserFixtures.create_user!(%{name: "Kim"})
      # The peer's author joins with the first message; count after it.
      ingest!(ctx, space, "hello")
      before = participant_count(space)

      ingest!(ctx, space, ours("Kim"))
      assert inbox(outsider) == []
      assert participant_count(space) == before
    end

    test "an archived user is not notified and does not make a name ambiguous", ctx do
      space = shared_channel!(ctx.peer, "people")
      {gone, _} = member!(space, "Kim")
      Repo.update!(Ecto.Changeset.change(gone, archived_at: DateTime.utc_now()))

      message = ingest!(ctx, space, ours("Kim"))
      assert inbox(gone) == []
      refute Map.has_key?(message.metadata, "peer_mentions")

      {kim, _} = member!(space, "Kim")
      ingest!(ctx, space, ours("Kim"))
      assert [_] = inbox(kim)
      assert inbox(gone) == []
    end

    test "a peer's own author is never a target", ctx do
      space = shared_channel!(ctx.peer, "people")
      ingest!(ctx, space, "hello")

      assert Enum.any?(
               Chat.list_participants(space.id),
               &(&1.participant_type == "system" and &1.display_name == "Pat (via Remote)")
             )

      message = ingest!(ctx, space, ours("Pat (via Remote)"))
      refute Map.has_key?(message.metadata, "peer_mentions")
    end

    test "a name after the 32 KB cap is not read", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, _} = member!(space, "Kim")
      {lee, _} = member!(space, "Lee")

      ingest!(ctx, space, ours("Lee") <> String.duplicate("a", 33_000) <> ours("Kim"))
      assert inbox(kim) == []
      assert [_] = inbox(lee)
    end
  end

  # ── agents ───────────────────────────────────────────────────────────────

  describe "people_and_agents" do
    test "the named agent is called once with the wrapped text; the mutex stays", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_, local} = member!(space, "Lee")
      {_agent, nova_p} = agent_member!(space, "Nova")
      {_agent, holder_p} = agent_member!(space, "Holder")
      ActiveAgentStore.set_active(space.id, holder_p.id)
      nova_id = nova_p.id

      p = payload(space, "please look " <> ours("Nova"), by("person"))
      {:ok, :message_ingested, %{"message_id" => id}} = deliver(ctx, p)
      drain()
      message = Repo.get!(Message, id)

      assert_received {:agent_called, ^nova_id, body}
      assert body == String.trim(message.content)
      assert body =~ Platform.Security.ExternalContent.warning()
      assert woken() == []
      assert ActiveAgentStore.get_active(space.id) == holder_p.id

      assert {:ok, :already_applied, _} = deliver(ctx, p)
      drain()
      assert woken() == []

      {:ok, decisions} = AttentionRouter.route(message)
      assert decisions == [%{participant_id: nova_p.id, reason: :mention}]
      assert woken() == [nova_p.id]

      # POSITIVE CONTROL: a local mention arms the mutex.
      post!(space, local, "please look " <> token("Nova"))
      assert woken() == [nova_p.id]
      assert ActiveAgentStore.get_active(space.id) == nova_p.id
    end

    test "a peer's message that names nobody reaches no agent, the listening one included",
         ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_agent, holder_p} = agent_member!(space, "Holder")
      ActiveAgentStore.set_active(space.id, holder_p.id)

      ingest!(ctx, space, "hello everyone", by("person"))
      assert woken() == []
      assert ActiveAgentStore.get_active(space.id) == holder_p.id
    end

    test "an agent outside the channel is neither added nor called", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      ingest!(ctx, space, "hello", by("person"))
      before = participant_count(space)
      agent!("Nova")

      ingest!(ctx, space, ours("Nova"), by("person"))
      assert woken() == []
      assert participant_count(space) == before
    end

    test "the named agent's answer does not wake the listening agent", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_agent, nova_p} = agent_member!(space, "Nova")
      {_agent, holder_p} = agent_member!(space, "Holder")
      ActiveAgentStore.set_active(space.id, holder_p.id)
      to_holder = %{participant_id: holder_p.id, reason: :active_agent}

      # POSITIVE CONTROL: before any mention from the peer it does, as locally.
      {:ok, decisions} = AttentionRouter.route(post!(space, nova_p, "a local remark"))
      assert to_holder in Enum.map(decisions, &Map.take(&1, [:participant_id, :reason]))

      # Two mentions, then two answers: the second is still an answer.
      ingest!(ctx, space, ours("Nova"), by("person"))
      ingest!(ctx, space, ours("Nova"), by("person"))

      for answer <- ["the first answer", "the second answer"] do
        assert {:ok, []} = AttentionRouter.route(post!(space, nova_p, answer))
      end

      assert ActiveAgentStore.get_active(space.id) == holder_p.id

      # An agent the peer did not name is routed as before.
      {_agent, other_p} = agent_member!(space, "Other")
      {:ok, decisions} = AttentionRouter.route(post!(space, other_p, "unrelated"))
      assert to_holder in Enum.map(decisions, &Map.take(&1, [:participant_id, :reason]))
    end

    test "an agent in the channel but off its roster is not called", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_agent, nova_p} = agent_member!(space, "Nova")
      {:ok, _} = Chat.update_participant(nova_p, %{role: "observer"})

      message = ingest!(ctx, space, ours("Nova"), by("person"))
      assert woken() == []
      refute Map.has_key?(message.metadata, "peer_mentions")
    end

    test "an agent author wakes nobody but still notifies a person", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {kim, kim_p} = member!(space, "Kim")
      agent_member!(space, "Nova")

      message = ingest!(ctx, space, ours("Nova") <> ours("Kim"), by("agent"))
      assert woken() == []
      assert [_] = inbox(kim)
      assert message.metadata["peer_mentions"] == [kim_p.id]
    end

    test "a missing author kind counts as a person", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_agent, nova_p} = agent_member!(space, "Nova")

      ingest!(ctx, space, ours("Nova"))
      assert woken() == [nova_p.id]
    end

    test "a system author, an unknown kind and a kind that is no string reach nobody", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {kim, _} = member!(space, "Kim")
      agent_member!(space, "Nova")

      for kind <- ["system", "robot", "Person", "", nil, %{"person" => true}, 1] do
        message = ingest!(ctx, space, ours("Nova") <> ours("Kim"), by(kind))
        refute Map.has_key?(message.metadata, "peer_mentions"), inspect(kind)
      end

      assert woken() == []
      assert inbox(kim) == []
    end

    test "two installs whose agents name each other wake nobody", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_agent, nova_p} = agent_member!(space, "Nova")
      shared = SharedSpaces.get_by_local_space(space.id)

      # What THIS version sends for its own agent's message, delivered as the
      # peer would send its agent's. Nova stands for the agent on either side.
      own = post!(space, nova_p, ours("Nova"))
      sent = Relay.payload(shared, own)
      assert sent["author"]["kind"] == "agent"

      for _ <- 1..3 do
        ingest!(ctx, space, sent["content"], %{"author" => sent["author"]})
      end

      assert woken() == []
    end

    test "a peer that hides the kind gets six wakes; people are notified all the same", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {kim, kim_p} = member!(space, "Kim")
      {_agent, nova_p} = agent_member!(space, "Nova")

      for _ <- 1..6, do: ingest!(ctx, space, ours("Nova"))
      assert woken() == List.duplicate(nova_p.id, 6)

      log =
        capture_log(fn ->
          message = ingest!(ctx, space, ours("Nova") <> ours("Kim"))
          assert message.metadata["peer_mentions"] == [kim_p.id]
        end)

      assert log =~ "reason=wake_limit"
      assert woken() == []
      assert [_] = inbox(kim)

      # The agents left out did not use up the sender's notifications: six
      # wakes and one person make seven of ten.
      for _ <- 1..5, do: ingest!(ctx, space, ours("Nova"))
      for _ <- 1..3, do: ingest!(ctx, space, ours("Kim"))
      assert length(inbox(kim)) == 4
    end

    test "a message refused for its sender gives its wakes back", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_agent, nova_p} = agent_member!(space, "Nova")
      :ok = MentionLimit.take(ctx.peer.id, "remote-author-1", MentionLimit.author_limit())

      for _ <- 1..6, do: ingest!(ctx, space, ours("Nova"))
      assert woken() == []

      other = %{"author" => %{"id" => "remote-author-2", "name" => "Sam"}}
      for _ <- 1..6, do: ingest!(ctx, space, ours("Nova"), other)
      assert woken() == List.duplicate(nova_p.id, 6)
    end

    test "people and agents count together toward the five targets", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      people = for n <- 1..3, do: "Kim #{n}"
      agents = for n <- 1..3, do: "Nova #{n}"
      [{kim, _} | _] = for name <- people, do: member!(space, name)
      for name <- agents, do: agent_member!(space, name)

      ingest!(ctx, space, Enum.map_join(people ++ agents, " ", &ours/1))
      assert inbox(kim) == []
      assert woken() == []

      # POSITIVE CONTROL: one fewer is five.
      ingest!(ctx, space, Enum.map_join(people ++ tl(agents), " ", &ours/1))
      assert [_] = inbox(kim)
      assert length(woken()) == 2
    end

    test "attention a local member adds to a peer's message still reaches no agent", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {_, local} = member!(space, "Lee")
      {_agent, nova_p} = agent_member!(space, "Nova")
      message = ingest!(ctx, space, ours("Nova"))
      assert woken() == [nova_p.id]

      assert {:ok, []} = AttentionRouter.route_attention(message, [nova_p.id], local)
      assert woken() == []
    end
  end

  # ── limits ───────────────────────────────────────────────────────────────

  describe "limits" do
    test "a message naming more than five people notifies nobody", ctx do
      space = shared_channel!(ctx.peer, "people")
      names = for n <- 1..6, do: "Kim #{n}"
      users = for name <- names, do: space |> member!(name) |> elem(0)
      [first | _] = users

      log = capture_log(fn -> ingest!(ctx, space, Enum.map_join(names, " ", &ours/1)) end)

      assert log =~ "reason=too_many_targets"
      refute log =~ "Kim"
      assert Enum.all?(users, &(inbox(&1) == []))

      # POSITIVE CONTROL: five are fine, and a repeated name counts once.
      five = Enum.take(names, InboundMentions.max_targets())
      ingest!(ctx, space, Enum.map_join(five ++ five, " ", &ours/1))
      assert [_] = inbox(first)
    end

    test "the 11th mention from one sender still posts and notifies nobody", ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, _} = member!(space, "Kim")

      for _ <- 1..10, do: ingest!(ctx, space, ours("Kim"))
      assert length(inbox(kim)) == 10

      log = capture_log(fn -> ingest!(ctx, space, "eleven " <> ours("Kim")) end)
      assert log =~ "reason=author_limit"
      assert length(inbox(kim)) == 10

      # Another sender on the same peer is not held back.
      ingest!(ctx, space, ours("Kim"), %{"author" => %{"id" => "remote-author-2"}})
      assert length(inbox(kim)) == 11
    end

    test "rotating author ids stops at the 61st", ctx do
      space = shared_channel!(ctx.peer, "people")
      {_kim, kim_p} = member!(space, "Kim")

      listed =
        for n <- 1..61 do
          message = ingest!(ctx, space, ours("Kim"), %{"author" => %{"id" => "rotating-#{n}"}})

          message.metadata["peer_mentions"]
        end

      assert Enum.take(listed, 60) == List.duplicate([kim_p.id], 60)
      assert List.last(listed) == nil
    end
  end

  # ── only the option writes the list ──────────────────────────────────────

  describe "metadata peer_mentions" do
    @inbound %{"source" => "federation_inbound", "skip_mention_scan" => true}

    setup ctx do
      space = shared_channel!(ctx.peer, "people")
      {kim, kim_p} = member!(space, "Kim")
      {_, local} = member!(space, "Lee")
      %{space: space, kim: kim, kim_p: kim_p, local: local}
    end

    test "a caller-supplied key is stripped, string or atom", ctx do
      forged = Map.put(@inbound, "peer_mentions", [ctx.kim_p.id])
      message = post!(ctx.space, ctx.local, "forged", forged)
      refute Map.has_key?(message.metadata, "peer_mentions")
      assert message.metadata["source"] == "federation_inbound"

      atom = %{source: "federation_inbound", skip_mention_scan: true}
      message = post!(ctx.space, ctx.local, "x", Map.put(atom, :peer_mentions, [ctx.kim_p.id]))
      message = Repo.get!(Message, message.id)
      refute Map.has_key?(message.metadata, "peer_mentions")
      assert inbox(ctx.kim) == []

      # POSITIVE CONTROL: the option writes it and it notifies.
      post!(ctx.space, ctx.local, "listed", @inbound, peer_mentions: [ctx.kim_p.id])
      assert [_] = inbox(ctx.kim)
    end

    test "a caller-supplied key is stripped on a post with attachments", ctx do
      n = System.unique_integer([:positive])

      {:ok, message, [_]} =
        Chat.post_message_with_attachments(
          %{
            space_id: ctx.space.id,
            participant_id: ctx.local.id,
            content_type: "text",
            content: "forged",
            metadata: Map.put(@inbound, "peer_mentions", [ctx.kim_p.id])
          },
          [
            %{
              filename: "a.txt",
              content_type: "text/plain",
              byte_size: 1,
              storage_key: "inbound-mentions-#{n}"
            }
          ]
        )

      drain()
      refute Map.has_key?(message.metadata, "peer_mentions")
      assert message.metadata["source"] == "federation_inbound"
      assert inbox(ctx.kim) == []
    end

    test "the list means nothing on a message from any other source", ctx do
      email = %{"source" => "email_inbound", "skip_mention_scan" => true}
      message = post!(ctx.space, ctx.local, "mail", email, peer_mentions: [ctx.kim_p.id])

      assert message.metadata["peer_mentions"] == [ctx.kim_p.id]
      refute AttentionRouter.peer_mention?(ctx.kim_p, message)
      assert inbox(ctx.kim) == []
      assert mention_decisions(message) == []

      # POSITIVE CONTROL: the same list on a peer's message.
      metadata = %{message.metadata | "source" => "federation_inbound"}
      peer_message = %Message{message | metadata: metadata}
      assert AttentionRouter.peer_mention?(ctx.kim_p, peer_message)
      refute AttentionRouter.peer_mention?(ctx.local, peer_message)
    end
  end

  # ── changing the setting ─────────────────────────────────────────────────

  describe "set_inbound_mentions/3" do
    defp audit_rows(space) do
      from(e in Platform.Audit.Event,
        where: e.event_type == @audit_event and e.resource_id == ^space.id,
        order_by: [asc: e.id]
      )
      |> Repo.all()
    end

    defp stored(space) do
      row = SharedSpaces.get_by_local_space(space.id)
      {row.inbound_mentions, row.inbound_mentions_set_by_user_id}
    end

    test "an admin's change is stored, audited once and broadcast", ctx do
      space = shared_channel!(ctx.peer, "off")
      {admin, _} = member!(space, "Admin", %{role: "admin"})
      :ok = Chat.PubSub.subscribe(space.id)
      space_id = space.id

      # The first choice counts even when it is the default.
      assert {:ok, %{inbound_mentions_set_at: %DateTime{}}} =
               SharedSpaces.set_inbound_mentions(admin.id, space.id, "off")

      assert_receive {:shared_space_changed, ^space_id}
      assert {:ok, _} = SharedSpaces.set_inbound_mentions(admin.id, space.id, "people")
      assert_receive {:shared_space_changed, ^space_id}
      assert stored(space) == {"people", admin.id}

      # The same value again changes nothing.
      assert {:ok, _} = SharedSpaces.set_inbound_mentions(admin.id, space.id, "people")
      refute_receive {:shared_space_changed, _}, 50

      assert [first, second] = audit_rows(space)
      assert {first.metadata["from"], first.metadata["to"]} == {"off", "off"}

      assert {second.actor_type, second.actor_id} == {"user", admin.id}

      assert second.metadata == %{
               "space_id" => space.id,
               "peer_id" => ctx.peer.id,
               "from" => "off",
               "to" => "people"
             }
    end

    test "a plain member and an external user are refused", ctx do
      space = shared_channel!(ctx.peer, "off")
      {member, _} = member!(space, "Member")
      external = ExternalUserFixtures.external_user!(Platform.Tenancy.get_org_by_slug!("globex"))

      {:ok, _} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: external.id,
          role: "admin",
          joined_at: DateTime.utc_now()
        })

      for id <- [member.id, external.id, nil] do
        assert SharedSpaces.set_inbound_mentions(id, space.id, "people") ==
                 {:error, :unauthorized}
      end

      assert stored(space) == {"off", nil}
      assert audit_rows(space) == []
    end

    test "an unknown value, an unshared, a revoked and an archived channel are refused", ctx do
      space = shared_channel!(ctx.peer, "off")
      {admin, _} = member!(space, "Admin", %{role: "admin"})
      set = &SharedSpaces.set_inbound_mentions(admin.id, &1, &2)

      for bad <- ["everyone", nil, :people] do
        assert set.(space.id, bad) == {:error, :invalid_value}
      end

      unshared = ExternalUserFixtures.channel!()

      {:ok, _} =
        Chat.add_participant(unshared.id, %{
          participant_type: "user",
          participant_id: admin.id,
          role: "admin",
          joined_at: DateTime.utc_now()
        })

      assert set.(unshared.id, "people") == {:error, :not_shared}
      assert set.(Ecto.UUID.generate(), "people") == {:error, :not_shared}
      assert set.("nope", "people") == {:error, :not_shared}

      archived = Repo.update!(Ecto.Changeset.change(space, archived_at: DateTime.utc_now()))
      assert set.(space.id, "people") == {:error, :space_archived}
      Repo.update!(Ecto.Changeset.change(archived, archived_at: nil))

      # POSITIVE CONTROL, then the revoked share.
      assert {:ok, _} = set.(space.id, "people")
      SharedSpaces.revoke_for_peer(ctx.peer.id)
      assert set.(space.id, "off") == {:error, :not_shared}
      assert length(audit_rows(space)) == 1
    end

    test "a share a peer creates starts at off, whatever its payload says", ctx do
      {:ok, :space_shared, %{"space_id" => id}} =
        SharedSpaces.accept_share(ctx.peer, %{
          "space_id" => Ecto.UUID.generate(),
          "name" => "Plans",
          "inbound_mentions" => "people_and_agents"
        })

      row = SharedSpaces.get_by_local_space(id)
      assert {row.inbound_mentions, row.inbound_mentions_set_at} == {"off", nil}
    end
  end

  test "peer_mentions carries chat_participants ids, never user ids", ctx do
    space = shared_channel!(ctx.peer, "people")
    {%User{id: user_id}, %Participant{id: participant_id}} = member!(space, "Kim")
    message = ingest!(ctx, space, ours("Kim"))
    assert message.metadata["peer_mentions"] == [participant_id]
    refute user_id in message.metadata["peer_mentions"]
  end
end
