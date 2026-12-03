defmodule Platform.Chat.ModerationPushTest do
  @moduledoc """
  Task 01a1934d stage 3: a blocked person's messages never notify the
  blocker. No push from `Platform.Chat.AttentionRouter`'s fan-out (so the iOS
  Notification Service extension never sees one), and no `chat_mention`
  Inbox row. Each case has its unblocked control, which DOES notify, so a
  quiet result means the block and not a rig that sends nothing.

  The push is observed through the router's `:notifications_module` seam, as
  in `attention_router_voice_listening_push_test.exs`.
  """
  use Platform.DataCase, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{ActiveAgentStore, AttentionRouter, Message, Moderation, Participant}
  alias Platform.Inbox.Item
  alias Platform.Repo

  defmodule PushRecorder do
    def fan_out_to_user(user_id, payload, _opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:push, user_id, payload})
      :ok
    end

    def fan_out_to_humans(ids, payload, opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:push_humans, ids, payload, opts})
      :ok
    end
  end

  setup do
    router = Process.whereis(AttentionRouter) || start_supervised!({AttentionRouter, []})
    Sandbox.allow(Repo, self(), router)
    store = Process.whereis(ActiveAgentStore) || start_supervised!({ActiveAgentStore, []})
    Sandbox.allow(Repo, self(), store)

    previous = Application.get_env(:platform, :notifications_module)
    Application.put_env(:platform, :notifications_module, PushRecorder)
    :persistent_term.put({PushRecorder, :owner}, self())

    on_exit(fn ->
      if previous,
        do: Application.put_env(:platform, :notifications_module, previous),
        else: Application.delete_env(:platform, :notifications_module)

      :persistent_term.erase({PushRecorder, :owner})
    end)

    :ok
  end

  defp user!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "mod-push-#{label}-#{n}",
        email: "mod-push-#{label}-#{n}@example.com",
        name: "#{String.capitalize(label)}#{n}"
      })

    user
  end

  defp participant!(space_id, type, id) do
    Repo.get_by!(Participant, space_id: space_id, participant_type: type, participant_id: id)
  end

  defp dm_post!(from, to, content) do
    {:ok, dm} = Chat.find_or_create_dm(from.id, "user", to.id)
    author = participant!(dm.id, "user", from.id)

    %Message{}
    |> Message.changeset(%{
      space_id: dm.id,
      participant_id: author.id,
      content_type: "text",
      content: content
    })
    |> Repo.insert!()
  end

  defp route!(message) do
    {:ok, decisions} = AttentionRouter.route(message)
    :ok = GenServer.call(AttentionRouter, :__drain__)
    decisions
  end

  describe "a DM push" do
    test "control: a DM from someone not blocked is pushed to the recipient" do
      a = user!("alice")
      b = user!("bob")

      route!(dm_post!(b, a, "hello"))

      a_id = a.id
      assert_received {:push, ^a_id, %{kind: "chat_message"}}
    end

    test "a DM from a blocked person is not pushed to the blocker" do
      a = user!("alice")
      b = user!("bob")
      {:ok, _} = Moderation.block(a.id, b.id)

      route!(dm_post!(b, a, "hello"))

      a_id = a.id
      refute_received {:push, ^a_id, _}
    end

    test "the blocked person still gets the blocker's DMs pushed (a block is one-way)" do
      a = user!("alice")
      b = user!("bob")
      {:ok, _} = Moderation.block(a.id, b.id)

      route!(dm_post!(a, b, "hello"))

      b_id = b.id
      assert_received {:push, ^b_id, %{kind: "chat_message"}}
    end

    test "a muted agent's DM is not pushed to the person who muted it" do
      a = user!("alice")
      n = System.unique_integer([:positive])
      agent = Repo.insert!(%Agent{slug: "mod-push-#{n}", name: "Helper #{n}", status: "active"})
      {:ok, dm} = Chat.find_or_create_dm(a.id, "agent", agent.id)
      agent_p = participant!(dm.id, "agent", agent.id)

      post = fn ->
        %Message{}
        |> Message.changeset(%{
          space_id: dm.id,
          participant_id: agent_p.id,
          content_type: "text",
          content: "build is green"
        })
        |> Repo.insert!()
      end

      a_id = a.id
      route!(post.())
      assert_received {:push, ^a_id, _}

      {:ok, _} = Moderation.mute_agent(a.id, agent.id)
      route!(post.())
      refute_received {:push, ^a_id, _}
    end
  end

  describe "a mention Inbox row" do
    defp mention_rows(user_id, message_id) do
      Repo.all(
        from(i in Item,
          where: i.user_id == ^user_id and i.kind == "chat_mention" and i.source_id == ^message_id
        )
      )
    end

    defp channel_with(a, b) do
      n = System.unique_integer([:positive])

      {:ok, space} =
        Chat.create_space(%{name: "Mod #{n}", slug: "mod-push-#{n}", kind: "channel"})

      for u <- [a, b] do
        {:ok, _} =
          Chat.add_participant(space.id, %{
            participant_type: "user",
            participant_id: u.id,
            display_name: u.name,
            joined_at: DateTime.utc_now()
          })
      end

      {space, participant!(space.id, "user", b.id)}
    end

    defp mention!(space, author, name) do
      {:ok, msg} =
        Chat.post_message(%{
          space_id: space.id,
          participant_id: author.id,
          content_type: "text",
          content: "@[#{name}] look at this"
        })

      msg
    end

    test "control: a mention from someone not blocked writes the row" do
      a = user!("alice")
      b = user!("bob")
      {space, pb} = channel_with(a, b)

      msg = mention!(space, pb, a.name)
      assert [_row] = mention_rows(a.id, msg.id)
    end

    test "a mention from a blocked person writes no row for the blocker" do
      a = user!("alice")
      b = user!("bob")
      {space, pb} = channel_with(a, b)
      {:ok, _} = Moderation.block(a.id, b.id)

      msg = mention!(space, pb, a.name)
      assert mention_rows(a.id, msg.id) == []
    end
  end
end
