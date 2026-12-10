defmodule PlatformWeb.AdminUpdatesLiveTest do
  @moduledoc """
  `/admin/updates` (task 01a1b7b6 stage 3): the root admin's toggle, Update
  now and last result, over `Platform.Updates`' tmp inbox and status file.
  The view re-checks root admin on mount and on every event.

  Task 01a24683 stage 3 adds the qualified auto-update line and the held
  block (design canvas 01a24689, states U1-U7b).
  """

  use PlatformWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest
  import Platform.InsightFixtures, only: [person!: 1]
  import Platform.TenancyFixtures
  import Platform.UpdaterFixtures

  alias Platform.Repo
  alias Platform.Tenancy.OrgMembership
  alias Platform.Updates
  alias Platform.Updates.Holds

  setup :setup_updater_dirs

  defp conn_for(conn, user), do: init_test_session(conn, %{"current_user_id" => user.id})

  defp inbox(core), do: core |> Path.join("inbox") |> File.ls!() |> Enum.sort()

  defp read_inbox(core, name),
    do: core |> Path.join("inbox") |> Path.join(name) |> File.read!() |> Jason.decode!()

  defp mount_root(ctx) do
    {:ok, view, _html} = ctx.conn |> conn_for(root_admin!()) |> live(~p"/admin/updates")
    view
  end

  test "the normal state: one toggle, the channel as text, Update now, the last result", ctx do
    write_status!(ctx.status_path)
    view = mount_root(ctx)

    assert has_element?(view, ~s([data-role="updates-channel"]), "stable")
    assert has_element?(view, ~s([data-role="updates-meta"]), "running 061fbe1")

    assert has_element?(
             view,
             ~s(input[type="checkbox"][data-role="updates-auto-update"][checked])
           )

    assert view
           |> render()
           |> LazyHTML.from_fragment()
           |> LazyHTML.query(~s([data-role="updates-page"] input[type="checkbox"]))
           |> Enum.count() == 1

    assert has_element?(
             view,
             ~s{button[data-role="updates-update-now"]:not([disabled])},
             "Update now"
           )

    assert has_element?(view, ~s(button[data-role="updates-update-now"].btn-primary))
    assert has_element?(view, ~s([data-role="updates-last-result"][data-result="ok"]), "updated")
    assert has_element?(view, ~s([data-role="updates-last-result"]), "2026-11-07 20:00 UTC")
    # The channel is host config: there is no control for it.
    refute has_element?(view, ~s([data-role="updates-page"] select))
    refute has_element?(view, ~s([data-role="updates-not-installed"]))
  end

  test "the root admin's toggle writes settings.json", ctx do
    write_status!(ctx.status_path)
    view = mount_root(ctx)

    view |> form("#admin-updates-form", updates: %{auto_update: "false"}) |> render_change()
    assert read_inbox(ctx.core_dir, "settings.json") == %{"auto_update" => false}
    refute has_element?(view, ~s([data-role="updates-auto-update"][checked]))
    assert has_element?(view, ~s([data-role="updates-auto-note"]), "Saved.")

    view |> form("#admin-updates-form", updates: %{auto_update: "true"}) |> render_change()
    assert read_inbox(ctx.core_dir, "settings.json") == %{"auto_update" => true}
  end

  test "Update now writes request.json with action update", ctx do
    write_status!(ctx.status_path)
    view = mount_root(ctx)

    view |> element(~s(button[data-role="updates-update-now"])) |> render_click()

    body = read_inbox(ctx.core_dir, "request.json")
    assert body["action"] == "update"
    assert Map.keys(body) |> Enum.sort() == ["action", "request_id", "requested_at"]
    assert has_element?(view, ~s([data-role="updates-requested"]))
  end

  test "a non-admin cannot mount the page", ctx do
    write_status!(ctx.status_path)

    assert {:error, {_, %{to: "/access-denied?module=admin"}}} =
             ctx.conn |> conn_for(person!("member")) |> live(~p"/admin/updates")
  end

  test "an admin-module holder who is not root admin is sent away on mount", ctx do
    write_status!(ctx.status_path)
    user = root_admin!()
    demote!(user)

    # Still holds the admin module through another grant? Either gate refuses.
    assert {:error, {_, %{to: to}}} = ctx.conn |> conn_for(user) |> live(~p"/admin/updates")
    assert to in ["/admin", "/access-denied?module=admin"]
    assert inbox(ctx.core_dir) == []
  end

  test "a forged event from a user who is no longer root admin writes nothing", ctx do
    write_status!(ctx.status_path)
    user = root_admin!()
    {:ok, view, _html} = ctx.conn |> conn_for(user) |> live(~p"/admin/updates")
    demote!(user)

    html = render_click(view, "update_now", %{})
    assert html =~ "Only this install&#39;s root admin can manage updates."

    render_click(view, "set_auto_update", %{"updates" => %{"auto_update" => "false"}})
    render_click(view, "unknown_event", %{})

    assert inbox(ctx.core_dir) == []
    assert File.ls!(Path.join(ctx.core_dir, "staging")) == []
  end

  test "pinned disables Update now and says so", ctx do
    write_status!(ctx.status_path, %{"channel" => "pinned", "last_result" => "pinned"})
    view = mount_root(ctx)

    assert has_element?(view, ~s(button[data-role="updates-update-now"][disabled]))

    assert has_element?(
             view,
             ~s([data-role="updates-pinned"]),
             "Pinned: this server does not move."
           )

    # A forged click on the disabled button writes nothing.
    render_click(view, "update_now", %{})
    assert inbox(ctx.core_dir) == []
  end

  test "not installed: says so, points at the docs, no controls", ctx do
    view = mount_root(ctx)

    assert has_element?(
             view,
             ~s([data-role="updates-not-installed"]),
             "The updater isn't installed on this server yet"
           )

    assert has_element?(view, ~s([data-role="updates-not-installed"]), "installs.md")
    # Positive control: the page container is there, so the refutes below look inside it.
    assert has_element?(view, ~s([data-role="updates-page"]))
    refute has_element?(view, ~s([data-role="updates-page"] button))
    refute has_element?(view, ~s([data-role="updates-page"] input))
    refute has_element?(view, ~s([data-role="updates-page"] form))
  end

  test "deferred: the waiting line with its since time; Update now stays enabled", ctx do
    write_status!(ctx.status_path, %{
      "last_result" => "deferred_meeting_live",
      "deferred_since" => "2026-11-07T19:42:00Z"
    })

    view = mount_root(ctx)

    assert has_element?(view, ~s([data-role="updates-deferred"]), "Waiting: a meeting is live")
    assert has_element?(view, ~s([data-role="updates-deferred"]), "2026-11-07 19:42 UTC")

    assert has_element?(
             view,
             ~s([data-role="updates-deferred"]),
             "Starts when the live meeting ends."
           )

    assert has_element?(view, ~s{button[data-role="updates-update-now"]:not([disabled])})
  end

  test "held_irreversible: the confirm text on Update now names the database backup", ctx do
    write_status!(ctx.status_path, held_status())

    view = mount_root(ctx)

    assert has_element?(view, ~s(#held[data-role="updates-held"]))

    assert has_element?(
             view,
             ~s(#held button[data-role="updates-update-now"][data-confirm*="Burrow backs up the database first"])
           )
  end

  test "a rollback is a warning line, never red; a failure always carries its reason", ctx do
    write_status!(ctx.status_path, %{
      "last_result" => "rolled_back",
      "last_rollback" => %{
        "at" => "2026-11-07T03:10:00Z",
        "from" => "913287c0d1e2f3a4b5c6d7e8f9a0b1c2d3e4f5a6",
        "to" => "061fbe1d2c3b4a5968778695a4b3c2d1e0f9a8b7"
      }
    })

    view = mount_root(ctx)
    assert has_element?(view, ~s([data-role="updates-last-rollback"]), "913287c → 061fbe1")
    assert has_element?(view, ~s([data-role="updates-last-rollback"] .text-warning))
    refute has_element?(view, ~s([data-role="updates-card"] .text-error))

    write_status!(ctx.status_path, %{"last_result" => "failed_rollback_blocked"})
    send(view.pid, :refresh)

    assert has_element?(
             view,
             ~s([data-role="updates-last-result"] .text-error),
             "update failed · rollback blocked by migration"
           )
  end

  test "the page re-reads status.json on refresh", ctx do
    write_status!(ctx.status_path, %{
      "last_result" => "checked",
      "available" => %{"digest" => "x"}
    })

    view = mount_root(ctx)

    assert has_element?(
             view,
             ~s([data-role="updates-headline"]),
             "A newer stable release is ready."
           )

    write_status!(ctx.status_path, %{"last_result" => "up_to_date", "auto_update" => false})
    send(view.pid, :refresh)

    assert has_element?(
             view,
             ~s([data-role="updates-headline"]),
             "You are on the latest stable release."
           )

    refute has_element?(view, ~s([data-role="updates-auto-update"][checked]))
  end

  test "the admin index links here", ctx do
    {:ok, view, _html} = ctx.conn |> conn_for(root_admin!()) |> live(~p"/admin")
    assert has_element?(view, ~s(a[data-role="admin-updates-link"][href="/admin/updates"]))
  end

  # -- held updates (task 01a24683 stage 3) -----------------------------------

  @digest_a "ghcr.io/example/core@sha256:" <> String.duplicate("b", 64)
  @ids ["20261114100000", "20261122120000"]
  @held %{
    "last_result" => "held_irreversible",
    "available" => %{"digest" => @digest_a},
    "pending_irreversible" => @ids
  }

  defp held_status(extra \\ %{}), do: Map.merge(@held, extra)

  # What the hold watcher would record: one sweep over the current status.
  defp sweep!(at \\ DateTime.utc_now()) do
    Holds.observe(Updates.status(), at)
  end

  defp text(view, selector) do
    view
    |> element(selector)
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.split()
    |> Enum.join(" ")
  end

  defp auto_line(view), do: text(view, ~s([data-role="updates-auto-line"]))

  # Auto-update never reads as a bare On (or Off): every occurrence anywhere
  # on the page is followed by its qualifier.
  defp refute_bare_on!(view) do
    page = text(view, ~s([data-role="updates-page"]))
    assert page =~ "Auto-update:"
    refute page =~ ~r/Auto-update: (On|Off)(?! · \S)/
  end

  defp days_ago(n), do: DateTime.add(DateTime.utc_now(), -n * 86_400, :second)

  defp day_month(%DateTime{} = at), do: "#{at.day} #{Calendar.strftime(at, "%b")}"

  describe "the auto-update line" do
    for {name, overrides, expected} <- [
          {"U1 up to date", %{}, "Auto-update: On · Up to date"},
          {"off and current", %{"last_result" => "up_to_date", "auto_update" => false},
           "Auto-update: Off · Up to date"},
          {"U7 off and behind, nothing held",
           %{
             "last_result" => "checked",
             "auto_update" => false,
             "available" => %{"digest" => "x"}
           }, "Auto-update: Off · An update is available"},
          {"pinned", %{"channel" => "pinned", "last_result" => "pinned", "auto_update" => false},
           "Auto-update: Off · Pinned"},
          {"meeting live", %{"last_result" => "deferred_meeting_live"},
           "Auto-update: On · Waiting for the live meeting to end"},
          {"U6 couldn't check", %{"last_result" => "checked", "error" => "registry_error"},
           "Auto-update: On · Couldn't check"},
          {"never run", %{"last_result" => "never_run"}, "Auto-update: On · Not checked yet"},
          {"U3 held", @held, "Auto-update: On · Waiting for you"},
          {"U7b off and held", Map.put(@held, "auto_update", false),
           "Auto-update: Off · An update is available"}
        ] do
      test "#{name}: #{expected}", ctx do
        write_status!(ctx.status_path, unquote(Macro.escape(overrides)))
        view = mount_root(ctx)

        assert auto_line(view) == unquote(expected)
        refute_bare_on!(view)
      end
    end

    test "U3: only the qualifier is in warning, beside the clock; On and it never part", ctx do
      write_status!(ctx.status_path, held_status())
      view = mount_root(ctx)

      line = ~s([data-role="updates-auto-line"])
      assert has_element?(view, line <> ~s( .whitespace-nowrap [data-role="updates-auto-state"]))

      assert has_element?(
               view,
               line <> ~s( .whitespace-nowrap.shrink-0 [data-role="updates-auto-qualifier"])
             )

      assert has_element?(view, line <> ~s( .hero-clock.text-warning[aria-hidden="true"]))

      assert has_element?(
               view,
               line <> ~s( [data-role="updates-auto-qualifier"].text-warning),
               "Waiting for you"
             )

      refute has_element?(view, line <> ~s( [data-role="updates-auto-state"].text-warning))
    end

    test "U6 sits beside the triangle, never the clock; U7 carries no warning colour", ctx do
      write_status!(ctx.status_path, %{"last_result" => "checked", "error" => "pull_failed"})
      view = mount_root(ctx)
      assert has_element?(view, ~s([data-role="updates-auto-line"] .hero-exclamation-triangle))
      refute has_element?(view, ~s([data-role="updates-auto-line"] .hero-clock))

      write_status!(ctx.status_path, %{
        "last_result" => "checked",
        "auto_update" => false,
        "available" => %{"digest" => "x"}
      })

      send(view.pid, :refresh)
      assert auto_line(view) == "Auto-update: Off · An update is available"
      refute has_element?(view, ~s([data-role="updates-auto-line"] .text-warning))
      refute has_element?(view, ~s([data-role="updates-held"]))
    end

    test "U4: Update now reads Updating until the updater's status moves", ctx do
      write_status!(ctx.status_path, held_status())
      view = mount_root(ctx)

      view |> element(~s(#held button[data-role="updates-update-now"])) |> render_click()
      assert read_inbox(ctx.core_dir, "request.json")["action"] == "update"
      assert auto_line(view) == "Auto-update: On · Updating"

      send(view.pid, :refresh)
      assert auto_line(view) == "Auto-update: On · Updating"

      write_status!(ctx.status_path, %{
        "last_result" => "ok",
        "last_checked_at" => "2026-11-08T09:00:00Z"
      })

      send(view.pid, :refresh)
      assert auto_line(view) == "Auto-update: On · Up to date"
    end

    test "the toggle note stops claiming hourly checks while an update is held", ctx do
      write_status!(ctx.status_path)
      view = mount_root(ctx)
      assert has_element?(view, ~s([data-role="updates-auto-note"]), "every hour")

      write_status!(ctx.status_path, held_status())
      send(view.pid, :refresh)

      assert text(view, ~s([data-role="updates-auto-note"])) ==
               "The waiting update needs an admin to start it, whether this is on or off."
    end
  end

  describe "the held block" do
    test "U3: wash, heading, why, backup, since, closed What changes, Update now", ctx do
      write_status!(ctx.status_path, held_status())
      since = days_ago(13)
      assert {:opened, _} = sweep!(since)
      view = mount_root(ctx)

      block = ~s(#held[data-role="updates-held"])

      assert has_element?(
               view,
               block <> ~s([data-wash="true"].border-l.border-warning.rounded-box)
             )

      assert view |> element(block) |> render() =~
               "bg-[color-mix(in_srgb,var(--color-warning)_10%,var(--color-base-100))]"

      assert text(view, ~s([data-role="updates-held-heading"])) == "Update waiting for you"
      assert has_element?(view, ~s(h2.font-semibold[data-role="updates-held-heading"]))

      assert text(view, ~s([data-role="updates-held-changes"])) == "2 changes to stored data"
      assert has_element?(view, ~s([data-role="updates-held-changes"].text-secondary))

      assert text(view, ~s([data-role="updates-held-why"])) ==
               "It changes stored data in a way only the backup can reverse, so auto-update won't start it on its own."

      assert text(view, ~s([data-role="updates-held-backup"])) ==
               "Burrow backs up the database before it starts."

      assert text(view, ~s([data-role="updates-held-since"])) ==
               "Waiting since #{day_month(since)} (13 days)."

      assert has_element?(
               view,
               block <> ~s{ details[data-role="updates-what-changes"]:not([open])}
             )

      assert text(view, block <> " details summary") == "What changes"

      # The page's only filled button, on its own row, inside the block.
      assert has_element?(
               view,
               block <>
                 ~s( > div > button.btn-primary.w-full.min-h-11[data-role="updates-update-now"]),
               "Update now"
             )

      assert view
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-role="updates-page"] .btn-primary))
             |> Enum.count() == 1

      refute has_element?(view, ~s([data-role="updates-fault"]))
      # No info-coloured "newer release" headline repeating the block.
      refute has_element?(view, ~s([data-role="updates-headline"]))
    end

    test "U7b: auto-update off keeps the block without the wash or the rule", ctx do
      write_status!(ctx.status_path, held_status(%{"auto_update" => false}))
      assert {:opened, _} = sweep!(days_ago(1))
      view = mount_root(ctx)

      block = ~s(#held[data-role="updates-held"])
      assert has_element?(view, block <> ~s([data-wash="false"]))
      refute has_element?(view, block <> ".border-warning")
      refute view |> element(block) |> render() =~ "color-mix"

      assert text(view, ~s([data-role="updates-held-why"])) ==
               "It changes stored data in a way only the backup can reverse, so it needs an admin to start it."

      assert text(view, ~s([data-role="updates-held-since"])) =~ "(1 day)."
      assert has_element?(view, block <> ~s( button[data-role="updates-update-now"]))
      refute has_element?(view, ~s([data-role="updates-auto-line"] .text-warning))
    end

    test "What changes lists each migration id under one plain line, in mono", ctx do
      write_status!(ctx.status_path, held_status())
      view = mount_root(ctx)

      # Each entry: the plain line, then the id on its own line.
      entries =
        view
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query(~s([data-role="updates-change"]))
        |> Enum.map(fn entry ->
          entry
          |> LazyHTML.query("span")
          |> Enum.map(&(&1 |> LazyHTML.text() |> String.trim()))
        end)

      assert entries == Enum.map(@ids, &["A change to stored data", &1])

      for id <- @ids do
        assert has_element?(view, ~s([data-role="updates-change"] .font-mono.text-secondary), id)
      end

      refute has_element?(view, ~s([data-role="updates-change-unlisted"]))
      # Ids live only inside the disclosure.
      refute text(view, ~s([data-role="updates-held-why"])) =~ "2026111"
    end

    test "the updater's no-list sentinel reads as a sentence, never as an id", ctx do
      write_status!(
        ctx.status_path,
        held_status(%{
          "pending_irreversible" => ["<new image has no irreversible-migrations list>"]
        })
      )

      view = mount_root(ctx)

      assert text(view, ~s([data-role="updates-change-unlisted"])) ==
               "This release doesn't list its data changes."

      refute has_element?(view, ~s([data-role="updates-change"]))
      refute has_element?(view, ~s([data-role="updates-held-changes"]))
      refute render(view) =~ "irreversible-migrations list"
    end

    test "held before the watcher has recorded it: the block shows, without a since line", ctx do
      write_status!(ctx.status_path, held_status())
      view = mount_root(ctx)

      assert has_element?(view, ~s(#held))
      refute has_element?(view, ~s([data-role="updates-held-since"]))
    end

    test "U4b: the backup failed: an error line above the block, announced politely", ctx do
      write_status!(ctx.status_path, held_status())
      assert {:opened, _} = sweep!(days_ago(2))

      write_status!(
        ctx.status_path,
        held_status(%{
          "last_result" => "refused",
          "last_request" => %{
            "request_id" => "r1",
            "result" => "refused",
            "reason" => "dump_failed"
          }
        })
      )

      assert {:changed, _} = sweep!()
      view = mount_root(ctx)

      assert text(view, ~s([data-role="updates-fault"].text-error)) ==
               "The backup didn't finish, so the update wasn't started. Your install is unchanged."

      assert text(view, ~s([aria-live="polite"][data-role="updates-announce"])) == "Backup failed"
      assert auto_line(view) == "Auto-update: On · Waiting for you"
      assert has_element?(view, ~s(#held button[data-role="updates-update-now"]))
      refute_bare_on!(view)
    end

    test "U5: the update didn't finish, with no claim that anything was restored", ctx do
      write_status!(ctx.status_path, held_status())
      assert {:opened, _} = sweep!(days_ago(2))
      write_status!(ctx.status_path, held_status(%{"last_result" => "failed_rollback_blocked"}))
      view = mount_root(ctx)

      assert text(view, ~s([data-role="updates-fault"].text-error)) == "The update didn't finish."
      refute render(view) =~ "restored"
      assert text(view, ~s([data-role="updates-announce"])) == "Update didn't finish"
      assert auto_line(view) == "Auto-update: On · Waiting for you"
      assert has_element?(view, ~s(#held))
    end

    test "no fault: the live region is present and silent", ctx do
      write_status!(ctx.status_path, held_status())
      view = mount_root(ctx)
      assert text(view, ~s([data-role="updates-announce"])) == ""
    end

    test "a non-root admin is still sent away while an update is held", ctx do
      write_status!(ctx.status_path, held_status())
      user = root_admin!()
      demote!(user)

      assert {:error, {_, %{to: to}}} = ctx.conn |> conn_for(user) |> live(~p"/admin/updates")
      assert to in ["/admin", "/access-denied?module=admin"]
    end

    # Task 01a25c59 stage 3: a run that refused the download below the
    # free-disk floor.
    test "low_disk renders its pill and keeps the held block", ctx do
      write_status!(ctx.status_path, held_status())
      assert {:opened, _} = sweep!(days_ago(2))

      write_status!(
        ctx.status_path,
        held_status(%{
          "last_result" => "low_disk",
          "disk" => %{
            "free_bytes" => 1_073_741_824,
            "floor_bytes" => 4_294_967_296,
            "low" => true
          }
        })
      )

      view = mount_root(ctx)

      assert has_element?(
               view,
               ~s([data-role="updates-last-result"][data-result="low_disk"] .text-warning),
               "not enough free disk to download the update"
             )

      assert has_element?(view, ~s(#held[data-role="updates-held"]))
    end

    test "the 5 s refresh moves held to up to date without a remount", ctx do
      write_status!(ctx.status_path, held_status())
      assert {:opened, _} = sweep!(days_ago(3))
      view = mount_root(ctx)
      pid = view.pid
      assert has_element?(view, ~s(#held))

      # The hold row is still open (the watcher has not swept yet); the
      # status alone takes the block away.
      write_status!(ctx.status_path, %{"last_result" => "ok"})
      send(view.pid, :refresh)

      assert view.pid == pid
      assert Process.alive?(pid)
      assert Holds.current() != nil
      refute has_element?(view, ~s(#held))
      assert auto_line(view) == "Auto-update: On · Up to date"
      assert has_element?(view, ~s{button[data-role="updates-update-now"]:not([data-confirm])})
    end
  end

  defp demote!(user) do
    from(m in OrgMembership, where: m.user_id == ^user.id)
    |> Repo.update_all(set: [role: "member"])
  end
end
