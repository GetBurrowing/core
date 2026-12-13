defmodule Platform.Chat.PeopleVisibleTest do
  @moduledoc """
  `Platform.Chat.PeopleVisible` (task 01a246e2 stage 2): the one rule for
  which conversations a person's surfaces show, and the people surfaces that
  read it, each measured with a background space in its worst case: the
  person IS a participant, holds unread messages there and is @mentioned by
  the agent, so the rule is the only thing hiding it.

  Every surface test carries a POSITIVE CONTROL: the same person, agent and
  message in an ordinary conversation, which DOES appear. A quiet result is
  then the rule, not a rig that shows nothing.

  NAMED MUTATION M2 (single rule): add `"background"` to
  `PeopleVisible.kinds/0`. Every "surface" test in this file and in
  `test/platform_web/live/chat_live_background_test.exs` must go red; one
  that stays green names a surface not routed through the rule.

  `async: false`: the push recorder is set through application env.
  """
  use Platform.DataCase, async: false

  # Plain built-in agents are listed only with model credentials present
  # (task 01a23353).
  @moduletag :tmp_dir

  setup %{tmp_dir: tmp_dir} do
    Platform.AgentCapabilityFixtures.put_credentials!(tmp_dir, :present)
  end

  import Ecto.Query, only: [from: 2]

  alias Ecto.Adapters.SQL.Sandbox
  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.{ActiveAgentStore, AttentionRouter, Message, PeopleVisible, Space}
  alias Platform.CodeModeFixtures
  alias Platform.Inbox.Item
  alias Platform.Mobile.{AppEntities, AppPeople, WidgetFeed}
  alias Platform.Plugins.Spaces
  alias Platform.Repo
  alias PlatformWeb.ChatLive.ReadScope
  alias PlatformWeb.CommandPalette.Sources

  @word "zebrafinch"

  defmodule PushRecorder do
    @moduledoc false
    def fan_out_to_user(user_id, payload, _opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:push, user_id, payload})
      :ok
    end

    def fan_out_to_humans(ids, payload, opts \\ []) do
      send(:persistent_term.get({__MODULE__, :owner}), {:push_humans, ids, payload, opts})
      :ok
    end
  end

  # ── Fixture: one person, one agent, a background space and a control ──

  defp person! do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "people-visible-#{n}@example.com",
      name: "Reader #{n}",
      oidc_sub: "oidc-people-visible-#{n}"
    })
  end

  defp seat_person!(space, user) do
    {:ok, p} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp seat_agent!(space, agent) do
    {:ok, p} = Chat.add_agent_participant(space.id, agent.id)
    p
  end

  # The agent posts an @mention of the person carrying `@word`.
  defp agent_post!(space, agent_seat, user) do
    {:ok, msg} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: agent_seat.id,
        content_type: "text",
        content: "@[#{user.name}] the summary is ready #{@word}"
      })

    msg
  end

  # The worst case: the person sits in the background space with unread
  # messages and an @mention from the agent. The control is a group with the
  # same three things in it.
  defp world! do
    user = person!()
    agent = CodeModeFixtures.insert_agent!()

    {:ok, bg} =
      Spaces.get_or_create("summaries", "doc-#{System.unique_integer([:positive])}",
        name: "Summaries doc"
      )

    {:ok, control} = Chat.create_space(%{kind: "group", name: "Control group"})

    msgs =
      for space <- [bg, control] do
        seat_person!(space, user)
        seat = seat_agent!(space, agent)
        agent_post!(space, seat, user)
      end

    %{user: user, agent: agent, bg: bg, control: control, msgs: msgs}
  end

  defp ids(list), do: Enum.map(list, & &1.id)

  # ── The rule itself ─────────────────────────────────────────────────

  describe "the rule" do
    test "kinds/0 is the chat allow-list and background is in no list" do
      assert PeopleVisible.kinds() == ~w(channel dm group)
      refute "background" in PeopleVisible.reachable_kinds()
      assert Chat.chat_surface_kinds() == PeopleVisible.kinds()
    end

    test "visible?/2: chat kinds pass, background and a surface marker do not" do
      assert PeopleVisible.visible?(%Space{kind: "dm", metadata: %{}})
      refute PeopleVisible.visible?(%Space{kind: "background", metadata: %{}})
      refute PeopleVisible.visible?(%Space{kind: "dm", metadata: %{"surface" => "goals"}})

      assert PeopleVisible.visible?(%Space{kind: "dm", metadata: %{"surface" => "goals"}},
               marker: false
             )

      refute PeopleVisible.visible?(%Space{kind: "execution", metadata: %{}})

      assert PeopleVisible.visible?(%Space{kind: "execution"},
               kinds: PeopleVisible.reachable_kinds()
             )
    end

    test "a caller cannot widen the rule to a hidden kind" do
      refute PeopleVisible.visible?(%Space{kind: "background"}, kinds: ["background"])
    end

    test "rail_visible?/1 delegates to the rule" do
      refute Chat.rail_visible?(%Space{kind: "background", metadata: %{}})
      assert Chat.rail_visible?(%Space{kind: "group", metadata: %{}})
    end
  end

  # ── Surfaces ────────────────────────────────────────────────────────

  describe "surface 1: chat sidebar channels (list_spaces/count_spaces default)" do
    test "a background space is not listed or counted" do
      %{bg: bg, control: control} = world!()

      listed = ids(Chat.list_spaces())
      refute bg.id in listed
      assert control.id in listed

      refute bg.id in ids(Chat.list_spaces(include_execution: true))
      assert Chat.count_spaces(kind: "background") == 0
      assert Chat.count_spaces(kind: "group") >= 1
    end
  end

  describe "surface 2: chat sidebar Direct (ReadScope.conversations)" do
    test "a background space is not a conversation" do
      %{user: user, bg: bg, control: control} = world!()
      convos = ids(ReadScope.conversations(user.id, nil))
      refute bg.id in convos
      assert control.id in convos
    end
  end

  describe "surface 3: rail unread badge and Mark all read" do
    test "the badge does not count it and Mark all read does not move its cursor" do
      %{user: user, bg: bg, control: control} = world!()

      assert Chat.total_unread_for_viewer(user) == 1
      assert {:ok, 1} = Chat.mark_all_chat_spaces_read(user)

      read_cursor = fn space ->
        Repo.one(
          from(p in Chat.Participant,
            where:
              p.space_id == ^space.id and p.participant_type == "user" and
                p.participant_id == ^user.id,
            select: p.last_read_message_id
          )
        )
      end

      assert read_cursor.(bg) == nil
      refute read_cursor.(control) == nil
    end
  end

  describe "surface 4: per-row unread pills (unread_counts_for_user)" do
    test "no unread count for the background space" do
      %{user: user, bg: bg, control: control} = world!()
      counts = Chat.unread_counts_for_user(user.id)
      refute Map.has_key?(counts, bg.id)
      assert Map.get(counts, control.id) == 1
    end
  end

  describe "surface 5: shell subscribe set (participant_spaces_query)" do
    test "the background space is not in the member or presence set" do
      %{user: user, bg: bg, control: control} = world!()

      members = Chat.list_member_space_ids(user.id)
      refute bg.id in members
      assert control.id in members

      presence = Chat.list_viewer_presence_space_ids(user)
      refute bg.id in presence
    end
  end

  describe "surface 6: chat search" do
    test "message and canvas search never receive the background space id" do
      %{user: user, bg: bg, control: control} = world!()

      # The Chat list searches the reader's own list; the canvas explorer and
      # picker search `list_user_conversations/2`.
      conversation_ids = ids(Chat.list_user_conversations(user.id))
      refute bg.id in conversation_ids
      assert control.id in conversation_ids

      hits = Chat.search_messages_in_spaces(conversation_ids, @word)
      assert Enum.map(hits, & &1.space_id) == [control.id]
    end
  end

  describe "surface 7: command palette" do
    test "no jump target for the background space" do
      %{user: user, bg: bg, control: control} = world!()
      user = Repo.get!(User, user.id)

      items =
        Sources.load(%{access_scope: Platform.Access.Scope.for_user(user), user_id: user.id})

      item_ids = Enum.map(items, & &1.id)
      refute "direct:#{bg.id}" in item_ids
      assert "direct:#{control.id}" in item_ids
      refute Enum.any?(items, &String.contains?(&1.path, bg.id))
    end
  end

  describe "surface 8: mobile Recent widget" do
    test "the background space is not a recent conversation" do
      %{user: user, bg: bg, control: control} = world!()
      rows = WidgetFeed.for_user(user).recent.rows
      refute bg.id in Enum.map(rows, & &1.space_id)
      assert control.id in Enum.map(rows, & &1.space_id)
    end
  end

  describe "surface 9: app API agents and people" do
    test "the background space contributes no agent and no recent collaborator" do
      user = person!()
      bg_agent = CodeModeFixtures.insert_agent!()
      control_agent = CodeModeFixtures.insert_agent!()
      {:ok, bg} = Spaces.get_or_create("summaries", "doc-#{System.unique_integer([:positive])}")
      {:ok, control} = Chat.create_space(%{kind: "group", name: "Control group"})

      for {space, agent} <- [{bg, bg_agent}, {control, control_agent}] do
        person_seat = seat_person!(space, user)
        seat = seat_agent!(space, agent)
        agent_post!(space, seat, user)

        # Recent collaborators count spaces the person posted in.
        {:ok, _} =
          Chat.post_message(%{
            space_id: space.id,
            participant_id: person_seat.id,
            content_type: "text",
            content: "thanks"
          })
      end

      agents = Enum.map(AppEntities.list_agents(user), & &1.id)
      refute bg_agent.id in agents
      assert control_agent.id in agents

      people = Enum.map(AppPeople.list_people(user), & &1.id)
      refute bg_agent.id in people
      assert control_agent.id in people
    end
  end

  describe "surface 10: notifications" do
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

    test "a mention in a background space makes no inbox row and no push" do
      %{user: user, bg: bg, control: control, msgs: [bg_msg, control_msg]} = world!()

      sources =
        Repo.all(
          from(i in Item,
            where: i.user_id == ^user.id and i.kind == "chat_mention",
            select: i.source_id
          )
        )

      refute bg_msg.id in sources
      assert control_msg.id in sources

      # Route both again synchronously, so every push either message can
      # cause has reached the recorder before the mailbox is read.
      for msg <- [bg_msg, control_msg], do: {:ok, _} = AttentionRouter.route(msg)
      :ok = GenServer.call(AttentionRouter, :__drain__)

      pushed = pushed_space_ids(user.id)
      refute bg.id in pushed
      assert control.id in pushed
    end
  end

  defp pushed_space_ids(user_id) do
    receive do
      {:push, ^user_id, payload} -> [payload.space_id | pushed_space_ids(user_id)]
    after
      0 -> []
    end
  end

  describe "surface 11: org memory search for a person" do
    test "a person's search carries no message hit at all, background or not" do
      %{} = world!()

      {:ok, result} =
        Platform.Org.Wiki.Search.search(@word, agent: nil, source: "message")

      assert result.results == []
    end
  end

  describe "surface 12: briefings and digests (digest_eligible_messages_query)" do
    test "background messages are not digest-eligible, even when asked for by kind" do
      %{bg: bg} = world!()

      {:ok, channel} =
        Chat.create_space(%{
          kind: "channel",
          name: "Digest control",
          slug: "digest-control-#{System.unique_integer([:positive])}"
        })

      agent = CodeModeFixtures.insert_agent!()
      seat = seat_agent!(channel, agent)

      {:ok, _} =
        Chat.post_message(%{
          space_id: channel.id,
          participant_id: seat.id,
          content_type: "text",
          content: "channel note #{@word}"
        })

      eligible = fn opts ->
        Chat.digest_eligible_messages_query(opts)
        |> Ecto.Query.select([m], m.space_id)
        |> Repo.all()
      end

      default = eligible.([])
      refute bg.id in default
      assert channel.id in default

      refute bg.id in eligible.(include_kinds: ["background", "channel"])
    end
  end

  describe "extra surfaces found by the grep" do
    test "space_accessible?/1 (the canvas org-reader grant) refuses a background space" do
      %{bg: bg, control: control} = world!()
      refute Chat.space_accessible?(bg.id)
      assert Chat.space_accessible?(control.id)
    end

    test "agents keep seeing their background space (no new agent filter)" do
      %{bg: bg, agent: agent} = world!()
      assert bg.id in ids(Chat.list_spaces_for_agent(agent.id))
      assert [%Message{}] = Spaces.messages(bg)
    end
  end
end
