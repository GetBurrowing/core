defmodule PlatformWeb.ChatLive.PeerMentionsTest do
  @moduledoc """
  What people see of the mentions in a peer install's message: the chat, a
  thread, the chat list, pins, search, the inbox row and the push text.

  Messages arrive through the real `Envelope.verify/3` and `Inbound.handle/1`.
  Mention tokens are built at runtime; none is written literally.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest
  import Platform.FederationPeerFixtures

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Chat
  alias Platform.Chat.{AttentionRouter, Message, Participant}
  alias Platform.ExternalUserFixtures
  alias Platform.Federation.Peers.{Envelope, Inbound, InstallIdentity, MentionLimit}
  alias Platform.Federation.Peers.{MentionNames, NonceCache, SharedSpace}
  alias Platform.Push.Notification
  alias Platform.Repo
  alias PlatformWeb.ChatLive.{QuotedMessage, RenderHelpers}

  @highlight ".chat-markdown span.font-medium"
  @hostile ~s(Kim <img src=x onerror="a"> "q" [x]\(javascript:a\) _i_ `c` @[here] ]&amp;)

  setup %{conn: conn} do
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
    space = ExternalUserFixtures.channel!()

    %SharedSpace{}
    |> SharedSpace.create_changeset(%{
      peer_id: peer.id,
      local_space_id: space.id,
      remote_space_id: Ecto.UUID.generate(),
      role: "replica"
    })
    |> Ecto.Changeset.put_change(:inbound_mentions, "people")
    |> Repo.insert!()

    {kim, kim_p} = member!(space, "Kim Lee")

    %{
      remote: remote,
      space: space,
      kim: kim,
      kim_p: kim_p,
      conn: init_test_session(conn, current_user_id: kim.id)
    }
  end

  defp member!(space, name) do
    user = ExternalUserFixtures.create_user!(%{name: name})

    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    {user, participant}
  end

  defp token(text), do: "@" <> "[" <> text <> "]"
  defp ours(name), do: token(name <> " (via Our Install)")

  defp ingest!(ctx, content) do
    payload = %{
      "space_id" => ctx.space.id,
      "message_id" => Platform.Types.UUIDv7.generate(),
      "author" => %{"id" => "remote-author-1", "name" => "Pat"},
      "content" => content,
      "sent_at" => DateTime.to_iso8601(DateTime.utc_now())
    }

    now = System.system_time(:millisecond)
    {raw, headers} = envelope(ctx.remote, "message.replicate", payload, ts: now)
    {:ok, verified} = Envelope.verify(raw, headers, now)
    {:ok, :message_ingested, %{"message_id" => id}} = Inbound.handle(verified)
    :ok = GenServer.call(AttentionRouter, :__drain__)
    Repo.get!(Message, id)
  end

  defp rename!(participant, name),
    do: participant |> Ecto.Changeset.change(display_name: name) |> Repo.update!()

  defp open(ctx) do
    {:ok, view, _html} = live(ctx.conn, "/chat/#{ctx.space.slug}")
    view
  end

  defp texts(html, selector) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.replace(~r/\s+/, " ") |> String.trim()))
  end

  defp row(view, message), do: view |> element("[data-message-id='#{message.id}']") |> render()

  # Every inbox row, also one that opening the chat has marked as read.
  defp ever_told(user) do
    Repo.all(from(i in Platform.Inbox.Item, where: i.user_id == ^user.id, select: i.id))
  end

  defp inbox(user), do: Platform.Inbox.list_unread_for_user(user.id)

  test "the chat highlights who was notified, by the name they have now", ctx do
    message = ingest!(ctx, "hi #{ours("Kim Lee")} and #{ours("Zoe")} and #{token("Sam")} @sam")
    assert message.metadata["peer_mentions"] == [ctx.kim_p.id]

    html = ctx |> open() |> row(message)
    assert texts(html, @highlight) == ["@Kim Lee"]

    assert texts(html, ".chat-markdown") == [
             "hi @Kim Lee and @Zoe (via Our Install) and @Sam @sam"
           ]

    rename!(ctx.kim_p, "Kim Moss")
    html = ctx |> open() |> row(message)
    assert texts(html, @highlight) == ["@Kim Moss"]
    refute html =~ "Kim Lee"

    # The stored text stays as it was: escaped.
    stored = Repo.get!(Message, message.id).content
    assert stored == message.content
    assert stored =~ "＠[Kim Lee (via Our Install)]"
    refute stored =~ "@["
  end

  test "two people who swapped names each keep their own mention", ctx do
    {_lee, lee_p} = member!(ctx.space, "Lee")
    message = ingest!(ctx, "#{ours("Lee")} then #{ours("Kim Lee")}")
    rename!(ctx.kim_p, "Lee")
    rename!(lee_p, "Kim Lee")

    assert ctx |> open() |> row(message) |> texts(@highlight) == ["@Kim Lee", "@Lee"]
  end

  test "a message from before the names were stored goes by the present name", ctx do
    message = ingest!(ctx, "hi #{ours("Kim Lee")}")

    message
    |> Ecto.Changeset.change(metadata: Map.delete(message.metadata, "peer_mention_names"))
    |> Repo.update!()

    assert ctx |> open() |> row(message) |> texts(@highlight) == ["@Kim Lee"]
  end

  test "a name is shown letter by letter, whatever it holds", ctx do
    message = ingest!(ctx, "**hi #{ours("Kim Lee")}** `#{ours("Kim Lee")}`")
    rename!(ctx.kim_p, @hostile)

    html = ctx |> open() |> row(message)
    [first, second] = texts(html, @highlight)
    assert first == "@" <> @hostile
    assert second == "@" <> @hostile

    doc = LazyHTML.from_fragment(html)
    body = LazyHTML.query(doc, ".chat-markdown")
    assert body |> LazyHTML.query("img, a, em, [onerror]") |> Enum.count() == 0
  end

  test "a token that notified nobody keeps its text and brings no markup in", ctx do
    name = ~s(_x_ <img src=x onerror="a"> **y**)
    html = ctx |> open() |> row(ingest!(ctx, "hi #{ours(name)} ok"))

    assert texts(html, @highlight) == []
    assert texts(html, ".chat-markdown") == ["hi @#{name} (via Our Install) ok"]
  end

  test "a reply in a thread shows them the same way", ctx do
    {:ok, root} =
      Chat.post_message(%{
        space_id: ctx.space.id,
        participant_id: ctx.kim_p.id,
        content_type: "text",
        content: "root"
      })

    {:ok, thread} = Chat.create_thread_for_message(ctx.space.id, root.id)
    reply = ingest!(ctx, "re #{ours("Kim Lee")} #{ours("Zoe")}")
    reply = reply |> Ecto.Changeset.change(thread_id: thread.id) |> Repo.update!()

    view = open(ctx)
    render_click(view, "toggle_inline_thread", %{"message-id" => root.id})
    html = render(view)

    assert html =~ reply.id
    assert texts(html, ".msg-text span.font-medium") == ["@Kim Lee"]
    assert "re @Kim Lee @Zoe (via Our Install)" in texts(html, ".msg-text")
  end

  test "plain text places name them without brackets", ctx do
    message = ingest!(ctx, "hi #{ours("Kim Lee")} and #{ours("Zoe")}")
    text = "hi @Kim Lee and @Zoe (via Our Install)"

    # the inbox row, written when the message came
    assert [%{kind: "chat_mention", body: ^text}] = inbox(ctx.kim)

    rename!(ctx.kim_p, "Kim Moss")
    text = "hi @Kim Moss and @Zoe (via Our Install)"

    assert Chat.human_content(message) == text
    assert Notification.body_text(Chat.human_content(message)) == text
    assert %{content: ^text} = Chat.last_message_excerpts([ctx.space.id])[ctx.space.id]
    assert message |> RenderHelpers.search_headline() |> Phoenix.HTML.safe_to_string() == text

    {:ok, _pin} =
      Chat.pin_message({:user, ctx.kim.id}, %{
        space_id: ctx.space.id,
        message_id: message.id,
        pinned_by: ctx.kim_p.id
      })

    assert [%{content: ^text}] = Chat.list_pins_with_messages(ctx.space.id)
  end

  test "asking for somebody's attention on it shows the text, not the wrapper", ctx do
    message = ingest!(ctx, "hi #{ours("Kim Lee")} and #{ours("Zoe")}")
    view = open(ctx)
    render_click(view, "open_message_attention", %{"message-id" => message.id})
    html = render(view)

    assert html =~ "hi @Kim Lee and @Zoe (via Our Install)"
    refute html =~ "SECURITY NOTICE"
  end

  test "a malformed participant id is skipped", ctx do
    metadata = %{"source" => "federation_inbound", "peer_mentions" => ["nope", ctx.kim_p.id, nil]}
    assert MentionNames.names([metadata, nil]) == %{ctx.kim_p.id => "Kim Lee"}
  end

  test "showing and copying a mention notifies nobody", ctx do
    message = ingest!(ctx, "hi #{ours("Kim Lee")}")
    assert [row] = inbox(ctx.kim)
    assert ever_told(ctx.kim) == [row.id]

    html = ctx |> open() |> row(message)
    render_click(open(ctx), "open_message_actions", %{"id" => message.id})
    assert ever_told(ctx.kim) == [row.id]

    [copy] =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("[data-role=message-pill-copy]")
      |> LazyHTML.attribute("data-clipboard-text")

    assert copy == "hi ＠Kim Lee"

    {_sam, sam_p} = member!(ctx.space, "Sam")

    {:ok, _pasted} =
      Chat.post_message(%{
        space_id: ctx.space.id,
        participant_id: sam_p.id,
        content_type: "text",
        content: copy
      })

    :ok = GenServer.call(AttentionRouter, :__drain__)
    assert ever_told(ctx.kim) == [row.id]
  end

  test "metadata of a message that did not come from a peer names nobody", ctx do
    metadata = %{
      "peer_mentions" => [ctx.kim_p.id],
      "peer_mention_names" => %{"kim lee" => ctx.kim_p.id}
    }

    {:ok, message} =
      Chat.post_message(%{
        space_id: ctx.space.id,
        participant_id: ctx.kim_p.id,
        content_type: "text",
        content: "x",
        metadata: metadata
      })

    refute Map.has_key?(message.metadata, "peer_mentions")
    refute Map.has_key?(message.metadata, "peer_mention_names")
    assert MentionNames.names([metadata]) == %{}
    assert Repo.get!(Participant, ctx.kim_p.id).display_name == "Kim Lee"
  end

  test "the sender's own message shows whom it names on the other install", ctx do
    {:ok, message} =
      Chat.post_message(%{
        space_id: ctx.space.id,
        participant_id: ctx.kim_p.id,
        content_type: "text",
        content: "hi " <> token("Pat (via Remote)")
      })

    assert ctx |> open() |> row(message) |> texts(@highlight) == ["@Pat (via Remote)"]

    text = "hi @Pat (via Remote)"
    assert Notification.body_text(message.content) == text
    assert %{content: ^text} = Chat.last_message_excerpts([ctx.space.id])[ctx.space.id]
    assert QuotedMessage.preview(Chat.human_content(message)) == text

    found = Map.put(message, :search_headline, "hi " <> token("<mark>Pat</mark> (via Remote)"))

    assert found |> RenderHelpers.search_headline() |> Phoenix.HTML.safe_to_string() ==
             "hi @<mark>Pat</mark> (via Remote)"
  end
end
