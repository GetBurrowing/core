defmodule Platform.Accounts do
  import Ecto.Query

  require Logger

  alias Ecto.Multi
  alias Platform.Accounts.ThemePreference
  alias Platform.Accounts.User
  alias Platform.BackgroundSweep
  alias Platform.Repo
  alias Platform.SignInAdmin.IdentityDeletion
  alias Platform.Tenancy

  @doc """
  Fetch a user by id with `:org_memberships` (and the nested `:org`)
  preloaded so the hot authentication path (RequireAuth plug → LV
  on_mount → admin nav gate) gets the user + their membership without
  follow-up DB calls downstream.

  Total: returns `nil` for ANY input that is not an existing user id, and
  never raises. That explicitly includes malformed ids — `"system"`,
  `"system:auto"`, agent slugs, `""`, non-binaries. Those are the majority
  of actor values at agent boundaries (a plan's `approved_by` is routinely
  the literal string `"system:auto"`), so a caller doing the obvious thing —
  "look the actor up; `nil` means not a human" — hits them on the common
  path, not an edge case.

  Before this guard, `Repo.get(User, "system")` raised `Ecto.Query.CastError`:
  `User`'s `@primary_key` is `Platform.Types.UUIDv7`, whose `cast/1` rejects
  any non-36-character binary. See `Platform.UUID` for why the check is a
  length test and not a bare `Ecto.UUID.cast/1`.

  There is deliberately no `get_user!/1`. All 28 call sites on main already
  `case`/`with`/`&&`-match on `nil`; none wants raise-on-malformed.

  See `Platform.Tenancy.load_membership/1` for the pure-function reader
  that consumes the preloaded shape.
  """
  @spec get_user(term()) :: User.t() | nil
  def get_user(id) when is_binary(id) do
    if Platform.UUID.valid?(id) do
      case Repo.get(User, id) do
        nil -> nil
        user -> Repo.preload(user, org_memberships: :org)
      end
    else
      nil
    end
  end

  def get_user(_), do: nil

  @doc """
  A user's display text: their `name` when set, else their `email`, else
  nil (unknown id, malformed id, or neither field set).
  """
  @spec display_name_or_email(term()) :: String.t() | nil
  def display_name_or_email(user_id) do
    case get_user(user_id) do
      %{name: name} when is_binary(name) and name != "" -> name
      %{email: email} when is_binary(email) and email != "" -> email
      _ -> nil
    end
  end

  @doc """
  Whether the given user is a root-org user (gates the Admin slot in the icon-rail
  and the Admin section in the More sheet).

  Stub: returns `true` for every user today. Multi-tenant org membership lives
  on a downstream stack (see TODO below); until that ships, all current Burrow
  users are root-org admins per product decision (design review, 2026-05-18).
  """
  # TODO(MT/RBAC stack 019e3c49-6983-755a-8550-d76ccd680c2c): replace with Platform.Tenancy.root_admin?/1
  # All current users are root-org admins (design review 2026-05-18); stub returns true until MT/RBAC ships.
  def root_user?(_user), do: true

  @doc """
  Return a map of user id => user for the given ids.

  Defaults to `include_archived: false` — archived users (`archived_at`
  IS NOT NULL, task 019f671f Stage 1) are silently dropped from the map.
  Historical-attribution call sites (memory-entry author resolution,
  past-message participant labels) opt in with `include_archived: true`;
  those overrides are enumerated in Stage 2 of the archival plan.
  """
  @spec get_users_map([binary()], keyword()) :: %{binary() => User.t()}
  def get_users_map(ids, opts \\ []) when is_list(ids) do
    include_archived = Keyword.get(opts, :include_archived, false)
    ids = ids |> Enum.reject(&is_nil/1) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      base = from(u in User, where: u.id in ^ids)

      base =
        if include_archived do
          base
        else
          where(base, [u], is_nil(u.archived_at))
        end

      base
      |> Repo.all()
      |> Map.new(&{&1.id, &1})
    end
  end

  @doc """
  List all users, optionally filtered by a search query (name or email).

  Defaults to `include_archived: false` — archived users are excluded so
  active-user pickers (task assignee, DM/group new-conversation, add-participant
  sheet) drop them with no explicit filter. The admin surface
  (`UserAccessLive`, task 019f671f Stage 6) opts in with
  `include_archived: true`.

  `:ids` narrows the list to those user ids (task 01a111bb). It is how
  `Platform.Chat.dm_candidates/3` asks the SAME query about a known set of
  people (recent collaborators, call invitees) instead of a search. The ids
  must already be valid UUIDs; callers guard them.
  """
  @spec list_users(keyword()) :: [User.t()]
  def list_users(opts \\ []) do
    query = Keyword.get(opts, :query)
    include_archived = Keyword.get(opts, :include_archived, false)

    base = from(u in User, order_by: [asc: u.name])

    base =
      case Keyword.get(opts, :ids) do
        ids when is_list(ids) -> where(base, [u], u.id in ^ids)
        _ -> base
      end

    base =
      if include_archived do
        base
      else
        where(base, [u], is_nil(u.archived_at))
      end

    base =
      if query && String.trim(query) != "" do
        pattern = "%#{String.trim(query)}%"
        where(base, [u], ilike(u.name, ^pattern) or ilike(u.email, ^pattern))
      else
        base
      end

    Repo.all(base)
  end

  # ── Soft-archive (task 019f671f Stage 1) ───────────────────────────────
  #
  # Users are never hard-deleted. Archive flips `archived_at` (+ optional
  # actor + reason), which flows through every read path that defaults to
  # `include_archived: false`. Historical attribution (past-authored
  # messages, task `reported_by`, memory-entry authorship) still resolves
  # because the row stays resident and callers can opt in.
  #
  # Auth boundaries close in Stage 5; participant + mention filtering
  # closes in Stage 3. This stage only wires the columns and the API.
  #
  # `get_user/1` is deliberately UNCHANGED — the auth plugs need to look
  # up an archived user to detect and bounce them (Stage 5).

  @doc """
  Soft-archive a user. Idempotent-ish: repeated calls re-stamp
  `archived_at` and (if provided) `archived_by_user_id` / `archived_reason`.

  ## Options

    * `:actor`  — `%User{}` performing the archive; stamped as
      `archived_by_user_id`. Nil (or absent) leaves the FK nil.
    * `:reason` — free-text note surfaced in the admin UI. Optional.

  Returns `{:ok, %User{}}` or `{:error, changeset}`.
  """
  @spec archive_user(User.t(), keyword()) ::
          {:ok, User.t()} | {:error, Ecto.Changeset.t()}
  def archive_user(%User{} = user, opts \\ []) do
    actor = Keyword.get(opts, :actor)
    reason = Keyword.get(opts, :reason)

    attrs = %{
      archived_at: DateTime.utc_now(),
      archived_by_user_id: actor && actor.id,
      archived_reason: reason
    }

    user
    |> User.changeset(attrs)
    |> Repo.update()
  end

  @doc """
  Reverse an archive by clearing all three archive columns. Mirrors
  `Platform.Chat.unarchive_space/2`.

  Refuses a self-deleted user (`deleted_at` set) with `{:error, :deleted}`:
  deletion is irreversible (task 01a1934d stage 2).
  """
  @spec unarchive_user(User.t()) :: {:ok, User.t()} | {:error, :deleted | Ecto.Changeset.t()}
  def unarchive_user(%User{deleted_at: %DateTime{}}), do: {:error, :deleted}

  def unarchive_user(%User{} = user) do
    user
    |> User.changeset(%{
      archived_at: nil,
      archived_by_user_id: nil,
      archived_reason: nil
    })
    |> Repo.update()
  end

  # ── Self-service deletion (task 01a1934d stage 2) ─────────────────────
  #
  # App Store guideline 5.1.1(v). Users are still never hard-deleted (see
  # above): deletion scrubs, archives and revokes, so attribution rows keep
  # resolving to an anonymous "Deleted user". Message content in shared
  # spaces stays; only its authorship is anonymised.

  @deleted_name "Deleted user"

  @doc "The display name a deleted account's row and messages carry."
  @spec deleted_name() :: String.t()
  def deleted_name, do: @deleted_name

  @doc """
  Delete the user's own account, irreversibly. In ONE transaction:

    * refuses `{:error, :sole_admin}` when the user is the only
      non-archived root admin (`install_admins/0`), and `{:error, :deleted}`
      for a row already deleted;
    * scrubs the row: name "Deleted user", email
      `deleted+<id>@deleted.invalid`, no avatar (`:generated`), and
      `oidc_sub` `deleted:<id>`, so a later login with the old sub creates a
      NEW empty user and never finds this one;
    * archives it (reason "self-deleted", by the user) and stamps
      `deleted_at`;
    * revokes every app session, deletes every push device row and every
      unconsumed app login code (`Platform.Mobile.revoke_all_for_user/1`);
    * renames the user's chat participant rows and the author snapshot on
      their messages to "Deleted user" with no avatar. Content stays;
    * removes their email, name, IP address and session id from the audit
      trail (`Platform.Audit.clear_personal_details/2`). When that fails,
      nothing is deleted and the answer is `{:error, :audit_not_cleared}`, so
      the person can try again.

  After the commit, and only when this install manages the bundled
  pocket-id (`Platform.SignInAdmin.Config.enabled?/0`), the identity under
  the OLD sub is deleted (`Platform.SignInAdmin.IdentityDeletion`). A failure
  there does not undo the deletion: the request was stored in the transaction,
  and is repeated until it succeeds.

  `opts` is reserved; nothing reads it yet.
  """
  @spec delete_own_account(User.t(), keyword()) ::
          {:ok, User.t()}
          | {:error,
             :sole_admin | :deleted | :not_found | :audit_not_cleared | Ecto.Changeset.t()}
  def delete_own_account(user, opts \\ [])

  def delete_own_account(%User{id: id}, _opts) do
    if Platform.UUID.valid?(id), do: delete_own_account_tx(id), else: {:error, :not_found}
  end

  defp delete_own_account_tx(id) do
    Repo.transaction(fn ->
      locked = Repo.one(from(u in User, where: u.id == ^id, lock: "FOR UPDATE"))

      cond do
        is_nil(locked) -> Repo.rollback(:not_found)
        locked.deleted_at -> Repo.rollback(:deleted)
        sole_admin?(locked) -> Repo.rollback(:sole_admin)
        true -> delete_locked!(locked)
      end
    end)
    |> case do
      {:ok, {deleted, identity_deletion}} ->
        # The account is gone whatever happens here; the sweeper repeats it.
        if identity_deletion == :pending do
          BackgroundSweep.run(IdentityDeletion, fn -> IdentityDeletion.attempt(deleted.id) end)
        end

        {:ok, deleted}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Whether `user` is the install's only non-archived root admin, the case
  `delete_own_account/2` refuses with `{:error, :sole_admin}`.
  """
  @spec sole_admin?(User.t()) :: boolean()
  def sole_admin?(%User{id: id}), do: match?([%{id: ^id}], install_admins())

  # The audit trail comes first: it reads the whole table, and the person's
  # messages should not stay locked meanwhile.
  defp delete_locked!(%User{} = user) do
    clear_audit_trail!(user)
    identity_deletion = IdentityDeletion.request!(user.id, user.oidc_sub)
    {scrub_and_revoke!(user), identity_deletion}
  end

  defp clear_audit_trail!(%User{id: id, email: email, name: name}) do
    {:ok, _counts} = Platform.Audit.clear_personal_details(id, emails: [email], names: [name])
    :ok
  rescue
    # The name only: a database error's message can carry row values.
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      Logger.error(
        "accounts.delete_own_account.audit_not_cleared suite_user_id=#{id} " <>
          "error=#{inspect(error.__struct__)}"
      )

      Repo.rollback(:audit_not_cleared)
  end

  defp scrub_and_revoke!(%User{id: id} = user) do
    now = DateTime.utc_now()

    changeset =
      user
      |> User.changeset(%{
        name: @deleted_name,
        email: "deleted+#{id}@deleted.invalid",
        avatar_url: nil,
        avatar_source: :generated,
        oidc_sub: "deleted:#{id}",
        archived_at: now,
        archived_by_user_id: id,
        archived_reason: "self-deleted"
      })
      |> Ecto.Changeset.put_change(:deleted_at, now)

    deleted =
      case Repo.update(changeset) do
        {:ok, deleted} -> deleted
        {:error, changeset} -> Repo.rollback(changeset)
      end

    Platform.Mobile.revoke_all_for_user(id)

    from(m in Platform.Chat.Message, where: m.author_user_id == ^id)
    |> Repo.update_all(set: [author_display_name: @deleted_name, author_avatar_url: nil])

    from(p in Platform.Chat.Participant,
      where: p.participant_type == "user" and p.participant_id == ^id
    )
    |> Repo.update_all(set: [display_name: @deleted_name, avatar_url: nil])

    deleted
  end

  @doc """
  The install's root-org admins as `%{id, name}`, earliest membership first.
  Archived users and vendor support users are excluded. The `id` is the user's principal id.

  Order: membership `inserted_at`, then user `inserted_at`, then user id. Never
  by membership id: memberships backfilled in one statement share an
  `inserted_at` and carry random v4 ids, so ordering by that id picked a
  different admin per install (task 01a1f42d). The final user-id key makes the
  order deterministic when two users also share an `inserted_at`; it carries no
  meaning beyond that.
  """
  @spec install_admins() :: [%{id: String.t(), name: String.t()}]
  def install_admins do
    case Tenancy.get_root_org() do
      nil ->
        []

      org ->
        from(m in Platform.Tenancy.OrgMembership,
          join: u in User,
          on: u.id == m.user_id,
          # A vendor support user (task 01a1b362, ADR 0059) holds admin only
          # for a support session and is never the install owner.
          where:
            m.org_id == ^org.id and m.role == "admin" and is_nil(u.archived_at) and
              not u.support_vendor,
          order_by: [asc: m.inserted_at, asc: u.inserted_at, asc: u.id],
          select: %{id: u.id, name: u.name}
        )
        |> Repo.all()
    end
  end

  @doc """
  The install owner: the first of `install_admins/0` (the earliest non-archived
  root-org admin by membership insert time, then user insert time, then user
  id), as `%{id, name}`, or nil when the install has none.

  There is no owner column. FrictionWatch's default recipient and the admin
  tools' audit `owner_id` call it. It does NOT decide who owns the Burrow
  agent: the acting root admin owns the Burrow they create (task 01a19505),
  and Burrow's start-file Owner line names its runtime's `owner_user_id`
  (`Platform.Agents.Burrow.admins_section/1`). Read from the database on every
  call, never cached.
  """
  @spec install_owner() :: %{id: String.t(), name: String.t()} | nil
  def install_owner, do: List.first(install_admins())

  @doc """
  Give an ARCHIVED user a new OIDC identity and unarchive them, in one row
  write: `oidc_sub` becomes `new_sub` and all three archive columns are
  cleared.

  Why it exists: re-inviting a person who was removed from the sign-in
  service (task 01a113ea, `Platform.SignInAdmin`) creates a NEW identity at
  the identity provider, with a new `sub`. Sign-in links a login to a user by
  `oidc_sub` only (`find_or_create_from_oidc/1`), so without this the
  returning person would land on a fresh row and lose the attribution of
  everything they authored. Relinking keeps their Burrow user id, so their
  messages, tasks and files stay theirs.

  Refuses a user that is not archived with `{:error, :not_archived}` and
  writes nothing: moving a live identity is not what this is for. Refuses a
  self-deleted user with `{:error, :deleted}` (task 01a1934d stage 2). A `new_sub`
  already held by another user returns `{:error, changeset}` (the unique
  `oidc_sub` constraint) and leaves the row unchanged.
  """
  @spec relink_oidc_identity(User.t(), String.t()) ::
          {:ok, User.t()} | {:error, :not_archived | :deleted} | {:error, Ecto.Changeset.t()}
  def relink_oidc_identity(%User{deleted_at: %DateTime{}}, new_sub) when is_binary(new_sub),
    do: {:error, :deleted}

  def relink_oidc_identity(%User{archived_at: %DateTime{}} = user, new_sub)
      when is_binary(new_sub) do
    user
    |> User.changeset(%{
      oidc_sub: new_sub,
      archived_at: nil,
      archived_by_user_id: nil,
      archived_reason: nil
    })
    |> Repo.update()
  end

  def relink_oidc_identity(%User{}, new_sub) when is_binary(new_sub),
    do: {:error, :not_archived}

  @doc """
  Record that a sign-in link valid until `expires_at` was minted for `user`
  (task 01a114c1, `Platform.SignInAdmin`). Stores the LATER of the user's
  current `sign_in_link_expires_at` and `expires_at`, so a second, shorter
  link never shortens the window of a longer one still live.

  The stored value is `expires_at` rounded UP to the next whole second, plus
  a 5-second margin (task 01a11503): pocket-id keeps the token alive to a
  later instant than Burrow's own sample, so a truncated or exact copy could
  let Enable through while the token still works.

  `Platform.SignInAdmin.enable/2` refuses while that value is in the future:
  pocket-id has no route to revoke a one-time token, and it restores a token
  a disabled user tried to redeem, so a link minted before a Disable would
  work again the moment the user is enabled. Only the expiry is stored, never
  the link or its code.

  The comparison runs in the database (`GREATEST`, which skips a NULL), so
  a stale `user` struct cannot move the value backwards. Returns
  `{:error, :not_found}` when the row no longer exists.
  """
  # Task 01a11503 (evidence canvas 01a11502-9e61-7001-8992-1be3e31eb59d):
  # a refused redeem restores pocket-id's token to a whole second that can sit
  # after Burrow's truncated copy, so Enable went through while the pre-Disable
  # link still worked. Rounding up closes the sub-second gap; the margin also
  # absorbs clock skew between the Burrow and pocket-id hosts.
  @sign_in_link_expiry_margin_seconds 5

  @spec note_sign_in_link_expiry(User.t(), DateTime.t()) ::
          {:ok, User.t()} | {:error, :not_found}
  def note_sign_in_link_expiry(
        %User{id: id},
        %DateTime{utc_offset: 0, std_offset: 0} = expires_at
      ) do
    # `users.sign_in_link_expires_at` is a UTC `timestamp` column: compare as
    # naive UTC so no session time zone is involved.
    expires_at =
      expires_at
      |> ceil_to_second()
      |> DateTime.add(@sign_in_link_expiry_margin_seconds, :second)
      |> DateTime.to_naive()

    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_naive()

    query =
      from(u in User,
        where: u.id == ^id,
        select: u,
        update: [
          set: [
            sign_in_link_expires_at:
              fragment("GREATEST(?, ?::timestamp)", u.sign_in_link_expires_at, ^expires_at),
            updated_at: ^now
          ]
        ]
      )

    case Repo.update_all(query, []) do
      {1, [user]} -> {:ok, user}
      {0, _} -> {:error, :not_found}
    end
  end

  # Whole-second ceiling: a value already on the second is left alone.
  defp ceil_to_second(%DateTime{microsecond: {0, _}} = at), do: DateTime.truncate(at, :second)

  defp ceil_to_second(%DateTime{} = at),
    do: at |> DateTime.truncate(:second) |> DateTime.add(1, :second)

  @doc """
  Find a user by OIDC `sub`, creating one if missing, or refreshing
  email/name/avatar from the OIDC payload.

  ## Self-healing admin rule (Stage 2) + manual-override overlay (Stage 3)

  Wrapped in `Ecto.Multi` so the user write and the root-org membership
  upsert are atomic:

    * **INSERT**: every new user gets an `org_memberships` row in the
      root org with role derived from
      `Platform.Tenancy.derive_role_from_email/1` (`:admin` for the
      configured `:root_org_admin_email_domain`, `:member` otherwise, and
      `:member` for everyone when no domain is set — except the very
      first membership on an empty root org, which is force-admined; see
      `apply_derived_role/1`'s bootstrap-admin fallback). No lock exists
      yet for a fresh user, so the rule always applies on first INSERT.
    * **UPDATE with email change**: if the email changes AND the new
      email derives `:admin`, promote the user in the root org — UNLESS
      the root-org membership row has `roles_locked_at` set, in which case the
      manual grant wins and the row is left untouched. **No auto-revoke**
      — an admin-domain email changing to another domain leaves the existing role
      untouched. Offboarding is explicitly out of scope (plan Stage 2).
    * **UPDATE without email change**: pure idempotent refresh of
      name/avatar; no membership write.

  Both paths go through `Platform.Tenancy.apply_derived_role/1`, which
  is the lock-aware entry point for the rule.

  See `Platform.Tenancy.derive_role_from_email/1` for the rule and the
  WARNING about alias domains. See `Platform.Tenancy.promote_to_admin/2`
  / `revoke_admin/2` for the manual-override ops API.
  """
  def find_or_create_from_oidc(%{sub: sub, email: email, name: name} = oidc_user)
      when is_binary(sub) and is_binary(email) and is_binary(name) do
    attrs = build_oidc_user_attrs(oidc_user)

    case Repo.get_by(User, oidc_sub: sub) do
      %User{archived_at: %DateTime{}} ->
        # Stage 5: archived users are refused at the OIDC seam. No attrs
        # refresh, no membership sync — the auth boundary decides here
        # so downstream telemetry (`[:platform, :auth, :access_blocked]`)
        # fires from the controller without a stale-but-refreshed row.
        {:error, :user_archived}

      %User{} = existing ->
        update_user_with_membership_sync(existing, attrs)

      nil ->
        insert_user_with_membership(attrs)
    end
  end

  def find_or_create_from_oidc(_attrs), do: {:error, :invalid_oidc_user}

  @doc "Refresh an OIDC game identity without creating or promoting an org membership."
  def find_or_create_game_player(%{sub: sub, email: email, name: name} = oidc_user)
      when is_binary(sub) and is_binary(email) and is_binary(name) do
    attrs = build_oidc_user_attrs(oidc_user)

    case Repo.get_by(User, oidc_sub: sub) do
      %User{archived_at: %DateTime{}} ->
        {:error, :user_archived}

      %User{} = user ->
        user |> User.changeset(refresh_oidc_user_attrs(user, attrs)) |> Repo.update()

      nil ->
        %User{} |> User.changeset(attrs) |> Repo.insert()
    end
  end

  def find_or_create_game_player(_), do: {:error, :invalid_oidc_user}

  # INSERT path: write the user, then upsert a root-org membership at the
  # derived role. Both writes share one transaction.
  defp insert_user_with_membership(attrs) do
    changeset = User.changeset(%User{}, attrs)

    Multi.new()
    |> Multi.insert(:user, changeset)
    |> Multi.run(:membership, fn _repo, %{user: user} ->
      # Fresh user → no row exists yet → no lock to honor. Going through
      # `apply_derived_role/1` (rather than `set_membership_role/3`
      # directly) keeps INSERT and UPDATE paths consistent: both ask the
      # tenancy module for the lock-aware decision.
      Tenancy.apply_derived_role(user)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{user: user}} ->
        {:ok, user}

      {:error, :user, changeset, _changes} ->
        {:error, changeset}

      {:error, :membership, reason, _changes} ->
        {:error, reason}
    end
  end

  # UPDATE path: refresh user fields. If the email actually changed AND
  # the new email derives :admin, promote in the root org. Never auto-revoke.
  defp update_user_with_membership_sync(%User{} = user, attrs) do
    refreshed = refresh_oidc_user_attrs(user, attrs)
    changeset = User.changeset(user, refreshed)

    Multi.new()
    |> Multi.update(:user, changeset)
    |> Multi.run(:membership, fn _repo, %{user: updated} ->
      maybe_promote_on_email_change(user, updated)
    end)
    |> Repo.transaction()
    |> case do
      {:ok, %{user: updated}} -> {:ok, updated}
      {:error, :user, changeset, _changes} -> {:error, changeset}
      {:error, :membership, reason, _changes} -> {:error, reason}
    end
  end

  # Promote only — no auto-revoke. If the email changed and the new
  # email derives :admin, set the root-org membership to :admin VIA the
  # lock-aware `apply_derived_role/1` — which is a no-op if the row is
  # manually locked (Stage 3). Otherwise leave the existing membership
  # row (if any) untouched. Returning `{:ok, :noop}` is harmless inside
  # `Multi.run/3`.
  defp maybe_promote_on_email_change(%User{email: old_email}, %User{email: new_email})
       when old_email == new_email,
       do: {:ok, :noop}

  defp maybe_promote_on_email_change(%User{}, %User{email: new_email} = updated) do
    case Tenancy.derive_role_from_email(new_email) do
      :admin -> Tenancy.apply_derived_role(updated)
      :member -> {:ok, :noop}
    end
  end

  defp build_oidc_user_attrs(attrs) do
    avatar_url =
      attrs
      |> get_attr(:avatar_url)
      |> case do
        nil -> get_attr(attrs, :picture)
        value -> value
      end
      |> normalize_optional_string()

    %{
      oidc_sub: get_attr(attrs, :sub),
      email: get_attr(attrs, :email),
      name: get_attr(attrs, :name),
      avatar_url: avatar_url,
      avatar_source: if(avatar_url, do: :oidc, else: :generated)
    }
  end

  defp refresh_oidc_user_attrs(%User{avatar_source: :local, avatar_url: avatar_url}, attrs) do
    attrs
    |> Map.put(:avatar_url, avatar_url)
    |> Map.put(:avatar_source, :local)
  end

  defp refresh_oidc_user_attrs(%User{} = user, %{avatar_url: nil} = attrs) do
    attrs
    |> Map.put(:avatar_url, user.avatar_url)
    |> Map.put(:avatar_source, user.avatar_source || :generated)
  end

  defp refresh_oidc_user_attrs(%User{}, attrs), do: attrs

  defp get_attr(attrs, key) when is_atom(key) do
    Map.get(attrs, key) || Map.get(attrs, Atom.to_string(key))
  end

  defp normalize_optional_string(value) when is_binary(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_optional_string(_value), do: nil

  # ── User preferences (chat plan v2 Stage 3) ────────────────────────────
  #
  # `users.preferences` is a single JSONB column holding lightweight UI prefs
  # keyed by string. Today's only consumer is the chat rail's
  # `chat_section_order` (drag-reorder of sub-org sections); future stages
  # can share the same column without another migration.
  #
  # `update_user_preference/3` is upsert-semantics: it merges the new key
  # into the existing map and persists. Returns `{:ok, user}` on success;
  # `{:error, :not_found}` when the user_id isn't a real row (anonymous
  # sessions in chat use a generated UUID — Stage 3 callers no-op those).

  @doc """
  Get a user's full preferences map. Returns `%{}` for unknown users so
  callers don't have to nil-guard.
  """
  @spec get_user_preferences(binary()) :: map()
  def get_user_preferences(user_id) when is_binary(user_id) do
    case get_user(user_id) do
      %User{preferences: prefs} when is_map(prefs) -> prefs
      %User{} -> %{}
      nil -> %{}
    end
  end

  def get_user_preferences(_), do: %{}

  @doc """
  Upsert a single preference key on the user. Merges into the existing
  preferences map and persists atomically.

  Accepts the key as atom or string; both round-trip through JSONB as
  string. Callers should pick one convention and stick to it (Stage 3
  uses `:chat_section_order`).

  Returns `{:ok, %User{}}` on success or `{:error, :not_found}` when no
  user with that id exists (anonymous chat sessions use a generated UUID
  that doesn't match any row — Stage 3's `handle_event` no-ops on that).
  """
  @spec update_user_preference(binary(), atom() | String.t(), any()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_user_preference(user_id, key, value) when is_binary(user_id) do
    string_key = to_string(key)

    case get_user(user_id) do
      %User{} = user ->
        next_prefs = Map.put(user.preferences || %{}, string_key, value)

        user
        |> User.changeset(%{preferences: next_prefs})
        |> Repo.update()

      nil ->
        {:error, :not_found}
    end
  end

  @insight_delivery_opt_out_key "insight_delivery_opt_out"

  @doc """
  The `users.preferences` key a person's insight-delivery opt-out is stored
  under (task 01a13867 stage 3). Set it with `update_user_preference/3`.
  """
  @spec insight_delivery_opt_out_key() :: String.t()
  def insight_delivery_opt_out_key, do: @insight_delivery_opt_out_key

  @doc """
  True when the user has opted out of insight delivery: no daily briefing,
  no question, nothing from `Platform.Memory.Insights.Disseminator`. Only a
  literal `true` opts out; an unknown user or a missing key is `false`.
  """
  @spec insight_delivery_opted_out?(binary() | nil) :: boolean()
  def insight_delivery_opted_out?(user_id) when is_binary(user_id) do
    Map.get(get_user_preferences(user_id), @insight_delivery_opt_out_key) == true
  end

  def insight_delivery_opted_out?(_user_id), do: false

  @email_notifications_key "email_notifications"

  @doc """
  The `users.preferences` key a member's meeting-invitation email setting is
  stored under (task 01a1a933 stage 3).
  """
  @spec email_notifications_key() :: String.t()
  def email_notifications_key, do: @email_notifications_key

  @doc """
  True unless the user has turned meeting-invitation emails off. Default ON:
  only a literal `false` opts out; an unknown user or a missing key is
  `true`. Accepts a loaded `%User{}` (no query) or a user id.
  """
  @spec email_notifications?(User.t() | binary() | nil) :: boolean()
  def email_notifications?(%User{preferences: prefs}),
    do: Map.get(prefs || %{}, @email_notifications_key) != false

  def email_notifications?(user_id) when is_binary(user_id) do
    Map.get(get_user_preferences(user_id), @email_notifications_key) != false
  end

  def email_notifications?(_user), do: true

  @doc "Turn meeting-invitation emails on (`true`) or off (`false`) for `user_id`."
  @spec put_email_notifications(binary(), boolean()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def put_email_notifications(user_id, enabled) when is_boolean(enabled) do
    update_user_preference(user_id, @email_notifications_key, enabled)
  end

  # ── Chat: move new messages to the top (task 01a1b6fd stage 1) ─────────

  @float_new_messages_key "chat_float_new_messages"

  @doc """
  The `users.preferences` key the chat list's unread-first setting lives
  under (`PlatformWeb.ChatLive.Partials.ChatList`, `## Order`).
  """
  @spec float_new_messages_key() :: String.t()
  def float_new_messages_key, do: @float_new_messages_key

  @doc """
  True unless the user has turned "Move new messages to the top" off.
  Default ON: only a literal `false` is off; a missing key or an unknown user
  is `true`. Accepts a loaded `%User{}` (no query) or a user id.
  """
  @spec float_new_messages?(User.t() | binary() | nil) :: boolean()
  def float_new_messages?(%User{preferences: prefs}),
    do: Map.get(prefs || %{}, @float_new_messages_key) != false

  def float_new_messages?(user_id) when is_binary(user_id) do
    Map.get(get_user_preferences(user_id), @float_new_messages_key) != false
  end

  def float_new_messages?(_user), do: true

  @doc """
  Turn "Move new messages to the top" on (`true`) or off (`false`).

  Writes the ONE key atomically with `jsonb_set`, never the whole map, so a
  sibling key written concurrently survives (unlike
  `update_user_preference/3`, which reads, modifies and writes the map).
  Then broadcasts `:sidebar_changed` so every open chat session of the user
  re-reads it. Returns `{:ok, user}` or `{:error, :not_found}`.

  Why this does not worsen cross-device sync (backlog 01a1b689-c4c7): that
  ticket is about the LIST keys (`chat_pinned_spaces`, `chat_channel_order`,
  `chat_section_order`), written whole and last-write-wins. A boolean has no
  element-level merge, so the last toggle winning is the correct semantics.
  A single-key `jsonb_set` cannot erase other keys. It adds no list and no
  device-local (localStorage) shadow.
  """
  @spec put_float_new_messages(binary(), boolean()) :: {:ok, User.t()} | {:error, :not_found}
  def put_float_new_messages(user_id, enabled) when is_binary(user_id) and is_boolean(enabled) do
    if Platform.UUID.valid?(user_id) do
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_naive()

      query =
        from(u in User,
          where: u.id == ^user_id,
          select: u,
          update: [
            set: [
              preferences:
                fragment(
                  "jsonb_set(coalesce(?, '{}'::jsonb), '{chat_float_new_messages}', to_jsonb(?::boolean))",
                  u.preferences,
                  ^enabled
                ),
              updated_at: ^now
            ]
          ]
        )

      case Repo.update_all(query, []) do
        {1, [user]} ->
          Platform.Chat.PubSub.broadcast_sidebar_changed(user.id)
          {:ok, user}

        {0, _} ->
          {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  # ── Meetings: ring for meetings I'm invited to (task 01a2805f stage 1) ──

  @meeting_ring_key "meeting_ring"

  @doc """
  The `users.preferences` key the "ring me for meetings I'm invited to"
  setting lives under.
  """
  @spec meeting_ring_key() :: String.t()
  def meeting_ring_key, do: @meeting_ring_key

  @doc """
  True unless the person has turned ringing for meeting starts off.

  Default ON is the owner's decision: only a stored literal `false` is off. A
  missing key, nil, an unknown id, a malformed id and any non-boolean stored
  value all read as `true`. A `%User{}` is read from the struct with no query;
  an id costs one query.

  Read by `Platform.Meetings.Ringing` only. DM calls (`kind: "dm_call"`)
  never read it: a direct call always rings.
  """
  @spec meeting_ring?(User.t() | binary() | nil) :: boolean()
  def meeting_ring?(%User{preferences: prefs}),
    do: Map.get(prefs || %{}, @meeting_ring_key) != false

  def meeting_ring?(user_id) when is_binary(user_id) do
    Map.get(get_user_preferences(user_id), @meeting_ring_key) != false
  end

  def meeting_ring?(_user), do: true

  @doc """
  Turn ringing for meeting starts on (`true`) or off (`false`).

  Writes the ONE key atomically with `jsonb_set`, never the whole map, so a
  sibling key written concurrently survives. Broadcasts nothing: no open
  session renders from this key. Returns `{:ok, user}`; `{:error, :invalid}`
  with nothing written when `enabled` is not a boolean; `{:error, :not_found}`
  when no user has that id (or the id is not a binary UUID).
  """
  @spec put_meeting_ring(binary(), boolean()) ::
          {:ok, User.t()} | {:error, :not_found | :invalid}
  def put_meeting_ring(user_id, enabled) when is_binary(user_id) and is_boolean(enabled) do
    if Platform.UUID.valid?(user_id) do
      now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_naive()

      query =
        from(u in User,
          where: u.id == ^user_id,
          select: u,
          update: [
            set: [
              preferences:
                fragment(
                  "jsonb_set(coalesce(?, '{}'::jsonb), '{meeting_ring}', to_jsonb(?::boolean))",
                  u.preferences,
                  ^enabled
                ),
              updated_at: ^now
            ]
          ]
        )

      case Repo.update_all(query, []) do
        {1, [user]} -> {:ok, user}
        {0, _} -> {:error, :not_found}
      end
    else
      {:error, :not_found}
    end
  end

  def put_meeting_ring(user_id, _enabled) when is_binary(user_id), do: {:error, :invalid}

  def put_meeting_ring(_user_id, _enabled), do: {:error, :not_found}

  # ── Chat: suggest what I'll say next (task 01a2b499) ───────────────────

  @composer_suggestions_key "chat_composer_suggestions"

  @doc """
  The `users.preferences` key the composer's next-message suggestion setting
  lives under (`Platform.Chat.ComposerSuggest`).
  """
  @spec composer_suggestions_key() :: String.t()
  def composer_suggestions_key, do: @composer_suggestions_key

  @doc """
  True unless the person has turned composer suggestions off. Default ON:
  only a stored literal `false` is off; a missing key, an unknown user and
  any non-boolean value read as `true`. A `%User{}` is read with no query.
  """
  @spec composer_suggestions?(User.t() | binary() | nil) :: boolean()
  def composer_suggestions?(%User{preferences: prefs}),
    do: Map.get(prefs || %{}, @composer_suggestions_key) != false

  def composer_suggestions?(user_id) when is_binary(user_id),
    do: Map.get(get_user_preferences(user_id), @composer_suggestions_key) != false

  def composer_suggestions?(_user), do: true

  @doc """
  Turn composer suggestions on (`true`) or off (`false`) for `user_id`,
  through `update_user_preference/3`. Returns `{:ok, user}` or
  `{:error, :not_found}`.
  """
  @spec put_composer_suggestions(binary(), boolean()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def put_composer_suggestions(user_id, enabled)
      when is_binary(user_id) and is_boolean(enabled) do
    update_user_preference(user_id, @composer_suggestions_key, enabled)
  end

  # ── Navigation order (`Platform.Navigation`) ───────────────────────────

  @doc """
  Change a person's stored navigation order (`preferences["nav"]`) with
  their row locked.

  `fun` receives the value stored at this moment (nil when none) and
  returns `{:ok, map}` to store or `{:error, reason}` to store nothing. The
  row is locked for the read and the write (`FOR NO KEY UPDATE`: the lock an
  ordinary update takes, so a new row that references this person, a
  message for example, is not held up), so two calls at the same moment
  run one after the other and the second sees the first's result. Only the
  one key is written (`jsonb_set`), never the whole map, so a sibling key
  written by another session survives.

  Returns `{:ok, user}` with the updated row, `{:error, reason}` from `fun`,
  or `{:error, :not_found}` when no user has that id (or the id is not a
  UUID). Validation of the map's shape is `Platform.Navigation`'s job;
  call this through it.
  """
  @spec update_nav_preference(term(), (term() -> {:ok, map()} | {:error, term()})) ::
          {:ok, User.t()} | {:error, term()}
  def update_nav_preference(user_id, fun) when is_binary(user_id) and is_function(fun, 1) do
    if Platform.UUID.valid?(user_id) do
      Repo.transaction(fn ->
        stored =
          Repo.one(
            from(u in User,
              where: u.id == ^user_id,
              lock: "FOR NO KEY UPDATE",
              select: {u.id, fragment("?->'nav'", u.preferences)}
            )
          )

        case stored do
          nil ->
            Repo.rollback(:not_found)

          {_id, current} ->
            case fun.(current) do
              {:ok, %{} = next} -> write_nav_preference!(user_id, next)
              {:error, reason} -> Repo.rollback(reason)
              _ -> Repo.rollback(:invalid)
            end
        end
      end)
    else
      {:error, :not_found}
    end
  end

  def update_nav_preference(_user_id, _fun), do: {:error, :not_found}

  defp write_nav_preference!(user_id, nav) do
    now = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_naive()

    query =
      from(u in User,
        where: u.id == ^user_id,
        select: u,
        update: [
          set: [
            preferences:
              fragment(
                "jsonb_set(coalesce(?, '{}'::jsonb), '{nav}', ?::jsonb)",
                u.preferences,
                type(^nav, :map)
              ),
            updated_at: ^now
          ]
        ]
      )

    {1, [user]} = Repo.update_all(query, [])
    user
  end

  # ── Tasks project and epic (task 01a161fd stage 2) ─────────────────────
  #
  # Stored as `preferences["tasks_project"] = %{"project_id" => uuid | nil,
  # "epic_id" => uuid | nil}`: the person's last resolved /tasks selection,
  # remembered per user rather than per device. Written only by
  # `PlatformWeb.Tasks.FilterPrefs.sync/1`; a nil project is "All projects".

  @tasks_project_key "tasks_project"

  @doc "The `users.preferences` key the remembered /tasks project lives under."
  @spec tasks_project_pref_key() :: String.t()
  def tasks_project_pref_key, do: @tasks_project_key

  @doc """
  The remembered /tasks selection as `{project_id, epic_id}` (either may be
  nil; `{nil, nil}` is "All projects"), or `nil` when nothing is stored or the
  stored value is malformed. No query: reads the `%User{}`'s preferences.
  """
  @spec tasks_project_pref(User.t() | nil) :: {binary() | nil, binary() | nil} | nil
  def tasks_project_pref(%User{preferences: %{@tasks_project_key => %{} = pref}}) do
    project_id = Map.get(pref, "project_id")
    epic_id = Map.get(pref, "epic_id")

    if (is_binary(project_id) or is_nil(project_id)) and (is_binary(epic_id) or is_nil(epic_id)),
      do: {project_id, epic_id},
      else: nil
  end

  def tasks_project_pref(_user), do: nil

  @doc """
  Remember a /tasks selection for this person, through
  `update_user_preference/3` (which re-reads the row before merging).
  """
  @spec put_tasks_project_pref(binary(), binary() | nil, binary() | nil) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def put_tasks_project_pref(user_id, project_id, epic_id) when is_binary(user_id) do
    update_user_preference(user_id, @tasks_project_key, %{
      "project_id" => project_id,
      "epic_id" => epic_id
    })
  end

  # ── Hidden channels (chat sidebar v3 Stage 1) ──────────────────────────
  #
  # Stored as `preferences["hidden_channel_ids"] = ["<uuid>", ...]`. The
  # render path reads via `get_hidden_channel_ids/1` which wraps the list
  # in a `MapSet` for O(1) row-level lookups in `chat_live`'s section
  # render. Stale ids (channel deleted while still hidden by some user)
  # are tolerated at read time — see `Platform.Chat.HiddenChannels.filter/2`.

  @hidden_channels_key "hidden_channel_ids"

  @doc """
  Returns the user's hidden-channel ids as a `MapSet`. Empty MapSet for
  unknown users or users with no hidden channels.

  MapSet (not List) is intentional so the per-row filter in the sidebar
  render path is O(1) instead of O(n) per section.
  """
  @spec get_hidden_channel_ids(binary() | nil) :: MapSet.t(String.t())
  def get_hidden_channel_ids(user_id) when is_binary(user_id) do
    user_id
    |> get_user_preferences()
    |> Map.get(@hidden_channels_key, [])
    |> List.wrap()
    |> MapSet.new()
  end

  def get_hidden_channel_ids(_), do: MapSet.new()

  @doc """
  Add a channel id to the user's hidden-channel set. Idempotent on
  double-hide (set semantics dedupe).

  Returns `{:ok, %User{}}`, or `{:error, :not_found}` when the user_id
  doesn't match a real row — anonymous chat sessions use a generated UUID,
  callers should treat the not-found case as a silent no-op.
  """
  @spec hide_channel(binary(), binary()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def hide_channel(user_id, space_id) when is_binary(user_id) and is_binary(space_id) do
    next =
      user_id
      |> get_hidden_channel_ids()
      |> MapSet.put(space_id)
      |> MapSet.to_list()

    update_user_preference(user_id, @hidden_channels_key, next)
  end

  def hide_channel(_, _), do: {:error, :not_found}

  @doc """
  Remove a channel id from the user's hidden-channel set. Idempotent on
  unhide of a never-hidden id (set semantics dedupe).

  Same return shape as `hide_channel/2`.
  """
  @spec unhide_channel(binary(), binary()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def unhide_channel(user_id, space_id) when is_binary(user_id) and is_binary(space_id) do
    next =
      user_id
      |> get_hidden_channel_ids()
      |> MapSet.delete(space_id)
      |> MapSet.to_list()

    update_user_preference(user_id, @hidden_channels_key, next)
  end

  def unhide_channel(_, _), do: {:error, :not_found}

  # ── Closed DMs (DM Close action) ───────────────────────────────────────
  #
  # Stored as `preferences["closed_dm_at"] = %{"<space_uuid>" => "<ISO8601>"}`
  # in the same JSONB column as `hidden_channel_ids` and `chat_section_order`.
  #
  # A DM row leaves the rail when its newest activity is not newer than the
  # stored timestamp, and returns on its own the moment a new message lands.
  # That is what removes the need for an undo surface or a hidden-DM list. The
  # comparison lives in `Platform.Chat.ClosedDms.filter/2`.
  #
  # Reads FAIL OPEN. A value that will not parse back into a `DateTime` is
  # dropped, which leaves that conversation visible. Both writers rebuild the
  # stored map from the parsed one, so anything unparsable is also cleaned up
  # on the next write rather than lingering.
  #
  # This is deliberately NOT the hidden-channel store. Hide and Close are two
  # actions with two honest meanings: a channel is a place you may want gone
  # even while it is busy, and a DM is a person.

  @closed_dms_key "closed_dm_at"

  @doc """
  Returns the user's closed DMs as `%{space_id => DateTime}`. Empty map for
  unknown users, users who have closed nothing, and stored values of an
  unexpected shape.

  Entries whose stored timestamp will not parse are dropped, so a corrupted
  value can only ever make a DM visible.
  """
  @spec get_closed_dm_at(binary() | nil) :: %{optional(String.t()) => DateTime.t()}
  def get_closed_dm_at(user_id) when is_binary(user_id) do
    user_id
    |> get_user_preferences()
    |> Map.get(@closed_dms_key)
    |> parse_closed_dm_at()
  end

  def get_closed_dm_at(_), do: %{}

  @doc """
  Record `space_id` as closed for this user, stamped `DateTime.utc_now()`.
  Closing an already-closed DM re-stamps it.

  Returns `{:ok, %User{}}`, or `{:error, :not_found}` when the user_id doesn't
  match a real row. Anonymous chat sessions use a generated UUID, so callers
  should treat the not-found case as a silent no-op.
  """
  @spec close_dm(binary(), binary()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def close_dm(user_id, space_id) when is_binary(user_id) and is_binary(space_id) do
    next =
      user_id
      |> get_closed_dm_at()
      |> Map.put(space_id, DateTime.utc_now())
      |> dump_closed_dm_at()

    update_user_preference(user_id, @closed_dms_key, next)
  end

  def close_dm(_, _), do: {:error, :not_found}

  @doc """
  Drop `space_id` from the user's closed DMs, so the row is visible again
  regardless of activity. Idempotent on a never-closed id.

  Same return shape as `close_dm/2`.
  """
  @spec reopen_dm(binary(), binary()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def reopen_dm(user_id, space_id) when is_binary(user_id) and is_binary(space_id) do
    next =
      user_id
      |> get_closed_dm_at()
      |> Map.delete(space_id)
      |> dump_closed_dm_at()

    update_user_preference(user_id, @closed_dms_key, next)
  end

  def reopen_dm(_, _), do: {:error, :not_found}

  defp parse_closed_dm_at(stored) when is_map(stored) do
    Enum.reduce(stored, %{}, fn {space_id, value}, acc ->
      case parse_closed_at(value) do
        {:ok, at} -> Map.put(acc, space_id, at)
        :error -> acc
      end
    end)
  end

  defp parse_closed_dm_at(_), do: %{}

  defp parse_closed_at(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, at, _utc_offset} -> {:ok, at}
      {:error, _reason} -> :error
    end
  end

  defp parse_closed_at(_), do: :error

  defp dump_closed_dm_at(parsed) do
    Map.new(parsed, fn {space_id, %DateTime{} = at} -> {space_id, DateTime.to_iso8601(at)} end)
  end

  # ── Notification-banner dismissal (task 019ffb7b stage 5) ──────────────
  #
  # Stored as `preferences["notification_banner_dismissed"] = true`. Same
  # column, same read/write helpers as `hidden_channel_ids` above — no new
  # table and no migration: `users.preferences` has been a JSONB column
  # since `20260519134626_add_preferences_to_users`.
  #
  # PERSISTENT, not session-scoped. See the rationale on
  # `PlatformWeb.ChatLive.Partials.notification_banner/1`: one of the two
  # reasons a user dismisses ("I don't want notifications") is permanent, and
  # a per-session flag would re-nag exactly that user on every visit.
  #
  # There is no un-dismiss writer, and that is deliberate rather than
  # unfinished. The banner is a contextual offer; the durable control lives on
  # `/inbox` (`PlatformWeb.Components.NotificationState`), which always renders
  # and never consults this key. A user who changes their mind goes there.

  @notification_banner_dismissed_key "notification_banner_dismissed"

  @doc """
  Whether the user has dismissed the chat notification opt-in banner.

  `false` for unknown users — anonymous chat sessions use a generated UUID
  that matches no row, so they see the offer and their dismissal is a no-op
  for the length of that LiveView.
  """
  @spec notification_banner_dismissed?(binary() | nil) :: boolean()
  def notification_banner_dismissed?(user_id) when is_binary(user_id) do
    user_id
    |> get_user_preferences()
    |> Map.get(@notification_banner_dismissed_key, false) == true
  end

  def notification_banner_dismissed?(_), do: false

  @doc """
  Record that the user dismissed the chat notification opt-in banner.
  Idempotent.

  Returns `{:ok, %User{}}`, or `{:error, :not_found}` when the user_id doesn't
  match a real row — same anonymous-session contract as `hide_channel/2`, and
  callers should treat not-found as a silent no-op.
  """
  @spec dismiss_notification_banner(binary()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def dismiss_notification_banner(user_id) when is_binary(user_id) do
    update_user_preference(user_id, @notification_banner_dismissed_key, true)
  end

  def dismiss_notification_banner(_), do: {:error, :not_found}

  # ── Theme preference (task 01a1557a stage 1) ───────────────────────────
  #
  # Stored as `preferences["theme"] = %{"preset" => id, "mode" => mode}`.
  # Same column and helpers as the notification-banner block above, no
  # migration. The presets and modes live in `Platform.Accounts.ThemePreference`,
  # the one registry later stages read.

  @theme_key "theme"

  @doc """
  The person's theme choice as a full, valid `%{"preset", "mode"}` map.

  Accepts a `%User{}` (read from the struct) or a user id. Returns
  `ThemePreference.default/0` for nil, an unknown id, a user with no stored
  choice, or a stored value that no longer names a registered preset or mode
  (each field falls back independently; see `ThemePreference.normalize/2`).

  A stored org preset (`"org-<uuid>"`, task 01a1557a-fe9b stage 3) is kept
  only while that theme is published and visible to the person: `visible`
  is their visible preset ids, and when it is not given and the stored value
  IS an org preset, it is read from `Platform.Theming.visible_preset_ids/1`
  (one query; none for a registry preset). An unpublished, deleted or no
  longer visible theme reads as the default preset.
  """
  @spec theme_preference(User.t() | binary() | nil, [String.t()] | nil) :: ThemePreference.t()
  def theme_preference(user, visible \\ nil)

  def theme_preference(%User{preferences: prefs} = user, visible) when is_map(prefs) do
    normalize_theme(Map.get(prefs, @theme_key), user.id, visible)
  end

  def theme_preference(%User{}, _visible), do: ThemePreference.default()

  def theme_preference(user_id, visible) when is_binary(user_id) do
    user_id
    |> get_user_preferences()
    |> Map.get(@theme_key)
    |> normalize_theme(user_id, visible)
  end

  def theme_preference(_, _), do: ThemePreference.default()

  defp normalize_theme(stored, user_id, nil) do
    visible =
      if ThemePreference.org_preset?(stored_preset(stored)),
        do: Platform.Theming.visible_preset_ids(%{id: user_id}),
        else: []

    ThemePreference.normalize(stored, visible)
  end

  defp normalize_theme(stored, _user_id, visible) when is_list(visible),
    do: ThemePreference.normalize(stored, visible)

  defp stored_preset(%{} = stored), do: Map.get(stored, "preset", Map.get(stored, :preset))
  defp stored_preset(_), do: nil

  @doc """
  Store the person's theme choice. `attrs` may carry `"preset"`, `"mode"` or
  both (string or atom keys); a field it leaves out keeps its current value.

  Returns `{:ok, %User{}}`; `{:error, :invalid}` with nothing written when a
  preset or mode is not in `ThemePreference`'s registry (or `attrs` carries any
  other key); `{:error, :not_found}` when no user has that id.

  An org preset is accepted only when it names a theme in the person's
  visible published set, read here, at the write, from
  `Platform.Theming.list_published_for_user/1` (via `visible_preset_ids/1`);
  no caller's earlier list is trusted.
  """
  @spec put_theme_preference(User.t() | binary() | nil, map()) ::
          {:ok, User.t()} | {:error, :invalid | :not_found | Ecto.Changeset.t()}
  def put_theme_preference(%User{id: user_id}, attrs), do: put_theme_preference(user_id, attrs)

  def put_theme_preference(user_id, attrs) when is_binary(user_id) do
    case get_user(user_id) do
      %User{} = user ->
        current = Map.get(user.preferences || %{}, @theme_key)
        visible = Platform.Theming.visible_preset_ids(user)

        with {:ok, next} <- ThemePreference.validate(attrs, current, visible) do
          user
          |> User.changeset(%{preferences: Map.put(user.preferences || %{}, @theme_key, next)})
          |> Repo.update()
        end

      nil ->
        {:error, :not_found}
    end
  end

  def put_theme_preference(_, _), do: {:error, :not_found}

  @doc """
  Forget the person's theme choice, so they follow the install default
  (`ThemePreference.default/0`) again (task 01a19555 stage 3). Deletes the
  `"theme"` key, preset and mode together, and nothing else.

  The delete is one atomic `UPDATE users SET preferences = preferences -
  'theme'`, never a read of the whole map followed by a write of it: a
  concurrent write of another key (the notification level or mask names
  from another tab or device) survives.

  Returns `{:ok, %User{}}` (also when nothing was stored) or
  `{:error, :not_found}`.
  """
  @spec clear_theme_preference(User.t() | binary() | nil) ::
          {:ok, User.t()} | {:error, :not_found}
  def clear_theme_preference(%User{id: user_id}), do: clear_theme_preference(user_id)

  def clear_theme_preference(user_id) when is_binary(user_id) do
    case Platform.UUID.cast(user_id) do
      {:ok, id} -> delete_theme_key(id)
      :error -> {:error, :not_found}
    end
  end

  def clear_theme_preference(_), do: {:error, :not_found}

  defp delete_theme_key(user_id) do
    query =
      from(u in User,
        where: u.id == ^user_id,
        select: u,
        update: [
          set: [
            preferences:
              fragment("coalesce(?, '{}'::jsonb) - ?::text", u.preferences, ^@theme_key),
            updated_at: ^NaiveDateTime.utc_now(:second)
          ]
        ]
      )

    case Repo.update_all(query, []) do
      {1, [%User{} = user]} -> {:ok, user}
      {0, _} -> {:error, :not_found}
    end
  end

  @doc """
  Whether the person has a theme choice stored (`users.preferences["theme"]`).
  `false` for nil, an unknown id, or a user who never chose (task 01a19555
  stage 3): the picker offers "Use install default" only when this is true.
  """
  @spec theme_preference_stored?(User.t() | binary() | nil) :: boolean()
  def theme_preference_stored?(%User{preferences: prefs}) when is_map(prefs),
    do: Map.has_key?(prefs, @theme_key)

  def theme_preference_stored?(%User{}), do: false

  def theme_preference_stored?(user_id) when is_binary(user_id),
    do: user_id |> get_user_preferences() |> Map.has_key?(@theme_key)

  def theme_preference_stored?(_), do: false

  # ── Notification level (task 01a1557a-e538 stage 1) ─────────────────────
  #
  # Stored as `preferences["notification_level"]`, in the same JSONB map as
  # the theme above, no migration. Read by `Platform.Push` (the "direct"
  # gate) and `Platform.Chat.AttentionRouter` (the "all" floor).

  @notification_level_key "notification_level"
  @notification_levels ~w(all mentions direct)
  @default_notification_level "mentions"

  @doc "The level a person with no stored choice gets: `\"mentions\"`."
  @spec default_notification_level() :: String.t()
  def default_notification_level, do: @default_notification_level

  @doc """
  The person's notification level: when Burrow may interrupt them with a push.

  | level | label | effect |
  |---|---|---|
  | `"all"` | All messages | every channel message also yields `:all` for you, which pushes while you are not present in that space |
  | `"mentions"` (default) | Mentions and direct messages | today's routing, unchanged |
  | `"direct"` | Only direct mentions | only `chat_mention` pushes. DMs, at-here, task, review, meeting and admission alerts are suppressed. VoIP calls still ring. Inbox rows are unaffected |

  The "all" floor is applied in `Platform.Chat.AttentionRouter`; the
  "direct" gate in `Platform.Push.send_to_user/2` and
  `Platform.Push.send_notification/2`.

  Lenient: nil, an unknown id, a user with no stored level, or a stored value
  that is not a level all read as `"mentions"`. A `%User{}` is read from the
  struct with no query; an id costs one query.
  """
  @spec notification_level(User.t() | binary() | nil) :: String.t()
  def notification_level(%User{preferences: prefs}) when is_map(prefs),
    do: normalize_notification_level(Map.get(prefs, @notification_level_key))

  def notification_level(%User{}), do: @default_notification_level

  def notification_level(user_id) when is_binary(user_id) do
    if Platform.UUID.valid?(user_id) do
      from(u in User,
        where: u.id == ^user_id,
        select: fragment("?->>?", u.preferences, ^@notification_level_key)
      )
      |> Repo.one()
      |> normalize_notification_level()
    else
      @default_notification_level
    end
  end

  def notification_level(_), do: @default_notification_level

  @doc """
  Store the person's notification level: `"all"`, `"mentions"` or `"direct"`.

  Strict: returns `{:ok, %User{}}`; `{:error, :invalid}` with nothing written
  when `level` is not a level; `{:error, :not_found}` when no user has that id.
  Every other preference key (the theme included) is kept.
  """
  @spec put_notification_level(User.t() | binary() | nil, term()) ::
          {:ok, User.t()} | {:error, :invalid | :not_found | Ecto.Changeset.t()}
  def put_notification_level(%User{id: user_id}, level),
    do: put_notification_level(user_id, level)

  def put_notification_level(user_id, level) when is_binary(user_id) do
    if level in @notification_levels do
      update_user_preference(user_id, @notification_level_key, level)
    else
      {:error, :invalid}
    end
  end

  def put_notification_level(_, _), do: {:error, :not_found}

  @doc """
  The stored notification level of each of `user_ids`, in ONE query.

  Returns `%{user_id => level}` holding ONLY users with a valid stored level;
  callers default every other id to `default_notification_level/0`. Invalid
  ids are dropped before the query; an empty list costs no query.
  """
  @spec notification_levels([binary()]) :: %{binary() => String.t()}
  def notification_levels(user_ids) when is_list(user_ids) do
    ids = user_ids |> Enum.filter(&(is_binary(&1) and Platform.UUID.valid?(&1))) |> Enum.uniq()

    if ids == [] do
      %{}
    else
      from(u in User,
        where: u.id in ^ids,
        where:
          fragment("?->>?", u.preferences, ^@notification_level_key) in ^@notification_levels,
        select: {u.id, fragment("?->>?", u.preferences, ^@notification_level_key)}
      )
      |> Repo.all()
      |> Map.new()
    end
  end

  defp normalize_notification_level(level) when level in @notification_levels, do: level
  defp normalize_notification_level(_), do: @default_notification_level

  # ── Mask names (task 01a1557a-e538 stage 2) ─────────────────────────────
  #
  # Stored as `preferences["mask_names_until"]`, an ISO8601 UTC instant, in
  # the same JSONB map as the theme and the notification level.

  @mask_names_key "mask_names_until"
  @mask_names_ttl_seconds 12 * 60 * 60

  @doc """
  Whether screen-share name masking is on for this person at `now`.

  Masking is a per-user preference with a 12-hour expiry: turning it on
  stores `now + 12h` under `preferences["mask_names_until"]`, and the person
  is masked while that instant is in the future. The product owner approved the 12-hour,
  cross-device scope on 2026-10-21: "12 hour cross-device is fine". The
  expiry keeps task 01a00c66's next-morning rule: a mask set for one call is
  gone by the next morning, so nobody returns to a rail whose orgs appear to
  be missing.

  Every masking LiveView (ChatLive, and TasksLive through
  `PlatformWeb.Tasks.MaskHooks`) seeds `:mask_names?` from this on mount.
  The state follows the person across their own devices; nothing is
  broadcast, so a LiveView already open elsewhere picks a change up at its
  next mount. Another user is never affected.

  Lenient: nil, a user with no stored value, an unparseable value or a past
  instant all read as `false`. Reads the `%User{}`'s preferences, so a mount
  costs no query.
  """
  @spec mask_names?(User.t() | nil, DateTime.t()) :: boolean()
  def mask_names?(user, now \\ DateTime.utc_now())

  def mask_names?(user, %DateTime{} = now) do
    case mask_names_until(user) do
      %DateTime{} = until -> DateTime.compare(until, now) == :gt
      nil -> false
    end
  end

  @doc """
  The stored end of this person's mask (`mask_names_until`) as a UTC
  `DateTime`, or nil when there is none or it does not parse. It can be in
  the past; `mask_names?/2` decides whether it is still on. Settings reads it
  to say when masking ends. No query: reads the `%User{}`'s preferences.
  """
  @spec mask_names_until(User.t() | nil) :: DateTime.t() | nil
  def mask_names_until(%User{preferences: prefs}) when is_map(prefs) do
    with value when is_binary(value) <- Map.get(prefs, @mask_names_key),
         {:ok, until, _offset} <- DateTime.from_iso8601(value) do
      until
    else
      _ -> nil
    end
  end

  def mask_names_until(_user), do: nil

  @doc """
  Turn screen-share name masking on (`now + 12h`) or off (the key is deleted)
  for this person. THE one write path for the mask state. The web layer
  reaches it only through `PlatformWeb.ShellLive.put_mask_names/2`, which
  ChatLive's and TasksLive's `toggle_mask_names` handlers, SettingsLive's
  `set_mask_names` and the shell's own `toggle_mask_names` clause call.

  Returns `{:ok, %User{}}`, or `{:error, :not_found}` when no user has that id
  (anonymous sessions use a generated id): nothing is written and the caller
  keeps its own assign. Every other preference key is kept.
  """
  @spec put_mask_names(User.t() | binary() | nil, boolean(), DateTime.t()) ::
          {:ok, User.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def put_mask_names(user, on?, now \\ DateTime.utc_now())

  def put_mask_names(%User{id: user_id}, on?, now), do: put_mask_names(user_id, on?, now)

  def put_mask_names(user_id, on?, %DateTime{} = now)
      when is_binary(user_id) and is_boolean(on?) do
    case get_user(user_id) do
      %User{} = user ->
        prefs = user.preferences || %{}

        next =
          if on? do
            until =
              now |> DateTime.add(@mask_names_ttl_seconds, :second) |> DateTime.truncate(:second)

            Map.put(prefs, @mask_names_key, DateTime.to_iso8601(until))
          else
            Map.delete(prefs, @mask_names_key)
          end

        user
        |> User.changeset(%{preferences: next})
        |> Repo.update()

      nil ->
        {:error, :not_found}
    end
  end

  def put_mask_names(_user, _on?, _now), do: {:error, :not_found}
end
