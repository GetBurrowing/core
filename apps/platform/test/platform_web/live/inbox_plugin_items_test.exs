defmodule PlatformWeb.InboxPluginItemsTest do
  @moduledoc """
  A runtime plugin's items in `/inbox` (task 01a25b38 stage 5, design canvas
  01a265ab states I1-I8 and the source tag), over the generic `digest`
  fixture published through `Platform.Plugins.Inbox`.

  Mutations this file is built to kill:

    1. the tag losing `shrink-0 whitespace-nowrap` (or gaining `truncate`):
       "a 24-character name and a 255-character title" fails;
    2. a plugin item using the kind icon its plugin declared even when it is
       one of core's: "a plugin item never borrows a core kind icon" fails;
    3. the open item ignoring a delete: "I4" fails;
    4. the off line keyed on the kind being registered rather than the plugin
       being on: "I8" still passes only if both agree, so it is checked on a
       row whose kind is gone with the plugin.

  NOT async: the plugin registry is node-wide.
  """
  use PlatformWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias Platform.Accounts.User
  alias Platform.Inbox.Item
  alias Platform.PluginFixtures
  alias Platform.Plugins.Inbox, as: PluginInbox
  alias Platform.Plugins.Loader
  alias Platform.Repo

  @digest Plugins.Digest.Extension

  setup %{conn: conn} do
    root = PluginFixtures.plugins_dir!()
    PluginFixtures.copy_fixture!(root, "digest")
    {:ok, @digest} = Loader.load(root, "digest")
    on_exit(fn -> Application.delete_env(:platform, :digest_fixture_title) end)

    n = System.unique_integer([:positive])

    user =
      Repo.insert!(%User{
        name: "Plugin Inbox #{n}",
        email: "plugin-inbox-ui-#{n}@example.com",
        oidc_sub: "plugin-inbox-ui-#{n}"
      })

    %{conn: init_test_session(conn, current_user_id: user.id), user: user, root: root}
  end

  defp publish!(user, key, title, kind \\ "digest_ready") do
    {:ok, %{delivered: 1}} =
      PluginInbox.publish(@digest, %{kind: kind, key: key, to: {:user, user.id}, title: title})

    Repo.one!(
      from(i in Item,
        where: i.user_id == ^user.id and i.kind == ^kind,
        order_by: [desc: i.inserted_at],
        limit: 1
      )
    )
  end

  defp desktop_row(view, item), do: element(view, "li#inbox-item-#{item.id}")

  describe "the row" do
    test "a 24-character name and a 255-character title: the tag never truncates, the title takes two lines",
         %{conn: conn, user: user} do
      name = "Twenty-four char plugin"
      assert String.length(name <> "s") == 24
      Application.put_env(:platform, :digest_fixture_title, name <> "s")
      item = publish!(user, "long", String.duplicate("a", 300))
      assert String.length(item.title) == 255

      {:ok, view, _html} = live(conn, ~p"/inbox")
      row = view |> desktop_row(item) |> render()

      [tag] = row |> Floki.parse_fragment!() |> Floki.find("[data-role='plugin-source-tag']")
      assert Floki.text(tag) == name <> "s"
      [class] = Floki.attribute(tag, "class")
      assert class =~ "shrink-0"
      assert class =~ "whitespace-nowrap"
      refute class =~ "truncate"
      refute class =~ "line-clamp"

      [title] = row |> Floki.parse_fragment!() |> Floki.find("[data-role='inbox-item-title']")
      assert hd(Floki.attribute(title, "class")) =~ "line-clamp-2"

      [label] =
        row
        |> Floki.parse_fragment!()
        |> Floki.find("[data-role='inbox-item-open']")
        |> Floki.attribute("aria-label")

      assert label == name <> "s: " <> item.title

      # The phone row: the tag on its own line with the time, the title below.
      phone = view |> element("#inbox-phone #inbox-row-link-#{item.id}") |> render()
      assert phone =~ ~s(data-role="plugin-source-tag")
      assert phone =~ "line-clamp-2"
    end

    test "a plugin item never borrows a core kind icon", %{conn: conn, user: user} do
      ready = publish!(user, "r1", "Ready", "digest_ready")
      # digest_alert declares hero-bell, core's catch-all kind icon.
      alert = publish!(user, "a1", "Alert", "digest_alert")

      {:ok, view, _html} = live(conn, ~p"/inbox")
      assert view |> desktop_row(ready) |> render() =~ "hero-newspaper"
      alert_row = view |> desktop_row(alert) |> render()
      assert alert_row =~ "hero-puzzle-piece"
      refute alert_row =~ "hero-bell"
    end

    test "I8: while the plugin is off the item stays readable, with one off line",
         %{conn: conn, user: user} do
      item = publish!(user, "off", "Three tasks closed overnight")
      :ok = Loader.unload("digest")

      {:ok, view, _html} = live(conn, ~p"/inbox")
      row = view |> desktop_row(item) |> render()
      assert row =~ "Three tasks closed overnight"
      assert row =~ ~s(data-role="plugin-source-tag")

      assert view
             |> element("li#inbox-item-#{item.id} [data-role='inbox-item-plugin-off']")
             |> render() =~ "Digest is off, so this can&#39;t be acted on."
    end
  end

  describe "the open item" do
    test "opening a plugin row shows it in the detail pane", %{conn: conn, user: user} do
      item = publish!(user, "o1", "Three tasks closed overnight")
      {:ok, view, _html} = live(conn, ~p"/inbox")

      view |> element("li#inbox-item-#{item.id} [data-role='inbox-item-open']") |> render_click()
      assert_patch(view, ~p"/inbox/plugin/#{item.id}")

      assert view |> element("[data-role='inbox-plugin-item']") |> render() =~
               "Three tasks closed overnight"
    end

    test "I2: an update changes it in place with one polite announcement", %{
      conn: conn,
      user: user
    } do
      item = publish!(user, "u1", "Three tasks closed overnight")
      {:ok, view, _html} = live(conn, ~p"/inbox/plugin/#{item.id}")

      {:ok, 1} = PluginInbox.update(@digest, "digest_ready", "u1", %{title: "Four tasks closed"})
      html = view |> element("[data-role='inbox-plugin-item']") |> render()
      assert html =~ "Four tasks closed"
      assert view |> element("#inbox-plugin-item-live") |> render() =~ "Updated by Digest"
    end

    test "I4: a delete leaves the removed line, which takes focus", %{conn: conn, user: user} do
      item = publish!(user, "d1", "Three tasks closed overnight")
      {:ok, view, _html} = live(conn, ~p"/inbox/plugin/#{item.id}")

      {:ok, 1} = PluginInbox.delete(@digest, "digest_ready", "d1", :all)

      removed = view |> element("[data-role='inbox-item-removed']") |> render()
      assert removed =~ "This item was removed by Digest."
      assert removed =~ ~s(tabindex="-1")
      assert removed =~ "phx-mounted"
      refute render(view) =~ "Three tasks closed overnight"
      refute has_element?(view, "li#inbox-item-#{item.id}")
    end

    test "I8: an open item of a plugin that is off says so and offers no link",
         %{conn: conn, user: user} do
      {:ok, %{delivered: 1}} =
        PluginInbox.publish(@digest, %{
          kind: "digest_ready",
          key: "l1",
          to: {:user, user.id},
          title: "Digest ready",
          url: "/m/digest"
        })

      item = Repo.one!(from(i in Item, where: i.user_id == ^user.id))
      :ok = Loader.unload("digest")

      {:ok, view, _html} = live(conn, ~p"/inbox/plugin/#{item.id}")
      pane = view |> element("[data-role='inbox-plugin-item']") |> render()
      assert pane =~ "Digest is off, so this can&#39;t be acted on."
      refute pane =~ "Open in Digest"
    end
  end
end
