defmodule PlatformWeb.ChatLiveNotificationMarkerTest do
  @moduledoc """
  The Chat list's Off marker and neutral unread (task 01a14a91 stage 4,
  canvas 01a16962): a bell-slash only on Off rows, unread still counted, a
  neutral dot on an Off avatar row, the name never dimmed, and the marker
  following a change made in another session.

  Every absence sits beside a presence on the same fixture.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.ExternalUserFixtures
  import Platform.TenancyFixtures

  alias Platform.Chat
  alias Platform.Tenancy

  @marker "[data-role='chat-list-muted'][role='img'][aria-label='Notifications off']"

  # ── fixtures ──────────────────────────────────────────────────────────

  defp acme, do: Tenancy.get_org!(acme_org_id())

  defp member! do
    user = create_user!()
    plain_member!(user, acme())
    user
  end

  defp channel_in(name) do
    n = System.unique_integer([:positive])
    channel!(%{name: name, slug: "marker-#{n}-#{String.downcase(name)}", org_id: acme().id})
  end

  defp join!(space, user_id, display_name) do
    {:ok, p} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user_id,
        display_name: display_name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp say!(space, participant, content) do
    {:ok, msg} =
      Chat.post_message(%{
        space_id: space.id,
        participant_id: participant.id,
        content_type: "text",
        content: content
      })

    msg
  end

  defp dm!(user, other_name) do
    {:ok, space} = Chat.create_space(%{kind: "dm", is_direct: true})
    join!(space, user.id, user.name)
    other = join!(space, Ecto.UUID.generate(), other_name)
    {space, other}
  end

  # The viewer in three channels (Off, Mentions, All) and two DMs (Off,
  # Mentions), each with unread from someone else.
  defp world(conn) do
    user = member!()
    off = channel_in("Quietroom")
    mention = channel_in("Mentionroom")
    all = channel_in("Allroom")

    for {space, n} <- [{off, 3}, {mention, 2}, {all, 1}] do
      join!(space, user.id, user.name)
      poster = join!(space, Ecto.UUID.generate(), "Poster")
      for i <- 1..n, do: say!(space, poster, "update #{i}")
    end

    {off_dm, off_other} = dm!(user, "Quiet Person")
    say!(off_dm, off_other, "hello there")
    {mention_dm, mention_other} = dm!(user, "Loud Person")
    say!(mention_dm, mention_other, "hello too")

    {:ok, _} = Chat.set_notification_mode(user.id, off.id, "off")
    {:ok, _} = Chat.set_notification_mode(user.id, all.id, "all")
    {:ok, _} = Chat.set_notification_mode(user.id, off_dm.id, "off")

    %{
      conn: conn,
      user: user,
      off: off,
      mention: mention,
      all: all,
      off_dm: off_dm,
      mention_dm: mention_dm
    }
  end

  defp open_list(conn, user) do
    {:ok, view, _html} = conn |> login(user.id) |> live(~p"/chat")
    view
  end

  defp row(space), do: "#chat-list a[data-role='chat-list-row'][data-space-id='#{space.id}']"

  defp q(view, selector) do
    view
    |> element("#chat-list")
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
  end

  defp count(view, selector), do: view |> q(selector) |> Enum.count()

  defp class_of(view, selector),
    do: view |> q(selector) |> LazyHTML.attribute("class") |> List.first()

  # ── the marker ────────────────────────────────────────────────────────

  test "an Off channel row carries the marker; Mentions and All rows do not", %{conn: conn} do
    w = world(conn)
    view = open_list(conn, w.user)

    for space <- [w.off, w.mention, w.all], do: assert(count(view, row(space)) == 1)

    assert count(view, "#{row(w.off)} #{@marker}") == 1
    assert count(view, "#{row(w.mention)} [data-role='chat-list-muted']") == 0
    assert count(view, "#{row(w.all)} [data-role='chat-list-muted']") == 0
  end

  test "the marker is the 14px subtle bell-slash right after the name", %{conn: conn} do
    w = world(conn)
    view = open_list(conn, w.user)

    marker_class = class_of(view, "#{row(w.off)} [data-role='chat-list-muted']")
    assert marker_class =~ "hero-bell-slash"
    assert marker_class =~ "size-3.5"
    assert marker_class =~ "text-subtle"

    assert count(
             view,
             "#{row(w.off)} [data-role='chat-list-row-name'] + [data-role='chat-list-muted']"
           ) == 1
  end

  test "an Off channel with 3 unread still shows the 3 pill", %{conn: conn} do
    w = world(conn)
    view = open_list(conn, w.user)

    assert view |> q("#{row(w.off)} [data-role='chat-list-unread-count']") |> LazyHTML.text() =~
             "3"

    # Control: the Mentions channel's pill counts its own 2.
    assert view |> q("#{row(w.mention)} [data-role='chat-list-unread-count']") |> LazyHTML.text() =~
             "2"
  end

  test "an Off DM shows a neutral dot; a Mentions DM keeps the primary dot", %{conn: conn} do
    w = world(conn)
    view = open_list(conn, w.user)

    off_dot = class_of(view, "#{row(w.off_dm)} [data-role='chat-list-unread-dot']")
    mention_dot = class_of(view, "#{row(w.mention_dm)} [data-role='chat-list-unread-dot']")

    assert is_binary(off_dot) and is_binary(mention_dot)
    refute off_dot =~ "bg-primary"
    assert off_dot =~ "bg-subtle"
    assert mention_dot =~ "bg-primary"

    assert count(view, "#{row(w.off_dm)} #{@marker}") == 1
    assert count(view, "#{row(w.mention_dm)} [data-role='chat-list-muted']") == 0
  end

  test "the name class is the same under Off and Mentions", %{conn: conn} do
    w = world(conn)
    view = open_list(conn, w.user)

    off_name = class_of(view, "#{row(w.off)} [data-role='chat-list-row-name']")
    mention_name = class_of(view, "#{row(w.mention)} [data-role='chat-list-row-name']")

    assert is_binary(off_name)
    assert off_name == mention_name
    assert off_name =~ "text-base-content"

    off_dm_name = class_of(view, "#{row(w.off_dm)} [data-role='chat-list-row-name']")
    mention_dm_name = class_of(view, "#{row(w.mention_dm)} [data-role='chat-list-row-name']")
    assert is_binary(off_dm_name)
    assert off_dm_name == mention_dm_name
  end

  # ── following changes ─────────────────────────────────────────────────

  test "a second LiveView gains the marker when the mode changes elsewhere, and loses it",
       %{conn: conn} do
    w = world(conn)
    view = open_list(conn, w.user)
    assert count(view, "#{row(w.mention)} [data-role='chat-list-muted']") == 0

    {:ok, _} = Chat.set_notification_mode(w.user.id, w.mention.id, "off")
    _ = :sys.get_state(view.pid)
    assert count(view, "#{row(w.mention)} #{@marker}") == 1

    {:ok, _} = Chat.set_notification_mode(w.user.id, w.mention.id, "mention")
    _ = :sys.get_state(view.pid)
    assert count(view, "#{row(w.mention)} [data-role='chat-list-muted']") == 0
  end

  test "the acting tab's own list updates after it sets Off and after Undo", %{conn: conn} do
    w = world(conn)
    {:ok, view, _html} = conn |> login(w.user.id) |> live(~p"/chat/#{w.mention.slug}")
    assert count(view, row(w.mention)) == 1
    assert count(view, "#{row(w.mention)} [data-role='chat-list-muted']") == 0

    render_click(view, "notification_mode_set", %{"mode" => "off"})
    assert count(view, "#{row(w.mention)} #{@marker}") == 1

    render_click(view, "notification_mode_undo", %{})
    assert count(view, "#{row(w.mention)} [data-role='chat-list-muted']") == 0
  end
end
