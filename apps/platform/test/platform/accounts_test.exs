defmodule Platform.AccountsTest do
  @moduledoc """
  Covers the Stage 2 self-healing email-domain admin rule wired into
  `Platform.Accounts.find_or_create_from_oidc/1`.

  The hook fires on:

    * **INSERT** — every new user gets an `org_memberships` row in Acme
      with role derived from `Platform.Tenancy.derive_role_from_email/1`.
    * **email-change UPDATE** — if a user's email refreshes to an Acme
      address, they auto-promote to admin. There is **no auto-revoke**;
      offboarding is explicitly out of scope per the plan.

  Tenancy-level rule semantics (anchoring, case-insensitivity, idempotent
  upsert) live in `Platform.TenancyTest`; this file exercises only the
  Accounts-side wiring.
  """

  use Platform.DataCase, async: true

  alias Platform.Accounts
  alias Platform.Repo
  alias Platform.Tenancy
  alias Platform.Tenancy.OrgMembership

  # ── Helpers ──────────────────────────────────────────────────────────

  defp acme_role(user) do
    acme = Tenancy.get_org_by_slug!("acme")

    Repo.one(
      from(m in OrgMembership,
        where: m.user_id == ^user.id and m.org_id == ^acme.id,
        select: m.role
      )
    )
  end

  defp acme_membership_count(user) do
    acme = Tenancy.get_org_by_slug!("acme")

    Repo.aggregate(
      from(m in OrgMembership, where: m.user_id == ^user.id and m.org_id == ^acme.id),
      :count,
      :id
    )
  end

  defp oidc_attrs(overrides) do
    n = System.unique_integer([:positive])

    Map.merge(
      %{
        sub: "accounts-oidc-#{n}",
        email: "accounts-#{n}@example.com",
        name: "Accounts Test #{n}"
      },
      overrides
    )
  end

  # `apply_derived_role/1`'s bootstrap-admin fallback (task 01a068f6 stage
  # 1) force-admins the FIRST-EVER membership on an empty root org,
  # regardless of the domain rule. This file is specifically about the
  # DOMAIN rule wiring (see moduledoc), not that fallback — it has its own
  # dedicated, isolated coverage in `tenancy_test.exs`. Seed an unrelated
  # membership first so Acme is never empty in a test's sandboxed
  # transaction and the fallback never fires here.
  defp seed_bystander_acme_membership! do
    acme = Tenancy.get_org_by_slug!("acme")
    n = System.unique_integer([:positive])

    bystander =
      %Accounts.User{}
      |> Accounts.User.changeset(%{
        email: "bystander-#{n}@example.com",
        name: "Bystander #{n}",
        oidc_sub: "oidc-bystander-#{n}"
      })
      |> Repo.insert!()

    %OrgMembership{}
    |> OrgMembership.changeset(%{user_id: bystander.id, org_id: acme.id, role: "member"})
    |> Repo.insert!()

    :ok
  end

  # ── INSERT hook ──────────────────────────────────────────────────────

  describe "find_or_create_from_oidc/1 — INSERT hook" do
    setup do
      seed_bystander_acme_membership!()
    end

    test "a brand-new @acme.test signup gets an Acme admin membership" do
      attrs = oidc_attrs(%{email: "newhire@acme.test"})
      assert {:ok, user} = Accounts.find_or_create_from_oidc(attrs)

      assert acme_role(user) == "admin"
      assert acme_membership_count(user) == 1
      assert Tenancy.root_admin?(user)
    end

    test "a brand-new @gmail.com signup gets an Acme member membership" do
      attrs = oidc_attrs(%{email: "external@gmail.com"})
      assert {:ok, user} = Accounts.find_or_create_from_oidc(attrs)

      assert acme_role(user) == "member"
      assert acme_membership_count(user) == 1
      refute Tenancy.root_admin?(user)
    end

    test "the case-insensitive rule applies on insert" do
      attrs = oidc_attrs(%{email: "Mixed-Case@ACME.TEST"})
      assert {:ok, user} = Accounts.find_or_create_from_oidc(attrs)
      assert acme_role(user) == "admin"
    end

    test "subdomain spoofs do NOT receive admin on insert" do
      attrs = oidc_attrs(%{email: "subdomain@us.acme.test"})
      assert {:ok, user} = Accounts.find_or_create_from_oidc(attrs)
      assert acme_role(user) == "member"
      refute Tenancy.root_admin?(user)
    end
  end

  # ── UPDATE / email-change hook ───────────────────────────────────────

  describe "find_or_create_from_oidc/1 — email-change hook" do
    setup do
      seed_bystander_acme_membership!()
    end

    test "an existing member changing email to @acme.test is promoted to admin" do
      sub = "promo-sub-#{System.unique_integer([:positive])}"

      {:ok, user} =
        Accounts.find_or_create_from_oidc(%{
          sub: sub,
          email: "alice@gmail.com",
          name: "Alice"
        })

      assert acme_role(user) == "member"

      {:ok, promoted} =
        Accounts.find_or_create_from_oidc(%{
          sub: sub,
          email: "alice@acme.test",
          name: "Alice"
        })

      assert promoted.id == user.id
      assert promoted.email == "alice@acme.test"
      assert acme_role(promoted) == "admin"
      assert acme_membership_count(promoted) == 1
      assert Tenancy.root_admin?(promoted)
    end

    test "an existing admin (Acme email) changing email to @gmail.com STAYS admin" do
      # DELIBERATE: offboarding is out of scope per plan Stage 2. The
      # hook is promote-only; an Acme email changing to non-Acme MUST
      # NOT auto-revoke admin. Stripping a departed employee is a
      # separate operation (planned for a later stage).
      sub = "offboard-sub-#{System.unique_integer([:positive])}"

      {:ok, acme_user} =
        Accounts.find_or_create_from_oidc(%{
          sub: sub,
          email: "bob@acme.test",
          name: "Bob"
        })

      assert acme_role(acme_user) == "admin"

      {:ok, after_change} =
        Accounts.find_or_create_from_oidc(%{
          sub: sub,
          email: "bob@gmail.com",
          name: "Bob"
        })

      assert after_change.id == acme_user.id
      assert after_change.email == "bob@gmail.com"
      # Role is preserved — no auto-revoke.
      assert acme_role(after_change) == "admin"
      assert acme_membership_count(after_change) == 1
    end

    test "an existing user whose email does NOT change is unaffected by the hook" do
      sub = "noop-sub-#{System.unique_integer([:positive])}"
      email = "carol@gmail.com"

      {:ok, user} =
        Accounts.find_or_create_from_oidc(%{sub: sub, email: email, name: "Carol"})

      assert acme_role(user) == "member"

      # Name refresh, same email — hook is a no-op.
      {:ok, refreshed} =
        Accounts.find_or_create_from_oidc(%{sub: sub, email: email, name: "Carol Renamed"})

      assert refreshed.id == user.id
      assert refreshed.name == "Carol Renamed"
      assert acme_role(refreshed) == "member"
      assert acme_membership_count(refreshed) == 1
    end

    test "a member changing email to another non-Acme address is NOT auto-promoted" do
      sub = "lateral-sub-#{System.unique_integer([:positive])}"

      {:ok, user} =
        Accounts.find_or_create_from_oidc(%{
          sub: sub,
          email: "dave@gmail.com",
          name: "Dave"
        })

      assert acme_role(user) == "member"

      {:ok, refreshed} =
        Accounts.find_or_create_from_oidc(%{
          sub: sub,
          email: "dave@yahoo.com",
          name: "Dave"
        })

      assert refreshed.email == "dave@yahoo.com"
      assert acme_role(refreshed) == "member"
    end
  end

  # ── Soft-archive (task 019f671f Stage 1) ──────────────────────────────

  describe "archive_user/2 + unarchive_user/1" do
    setup do
      {:ok, target} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "target@example.com"}))

      {:ok, actor} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "actor@acme.test"}))

      %{target: target, actor: actor}
    end

    test "archive_user/2 stamps archived_at (no actor, no reason)", %{target: target} do
      assert is_nil(target.archived_at)
      assert {:ok, archived} = Accounts.archive_user(target)
      refute is_nil(archived.archived_at)
      assert is_nil(archived.archived_by_user_id)
      assert is_nil(archived.archived_reason)
    end

    test "archive_user/2 with :actor stamps archived_by_user_id", %{target: target, actor: actor} do
      assert {:ok, archived} = Accounts.archive_user(target, actor: actor)
      assert archived.archived_by_user_id == actor.id
    end

    test "archive_user/2 with :reason stamps archived_reason", %{target: target} do
      assert {:ok, archived} = Accounts.archive_user(target, reason: "left the company")
      assert archived.archived_reason == "left the company"
    end

    test "archive_user/2 with actor + reason stamps both", %{target: target, actor: actor} do
      assert {:ok, archived} = Accounts.archive_user(target, actor: actor, reason: "offboard")
      refute is_nil(archived.archived_at)
      assert archived.archived_by_user_id == actor.id
      assert archived.archived_reason == "offboard"
    end

    test "unarchive_user/1 clears all three columns", %{target: target, actor: actor} do
      {:ok, archived} = Accounts.archive_user(target, actor: actor, reason: "test")

      assert {:ok, restored} = Accounts.unarchive_user(archived)

      assert is_nil(restored.archived_at)
      assert is_nil(restored.archived_by_user_id)
      assert is_nil(restored.archived_reason)
    end

    test "archive/unarchive round-trip preserves other fields", %{target: target, actor: actor} do
      original_email = target.email

      {:ok, archived} = Accounts.archive_user(target, actor: actor)
      {:ok, restored} = Accounts.unarchive_user(archived)

      assert restored.id == target.id
      assert restored.email == original_email
      assert restored.name == target.name
    end
  end

  describe "list_users/1 include_archived option" do
    setup do
      {:ok, active} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "active@example.com"}))

      {:ok, archived_user} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "archived@example.com"}))

      {:ok, archived_user} = Accounts.archive_user(archived_user)

      %{active: active, archived_user: archived_user}
    end

    test "defaults to excluding archived users", %{
      active: active,
      archived_user: archived_user
    } do
      ids = Accounts.list_users() |> Enum.map(& &1.id)
      assert active.id in ids
      refute archived_user.id in ids
    end

    test "include_archived: true includes archived users", %{
      active: active,
      archived_user: archived_user
    } do
      ids = Accounts.list_users(include_archived: true) |> Enum.map(& &1.id)
      assert active.id in ids
      assert archived_user.id in ids
    end

    test "query filter composes with archived filter by default", %{
      archived_user: archived_user
    } do
      # Even if the query would match, archived rows are dropped by default.
      ids = Accounts.list_users(query: "archived@example.com") |> Enum.map(& &1.id)
      refute archived_user.id in ids
    end

    test "query filter + include_archived: true returns matching archived rows", %{
      archived_user: archived_user
    } do
      ids =
        Accounts.list_users(query: "archived@example.com", include_archived: true)
        |> Enum.map(& &1.id)

      assert archived_user.id in ids
    end
  end

  describe "get_users_map/2 include_archived option" do
    setup do
      {:ok, active} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "map-active@example.com"}))

      {:ok, archived_user} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "map-archived@example.com"}))

      {:ok, archived_user} = Accounts.archive_user(archived_user)

      %{active: active, archived_user: archived_user}
    end

    test "get_users_map/1 defaults to dropping archived rows", %{
      active: active,
      archived_user: archived_user
    } do
      result = Accounts.get_users_map([active.id, archived_user.id])
      assert Map.has_key?(result, active.id)
      refute Map.has_key?(result, archived_user.id)
    end

    test "get_users_map/2 with include_archived: true returns archived rows", %{
      active: active,
      archived_user: archived_user
    } do
      result =
        Accounts.get_users_map([active.id, archived_user.id], include_archived: true)

      assert Map.has_key?(result, active.id)
      assert Map.has_key?(result, archived_user.id)
    end

    test "get_users_map/1 handles archived-only id list by returning empty map", %{
      archived_user: archived_user
    } do
      assert Accounts.get_users_map([archived_user.id]) == %{}
    end

    test "get_users_map/1 for empty list is empty map (regression guard)" do
      assert Accounts.get_users_map([]) == %{}
    end
  end

  describe "find_or_create_from_oidc/1 — archived user (Stage 5)" do
    test "returns {:error, :user_archived} for a sub whose user is archived, no mutation" do
      attrs = oidc_attrs(%{email: "archived-oidc@example.com"})

      {:ok, user} = Accounts.find_or_create_from_oidc(attrs)
      {:ok, archived} = Accounts.archive_user(user)

      snapshot = %{
        email: archived.email,
        name: archived.name,
        avatar_url: archived.avatar_url,
        archived_at: archived.archived_at
      }

      # Simulate a re-login attempt with a fresh (would-be-refreshed)
      # name + avatar payload from the OIDC provider.
      relogin_attrs = %{
        sub: user.oidc_sub,
        email: archived.email,
        name: "Renamed Post-Archive",
        avatar_url: "https://issuer.example.com/new-avatar-post-archive.png"
      }

      assert {:error, :user_archived} =
               Accounts.find_or_create_from_oidc(relogin_attrs)

      # Row is untouched — nothing on the archived user got refreshed.
      reloaded = Repo.get!(Platform.Accounts.User, user.id)
      assert reloaded.email == snapshot.email
      assert reloaded.name == snapshot.name
      assert reloaded.avatar_url == snapshot.avatar_url
      assert reloaded.archived_at == snapshot.archived_at
    end
  end

  describe "get_user/1 (unchanged by archival)" do
    # get_user/1 is deliberately NOT filtered by archived_at — Stage 5's
    # auth plugs need to look up the archived user in order to bounce it.
    # This test locks that behavior in.
    test "returns archived user unchanged" do
      {:ok, user} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "auth-lookup@example.com"}))

      {:ok, archived} = Accounts.archive_user(user)

      fetched = Accounts.get_user(archived.id)
      assert fetched.id == archived.id
      refute is_nil(fetched.archived_at)
    end
  end

  describe "get_user/1 totality" do
    # `get_user/1` promises `User.t() | nil` and is named like a total
    # function. Before the `Platform.UUID.valid?/1` guard it raised
    # `Ecto.Query.CastError` on every non-UUID id, because `User`'s
    # `@primary_key` is `Platform.Types.UUIDv7` and its `cast/1` rejects
    # any non-36-character binary.
    #
    # WHICH OF THESE CASES ARE LOAD-BEARING. Reverting the guard fails
    # EXACTLY the malformed-id assertions below while
    # "returns nil for a valid but absent UUID" still PASSES. That
    # asymmetry is what makes this block non-vacuous: a suite written with
    # only the valid-but-absent UUID is fully green against the bug.
    #
    # `"higginshigginsxx"` is 16 characters and is the subtlest case —
    # `Ecto.UUID.cast/1` ACCEPTS a raw 16-byte binary (it hex-encodes it),
    # so a cast-only guard lets it through and `Repo` raises anyway. Do
    # not prune it as a duplicate of `"higgins"`; it is the only input
    # here that discriminates between the correct predicate and the
    # obvious-but-wrong one. See `Platform.UUID`'s moduledoc.

    test "returns nil for the actor sentinel \"system\"" do
      assert Accounts.get_user("system") == nil
    end

    test "returns nil for the qualified actor sentinel \"system:auto\"" do
      assert Accounts.get_user("system:auto") == nil
    end

    test "returns nil for an agent slug" do
      assert Accounts.get_user("higgins") == nil
    end

    test "returns nil for a 16-character slug that Ecto.UUID.cast/1 would accept" do
      # Guards the cast/dump gap: cast/1 hex-encodes this into a UUID,
      # dump/1 rejects it, so a bare-cast guard still raises inside Repo.
      assert {:ok, _} = Ecto.UUID.cast("higginshigginsxx")
      assert Accounts.get_user("higginshigginsxx") == nil
    end

    test "returns nil for the empty string" do
      assert Accounts.get_user("") == nil
    end

    test "returns nil for a valid but absent UUID" do
      assert Accounts.get_user(Platform.Types.UUIDv7.generate()) == nil
    end

    test "returns nil for non-binary ids" do
      assert Accounts.get_user(nil) == nil
      assert Accounts.get_user(:system) == nil
      assert Accounts.get_user(42) == nil
    end

    # "Total" must not degrade into "always nil" — these two lock in that
    # the guard made the function total by CASTING, not by short-circuiting.
    test "still returns the user for a real id" do
      {:ok, user} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "totality@example.com"}))

      assert %Platform.Accounts.User{} = fetched = Accounts.get_user(user.id)
      assert fetched.id == user.id
    end

    test "still preloads org_memberships and the nested org for a real id" do
      {:ok, user} =
        Accounts.find_or_create_from_oidc(oidc_attrs(%{email: "totality-preload@example.com"}))

      fetched = Accounts.get_user(user.id)

      refute match?(%Ecto.Association.NotLoaded{}, fetched.org_memberships)
      assert [membership | _] = fetched.org_memberships
      refute match?(%Ecto.Association.NotLoaded{}, membership.org)
      assert membership.org.slug == "acme"
    end
  end

  # ── relink_oidc_identity/2 (task 01a113ea stage 2) ───────────────────

  describe "relink_oidc_identity/2" do
    setup do
      seed_bystander_acme_membership!()
    end

    test "relinks an archived user to a new sub and unarchives them; a login with the new sub finds the same row" do
      attrs = oidc_attrs(%{email: "relink-me@example.com"})
      {:ok, user} = Accounts.find_or_create_from_oidc(attrs)
      {:ok, archived} = Accounts.archive_user(user, reason: "sign-in removed")
      new_sub = "relinked-#{System.unique_integer([:positive])}"

      assert {:ok, relinked} = Accounts.relink_oidc_identity(archived, new_sub)

      assert relinked.id == user.id
      assert relinked.oidc_sub == new_sub
      assert is_nil(relinked.archived_at)
      assert is_nil(relinked.archived_by_user_id)
      assert is_nil(relinked.archived_reason)

      count_before = Repo.aggregate(Accounts.User, :count)

      assert {:ok, logged_in} =
               Accounts.find_or_create_from_oidc(%{
                 sub: new_sub,
                 email: attrs.email,
                 name: attrs.name
               })

      assert logged_in.id == user.id
      assert Repo.aggregate(Accounts.User, :count) == count_before

      # The old sub no longer reaches the row.
      assert {:ok, other} =
               Accounts.find_or_create_from_oidc(%{attrs | email: "old-sub@example.com"})

      refute other.id == user.id
    end

    test "refuses a user that is not archived and writes nothing" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))
      before = Repo.get!(Accounts.User, user.id)

      assert {:error, :not_archived} = Accounts.relink_oidc_identity(user, "never-applied")

      assert Repo.get!(Accounts.User, user.id) == before
    end

    test "a sub already held by another user returns a changeset and leaves the row unchanged" do
      {:ok, holder} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))
      {:ok, archived} = Accounts.archive_user(user, reason: "sign-in removed")
      before = Repo.get!(Accounts.User, user.id)

      assert {:error, %Ecto.Changeset{} = changeset} =
               Accounts.relink_oidc_identity(archived, holder.oidc_sub)

      assert {_, [constraint: :unique, constraint_name: _]} = changeset.errors[:oidc_sub]
      assert Repo.get!(Accounts.User, user.id) == before
    end
  end

  # ── note_sign_in_link_expiry/2 (task 01a114c1 stage 1) ───────────────

  describe "note_sign_in_link_expiry/2" do
    setup do
      seed_bystander_acme_membership!()
    end

    @earlier ~U[2030-01-01 12:00:00Z]
    @later ~U[2030-01-01 12:30:00Z]
    # What each is stored as: already whole seconds, so only the 5 s margin
    # is added (task 01a11503).
    @earlier_stored ~U[2030-01-01 12:00:05Z]
    @later_stored ~U[2030-01-01 12:30:05Z]

    test "stores the first value on a user with none" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))
      assert is_nil(user.sign_in_link_expires_at)

      assert {:ok, noted} = Accounts.note_sign_in_link_expiry(user, @earlier)
      assert noted.sign_in_link_expires_at == @earlier_stored
      assert Repo.get!(Accounts.User, user.id).sign_in_link_expires_at == @earlier_stored
    end

    test "earlier then later keeps the later" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))

      {:ok, user} = Accounts.note_sign_in_link_expiry(user, @earlier)
      assert {:ok, noted} = Accounts.note_sign_in_link_expiry(user, @later)

      assert noted.sign_in_link_expires_at == @later_stored
      assert Repo.get!(Accounts.User, user.id).sign_in_link_expires_at == @later_stored
    end

    test "later then earlier keeps the later, even through a stale struct" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))

      {:ok, noted} = Accounts.note_sign_in_link_expiry(user, @later)
      assert noted.sign_in_link_expires_at == @later_stored

      # `user` still carries nil: the comparison must use the stored value.
      assert {:ok, again} = Accounts.note_sign_in_link_expiry(user, @earlier)
      assert again.sign_in_link_expires_at == @later_stored
      assert Repo.get!(Accounts.User, user.id).sign_in_link_expires_at == @later_stored
    end

    # Task 01a11503: the ticket's evidence. Truncating stored :18, before the
    # token pocket-id restored to :19 had expired.
    test "a sub-second expiry is rounded UP to the next second, plus 5 s" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))

      assert {:ok, noted} =
               Accounts.note_sign_in_link_expiry(user, ~U[2026-10-07 06:42:18.608Z])

      assert noted.sign_in_link_expires_at == ~U[2026-10-07 06:42:24Z]
      assert Repo.get!(Accounts.User, user.id).sign_in_link_expires_at == ~U[2026-10-07 06:42:24Z]
    end

    test "a whole-second expiry is not bumped by the rounding, only by the 5 s" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))

      assert {:ok, noted} = Accounts.note_sign_in_link_expiry(user, ~U[2026-10-07 06:42:18Z])

      assert noted.sign_in_link_expires_at == ~U[2026-10-07 06:42:23Z]
      assert Repo.get!(Accounts.User, user.id).sign_in_link_expires_at == ~U[2026-10-07 06:42:23Z]
    end

    test "GREATEST compares the rounded values" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))

      {:ok, _} = Accounts.note_sign_in_link_expiry(user, ~U[2026-10-07 06:42:18.608Z])
      assert {:ok, same} = Accounts.note_sign_in_link_expiry(user, ~U[2026-10-07 06:42:18.200Z])
      assert same.sign_in_link_expires_at == ~U[2026-10-07 06:42:24Z]

      assert {:ok, moved} = Accounts.note_sign_in_link_expiry(user, ~U[2026-10-07 06:42:19.001Z])
      assert moved.sign_in_link_expires_at == ~U[2026-10-07 06:42:25Z]
      assert Repo.get!(Accounts.User, user.id).sign_in_link_expires_at == ~U[2026-10-07 06:42:25Z]
    end

    test "a user row that no longer exists is :not_found" do
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))
      Repo.delete_all(from(m in OrgMembership, where: m.user_id == ^user.id))
      Repo.delete!(user)

      assert {:error, :not_found} = Accounts.note_sign_in_link_expiry(user, @later)
    end
  end

  # Task 01a1f42d stage 3. The production shape that broke the old order:
  # every root-org membership backfilled in one statement, so all share an
  # `inserted_at`, with random v4 membership ids. Ordering by membership id
  # then picked whichever admin's random id sorted first.
  describe "install_admins/0 and install_owner/0 — backfilled memberships" do
    defp backfilled_user!(label, inserted_at, archived? \\ false) do
      n = System.unique_integer([:positive])

      Repo.insert!(%Accounts.User{
        email: "backfill-#{label}-#{n}@example.com",
        name: "Backfill #{label} #{n}",
        oidc_sub: "oidc-backfill-#{label}-#{n}",
        inserted_at: inserted_at,
        updated_at: inserted_at,
        archived_at: if(archived?, do: DateTime.utc_now())
      })
    end

    defp backfilled_membership!(user, role, id_suffix) do
      id = "00000000-0000-4000-8000-" <> String.pad_leading("#{id_suffix}", 12, "0")

      Repo.insert!(%OrgMembership{
        id: id,
        user_id: user.id,
        org_id: Tenancy.get_org_by_slug!("acme").id,
        role: role
      })

      id
    end

    setup do
      # User insert times: the oldest admin is created first; the demoted
      # member and the archived former admin are older still, so only the
      # role and archive filters keep them out.
      demoted = backfilled_user!("demoted", ~N[2019-01-01 00:00:00])
      archived = backfilled_user!("archived-admin", ~N[2019-02-01 00:00:00], true)
      oldest_admin = backfilled_user!("oldest-admin", ~N[2020-01-01 00:00:00])
      middle_admin = backfilled_user!("middle-admin", ~N[2021-01-01 00:00:00])
      newest_admin = backfilled_user!("newest-admin", ~N[2022-01-01 00:00:00])
      member_a = backfilled_user!("member-a", ~N[2023-01-01 00:00:00])
      member_b = backfilled_user!("member-b", ~N[2023-02-01 00:00:00])

      # Membership ids: the archived former admin's sorts lowest overall, and
      # among the live admins the NEWEST admin's sorts lowest and the oldest
      # admin's highest — the reverse of the intended order.
      ids = [
        backfilled_membership!(archived, "admin", 1),
        backfilled_membership!(newest_admin, "admin", 2),
        # Demoted from admin: the row is a member row now.
        backfilled_membership!(demoted, "member", 3),
        backfilled_membership!(member_a, "member", 4),
        backfilled_membership!(middle_admin, "admin", 5),
        backfilled_membership!(member_b, "member", 6),
        backfilled_membership!(oldest_admin, "admin", 7)
      ]

      # One instant for all seven memberships, earlier than any other row in
      # the sandbox, so these memberships are the earliest in the root org.
      {7, _} =
        Repo.update_all(
          from(m in OrgMembership,
            where: m.id in type(^ids, {:array, Platform.Types.UUIDv7}),
            update: [
              set: [
                inserted_at: fragment("'2000-01-01 00:00:00'::timestamp"),
                updated_at: fragment("'2000-01-01 00:00:00'::timestamp")
              ]
            ]
          ),
          []
        )

      %{
        ids: ids,
        oldest_admin: oldest_admin,
        middle_admin: middle_admin,
        newest_admin: newest_admin,
        archived: archived,
        demoted: demoted
      }
    end

    test "the shape holds: seven memberships share one inserted_at", %{ids: ids} do
      stamps =
        Repo.all(
          from(m in OrgMembership,
            where: m.id in type(^ids, {:array, Platform.Types.UUIDv7}),
            select: m.inserted_at
          )
        )

      assert length(stamps) == 7
      assert stamps |> Enum.uniq() |> length() == 1
    end

    test "install_owner/0 is the oldest non-archived admin by user inserted_at", ctx do
      assert Accounts.install_owner().id == ctx.oldest_admin.id

      ordered = Accounts.install_admins() |> Enum.map(& &1.id) |> Enum.take(3)
      assert ordered == [ctx.oldest_admin.id, ctx.middle_admin.id, ctx.newest_admin.id]

      admin_ids = Enum.map(Accounts.install_admins(), & &1.id)
      refute ctx.archived.id in admin_ids
      refute ctx.demoted.id in admin_ids
    end

    test "the result is the same on every call", ctx do
      for _ <- 1..5, do: assert(Accounts.install_owner().id == ctx.oldest_admin.id)
    end
  end

  # ── Self-service deletion (task 01a1934d stage 2) ────────────────────

  describe "delete_own_account/2" do
    alias Platform.Chat
    alias Platform.Chat.Message
    alias Platform.Chat.Participant
    alias Platform.Mobile
    alias Platform.Mobile.ApnsDevice
    alias Platform.Mobile.ApnsVoipDevice
    alias Platform.Mobile.AppLoginCode
    alias Platform.Mobile.AppSession
    alias Platform.Mobile.FcmDevice

    setup do
      seed_bystander_acme_membership!()
      {:ok, user} = Accounts.find_or_create_from_oidc(oidc_attrs(%{name: "Dana Delete"}))
      %{user: user}
    end

    defp pkce_pair do
      verifier = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
      {verifier, :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)}
    end

    defp app_session!(user) do
      {verifier, challenge} = pkce_pair()
      {:ok, code} = Mobile.issue_exchange_code(user, challenge)

      {:ok, result} =
        Mobile.exchange_code(code, verifier, %{
          app_install_id: "install-del",
          device_name: "Phone"
        })

      result
    end

    defp authored!(user) do
      {:ok, space} =
        Chat.create_space(%{
          name: "Deletion",
          slug: "deletion-#{System.unique_integer([:positive])}",
          kind: "channel"
        })

      {:ok, participant} =
        Chat.add_participant(space.id, %{
          participant_type: "user",
          participant_id: user.id,
          display_name: user.name,
          avatar_url: "https://avatars.example/dana.png",
          joined_at: DateTime.utc_now()
        })

      message =
        %Message{}
        |> Message.changeset(%{
          space_id: space.id,
          participant_id: participant.id,
          content_type: "text",
          content: "kept after deletion",
          author_user_id: user.id,
          author_display_name: user.name,
          author_avatar_url: "https://avatars.example/dana.png"
        })
        |> Repo.insert!()

      {participant, message}
    end

    test "scrubs the row's PII, archives it and stamps deleted_at", %{user: user} do
      {:ok, user} =
        user
        |> Accounts.User.changeset(%{avatar_url: "https://a.example/x.png", avatar_source: :oidc})
        |> Repo.update()

      assert {:ok, deleted} = Accounts.delete_own_account(user)

      row = Repo.reload!(deleted)
      assert row.id == user.id
      assert row.name == "Deleted user"
      assert row.email == "deleted+#{user.id}@deleted.invalid"
      assert is_nil(row.avatar_url)
      assert row.avatar_source == :generated
      assert row.oidc_sub == "deleted:#{user.id}"
      assert %DateTime{} = row.deleted_at
      assert %DateTime{} = row.archived_at
      assert row.archived_reason == "self-deleted"
      assert row.archived_by_user_id == user.id
      refute row.email =~ user.email
    end

    test "anonymises chat authorship and keeps message content", %{user: user} do
      {participant, message} = authored!(user)

      assert {:ok, _} = Accounts.delete_own_account(user)

      kept = Repo.get!(Message, message.id)
      assert kept.content == "kept after deletion"
      assert kept.author_user_id == user.id
      assert kept.author_display_name == "Deleted user"
      assert is_nil(kept.author_avatar_url)

      renamed = Repo.get!(Participant, participant.id)
      assert renamed.display_name == "Deleted user"
      assert is_nil(renamed.avatar_url)
    end

    test "revokes every app session and deletes devices and unconsumed codes", %{user: user} do
      %{token: token, session: session, handoff_code: handoff} = app_session!(user)

      {:ok, _} =
        Mobile.register_device(session, %{
          "token" => String.duplicate("de1e", 16),
          "environment" => "sandbox",
          "bundle_id" => "com.kobo-ai.burrow",
          "app_install_id" => "install-del"
        })

      {:ok, _} =
        Mobile.register_device(session, %{
          "platform" => "android",
          "token" => "fcmDel:APA91b" <> String.duplicate("Del_T0ken-", 12),
          "package_name" => "com.koboai.burrow",
          "app_install_id" => "install-del"
        })

      # The new store app on the same phone is an install of its own.
      {:ok, _} =
        Mobile.register_device(session, %{
          "platform" => "android",
          "token" => "fcmNew:APA91b" <> String.duplicate("New_T0ken-", 12),
          "package_name" => "ing.getburrow.app",
          "app_install_id" => "install-new"
        })

      {:ok, _} =
        Mobile.register_voip_device(session, %{
          "token" => String.duplicate("401b", 16),
          "environment" => "sandbox",
          "bundle_id" => "com.kobo-ai.burrow",
          "app_install_id" => "install-del"
        })

      {_verifier, challenge} = pkce_pair()
      {:ok, _exchange} = Mobile.issue_exchange_code(user, challenge)
      {:ok, handoff2} = Mobile.issue_handoff_code(session)

      assert {:ok, %Accounts.User{id: live_id}, _} = Mobile.verify_bearer(token)
      assert live_id == user.id

      assert {:ok, _} = Accounts.delete_own_account(user)

      assert %AppSession{revoked_at: %DateTime{}} = Repo.get_by!(AppSession, id: session.id)
      assert :error = Mobile.verify_bearer(token)

      for schema <- [ApnsDevice, FcmDevice, ApnsVoipDevice] do
        assert Repo.aggregate(from(d in schema, where: d.user_id == ^user.id), :count) == 0
      end

      assert Repo.aggregate(
               from(c in AppLoginCode, where: c.user_id == ^user.id and is_nil(c.consumed_at)),
               :count
             ) == 0

      assert {:error, :invalid_code} = Mobile.consume_handoff_code(handoff)
      assert {:error, :invalid_code} = Mobile.consume_handoff_code(handoff2)
    end

    test "is irreversible: unarchive and relink are refused", %{user: user} do
      assert {:ok, deleted} = Accounts.delete_own_account(user)

      assert {:error, :deleted} = Accounts.unarchive_user(deleted)
      assert {:error, :deleted} = Accounts.relink_oidc_identity(deleted, "new-sub-#{user.id}")
      assert {:error, :deleted} = Accounts.delete_own_account(deleted)

      row = Repo.reload!(deleted)
      assert %DateTime{} = row.archived_at
      assert row.oidc_sub == "deleted:#{user.id}"
    end

    test "a later OIDC login with the old sub creates a new, empty user", %{user: user} do
      old_sub = user.oidc_sub
      old_email = user.email
      assert {:ok, _} = Accounts.delete_own_account(user)

      assert {:ok, fresh} =
               Accounts.find_or_create_from_oidc(%{
                 sub: old_sub,
                 email: old_email,
                 name: "Back Again"
               })

      refute fresh.id == user.id
      assert is_nil(fresh.deleted_at)
      assert Repo.reload!(user).name == "Deleted user"
    end

    test "refuses the install's sole admin and writes nothing", %{user: user} do
      {:ok, _} = Tenancy.promote_to_admin(user)
      assert [%{id: id}] = Accounts.install_admins()
      assert id == user.id

      assert Accounts.sole_admin?(user)
      assert {:error, :sole_admin} = Accounts.delete_own_account(user)

      row = Repo.reload!(user)
      assert row.name == user.name
      assert is_nil(row.deleted_at)
      assert is_nil(row.archived_at)
    end

    test "an admin with another admin beside them can delete", %{user: user} do
      {:ok, other} = Accounts.find_or_create_from_oidc(oidc_attrs(%{}))
      {:ok, _} = Tenancy.promote_to_admin(user)
      {:ok, _} = Tenancy.promote_to_admin(other)

      refute Accounts.sole_admin?(user)
      assert {:ok, _} = Accounts.delete_own_account(user)
      assert [%{id: id}] = Accounts.install_admins()
      assert id == other.id
    end
  end
end
