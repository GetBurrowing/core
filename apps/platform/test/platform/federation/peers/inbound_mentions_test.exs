defmodule Platform.Federation.Peers.InboundMentionsTest do
  @moduledoc """
  Task 01a2b37e stage 1 (ADR 0054, "Mentions between installs"): a mention in
  a peer's message notifies a PERSON who is already in the shared channel,
  only when this install's own setting allows it.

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
  alias Platform.Chat.{AttentionRouter, Message, Participant}
  alias Platform.ExternalUserFixtures
  alias Platform.Federation.Peers.Envelope
  alias Platform.Federation.Peers.Inbound
  alias Platform.Federation.Peers.InboundMentions
  alias Platform.Federation.Peers.InstallIdentity
  alias Platform.Federation.Peers.MentionLimit
  alias Platform.Federation.Peers.NonceCache
  alias Platform.Federation.Peers.SharedSpace
  alias Platform.Federation.Peers.SharedSpaces

  @audit_event "federation.shared_space.inbound_mentions_changed"

  setup do
    enable_federation!()

    for reset <- [&NonceCache.reset/0, &MentionLimit.reset/0] do
      reset.()
      on_exit(reset)
    end

    InstallIdentity.ensure!()
    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)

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
    agent =
      %Agent{}
      |> Agent.changeset(%{
        slug: "#{String.downcase(name)}-#{System.unique_integer([:positive])}",
        name: name,
        status: "active",
        max_concurrent: 1,
        sandbox_mode: "off",
        model_config: %{"primary" => "anthropic/claude-sonnet-4-6"}
      })
      |> Repo.insert!()

    {:ok, participant} = Chat.add_agent_participant(space.id, agent, display_name: name)
    Chat.add_space_agent(space.id, agent.id, role: "member")
    {agent, participant}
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

    test "people_and_agents notifies people and, for now, no agent", ctx do
      space = shared_channel!(ctx.peer, "people_and_agents")
      {kim, kim_p} = member!(space, "Kim")
      {_agent, agent_p} = agent_member!(space, "Nova")

      message = ingest!(ctx, space, ours("Kim") <> " and " <> ours("Nova"))
      assert [_] = inbox(kim)
      assert message.metadata["peer_mentions"] == [kim_p.id]
      {:ok, decisions} = AttentionRouter.route(message)
      refute Enum.any?(decisions, &(&1.participant_id == agent_p.id))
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
