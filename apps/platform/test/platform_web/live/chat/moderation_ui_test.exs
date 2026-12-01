defmodule PlatformWeb.ChatLive.ModerationUITest do
  @moduledoc """
  Report and Block in chat (task 01a1934d stage 3, App Store guideline 1.2):
  the message actions' Report message / Block <name> / Mute <name> rows, the
  sheets `PlatformWeb.ChatLive.ModerationHooks` opens, and what the reader
  sees afterwards: a blocked person's messages leave the window and a new
  one never streams in, live, in a channel or a DM.
  """
  use PlatformWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts
  alias Platform.Agents.Agent
  alias Platform.Chat
  alias Platform.Chat.Moderation
  alias Platform.Inbox.Item
  alias Platform.Repo
  alias Platform.Tenancy

  defp user!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "mod-ui-#{label}-#{n}",
        email: "mod-ui-#{label}-#{n}@example.com",
        name: "#{String.capitalize(label)} #{n}"
      })

    user
  end

  defp join!(space, type, id, name) do
    {:ok, p} =
      Chat.add_participant(space.id, %{
        participant_type: type,
        participant_id: id,
        display_name: name,
        joined_at: DateTime.utc_now()
      })

    p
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

  setup %{conn: conn} do
    n = System.unique_integer([:positive])
    viewer = user!("viewer")
    other = user!("other")
    third = user!("third")
    admin = user!("admin")
    {:ok, _} = Tenancy.promote_to_admin(admin)

    {:ok, space} = Chat.create_space(%{name: "Mod UI #{n}", slug: "mod-ui-#{n}", kind: "channel"})

    agent_row =
      Repo.insert!(%Agent{slug: "mod-ui-agent-#{n}", name: "Helper #{n}", status: "active"})

    %{
      conn: init_test_session(conn, current_user_id: viewer.id),
      viewer: viewer,
      other: other,
      third: third,
      admin: admin,
      agent_row: agent_row,
      space: space,
      pv: join!(space, "user", viewer.id, viewer.name),
      po: join!(space, "user", other.id, other.name),
      pt: join!(space, "user", third.id, third.name),
      pa: join!(space, "agent", agent_row.id, agent_row.name)
    }
  end

  defp open_chat(conn, path) do
    {:ok, view, _html} = live(conn, path)
    view
  end

  defp labels(view) do
    view
    |> render()
    |> LazyHTML.from_document()
    |> LazyHTML.query(~s(#message-actions-sheet [data-role="message-actions-label"]))
    |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
  end

  describe "the message actions rows" do
    test "another person's message offers Report message and Block <name>",
         %{conn: conn, space: space, po: po, other: other} do
      msg = post!(space, po, "hi there")
      view = open_chat(conn, "/chat/#{space.slug}")
      render_click(view, "open_message_actions", %{"id" => msg.id})

      rows = labels(view)
      assert "Report message" in rows
      assert "Block #{other.name}" in rows
      refute Enum.any?(rows, &String.starts_with?(&1, "Mute"))
    end

    test "an agent's message offers Report message and Mute, never Block",
         %{conn: conn, space: space, pa: pa, agent_row: agent_row} do
      msg = post!(space, pa, "agent says")
      view = open_chat(conn, "/chat/#{space.slug}")
      render_click(view, "open_message_actions", %{"id" => msg.id})

      rows = labels(view)
      assert "Report message" in rows
      assert "Mute #{agent_row.name}" in rows
      refute Enum.any?(rows, &String.starts_with?(&1, "Block"))
    end

    test "the viewer's own message offers neither", %{conn: conn, space: space, pv: pv} do
      msg = post!(space, pv, "mine")
      view = open_chat(conn, "/chat/#{space.slug}")
      render_click(view, "open_message_actions", %{"id" => msg.id})

      rows = labels(view)
      refute "Report message" in rows

      refute Enum.any?(
               rows,
               &(String.starts_with?(&1, "Block") or String.starts_with?(&1, "Mute"))
             )
    end
  end

  describe "Report message" do
    test "the reason sheet sends the report, says the admins were told, and hides the message",
         %{conn: conn, space: space, po: po, admin: admin} do
      msg = post!(space, po, "reported line")
      view = open_chat(conn, "/chat/#{space.slug}")
      assert has_element?(view, "#messages-#{msg.id}")

      render_click(view, "open_message_actions", %{"id" => msg.id})

      view
      |> element(~s(#message-actions-sheet [data-role="message-actions-report"]))
      |> render_click()

      refute has_element?(view, "#message-actions-sheet")
      assert has_element?(view, ~s(#moderation-sheet[data-kind="report"]))
      assert has_element?(view, ~s([data-role="moderation-report-reason"][value="harassment"]))

      view
      |> form("#moderation-report-form", %{"reason" => "harassment", "note" => "not ok"})
      |> render_submit()

      assert has_element?(view, ~s(#moderation-sheet[data-kind="report_sent"]))

      assert has_element?(
               view,
               ~s([data-role="moderation-report-sent"]),
               "The admins of this install have been told."
             )

      refute has_element?(view, "#messages-#{msg.id}")

      assert [%Item{kind: "content_report"}] =
               Repo.all(from(i in Item, where: i.user_id == ^admin.id))
    end

    test "submitting with no reason is refused inline and files nothing",
         %{conn: conn, space: space, po: po} do
      msg = post!(space, po, "line")
      view = open_chat(conn, "/chat/#{space.slug}")
      render_click(view, "open_report_message", %{"message-id" => msg.id})
      render_click(view, "submit_report", %{"message-id" => msg.id})

      assert has_element?(view, ~s([data-role="moderation-sheet-error"]))
      assert Repo.aggregate(Platform.Chat.Moderation.ContentReport, :count) == 0
    end
  end

  describe "Block" do
    test "confirming hides the person's messages now and drops their new ones live",
         %{conn: conn, space: space, po: po, pt: pt, viewer: viewer, other: other} do
      old = post!(space, po, "before the block")
      view = open_chat(conn, "/chat/#{space.slug}")
      assert has_element?(view, "#messages-#{old.id}")

      render_click(view, "open_message_actions", %{"id" => old.id})

      view
      |> element(~s(#message-actions-sheet [data-role="message-actions-block"]))
      |> render_click()

      assert has_element?(view, ~s(#moderation-sheet[data-kind="block"]))
      view |> element(~s([data-role="moderation-block-confirm"])) |> render_click()

      assert Moderation.blocked_user_ids(viewer.id) == [other.id]
      refute has_element?(view, "#moderation-sheet")
      refute has_element?(view, "#messages-#{old.id}")

      # Live: the blocked person's new message never streams in; a third
      # person's does (the control that the live path is working at all).
      blocked_live = post!(space, po, "after the block")
      control_live = post!(space, pt, "from someone else")
      _ = render(view)

      refute has_element?(view, "#messages-#{blocked_live.id}")
      assert has_element?(view, "#messages-#{control_live.id}")
    end

    test "a blocked person's DM never streams into the open DM",
         %{conn: conn, viewer: viewer, other: other} do
      {:ok, dm} = Chat.find_or_create_dm(viewer.id, "user", other.id)

      other_p =
        Repo.get_by!(Chat.Participant,
          space_id: dm.id,
          participant_type: "user",
          participant_id: other.id
        )

      view = open_chat(conn, "/chat/#{Chat.space_path_segment(dm)}")

      before = post!(dm, other_p, "dm before")
      _ = render(view)
      assert has_element?(view, "#messages-#{before.id}")

      {:ok, _} = Moderation.block(viewer.id, other.id)
      # A fresh mount reads the block (as after a block from any surface).
      view = open_chat(conn, "/chat/#{Chat.space_path_segment(dm)}")
      refute has_element?(view, "#messages-#{before.id}")

      after_block = post!(dm, other_p, "dm after")
      _ = render(view)
      refute has_element?(view, "#messages-#{after_block.id}")
    end

    test "a forged confirm_block on an agent's message blocks nothing",
         %{conn: conn, space: space, pa: pa, viewer: viewer} do
      msg = post!(space, pa, "agent line")
      view = open_chat(conn, "/chat/#{space.slug}")
      render_click(view, "confirm_block", %{"message-id" => msg.id})

      assert Moderation.blocked_user_ids(viewer.id) == []
      assert Moderation.muted_agent_ids(viewer.id) == []
      assert has_element?(view, "#messages-#{msg.id}")
    end

    test "Mute on an agent's message hides it for the viewer",
         %{conn: conn, space: space, pa: pa, viewer: viewer, agent_row: agent_row} do
      msg = post!(space, pa, "agent line")
      view = open_chat(conn, "/chat/#{space.slug}")
      render_click(view, "open_mute_agent", %{"message-id" => msg.id})
      view |> element(~s([data-role="moderation-mute-confirm"])) |> render_click()

      assert Moderation.muted_agent_ids(viewer.id) == [agent_row.id]
      refute has_element?(view, "#messages-#{msg.id}")
    end
  end
end
