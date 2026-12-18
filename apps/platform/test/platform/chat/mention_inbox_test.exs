defmodule Platform.Chat.MentionInboxTest do
  @moduledoc """
  Tests the chat @mention -> Inbox producer (task 019f904c-904d — M2).

  `Platform.Chat.emit_inbox_for_mentions/1` is a private post-commit
  side-effect exercised here through the PUBLIC `Platform.Chat.post_message/2`
  (and `post_message_with_attachments/3`) seam — the same seam production code
  posts through. It resolves the @mentioned USER participants of a space,
  excludes the author at the USER level, dedups by user, gates each through
  `inbox_emit_allowed?/2`, and calls `Platform.Inbox.emit/1` once per surviving
  user (M1: inserts one `inbox_items` row + broadcasts
  `{:inbox_item_added, item}` on `inbox:<user_id>`).

  Because the producer hooks ONLY the create seam, no-backfill-on-edit and
  no-retro-delete-on-delete are structural — the edit/delete paths never touch
  inbox rows.
  """
  use Platform.DataCase, async: false

  import Platform.TenancyFixtures, only: [acme_org_id: 0]

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Inbox
  alias Platform.Inbox.Item
  alias Platform.Repo

  # ── Fixtures ───────────────────────────────────────────────────────────────

  defp create_user!(name) do
    n = System.unique_integer([:positive])

    %User{}
    |> User.changeset(%{
      email: "mention-inbox-#{n}@example.com",
      name: name,
      oidc_sub: "oidc-mention-inbox-#{n}"
    })
    |> Repo.insert!()
  end

  defp create_space(kind, attrs \\ %{}) do
    default = %{
      name: "Space #{System.unique_integer([:positive])}",
      slug: unique_slug(),
      kind: kind
    }

    {:ok, space} = Chat.create_space(Map.merge(default, attrs))
    space
  end

  # A USER participant whose `participant_id` IS the user's id (the identity the
  # producer maps straight onto `Inbox.emit/1`'s `:user_id`).
  defp add_user(space_id, %User{} = user, display_name) do
    {:ok, p} =
      Chat.add_participant(space_id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: display_name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp add_agent(space_id, display_name) do
    {:ok, p} =
      Chat.add_participant(space_id, %{
        participant_type: "agent",
        participant_id: Ecto.UUID.generate(),
        display_name: display_name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp inbox_rows(user_id) do
    Item |> where(user_id: ^user_id) |> Repo.all()
  end

  defp unique_slug, do: "mention-inbox-#{System.unique_integer([:positive])}"

  # ── Channel mention (happy path) ────────────────────────────────────────────

  describe "channel @mention" do
    test "inserts exactly one inbox row with the expected fields and broadcasts it" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")

      space = create_space("channel", %{name: "General"})
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      :ok = Inbox.subscribe(bob.id)

      {:ok, msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: alice_p.id,
          content_type: "text",
          content: "@[Bob] please review"
        })

      rows = inbox_rows(bob.id)
      assert length(rows) == 1
      [row] = rows

      assert row.user_id == bob.id
      assert row.kind == "chat_mention"
      assert row.source_type == "chat_message"
      assert row.source_id == msg.id
      assert row.title == "@Mention from Alice in #General"
      assert row.body == "@Bob please review"
      assert row.url == "/chat/#{space.slug}?message=#{msg.id}"

      assert_receive {:inbox_item_added, %Item{id: id, user_id: user_id}}
      assert id == row.id
      assert user_id == bob.id

      # Author gets nothing.
      assert inbox_rows(alice.id) == []
    end

    test "body is rendered, then cut at a word boundary" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")

      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      long = "@[Bob] " <> String.duplicate("x", 500)

      {:ok, _msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: alice_p.id,
          content_type: "text",
          content: long
        })

      [row] = inbox_rows(bob.id)
      assert row.body == "@Bob…"
    end

    test "reaches the producer through post_message_with_attachments/3 as well" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")

      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      {:ok, _msg, _attachments} =
        Chat.post_message_with_attachments(
          %{
            space_id: space.id,
            participant_id: alice_p.id,
            content_type: "text",
            content: "@[Bob] see attached"
          },
          [
            %{
              filename: "a.txt",
              content_type: "text/plain",
              byte_size: 3,
              storage_key: "k/#{System.unique_integer([:positive])}"
            }
          ]
        )

      assert length(inbox_rows(bob.id)) == 1
    end
  end

  # ── Body is the plain-text preview push uses (task 01a28803 stage 1) ──────
  #
  # The row body used to be the first 200 raw characters, so the Inbox showed
  # `@[Bob]` tokens and a cut could end inside one. Expected strings are
  # literals, never computed through the function under test.

  describe "mention row body" do
    defp post_as!(space_id, participant_id, content) do
      {:ok, msg} =
        Chat.post_message(%{
          space_id: space_id,
          participant_id: participant_id,
          content_type: "text",
          content: content
        })

      msg
    end

    test "a user mention renders as plain @Name" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")
      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      post_as!(space.id, alice_p.id, "@[Bob] the printer needs paper")

      [row] = inbox_rows(bob.id)
      assert row.body == "@Bob the printer needs paper"
    end

    test "an agent mention in the text renders as plain @Name too" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")
      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")
      _scout_p = add_agent(space.id, "Scout")

      post_as!(space.id, alice_p.id, "@[Bob] can you ask @[Scout] about it")

      [row] = inbox_rows(bob.id)
      assert row.body == "@Bob can you ask @Scout about it"
    end

    test "an agent-authored mention renders as plain @Name" do
      bob = create_user!("Bob")
      space = create_space("channel")
      scout_p = add_agent(space.id, "Scout")
      _bob_p = add_user(space.id, bob, "Bob")

      post_as!(space.id, scout_p.id, "@[Bob] the printer needs paper")

      [row] = inbox_rows(bob.id)
      assert row.body == "@Bob the printer needs paper"
    end

    test "two mentioned users both get the rendered body" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")
      robin = create_user!("Robin Hale")
      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")
      _robin_p = add_user(space.id, robin, "Robin Hale")

      post_as!(
        space.id,
        alice_p.id,
        "@[Robin Hale] the printer needs paper and @[Bob] should order more"
      )

      [bob_row] = inbox_rows(bob.id)
      [robin_row] = inbox_rows(robin.id)
      assert bob_row.body == "@Robin Hale the printer needs paper and @Bob should order more"
      assert robin_row.body == "@Robin Hale the printer needs paper and @Bob should order more"
    end

    test "a token the old raw cut split fits whole once rendered" do
      alice = create_user!("Alice")
      robin = create_user!("Robin Hale")
      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _robin_p = add_user(space.id, robin, "Robin Hale")

      post_as!(space.id, alice_p.id, String.duplicate("b", 188) <> " @[Robin Hale]")

      [row] = inbox_rows(robin.id)
      assert row.body == String.duplicate("b", 188) <> " @Robin Hale"
    end

    test "a token the cut still reaches is never left half-bracketed" do
      alice = create_user!("Alice")
      robin = create_user!("Robin Hale")
      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _robin_p = add_user(space.id, robin, "Robin Hale")

      post_as!(space.id, alice_p.id, String.duplicate("a", 190) <> " @[Robin Hale] the printer")

      [row] = inbox_rows(robin.id)
      assert row.body == String.duplicate("a", 190) <> " @Robin…"
      refute row.body =~ "@["
    end

    test "a literal bracket that is not a mention is left alone" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")
      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      post_as!(space.id, alice_p.id, "[draft] notes for @[Bob]")

      [row] = inbox_rows(bob.id)
      assert row.body == "[draft] notes for @Bob"
    end

    # A peer install's message is stored wrapped (provenance line, notice,
    # markers) with its `@[` escaped, so it reaches Bob here through his
    # attention keyword. The row shows the peer's text, as push does.
    test "a peer install's message shows the peer's text, not the wrapper" do
      bob = create_user!("Bob")
      space = create_space("channel")

      {:ok, _bob_p} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: bob.id,
          display_name: "Bob",
          attention_config: %{"keywords" => ["printer"]},
          joined_at: DateTime.utc_now()
        })

      {:ok, remote_p} =
        Chat.add_participant(space.id, %{
          participant_type: "system",
          participant_id: Ecto.UUID.generate(),
          display_name: "Pat (via Red Star)",
          joined_at: DateTime.utc_now()
        })

      content =
        Platform.Federation.Peers.Ingest.render_content(
          %Platform.Federation.Peers.Peer{display_name: "Red Star"},
          %{content: "the printer needs paper", author_name: "Pat"}
        )

      assert content =~ "Shared from"
      assert content =~ "SECURITY NOTICE"

      {:ok, _msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: remote_p.id,
          content_type: "text",
          content: content,
          metadata: %{"source" => "federation_inbound"}
        })

      [row] = inbox_rows(bob.id)
      assert row.body == "the printer needs paper"
    end
  end

  # ── Author self-mention excluded at USER level ──────────────────────────────

  describe "author exclusion" do
    test "an author who @mentions themselves gets no row, even holding rows in multiple spaces" do
      alice = create_user!("Alice")

      channel = create_space("channel")
      group = create_space("group")

      alice_channel_p = add_user(channel.id, alice, "Alice")
      _alice_group_p = add_user(group.id, alice, "Alice")

      :ok = Inbox.subscribe(alice.id)

      {:ok, _msg} =
        Chat.post_message(%{
          space_id: channel.id,
          participant_id: alice_channel_p.id,
          content_type: "text",
          content: "note to self @[Alice]"
        })

      assert inbox_rows(alice.id) == []
      refute_receive {:inbox_item_added, _}, 200
    end
  end

  # ── No back-fill on edit ────────────────────────────────────────────────────

  describe "no back-fill on edit" do
    test "editing to swap mentions creates no new row and revokes none" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")
      eve = create_user!("Eve")

      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")
      _eve_p = add_user(space.id, eve, "Eve")

      {:ok, msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: alice_p.id,
          content_type: "text",
          content: "@[Bob] hi"
        })

      assert length(inbox_rows(bob.id)) == 1
      assert inbox_rows(eve.id) == []

      {:ok, _edited} = Chat.edit_message(msg, "@[Eve] only")

      # Eve was mentioned only on edit → no row. Bob's original row survives.
      assert inbox_rows(eve.id) == []
      assert length(inbox_rows(bob.id)) == 1
    end
  end

  # ── No retro-delete on message delete ───────────────────────────────────────

  describe "no retro-delete on delete" do
    test "deleting the message leaves the inbox row intact" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")

      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      {:ok, msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: alice_p.id,
          content_type: "text",
          content: "@[Bob] hi"
        })

      assert length(inbox_rows(bob.id)) == 1

      {:ok, _deleted} = Chat.delete_message(msg)

      assert length(inbox_rows(bob.id)) == 1
    end
  end

  # ── DM peer-name title ──────────────────────────────────────────────────────

  describe "DM mention" do
    test "emits with a title using the DM peer (author) name" do
      carol = create_user!("Carol")
      dave = create_user!("Dave")

      dm = create_space("dm", %{name: nil})
      carol_p = add_user(dm.id, carol, "Carol")
      _dave_p = add_user(dm.id, dave, "Dave")

      :ok = Inbox.subscribe(dave.id)

      {:ok, msg} =
        Chat.post_message(%{
          space_id: dm.id,
          participant_id: carol_p.id,
          content_type: "text",
          content: "@[Dave] ping"
        })

      [row] = inbox_rows(dave.id)
      assert row.title == "@Mention from Carol in #Carol"
      assert row.source_id == msg.id
      assert_receive {:inbox_item_added, %Item{user_id: user_id}}
      assert user_id == dave.id
    end
  end

  # ── Mention url is resolvable for EVERY space kind (task 019fabe8 st.4) ─────
  #
  # The producer used to interpolate `space.slug` raw. `create_dm_space/3`
  # inserts no slug, so a DM/group mention emitted "/chat/?message=<uuid>",
  # which does not match the `/chat/:space_slug` route at all — the reader fell
  # through the catch-all `handle_params/3` clause and was pushed to their
  # FIRST CHANNEL. These cases pin the url against
  # `Chat.space_path_segment/1`, the single addressing rule.

  describe "mention url addressing" do
    test "a DM mention addresses the DM by id, not by an empty slug" do
      carol = create_user!("Carol")
      dave = create_user!("Dave")

      # Exactly what `create_dm_space/3` produces: no slug, no name, no org.
      dm = create_space("dm", %{name: nil, slug: nil})
      assert is_nil(dm.slug), "fixture must reproduce the slug-less DM shape"

      carol_p = add_user(dm.id, carol, "Carol")
      _dave_p = add_user(dm.id, dave, "Dave")

      {:ok, msg} =
        Chat.post_message(%{
          space_id: dm.id,
          participant_id: carol_p.id,
          content_type: "text",
          content: "@[Dave] ping"
        })

      [row] = inbox_rows(dave.id)

      assert row.url == "/chat/#{dm.id}?message=#{msg.id}"

      # The pre-fix shape, spelled out so a regression is unmistakable.
      refute row.url == "/chat/?message=#{msg.id}"
      refute String.starts_with?(row.url, "/chat/?")
    end

    test "a group mention titles from the author, not a bare `in #`" do
      carol = create_user!("Carol")
      dave = create_user!("Dave")

      # Groups carry no name (the changeset requires one only for channels),
      # so the title used to render "@Mention from Carol in #".
      group = create_space("group", %{name: nil, slug: nil})
      carol_p = add_user(group.id, carol, "Carol")
      _dave_p = add_user(group.id, dave, "Dave")

      {:ok, _msg} =
        Chat.post_message(%{
          space_id: group.id,
          participant_id: carol_p.id,
          content_type: "text",
          content: "@[Dave] ping"
        })

      [row] = inbox_rows(dave.id)
      assert row.title == "@Mention from Carol in #Carol"
      refute row.title == "@Mention from Carol in #"
    end

    test "a group mention addresses the group by id" do
      carol = create_user!("Carol")
      dave = create_user!("Dave")

      group = create_space("group", %{name: nil, slug: nil})
      carol_p = add_user(group.id, carol, "Carol")
      _dave_p = add_user(group.id, dave, "Dave")

      {:ok, msg} =
        Chat.post_message(%{
          space_id: group.id,
          participant_id: carol_p.id,
          content_type: "text",
          content: "@[Dave] ping"
        })

      [row] = inbox_rows(dave.id)
      assert row.url == "/chat/#{group.id}?message=#{msg.id}"
    end

    test "an ORG-SCOPED channel addresses by id, matching the sidebar rail" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")

      space = create_space("channel", %{name: "General", org_id: acme_org_id()})
      refute is_nil(space.slug), "org-scoped channels still HAVE a slug"

      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      {:ok, msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: alice_p.id,
          content_type: "text",
          content: "@[Bob] review"
        })

      [row] = inbox_rows(bob.id)

      # ID, not slug: a slug url resolves through the org-scoped
      # `get_space_by_slug/2`, so it only works while the READER's active org
      # matches the space's — and a miss falls through to the auto-create path.
      assert row.url == "/chat/#{space.id}?message=#{msg.id}"
      refute row.url == "/chat/#{space.slug}?message=#{msg.id}"

      # The rail and the mention now agree by construction.
      assert row.url == "/chat/#{PlatformWeb.ChatLive.space_nav_target(space)}?message=#{msg.id}"
    end

    test "an org-less channel keeps its shareable slug url" do
      alice = create_user!("Alice")
      bob = create_user!("Bob")

      space = create_space("channel", %{name: "Legacy"})
      assert is_nil(space.org_id)

      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")

      {:ok, msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: alice_p.id,
          content_type: "text",
          content: "@[Bob] review"
        })

      [row] = inbox_rows(bob.id)
      assert row.url == "/chat/#{space.slug}?message=#{msg.id}"
    end
  end

  # ── Bot / system-authored messages still emit ───────────────────────────────

  describe "bot/system author" do
    test "an agent-authored message mentioning a user emits normally" do
      bob = create_user!("Bob")

      space = create_space("channel")
      bot_p = add_agent(space.id, "Botty")
      _bob_p = add_user(space.id, bob, "Bob")

      {:ok, _msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: bot_p.id,
          content_type: "text",
          content: "@[Bob] heads up"
        })

      [row] = inbox_rows(bob.id)
      assert row.kind == "chat_mention"
      assert row.title == "@Mention from Botty in #" <> space.name
    end
  end

  # ── External-scope gate (currently: space participation) ────────────────────

  describe "external-scope gate" do
    test "a mention of a user who is not a participant of the space produces no row" do
      # Until the RBAC M6/M7 predicate lands, `inbox_emit_allowed?/2` reduces to
      # space participation: a non-participant user never appears in
      # `list_participants/1`, so the producer never even considers Xavier.
      alice = create_user!("Alice")
      bob = create_user!("Bob")
      xavier = create_user!("Xavier")

      space = create_space("channel")
      alice_p = add_user(space.id, alice, "Alice")
      _bob_p = add_user(space.id, bob, "Bob")
      # Xavier is intentionally NOT added to the space.

      {:ok, _msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: alice_p.id,
          content_type: "text",
          content: "@[Xavier] and @[Bob]"
        })

      assert inbox_rows(xavier.id) == []
      assert length(inbox_rows(bob.id)) == 1
    end
  end
end
