defmodule Platform.Chat.NotificationModeTest do
  @moduledoc """
  The per-space notification setting writer and read (task 01a14a91
  stage 2): `Platform.Chat.set_notification_mode/3` writes only the caller's
  own user row, and `Platform.Chat.muted_space_ids_for_user/1` reads the
  spaces a person set to "off". Unread counts never depend on the setting.
  """
  use Platform.DataCase, async: false

  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.{Message, Participant, Space}
  alias Platform.Chat.PubSub, as: ChatPubSub
  alias Platform.Repo

  defp user!(name) do
    n = System.unique_integer([:positive])

    Repo.insert!(%Platform.Accounts.User{
      name: "#{name} #{n}",
      email: "notif-#{n}@example.com",
      oidc_sub: "notif-sub-#{n}"
    })
  end

  defp channel! do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Notif #{n}", slug: "notif-#{n}", kind: "channel"})
    space
  end

  defp join!(space, user, name) do
    {:ok, row} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    row
  end

  defp post!(space, row, content) do
    {:ok, message} =
      %Message{}
      |> Message.changeset(%{
        space_id: space.id,
        participant_id: row.id,
        content_type: "text",
        content: content
      })
      |> Repo.insert()

    message
  end

  defp mode(row), do: Repo.get!(Participant, row.id).attention_mode

  test "each of all, mention and off round-trips on the caller's own row" do
    space = channel!()
    a = user!("Avery")
    a_row = join!(space, a, "Avery")

    for m <- ~w(all mention off) do
      assert {:ok, %Participant{id: id, attention_mode: ^m}} =
               Chat.set_notification_mode(a.id, space.id, m)

      assert id == a_row.id
      assert mode(a_row) == m
    end
  end

  test "a space where only another user is a participant is :not_found and their row is unchanged" do
    space = channel!()
    a = user!("Avery")
    b = user!("Blake")
    b_row = join!(space, b, "Blake")

    assert {:error, :not_found} = Chat.set_notification_mode(a.id, space.id, "off")
    assert mode(b_row) == "mention"
  end

  test "setting off in a shared space leaves the other member's row on mention" do
    space = channel!()
    a = user!("Avery")
    b = user!("Blake")
    a_row = join!(space, a, "Avery")
    b_row = join!(space, b, "Blake")

    assert {:ok, _} = Chat.set_notification_mode(a.id, space.id, "off")

    assert mode(a_row) == "off"
    assert mode(b_row) == "mention"
  end

  test "heartbeat, active, empty and OFF are :invalid_mode and the row is unchanged" do
    space = channel!()
    a = user!("Avery")
    a_row = join!(space, a, "Avery")

    for m <- ["heartbeat", "active", "", "OFF"] do
      assert {:error, :invalid_mode} = Chat.set_notification_mode(a.id, space.id, m)
      assert mode(a_row) == "mention"
    end
  end

  test "an agent participant's agent id as user_id is :not_found and the agent row is unchanged" do
    space = channel!()
    n = System.unique_integer([:positive])
    agent = Repo.insert!(%Agent{slug: "notif-agent-#{n}", name: "Helper #{n}", status: "active"})
    {:ok, agent_row} = Chat.add_agent_participant(space.id, agent, display_name: "Helper")
    before = mode(agent_row)

    assert {:error, :not_found} = Chat.set_notification_mode(agent.id, space.id, "off")
    assert mode(agent_row) == before
  end

  test "a successful set broadcasts :sidebar_changed to the user; a refused set sends nothing" do
    space = channel!()
    a = user!("Avery")
    join!(space, a, "Avery")
    other_space = channel!()
    :ok = ChatPubSub.subscribe_sidebar(a.id)

    assert {:error, :invalid_mode} = Chat.set_notification_mode(a.id, space.id, "heartbeat")
    assert {:error, :not_found} = Chat.set_notification_mode(a.id, other_space.id, "off")
    refute_receive :sidebar_changed, 100

    assert {:ok, _} = Chat.set_notification_mode(a.id, space.id, "off")
    assert_receive :sidebar_changed
  end

  test "muted_space_ids_for_user/1 returns exactly the caller's off spaces" do
    a = user!("Avery")
    b = user!("Blake")

    a_off_1 = channel!()
    a_off_2 = channel!()
    a_all = channel!()
    a_mention = channel!()
    b_off = channel!()

    for s <- [a_off_1, a_off_2, a_all, a_mention], do: join!(s, a, "Avery")
    join!(b_off, b, "Blake")
    # B is also a member of one of A's off spaces, on mention.
    join!(a_off_1, b, "Blake")

    {:ok, _} = Chat.set_notification_mode(a.id, a_off_1.id, "off")
    {:ok, _} = Chat.set_notification_mode(a.id, a_off_2.id, "off")
    {:ok, _} = Chat.set_notification_mode(a.id, a_all.id, "all")
    {:ok, _} = Chat.set_notification_mode(b.id, b_off.id, "off")

    assert Chat.muted_space_ids_for_user(a.id) == MapSet.new([a_off_1.id, a_off_2.id])
    assert Chat.muted_space_ids_for_user(b.id) == MapSet.new([b_off.id])
  end

  test "unread counts are the same before and after switching modes" do
    space = channel!()
    a = user!("Avery")
    b = user!("Blake")
    join!(space, a, "Avery")
    b_row = join!(space, b, "Blake")
    post!(space, b_row, "one")
    post!(space, b_row, "two")

    before = Chat.unread_counts_for_user(a.id)
    assert before[space.id] == 2

    for m <- ~w(off all mention) do
      {:ok, _} = Chat.set_notification_mode(a.id, space.id, m)
      assert Chat.unread_counts_for_user(a.id) == before
    end
  end

  # ── Explicit-choice marker and the people-only group default (task 01a2c911) ──

  defp config(row), do: Repo.get!(Participant, row.id).attention_config

  @marker "notification_mode_chosen"

  test "set_notification_mode writes the marker and keeps existing attention_config keys" do
    space = channel!()
    a = user!("Avery")
    a_row = join!(space, a, "Avery")

    a_row
    |> Participant.changeset(%{attention_config: %{"keywords" => ["deploy"]}})
    |> Repo.update!()

    assert {:ok, updated} = Chat.set_notification_mode(a.id, space.id, "mention")
    assert Participant.notification_mode_chosen?(updated)
    assert config(a_row) == %{"keywords" => ["deploy"], @marker => true}
    assert mode(a_row) == "mention"
  end

  test "reset_notification_mode clears the marker, keeps other keys, touches only own row" do
    space = channel!()
    a = user!("Avery")
    b = user!("Blake")
    a_row = join!(space, a, "Avery")
    b_row = join!(space, b, "Blake")

    a_row
    |> Participant.changeset(%{attention_config: %{"keywords" => ["deploy"]}})
    |> Repo.update!()

    {:ok, _} = Chat.set_notification_mode(a.id, space.id, "all")
    {:ok, _} = Chat.set_notification_mode(b.id, space.id, "off")
    :ok = ChatPubSub.subscribe_sidebar(a.id)

    assert {:ok, reset} = Chat.reset_notification_mode(a.id, space.id)
    refute Participant.notification_mode_chosen?(reset)
    assert_receive :sidebar_changed

    assert mode(a_row) == "mention"
    assert config(a_row) == %{"keywords" => ["deploy"]}
    assert mode(b_row) == "off"
    assert config(b_row) == %{@marker => true}
  end

  test "reset_notification_mode is :not_found without an own user row and sends nothing" do
    space = channel!()
    a = user!("Avery")
    b = user!("Blake")
    b_row = join!(space, b, "Blake")
    {:ok, _} = Chat.set_notification_mode(b.id, space.id, "all")
    :ok = ChatPubSub.subscribe_sidebar(a.id)

    assert {:error, :not_found} = Chat.reset_notification_mode(a.id, space.id)
    assert {:error, :not_found} = Chat.reset_notification_mode("not-a-uuid", space.id)
    refute_receive :sidebar_changed, 100
    assert mode(b_row) == "all"
    assert config(b_row) == %{@marker => true}
  end

  test "notification_mode_chosen?/1 is true only for the marker set to true" do
    marked = %Participant{attention_config: %{@marker => true}}
    marked_false = %Participant{attention_config: %{@marker => false}}

    assert Participant.notification_mode_chosen?(marked)
    refute Participant.notification_mode_chosen?(%Participant{attention_config: %{}})
    refute Participant.notification_mode_chosen?(%Participant{attention_config: nil})
    refute Participant.notification_mode_chosen?(marked_false)
    refute Participant.notification_mode_chosen?(nil)
  end

  defp row(type, mode \\ "mention", config \\ %{}),
    do: %Participant{participant_type: type, attention_mode: mode, attention_config: config}

  test "people_only_group?/2: a group with no agent row, whatever its other rows" do
    group = %Space{kind: "group"}
    silenced_agent = %{row("agent") | silenced: true}

    cases = [
      {group, [row("user"), row("user"), row("user")], true},
      {group, [row("user"), row("system")], true},
      {group, [], true},
      {group, [row("user"), row("agent")], false},
      {group, [row("user"), silenced_agent], false},
      {%Space{kind: "dm"}, [row("user"), row("user")], false},
      {%Space{kind: "channel"}, [row("user"), row("user")], false}
    ]

    for {space, participants, expected} <- cases do
      assert Chat.people_only_group?(space, participants) == expected,
             "kind #{space.kind}, #{inspect(Enum.map(participants, & &1.participant_type))}"
    end
  end

  test "effective_notification_mode/3 tells the default from an explicit choice" do
    people = %Space{kind: "group"}
    people_rows = [row("user"), row("user")]
    with_agent_rows = [row("user"), row("agent")]
    chosen = %{@marker => true}

    cases = [
      # People-only group: never chose -> every message, by default.
      {row("user"), people, people_rows, {"all", :default}},
      {row("user", "mention", chosen), people, people_rows, {"mention", :chosen}},
      {row("user", "all"), people, people_rows, {"all", :chosen}},
      {row("user", "all", chosen), people, people_rows, {"all", :chosen}},
      {row("user", "off", chosen), people, people_rows, {"off", :chosen}},
      # Group with an agent: the stored mode.
      {row("user"), people, with_agent_rows, {"mention", :default}},
      {row("user", "mention", chosen), people, with_agent_rows, {"mention", :chosen}},
      {row("user", "all"), people, with_agent_rows, {"all", :chosen}},
      # DM and channel: the stored mode.
      {row("user"), %Space{kind: "dm"}, people_rows, {"mention", :default}},
      {row("user"), %Space{kind: "channel"}, people_rows, {"mention", :default}},
      {row("user", "off"), %Space{kind: "channel"}, people_rows, {"off", :chosen}}
    ]

    for {participant, space, participants, expected} <- cases do
      assert Chat.effective_notification_mode(participant, space, participants) == expected,
             "#{space.kind} #{participant.attention_mode}"
    end
  end
end
