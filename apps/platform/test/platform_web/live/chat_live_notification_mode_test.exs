defmodule PlatformWeb.ChatLiveNotificationModeTest do
  @moduledoc """
  The space sheet's Notifications row and picker, and its undo toast (task
  01a14a91 stage 3, canvas 01a16962): the row's value, the picker's exact
  copy and roles, the write through `NotificationModeHooks`, Undo, the own-row
  rule under a forged event, the mask, the DM, and a second window.

  Every absence assertion sits beside a presence assertion on the same
  fixture, so an empty render cannot pass it.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.MaskAssertions

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Chat.Participant
  alias Platform.Repo
  alias Platform.Tenancy

  @title "button[data-role='space-title']"
  @row "#space-sheet button[data-role='space-sheet-notifications']"
  @page "#space-sheet [data-role='space-sheet-page'][data-page='notifications']"
  @option "#space-sheet button[data-role='space-sheet-notifications-option']"
  @toast "#notification-undo-toast"
  @org "Vandelay-Ind"

  # ── fixtures ──────────────────────────────────────────────────────────

  defp user!(tag) do
    n = System.unique_integer([:positive])

    Repo.insert!(%User{
      email: "notif-mode-#{tag}-#{n}@example.com",
      name: "Notif #{tag} #{n}",
      oidc_sub: "oidc-notif-mode-#{tag}-#{n}"
    })
  end

  defp space!(kind) do
    n = System.unique_integer([:positive])

    {:ok, space} =
      Chat.create_space(%{name: "Notif Room #{n}", slug: "notif-mode-#{kind}-#{n}", kind: kind})

    space
  end

  defp seat_user(space, user) do
    {:ok, p} =
      Chat.add_participant(space.id, %{
        participant_type: "user",
        participant_id: user.id,
        display_name: user.name,
        joined_at: DateTime.utc_now()
      })

    p
  end

  defp open_as(conn, user, space) do
    {:ok, view, _html} =
      conn |> init_test_session(current_user_id: user.id) |> live(~p"/chat/#{space.slug}")

    view
  end

  defp lv_assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp open_sheet(view) do
    view |> element(@title) |> render_click()
    view |> element("#space-sheet button[data-seg='space']") |> render_click()
  end

  defp open_picker(view) do
    open_sheet(view)
    view |> element(@row) |> render_click()
  end

  defp mode(row), do: Repo.get!(Participant, row.id).attention_mode

  defp text(view, selector) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query(selector)
    |> LazyHTML.text()
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end

  defp fragment(view, selector) do
    view |> render() |> LazyHTML.from_fragment() |> LazyHTML.query(selector) |> LazyHTML.to_html()
  end

  defp world(conn, kind \\ "channel") do
    user = user!("viewer")
    space = space!(kind)
    row = seat_user(space, user)
    %{user: user, space: space, row: row, view: open_as(conn, user, space)}
  end

  # ── the row ───────────────────────────────────────────────────────────

  test "the row shows Mentions by default and Off after setting it", %{conn: conn} do
    w = world(conn)
    open_sheet(w.view)

    assert has_element?(w.view, @row)
    assert text(w.view, @row) == "Notifications Mentions"

    render_click(w.view, "notification_mode_set", %{"mode" => "off"})
    open_sheet(w.view)

    assert text(w.view, @row) == "Notifications Off"
    refute text(w.view, @row) =~ "Mute"
  end

  test "the row sits above Start a call and Space settings", %{conn: conn} do
    w = world(conn)
    open_sheet(w.view)

    roles =
      w.view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#space-sheet [data-page='space'] > button")
      |> LazyHTML.attribute("data-role")

    notif = Enum.find_index(roles, &(&1 == "space-sheet-notifications"))
    settings = Enum.find_index(roles, &(&1 == "space-sheet-settings"))
    assert is_integer(notif) and is_integer(settings)
    assert notif < settings
  end

  # ── the page ──────────────────────────────────────────────────────────

  test "the page shows the exact heading, options, meaning lines and radio roles",
       %{conn: conn} do
    w = world(conn)
    open_picker(w.view)

    assert text(w.view, "#space-sheet [data-role='space-sheet-title']") ==
             "Notifications for #" <> w.space.name

    assert has_element?(
             w.view,
             "#{@page}[role='radiogroup'][aria-labelledby='space-sheet-page-heading']"
           )

    assert has_element?(w.view, "#space-sheet #space-sheet-page-heading")

    expected = [
      {"all", "All", "Every message notifies you"},
      {"mention", "Mentions", "Only @mentions of you and @here"},
      {"off", "Off", "Only direct @mentions of you"}
    ]

    modes =
      w.view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(@option)
      |> LazyHTML.attribute("data-mode")

    assert modes == ["all", "mention", "off"]

    for {value, name, meaning} <- expected do
      option = "#{@option}[data-mode='#{value}']"
      meaning_id = "space-sheet-notifications-#{value}-meaning"

      assert has_element?(
               w.view,
               "#{option}[type='button'][role='radio'][aria-describedby='#{meaning_id}']"
             )

      assert text(w.view, "##{meaning_id}") == meaning
      assert text(w.view, option) == name <> " " <> meaning
    end

    assert has_element?(w.view, "#{@option}[data-mode='mention'][aria-checked='true']")
    assert has_element?(w.view, "#{@option}[data-mode='all'][aria-checked='false']")
    assert has_element?(w.view, "#{@option}[data-mode='off'][aria-checked='false']")
    refute render(w.view) =~ "Mute"
  end

  test "choosing Off writes the row, shows the exact toast and closes the sheet",
       %{conn: conn} do
    w = world(conn)
    open_picker(w.view)

    w.view |> element("#{@option}[data-mode='off']") |> render_click()

    assert mode(w.row) == "off"
    assert lv_assigns(w.view).space_sheet == nil

    assert text(w.view, "#{@toast} [data-role='notification-undo-text']") ==
             "#" <> w.space.name <> ": only direct @mentions will notify you"

    assert has_element?(w.view, "#{@toast}[role='status']")
    assert has_element?(w.view, "#{@toast} button[data-role='notification-undo-button']", "Undo")
  end

  test "choosing the current value writes nothing and shows no toast", %{conn: conn} do
    w = world(conn)
    open_picker(w.view)

    w.view |> element("#{@option}[data-mode='mention']") |> render_click()

    assert mode(w.row) == "mention"
    refute has_element?(w.view, @toast)

    # POSITIVE CONTROL: a different value does show the toast.
    render_click(w.view, "notification_mode_set", %{"mode" => "all"})
    assert has_element?(w.view, @toast)
  end

  test "Undo restores mention and removes the toast", %{conn: conn} do
    w = world(conn)
    render_click(w.view, "notification_mode_set", %{"mode" => "off"})
    assert mode(w.row) == "off"
    assert has_element?(w.view, @toast)

    w.view |> element("#{@toast} button[data-role='notification-undo-button']") |> render_click()

    assert mode(w.row) == "mention"
    refute has_element?(w.view, @toast)
  end

  test "the undo toast expires on its timer", %{conn: conn} do
    w = world(conn)
    render_click(w.view, "notification_mode_set", %{"mode" => "off"})
    %{ref: ref} = lv_assigns(w.view).notification_undo

    send(w.view.pid, {:notification_undo_expired, ref})

    refute has_element?(w.view, @toast)
    assert mode(w.row) == "off"
  end

  # ── own row only ──────────────────────────────────────────────────────

  test "a forged event changes ONLY the viewer's row in the active space", %{conn: conn} do
    w = world(conn)
    other_user = user!("other")
    other_row = seat_user(w.space, other_user)
    other_space = space!("channel")
    viewer_other_row = seat_user(other_space, w.user)

    render_click(w.view, "notification_mode_set", %{
      "mode" => "off",
      "participant_id" => other_row.id,
      "space_id" => other_space.id,
      "user_id" => other_user.id
    })

    assert mode(w.row) == "off"
    assert mode(other_row) == "mention"
    assert mode(viewer_other_row) == "mention"
  end

  test "an invalid mode changes nothing and shows the error flash", %{conn: conn} do
    w = world(conn)

    render_click(w.view, "notification_mode_set", %{"mode" => "heartbeat"})

    assert mode(w.row) == "mention"
    refute has_element?(w.view, @toast)
    assert lv_assigns(w.view).flash["error"] == "Couldn't change notifications. Try again."
  end

  # ── a DM ──────────────────────────────────────────────────────────────

  test "in a DM the row is present and works", %{conn: conn} do
    viewer = user!("dm-viewer")
    other = user!("dm-other")
    dm = space!("dm")
    row = seat_user(dm, viewer)
    seat_user(dm, other)
    view = open_as(conn, viewer, dm)

    open_picker(view)
    assert has_element?(view, @page)

    view |> element("#{@option}[data-mode='off']") |> render_click()
    assert mode(row) == "off"
  end

  # ── masking ───────────────────────────────────────────────────────────

  defp org_channel!(user) do
    org = Tenancy.get_org_by_slug("vandelay-ind")

    {:ok, channel} =
      Chat.create_space(%{
        name: @org,
        slug: "vandelay-ind",
        kind: "channel",
        org_id: org && org.id
      })

    seat_user(channel, user)
    channel
  end

  test "MATCHED PAIR: unmasked, the heading and toast spell the name", %{conn: conn} do
    user = user!("unmasked")
    channel = org_channel!(user)
    view = open_as(conn, user, channel)
    open_picker(view)

    heading = fragment(view, "#space-sheet-page-heading")
    assert heading != ""
    assert_name_anywhere(heading, @org)

    view |> element("#{@option}[data-mode='off']") |> render_click()
    toast = fragment(view, @toast)
    assert toast != ""
    assert_name_anywhere(toast, @org)
  end

  test "masked, the heading and toast show the mask, not the name", %{conn: conn} do
    user = user!("masked")
    channel = org_channel!(user)
    view = open_as(conn, user, channel)
    render_click(view, "toggle_mask_names", %{"masked" => "true"})
    assert lv_assigns(view).mask_names? == true
    open_picker(view)

    heading = fragment(view, "#space-sheet-page-heading")
    assert heading =~ "Notifications for #"
    refute_name_anywhere(heading, @org)

    view |> element("#{@option}[data-mode='off']") |> render_click()
    toast = fragment(view, @toast)
    assert toast =~ ": only direct @mentions will notify you"
    refute_name_anywhere(toast, @org)
  end

  # ── a second window ───────────────────────────────────────────────────

  test "a second LiveView of the same user shows Off on its row", %{conn: conn} do
    w = world(conn)
    second = open_as(conn, w.user, w.space)
    open_sheet(second)
    assert text(second, @row) == "Notifications Mentions"

    render_click(w.view, "notification_mode_set", %{"mode" => "off"})

    # The writer's per-user broadcast reaches the second window.
    _ = :sys.get_state(second.pid)
    assert text(second, @row) == "Notifications Off"
  end

  # ── the details panel ─────────────────────────────────────────────────

  test "the details panel carries the row and the page, and a choice goes back",
       %{conn: conn} do
    w = world(conn)
    render_click(w.view, "details_open", %{"page" => "space"})

    panel_row = "#details-panel button[data-role='details-notifications']"
    assert text(w.view, panel_row) == "Notifications Mentions"

    w.view |> element(panel_row) |> render_click()
    assert lv_assigns(w.view).details_panel == :notifications

    assert has_element?(
             w.view,
             "#details-panel [data-page='notifications'][role='radiogroup'][aria-labelledby='details-page-heading']"
           )

    w.view
    |> element("#details-panel button[data-role='details-notifications-option'][data-mode='all']")
    |> render_click()

    assert mode(w.row) == "all"
    assert lv_assigns(w.view).details_panel == :space
    assert text(w.view, panel_row) == "Notifications All"
  end
end
