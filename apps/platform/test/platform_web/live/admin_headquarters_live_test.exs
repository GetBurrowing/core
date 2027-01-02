defmodule PlatformWeb.AdminHeadquartersLiveTest do
  @moduledoc """
  A location's Headquarters page (task 01a23287 stage 5): every inventory
  string of the stage, verbatim, in each state (linked, limited, late,
  failing, not sending, unlinked), the limit controls, the ledger and its
  export, and role gating. `async: false`: the link state cache is
  node-wide.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Platform.InsightFixtures
  import Platform.TenancyFixtures

  alias Platform.Repo
  alias Platform.Rollup.{Ledger, Limits, Link, RollupLimit}
  alias Platform.Rollup.RollupFixtures

  setup do
    Link.reset_cache()
    on_exit(&Link.reset_cache/0)
    :ok
  end

  defp conn_for(conn, user), do: init_test_session(conn, %{"current_user_id" => user.id})

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  defp child!(overrides \\ %{}) do
    token = "brf_" <> Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)

    {:ok, _} =
      Link.apply_link(%{
        "rollup" =>
          Map.merge(
            %{
              "role" => "child",
              "status" => "linked",
              "counterpart_name" => "Franchise HQ",
              "linked_by" => "An Operator",
              "linked_at" => "2026-11-20T10:00:00Z",
              "unlinked_by" => nil,
              "unlinked_at" => nil,
              "hq" => %{"feed_url" => "http://hq.test/api/rollup/v1/feed", "token" => token}
            },
            overrides
          )
      })

    :ok
  end

  defp batch!(outcome, sent_at, items \\ 3) do
    body =
      if outcome == "accepted",
        do: RollupFixtures.feed_body([RollupFixtures.feed_item("message", Ecto.UUID.generate())]),
        else: nil

    {:ok, b} =
      Ledger.record(%{
        outcome: outcome,
        sent_at: sent_at,
        cursor_to: sent_at,
        item_count: items,
        body: body
      })

    b
  end

  describe "role gating" do
    test "404 for a never-linked install and for headquarters; the admin card only on a location",
         %{conn: conn} do
      admin = root_admin!()
      unknown = conn |> conn_for(admin) |> get("/admin/no-such-route")

      paths = [
        "/admin/headquarters",
        "/admin/headquarters/export",
        "/admin/headquarters/batches/x"
      ]

      for path <- paths do
        res = conn |> conn_for(admin) |> get(path)
        assert {res.status, res.resp_body} == {404, unknown.resp_body}, path
      end

      {:ok, view, _} = conn |> conn_for(admin) |> live(~p"/admin")
      refute has_element?(view, ~s([data-admin-card="headquarters"]))

      RollupFixtures.parent!([%{"install_id" => "0b7f1c4e-0000-4000-8000-00000000000a"}])

      for path <- paths do
        res = conn |> conn_for(admin) |> get(path)
        assert {res.status, res.resp_body} == {404, unknown.resp_body}, path
      end

      Link.reset_cache()
      child!()
      assert conn |> conn_for(admin) |> get("/admin/headquarters") |> html_response(200)

      {:ok, view, _} = conn |> conn_for(admin) |> live(~p"/admin")

      assert has_element?(
               view,
               ~s(a[data-admin-card="headquarters"][href="/admin/headquarters"])
             )
    end

    test "a member who is not an admin cannot open it", %{conn: conn} do
      child!()

      assert {:error, {_, %{to: "/access-denied?module=admin"}}} =
               conn |> conn_for(person!("member")) |> live(~p"/admin/headquarters")
    end
  end

  describe "linked" do
    test "the link line, last update, scope and never-sent line, verbatim", %{conn: conn} do
      child!()
      batch!("accepted", ago(600))

      {:ok, view, html} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")

      assert view |> element(~s([data-role="hq-link"] h2)) |> render() =~ "Headquarters"
      line = view |> element(~s([data-role="link-line"])) |> render()
      assert line =~ "Linked to Franchise HQ"
      assert line =~ "· linked by An Operator on Nov 20, 2026"

      update = view |> element(~s([data-role="last-update"])) |> render()
      assert update =~ "Last update to headquarters:"
      assert update =~ ~s(data-state="current")
      refute update =~ "data-mark"

      assert html =~ "What headquarters receives"
      assert html =~ "All channels, pages and journal"

      assert html =~
               "Never sent: direct messages, group messages, task execution spaces, system spaces, " <>
                 "meeting chats, meeting transcripts, vault and credentials, private agent notes, " <>
                 "private people pages, product docs, files, mail and calendar, user emails and accounts"

      refute html =~ "Not sending to headquarters right now."
      refute has_element?(view, ~s([data-role="limit-row"]))
    end

    test "every class Feed never sends has a label, and its label is on the rendered line",
         %{conn: conn} do
      child!()
      batch!("accepted", ago(600))

      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")
      line = view |> element(~s([data-role="never-sent"])) |> render()
      labels = PlatformWeb.AdminHeadquartersLive.never_sent_labels()
      classes = Platform.Rollup.Feed.never_sent()

      # Positive control: Feed's list is the 13 classes, not an empty list.
      assert length(classes) == 13

      for class <- classes do
        assert Map.has_key?(labels, class), "no \"Never sent:\" label for #{class}"
        assert line =~ labels[class], "#{class} (#{labels[class]}) is not on the line"
      end

      # No label for a class Feed no longer excludes.
      assert labels |> Map.keys() |> Enum.sort() == Enum.sort(classes)
    end

    test "late: the warning mark with words", %{conn: conn} do
      child!()
      batch!("accepted", ago(3 * 86_400))

      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")
      update = view |> element(~s([data-role="last-update"])) |> render()
      assert update =~ ~s(data-mark="late">▲</span>)
      assert update =~ "Last update to headquarters:"
      assert update =~ "(3 days ago)"
      assert update =~ "text-warning"
    end

    test "failing: the error glyph, and its words beside it", %{conn: conn} do
      child!()
      batch!("accepted", ago(86_400))
      batch!("refused", ago(3000))
      batch!("unreachable", ago(2000))
      batch!("refused", ago(1000))

      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")
      update = view |> element(~s([data-role="last-update"])) |> render()
      assert update =~ ~s(data-mark="failing">✕</span>)
      assert update =~ ~r/· updates failing since \w{3} \d+, \d{4} \d\d:\d\d UTC/
      assert update =~ ~s(<p class="text-sm text-base-content" data-role="last-update")
    end
  end

  describe "limits" do
    test "the limit control calls Limits.set/3; the row shows set by and set on, never the space name",
         %{conn: conn} do
      child!()
      admin = root_admin!()
      channel = RollupFixtures.space!("channel", name: "hr-notes-canary")

      {:ok, view, html} = conn |> conn_for(admin) |> live(~p"/admin/headquarters")
      assert html =~ "hr-notes-canary"

      view
      |> element(~s([data-role="channel-row"] button[phx-value-target_id="#{channel.id}"]))
      |> render_click()

      assert [%RollupLimit{category: "space", target_id: target, set_by_user_id: by}] =
               Limits.active()

      assert target == channel.id
      assert by == admin.id

      row = view |> element(~s([data-role="limit-row"])) |> render()
      assert row =~ ~s(data-mark="limit">ⓘ</span> Limited: 1 space)

      assert row =~
               "· set by #{admin.name} on #{Platform.Rollup.Coverage.date(DateTime.utc_now())}"

      assert row =~ "text-info"
      refute row =~ "hr-notes-canary"

      # The channel's control now reads Remove limit, and clears it.
      view
      |> element(~s([data-role="channel-row"] button[data-role="remove-limit"]))
      |> render_click()

      assert Limits.active() == []
      refute has_element?(view, ~s([data-role="limit-row"]))
    end

    test "whole-category limits for messages, journal and pages", %{conn: conn} do
      child!()
      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")

      for category <- ~w(messages journal pages) do
        view
        |> element(~s([data-role="category-limits"] button[phx-value-category="#{category}"]))
        |> render_click()
      end

      rows = view |> element(~s([data-role="limit-rows"])) |> render()
      assert rows =~ "Limited: messages"
      assert rows =~ "Limited: journal"
      assert rows =~ "Limited: pages"
      assert Enum.map(Limits.active(), & &1.category) |> Enum.sort() == ~w(journal messages pages)
    end

    test "an event from someone who is no longer an admin writes nothing", %{conn: conn} do
      child!()
      admin = root_admin!()
      {:ok, view, _} = conn |> conn_for(admin) |> live(~p"/admin/headquarters")

      Repo.update_all(Platform.Tenancy.OrgMembership, set: [role: "member"])

      view
      |> element(~s([data-role="category-limits"] button[phx-value-category="messages"]))
      |> render_click()

      assert Limits.active() == []
      assert {:error, :forbidden} = Limits.set(person!("member"), "messages")
    end
  end

  describe "not sending and unlinked" do
    test "unlinked: the record line and not sending", %{conn: conn} do
      child!(%{
        "status" => "unlinked",
        "unlinked_by" => "An Operator",
        "unlinked_at" => "2026-11-30T09:00:00Z"
      })

      {:ok, view, html} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")

      assert view |> element(~s([data-role="unlinked-line"])) |> render() =~
               "Unlinked by An Operator on Nov 30, 2026"

      assert html =~ "Not sending to headquarters right now."
      refute has_element?(view, ~s([data-role="link-line"]))
    end

    test "linked but not sending (the pusher recorded not_sending)", %{conn: conn} do
      child!()
      batch!("accepted", ago(600))
      {:ok, _} = Ledger.record(%{outcome: "not_sending"})

      {:ok, _view, html} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")
      assert html =~ "Not sending to headquarters right now."
    end
  end

  describe "the ledger" do
    test "rows, View, and the export: byte-equal to what was POSTed", %{conn: conn} do
      child!()
      admin = root_admin!()
      b1 = batch!("accepted", ago(7200), 1)
      _refused = batch!("refused", ago(3600))
      b2 = batch!("accepted", ago(600), 2)

      {:ok, view, html} = conn |> conn_for(admin) |> live(~p"/admin/headquarters")
      ledger = render_async(view)

      assert html =~ "Received by headquarters"
      assert ledger =~ "Export what headquarters received"
      assert ledger =~ "in the documented burrow-rollup-feed v1 format"
      assert length(Regex.scan(~r/btn-primary/, ledger)) == 1

      rows =
        view |> render() |> Floki.parse_document!() |> Floki.find(~s([data-role="ledger-row"]))

      assert length(rows) == 2
      # Both forms: the singular for one item, the plural otherwise.
      assert Floki.text(rows) =~ "· 1 item sent"
      assert Floki.text(rows) =~ "· 2 items sent"
      refute Floki.text(rows) =~ "1 items sent"
      assert ledger =~ ~s(href="/admin/headquarters/batches/#{b2.id}")
      assert ledger =~ "View"

      res = conn |> conn_for(admin) |> get("/admin/headquarters/batches/#{b1.id}")
      assert res.status == 200
      assert get_resp_header(res, "content-type") |> hd() =~ "application/x-ndjson"
      assert {:ok, res.resp_body} == Ledger.export(b1)

      all = conn |> conn_for(admin) |> get("/admin/headquarters/export")
      assert all.status == 200
      lines = String.split(all.resp_body, "\n", trim: true)
      assert length(lines) == 4
      assert Enum.all?(lines, &match?({:ok, %{}}, Jason.decode(&1)))
      assert %{"format" => "burrow-rollup-feed", "version" => 1} = Jason.decode!(hd(lines))

      assert conn
             |> conn_for(person!("member"))
             |> get("/admin/headquarters/export")
             |> Map.get(:status) ==
               403
    end

    test "empty ledger", %{conn: conn} do
      child!()
      {:ok, view, _} = conn |> conn_for(root_admin!()) |> live(~p"/admin/headquarters")
      assert render_async(view) =~ "Nothing has been sent to headquarters yet."
    end
  end
end
