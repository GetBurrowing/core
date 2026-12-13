defmodule Platform.Chat.ModerationTest do
  @moduledoc """
  Report and block (task 01a1934d stage 3, App Store guideline 1.2):
  `Platform.Chat.Moderation` and the `:hide_blocked_for` read filter it puts
  into `Platform.Chat.messages_query/2`.
  """
  use Platform.DataCase, async: false

  alias Platform.Accounts
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Moderation
  alias Platform.Chat.Moderation.ContentReport
  alias Platform.Inbox.Item
  alias Platform.Repo
  alias Platform.Tenancy

  defp user!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "moderation-#{label}-#{n}",
        email: "moderation-#{label}-#{n}@example.com",
        name: "#{String.capitalize(label)} #{n}"
      })

    user
  end

  defp admin!(label) do
    user = user!(label)
    {:ok, _} = Tenancy.promote_to_admin(user)
    user
  end

  defp agent! do
    n = System.unique_integer([:positive])
    Repo.insert!(%Agent{slug: "moderation-agent-#{n}", name: "Helper #{n}", status: "active"})
  end

  defp channel! do
    n = System.unique_integer([:positive])
    {:ok, space} = Chat.create_space(%{name: "Mod #{n}", slug: "mod-#{n}", kind: "channel"})
    space
  end

  defp join!(space, type, id, name) do
    {:ok, participant} =
      Chat.add_participant(space.id, %{
        participant_type: type,
        participant_id: id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    participant
  end

  defp post!(space, participant, content) do
    {:ok, msg} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: content
      })

    msg
  end

  # A channel with two people (A reads, B writes) and an agent, each with a
  # message. C is an onlooker.
  defp room! do
    a = user!("alice")
    b = user!("bob")
    c = user!("carol")
    agent = agent!()
    space = channel!()

    pa = join!(space, "user", a.id, a.name)
    pb = join!(space, "user", b.id, b.name)
    pc = join!(space, "user", c.id, c.name)
    pagent = join!(space, "agent", agent.id, agent.name)

    %{
      a: a,
      b: b,
      c: c,
      agent: agent,
      space: space,
      pa: pa,
      pb: pb,
      pc: pc,
      pagent: pagent,
      a_msg: post!(space, pa, "from alice"),
      b_msg: post!(space, pb, "from bob"),
      agent_msg: post!(space, pagent, "from the agent")
    }
  end

  defp ids(space, user_id, opts \\ []) do
    space.id
    |> Chat.list_messages(Keyword.put(opts, :hide_blocked_for, user_id))
    |> Enum.map(& &1.id)
    |> MapSet.new()
  end

  describe "block/2" do
    test "is idempotent: a second block returns the same row" do
      a = user!("a")
      b = user!("b")

      assert {:ok, first} = Moderation.block(a.id, b.id)
      assert {:ok, second} = Moderation.block(a.id, b.id)
      assert first.id == second.id
      assert Moderation.blocked_user_ids(a.id) == [b.id]
    end

    test "refuses a self-block" do
      a = user!("a")
      assert {:error, :self} = Moderation.block(a.id, a.id)
      assert Moderation.blocked_user_ids(a.id) == []
    end

    test "an agent cannot be blocked, by id or by its message; it is muted instead" do
      %{a: a, agent: agent, agent_msg: agent_msg} = room!()

      assert {:error, :agent} = Moderation.block(a.id, agent.id)
      assert {:error, :agent} = Moderation.block_author(a.id, agent_msg)
      assert Moderation.blocked_user_ids(a.id) == []

      assert {:ok, _} = Moderation.mute_agent(a.id, agent.id)
      assert Moderation.muted_agent_ids(a.id) == [agent.id]
    end

    test "block_author blocks a person by their message's participant row" do
      %{a: a, b: b, b_msg: b_msg} = room!()
      assert {:ok, _} = Moderation.block_author(a.id, b_msg)
      assert Moderation.blocked_user_ids(a.id) == [b.id]
    end

    test "an unknown or malformed id is not found" do
      a = user!("a")
      assert {:error, :not_found} = Moderation.block(a.id, Ecto.UUID.generate())
      assert {:error, :not_found} = Moderation.block(a.id, "not-a-uuid")
    end
  end

  describe "the :hide_blocked_for read filter (Chat.list_messages/2, Chat.count_messages/2)" do
    test "a blocked author's messages leave the blocker's reads only" do
      %{a: a, b: b, c: c, space: space} = r = room!()
      all = MapSet.new([r.a_msg.id, r.b_msg.id, r.agent_msg.id])

      assert ids(space, a.id) == all
      assert Chat.count_messages(space.id, hide_blocked_for: a.id) == 3

      {:ok, _} = Moderation.block(a.id, b.id)

      # The blocker no longer sees B, in the list and in the count.
      assert ids(space, a.id) == MapSet.new([r.a_msg.id, r.agent_msg.id])
      assert Chat.count_messages(space.id, hide_blocked_for: a.id) == 2

      # B still sees their own messages, and C sees everything.
      assert ids(space, b.id) == all
      assert ids(space, c.id) == all
      assert Chat.count_messages(space.id, hide_blocked_for: c.id) == 3

      # No reader: unfiltered.
      assert space.id |> Chat.list_messages() |> length() == 3
    end

    test "unblock restores the messages" do
      %{a: a, b: b, space: space} = r = room!()
      {:ok, _} = Moderation.block(a.id, b.id)
      refute MapSet.member?(ids(space, a.id), r.b_msg.id)

      :ok = Moderation.unblock(a.id, b.id)

      assert MapSet.member?(ids(space, a.id), r.b_msg.id)
      assert Chat.count_messages(space.id, hide_blocked_for: a.id) == 3
    end

    test "a muted agent's messages leave the muter's reads only; unmute restores them" do
      %{a: a, c: c, agent: agent, space: space} = r = room!()
      {:ok, _} = Moderation.mute_agent(a.id, agent.id)

      refute MapSet.member?(ids(space, a.id), r.agent_msg.id)
      assert MapSet.member?(ids(space, c.id), r.agent_msg.id)

      :ok = Moderation.unmute_agent(a.id, agent.id)
      assert MapSet.member?(ids(space, a.id), r.agent_msg.id)
    end

    test "hidden?/2 is the same rule for a message in hand" do
      %{a: a, b: b} = r = room!()
      refute Moderation.hidden?(Moderation.hidden_for(a.id), r.b_msg)

      {:ok, _} = Moderation.block(a.id, b.id)
      hidden = Moderation.hidden_for(a.id)

      assert Moderation.hidden?(hidden, r.b_msg)
      refute Moderation.hidden?(hidden, r.a_msg)
      refute Moderation.hidden?(hidden, r.agent_msg)
      refute Moderation.hidden?(Moderation.hidden_for(r.c.id), r.b_msg)
    end
  end

  describe "unread counts (Chat.unread_counts_for_user/1, the badges)" do
    # Task 01a1934d stage 7: a blocked person's message raised the blocker's
    # unread badge for a row that never renders.
    test "a blocked author's messages are not unread for the blocker, with or without a read cursor" do
      %{a: a, b: b, c: c, space: space, pa: pa} = r = room!()

      # No read cursor yet: B's and the agent's messages.
      assert Chat.unread_counts_for_user(a.id)[space.id] == 2

      {:ok, _} = Moderation.block(a.id, b.id)
      assert Chat.unread_counts_for_user(a.id)[space.id] == 1

      # A read cursor at A's own message: B writes twice more.
      pa |> Ecto.Changeset.change(last_read_message_id: r.a_msg.id) |> Repo.update!()
      post!(space, r.pb, "more from bob")
      post!(space, r.pb, "and more")
      assert Chat.unread_counts_for_user(a.id)[space.id] == 1
      assert Chat.total_unread_for_viewer(a) == 1

      # Others still count B: C has B's three messages, A's and the agent's.
      assert Chat.unread_counts_for_user(c.id)[space.id] == 5

      # Unblock restores the count.
      :ok = Moderation.unblock(a.id, b.id)
      assert Chat.unread_counts_for_user(a.id)[space.id] == 4
    end

    test "a muted agent's and a reported message are not unread either" do
      %{a: a, b: b, agent: agent, space: space} = r = room!()
      {:ok, _} = Moderation.mute_agent(a.id, agent.id)
      assert Chat.unread_counts_for_user(a.id)[space.id] == 1

      {:ok, _} = Moderation.report_message(a, r.b_msg, %{reason: "spam"})
      assert Chat.unread_counts_for_user(a.id)[space.id] == nil
      assert Chat.unread_counts_for_user(b.id)[space.id] == 2
    end
  end

  describe "report_message/3" do
    test "fans out one content_report inbox item per install admin, and none to anyone else" do
      %{a: a, b: b, c: c, b_msg: b_msg} = room!()
      admin1 = admin!("admin1")
      admin2 = admin!("admin2")
      admin_ids = Enum.map(Accounts.install_admins(), & &1.id)
      assert admin1.id in admin_ids and admin2.id in admin_ids
      # Preconditions: the reported person and the onlooker are not admins.
      # (The reporter may be: an admin reporting never notifies themselves.)
      refute b.id in admin_ids
      refute c.id in admin_ids
      expected = admin_ids -- [a.id]

      assert {:ok, %{report: report, admins_notified: n}} =
               Moderation.report_message(a, b_msg, %{"reason" => "harassment", "note" => "rude"})

      assert n == length(expected)

      rows =
        Repo.all(
          from(i in Item, where: i.source_type == "content_report" and i.source_id == ^report.id)
        )

      assert Enum.sort(Enum.map(rows, & &1.user_id)) == Enum.sort(expected)
      assert Enum.all?(rows, &(&1.kind == "content_report" and &1.url == "/admin/reports"))
      assert Enum.all?(rows, &(&1.title =~ "Harassment"))

      # Not the reporter, not the reported person, not an onlooker.
      for non_admin <- [a, b, c] do
        refute non_admin.id in Enum.map(rows, & &1.user_id)
      end

      assert report.reporter_user_id == a.id
      assert report.reported_user_id == b.id
      assert report.reason == "harassment"
      assert report.note == "rude"
      assert report.message_excerpt == "from bob"
      assert report.status == "open"
    end

    test "hides the reported message for the reporter only" do
      %{a: a, c: c, space: space, b_msg: b_msg} = room!()
      _admin = admin!("admin")

      {:ok, _} = Moderation.report_message(a, b_msg, %{reason: "spam"})

      refute MapSet.member?(ids(space, a.id), b_msg.id)
      assert MapSet.member?(ids(space, c.id), b_msg.id)
    end

    test "an agent's message can be reported" do
      %{a: a, agent: agent, agent_msg: agent_msg} = room!()
      _admin = admin!("admin")

      assert {:ok, %{report: report}} =
               Moderation.report_message(a, agent_msg, %{reason: "objectionable"})

      assert report.reported_agent_id == agent.id
      assert is_nil(report.reported_user_id)
    end

    test "refuses the reporter's own message, a bad reason and a deleted message" do
      %{a: a, a_msg: a_msg, b_msg: b_msg} = room!()

      assert {:error, :own_message} = Moderation.report_message(a, a_msg, %{reason: "spam"})
      assert {:error, %Ecto.Changeset{}} = Moderation.report_message(a, b_msg, %{reason: "meh"})

      {:ok, _} = Chat.delete_message(b_msg)
      assert {:error, :not_found} = Moderation.report_message(a, b_msg.id, %{reason: "spam"})
      assert Repo.aggregate(ContentReport, :count) == 0
    end
  end

  describe "resolve_report/3" do
    setup do
      r = room!()
      admin = admin!("admin")
      {:ok, %{report: report}} = Moderation.report_message(r.a, r.b_msg, %{reason: "spam"})
      Map.merge(r, %{admin: admin, report: report})
    end

    test "a non-admin is refused and nothing changes", %{c: c, report: report, b_msg: b_msg} do
      assert {:error, :unauthorized} = Moderation.resolve_report(c, report.id, "delete_message")
      assert Repo.reload!(report).status == "open"
      assert is_nil(Repo.reload!(b_msg).deleted_at)
    end

    test "delete_message deletes the message and dismisses every admin's row",
         %{admin: admin, report: report, b_msg: b_msg} do
      assert {:ok, resolved} = Moderation.resolve_report(admin, report.id, "delete_message")
      assert resolved.status == "resolved"
      assert resolved.resolution == "message_deleted"
      assert resolved.resolved_by_user_id == admin.id
      refute is_nil(Repo.reload!(b_msg).deleted_at)

      assert Repo.all(
               from(i in Item,
                 where: i.source_id == ^report.id and is_nil(i.dismissed_at)
               )
             ) == []

      assert {:error, :already_resolved} =
               Moderation.resolve_report(admin, report.id, "dismiss")
    end

    test "remove_from_space removes the person from the message's space",
         %{admin: admin, report: report, pb: pb} do
      assert {:ok, %{resolution: "removed_from_space"}} =
               Moderation.resolve_report(admin, report.id, "remove_from_space")

      assert is_nil(Repo.get(Chat.Participant, pb.id))
    end

    test "remove_from_install archives the person", %{admin: admin, report: report, b: b} do
      assert {:ok, %{resolution: "removed_from_install"}} =
               Moderation.resolve_report(admin, report.id, "remove_from_install")

      refute is_nil(Repo.reload!(b).archived_at)
    end

    test "dismiss closes the report and touches nothing else",
         %{admin: admin, report: report, b_msg: b_msg, b: b} do
      assert {:ok, %{resolution: "dismissed"}} =
               Moderation.resolve_report(admin, report.id, "dismiss")

      assert is_nil(Repo.reload!(b_msg).deleted_at)
      assert is_nil(Repo.reload!(b).archived_at)
      assert Moderation.list_reports("open") == []
      assert [%{report: %{id: id}}] = Moderation.list_reports("resolved")
      assert id == report.id
    end

    test "list_reports names the people and links the message",
         %{report: report, a: a, b: b, space: space, b_msg: b_msg} do
      assert [row] = Moderation.list_reports()
      assert row.report.id == report.id
      assert row.reporter_name == a.name
      assert row.reported_name == b.name
      assert row.message_url == "/chat/#{Chat.space_path_segment(space)}?message=#{b_msg.id}"
    end
  end
end
