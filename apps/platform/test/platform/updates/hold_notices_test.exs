defmodule Platform.Updates.HoldNoticesTest do
  @moduledoc """
  `Platform.Updates.HoldNotices` (task 01a24683 stage 2), driven through
  `Platform.Updates.HoldWatcher.sweep/1` with the `:status` and `:now` seams:
  one `update_held` Inbox row and one push per root-org admin per held
  release, changed in place as the hold moves; nothing for anyone else.
  """

  # async: false: push is observed through app env (`:notifications_module`).
  use Platform.DataCase, async: false

  import Ecto.Query

  alias Platform.Accounts
  alias Platform.Inbox
  alias Platform.Inbox.Item
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.Org
  alias Platform.Tenancy.OrgMembership
  alias Platform.Updates.Hold
  alias Platform.Updates.HoldNotices
  alias Platform.Updates.HoldWatcher

  @digest_a "ghcr.io/example/core@sha256:" <> String.duplicate("a", 64)
  @digest_b "ghcr.io/example/core@sha256:" <> String.duplicate("b", 64)
  @day1 ~U[2026-11-22 09:00:00.000000Z]
  @day2 ~U[2026-11-23 09:00:00.000000Z]
  @day3 ~U[2026-11-24 09:00:00.000000Z]

  @why "This update waits for an admin because it changes stored data in a way only the backup can reverse."
  @backup_failed "The backup didn't finish, so the update wasn't started. Your install is unchanged. See Updates."

  defmodule Recorder do
    @moduledoc "Records `fan_out_to_user/3` as `{:notif, user_id, payload}`."
    def install(pid), do: :persistent_term.put({__MODULE__, :owner}, pid)

    def fan_out_to_user(user_id, payload, _opts \\ []) do
      case :persistent_term.get({__MODULE__, :owner}, nil) do
        nil -> :ok
        owner -> send(owner, {:notif, user_id, payload})
      end

      :ok
    end
  end

  setup do
    Application.put_env(:platform, :notifications_module, Recorder)
    Recorder.install(self())

    on_exit(fn ->
      Application.delete_env(:platform, :notifications_module)
      :persistent_term.erase({Recorder, :owner})
    end)

    admin1 = admin!("admin1")
    admin2 = admin!("admin2")
    member = member!("member")
    sub_admin = sub_org_admin!("subadmin")

    admin_ids = Enum.map(Accounts.install_admins(), & &1.id)
    # Preconditions: exactly the two root admins are install admins here.
    assert admin1.id in admin_ids and admin2.id in admin_ids
    refute member.id in admin_ids
    refute sub_admin.id in admin_ids

    %{admin1: admin1, admin2: admin2, member: member, sub_admin: sub_admin, admin_ids: admin_ids}
  end

  # ── fixtures ────────────────────────────────────────────────────────────

  defp user!(label) do
    n = System.unique_integer([:positive])

    {:ok, user} =
      Accounts.find_or_create_from_oidc(%{
        sub: "hold-notices-#{label}-#{n}",
        email: "hold-notices-#{label}-#{n}@example.com",
        name: "#{String.capitalize(label)} #{n}"
      })

    user
  end

  defp admin!(label) do
    user = user!(label)
    {:ok, _} = Tenancy.promote_to_admin(user)
    user
  end

  defp member!(label) do
    user = user!(label)
    root = Tenancy.get_root_org()

    case Repo.get_by(OrgMembership, user_id: user.id, org_id: root.id) do
      nil ->
        %OrgMembership{}
        |> OrgMembership.changeset(%{user_id: user.id, org_id: root.id, role: "member"})
        |> Repo.insert!()

      %OrgMembership{role: "member"} = membership ->
        membership
    end

    user
  end

  defp sub_org_admin!(label) do
    user = user!(label)
    n = System.unique_integer([:positive])

    org =
      %Org{}
      |> Org.changeset(%{
        name: "Tenant #{n}",
        slug: "tenant_#{n}",
        parent_org_id: Tenancy.get_root_org().id
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: user.id, org_id: org.id, role: "admin"})
    |> Repo.insert!()

    user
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
        pending_irreversible: ["20261114100000", "20261122120000"],
        last_request: nil,
        error: nil
      },
      overrides
    )
  end

  defp sweep!(overrides, now), do: HoldWatcher.sweep(status: status(overrides), now: now)

  defp rows, do: Repo.all(from(i in Item, where: i.kind == "update_held", order_by: i.id))

  defp rows_for(%Hold{id: id}),
    do: Repo.all(from(i in Item, where: i.source_type == "update_hold" and i.source_id == ^id))

  defp hold!(digest), do: Repo.get_by!(Hold, release_digest: digest)

  defp drain_pushes(acc \\ []) do
    receive do
      {:notif, user_id, payload} -> drain_pushes([{user_id, payload} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  # ── tests ───────────────────────────────────────────────────────────────

  test "three sweeps over the same held status leave one row per root admin and none for anyone else",
       ctx do
    sweep!(%{}, @day1)
    sweep!(%{}, @day2)
    sweep!(%{last_checked_at: "2026-11-24T09:00:00Z"}, @day3)

    rows = rows()
    assert Enum.sort(Enum.map(rows, & &1.user_id)) == Enum.sort(ctx.admin_ids)
    assert length(rows) == length(ctx.admin_ids)

    for other <- [ctx.member, ctx.sub_admin] do
      refute other.id in Enum.map(rows, & &1.user_id)
    end

    hold = hold!(@digest_a)
    assert hold.notified_at == @day1

    for row <- rows do
      assert row.source_id == hold.id
      assert row.source_type == "update_hold"
      assert row.url == "/admin/updates#held"
      assert row.title == "An update is waiting for you"

      assert row.body ==
               @why <>
                 " Burrow backs up the database first. Auto-update is on. Waiting since 22 Nov."
    end
  end

  test "push is sent once per admin across repeated sweeps", ctx do
    for now <- [@day1, @day2, @day3], do: sweep!(%{}, now)

    pushes = drain_pushes()
    assert Enum.sort(Enum.map(pushes, &elem(&1, 0))) == Enum.sort(ctx.admin_ids)
    assert Enum.all?(pushes, fn {_, n} -> n.kind == "update_held" end)
    assert Enum.all?(pushes, fn {_, n} -> n.title == "An update is waiting for you" end)
  end

  test "a new digest replaces the old notice in place and sends one new row each", ctx do
    sweep!(%{}, @day1)
    drain_pushes()
    sweep!(%{available: %{digest: @digest_b}}, @day2)

    old = hold!(@digest_a)
    new = hold!(@digest_b)

    old_rows = rows_for(old)
    assert length(old_rows) == length(ctx.admin_ids)
    assert Enum.all?(old_rows, &(&1.title == "Replaced by a newer update" and is_nil(&1.body)))

    new_rows = rows_for(new)
    assert Enum.sort(Enum.map(new_rows, & &1.user_id)) == Enum.sort(ctx.admin_ids)
    assert Enum.all?(new_rows, &(&1.title == "An update is waiting for you"))
    assert length(rows()) == 2 * length(ctx.admin_ids)

    # One push per admin for the new release, none for the rewrite.
    assert length(drain_pushes()) == length(ctx.admin_ids)
  end

  test "ok rewrites the notice to Updated on <date> without adding rows", ctx do
    sweep!(%{}, @day1)
    count = length(rows())
    drain_pushes()

    sweep!(%{last_result: "ok", available: nil}, @day3)

    assert length(rows()) == count
    assert count == length(ctx.admin_ids)
    assert Enum.all?(rows(), &(&1.title == "Updated on 24 Nov. Nothing more to do."))
    assert drain_pushes() == []
  end

  test "dump_failed puts the backup-failed sentence first; no new rows" do
    sweep!(%{}, @day1)
    count = length(rows())

    sweep!(
      %{last_result: "refused", last_request: %{reason: "dump_failed"}},
      @day2
    )

    assert length(rows()) == count

    for row <- rows() do
      assert row.title == "An update is waiting for you"
      assert String.starts_with?(row.body, @backup_failed <> " " <> @why)
    end
  end

  test "failed_rollback_blocked adds the update-failed sentence without claiming a restore" do
    sweep!(%{}, @day1)
    sweep!(%{last_result: "failed_rollback_blocked"}, @day2)

    for row <- rows() do
      assert String.starts_with?(row.body, "The update didn't finish. See Updates. ")
      refute row.body =~ "restored"
    end
  end

  test "auto_update turning off swaps that sentence in place" do
    sweep!(%{}, @day1)
    sweep!(%{auto_update: false}, @day2)

    for row <- rows() do
      assert row.body =~ "Auto-update is now off."
      refute row.body =~ "Auto-update is on."
      assert row.body =~ "Waiting since 22 Nov."
    end
  end

  test "a dismissed row is rewritten but stays dismissed and unlisted", ctx do
    sweep!(%{}, @day1)
    [row] = Enum.filter(rows(), &(&1.user_id == ctx.admin1.id))
    {:ok, _} = Inbox.dismiss_many(ctx.admin1.id, [row.id])
    dismissed_at = Repo.get!(Item, row.id).dismissed_at
    assert dismissed_at

    sweep!(%{last_result: "ok", available: nil}, @day2)

    after_row = Repo.get!(Item, row.id)
    assert after_row.title == "Updated on 23 Nov. Nothing more to do."
    assert after_row.dismissed_at == dismissed_at
    refute row.id in Enum.map(Repo.all(Inbox.unread_scope(ctx.admin1.id)), & &1.id)
  end

  test "an admin added after the notice went out is not back-filled" do
    sweep!(%{}, @day1)
    late = admin!("late")
    sweep!(%{}, @day2)

    refute late.id in Enum.map(rows(), & &1.user_id)
  end

  test "an open hold opened before any notice is sent by the next sweep, once", ctx do
    # A sweep that recorded the hold and died before sending.
    {:opened, _} =
      Platform.Updates.Holds.observe(status(%{}), @day1)

    assert rows() == []

    sweep!(%{}, @day2)
    sweep!(%{}, @day3)
    assert length(rows()) == length(ctx.admin_ids)
  end

  test "an update_hold row stays in its admin's reachable list", ctx do
    sweep!(%{}, @day1)

    listed =
      ctx.admin1.id
      |> Inbox.reachable_unread_scope(false, Platform.Access.Scope.for_user(ctx.admin1))
      |> Repo.all()

    assert Enum.any?(listed, &(&1.kind == "update_held"))
    assert Inbox.resource_for("update_hold", hold!(@digest_a).id) == nil
  end

  test "kind and source type" do
    assert HoldNotices.kind() == "update_held"
    assert HoldNotices.source_type() == "update_hold"
    assert "update_held" in Item.kinds()
    assert "update_hold" in Item.source_types()
    assert "update_held" in Inbox.push_kinds()
  end
end
