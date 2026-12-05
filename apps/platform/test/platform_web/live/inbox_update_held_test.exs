defmodule PlatformWeb.InboxUpdateHeldTest do
  @moduledoc """
  The held-update notice in the Inbox (task 01a24683 stage 2), on both the
  desktop row (`PlatformWeb.Components.InboxItem`) and the phone row
  (`PlatformWeb.Inbox.InboxList`): the clock in `warning` while the hold is
  open, the fault sentence in `error`, and the Open Updates action only while
  the hold is open.
  """

  use PlatformWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Platform.Accounts
  alias Platform.Tenancy
  alias Platform.Updates.HoldWatcher

  @digest_a "ghcr.io/example/core@sha256:" <> String.duplicate("a", 64)
  @digest_b "ghcr.io/example/core@sha256:" <> String.duplicate("b", 64)
  @day1 ~U[2026-11-22 09:00:00.000000Z]
  @day2 ~U[2026-11-23 09:00:00.000000Z]

  setup do
    n = System.unique_integer([:positive])

    {:ok, admin} =
      Accounts.find_or_create_from_oidc(%{
        sub: "inbox-update-held-#{n}",
        email: "inbox-update-held-#{n}@example.com",
        name: "Admin #{n}"
      })

    {:ok, _} = Tenancy.promote_to_admin(admin)
    %{admin: admin}
  end

  defp status(overrides) do
    Map.merge(
      %{
        channel: "stable",
        auto_update: true,
        last_result: "held_irreversible",
        last_checked_at: "2026-11-22T09:00:00Z",
        deferred_since: nil,
        current: nil,
        available: %{digest: @digest_a},
        last_rollback: nil,
        pending_irreversible: ["20261114100000"],
        last_request: nil,
        error: nil
      },
      overrides
    )
  end

  defp sweep!(overrides, now), do: HoldWatcher.sweep(status: status(overrides), now: now)

  defp inbox(conn, admin) do
    {:ok, _lv, html} = conn |> init_test_session(current_user_id: admin.id) |> live("/inbox")
    LazyHTML.from_fragment(html)
  end

  defp count(doc, selector), do: doc |> LazyHTML.query(selector) |> Enum.count()

  test "an open hold: clock in warning, Open Updates on both rows, no fault", %{
    conn: conn,
    admin: admin
  } do
    sweep!(%{}, @day1)
    doc = inbox(conn, admin)

    # Desktop row and phone row.
    assert count(doc, ~s([data-item-kind="update_held"])) == 2
    assert count(doc, ".hero-clock.text-warning") == 2

    actions = LazyHTML.query(doc, ~s(a[data-role="update-held-open"]))
    assert Enum.count(actions) == 2

    for action <- actions do
      assert LazyHTML.text(action) =~ "Open Updates"

      assert LazyHTML.attribute(action, "aria-label") == [
               "Open Updates to review the waiting update"
             ]

      assert LazyHTML.attribute(action, "href") == ["/admin/updates#held"]
    end

    assert count(doc, ~s([data-role="update-held-fault"])) == 0
    assert LazyHTML.text(doc) =~ "An update is waiting for you"
    assert LazyHTML.text(doc) =~ "Burrow backs up the database first."
    assert LazyHTML.text(doc) =~ "Update waiting"
  end

  test "a failed backup: the sentence carries the error slot and the action stays", %{
    conn: conn,
    admin: admin
  } do
    sweep!(%{}, @day1)
    sweep!(%{last_result: "refused", last_request: %{reason: "dump_failed"}}, @day2)
    doc = inbox(conn, admin)

    faults = LazyHTML.query(doc, ~s([data-role="update-held-fault"]))
    assert Enum.count(faults) == 2
    # Desktop row (base-100 ground): the sentence in the error slot.
    assert count(doc, ~s(#inbox-review-list [data-role="update-held-fault"].text-error)) == 1
    # Phone row (base-200 ground): body text with the error dot, the list's
    # status-dot rule.
    assert count(doc, ~s(#inbox-phone [data-role="update-held-fault-dot"].bg-error)) == 1

    for fault <- faults do
      assert LazyHTML.text(fault) =~
               "The backup didn't finish, so the update wasn't started. Your install is unchanged. See Updates."
    end

    assert count(doc, ~s(a[data-role="update-held-open"])) == 2
  end

  test "a replaced hold drops its action; the newer one keeps it", %{conn: conn, admin: admin} do
    sweep!(%{}, @day1)
    sweep!(%{available: %{digest: @digest_b}}, @day2)
    doc = inbox(conn, admin)

    assert count(doc, ~s([data-item-kind="update_held"])) == 4
    assert LazyHTML.text(doc) =~ "Replaced by a newer update"
    # One open hold, rendered on two surfaces.
    assert count(doc, ~s(a[data-role="update-held-open"])) == 2
    assert count(doc, ".hero-clock.text-warning") == 2
  end

  test "an applied hold reads Updated on <date> with no action and no warning clock", %{
    conn: conn,
    admin: admin
  } do
    sweep!(%{}, @day1)
    sweep!(%{last_result: "ok", available: nil}, @day2)
    doc = inbox(conn, admin)

    assert LazyHTML.text(doc) =~ "Updated on 23 Nov. Nothing more to do."
    assert count(doc, ~s(a[data-role="update-held-open"])) == 0
    assert count(doc, ".hero-clock.text-warning") == 0
    assert count(doc, ".hero-clock") == 2
  end

  test "a root member's Inbox shows none of it", %{conn: conn} do
    sweep!(%{}, @day1)
    n = System.unique_integer([:positive])

    {:ok, member} =
      Accounts.find_or_create_from_oidc(%{
        sub: "inbox-update-held-member-#{n}",
        email: "inbox-update-held-member-#{n}@example.com",
        name: "Member #{n}"
      })

    doc = inbox(conn, member)
    assert count(doc, ~s([data-item-kind="update_held"])) == 0
  end
end
