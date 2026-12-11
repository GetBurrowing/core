defmodule Platform.Tenancy do
  @moduledoc """
  Context module for the MT/RBAC foundation — orgs, memberships, and the
  pure-function scope display helpers used by UI surfaces.

  Lands stack member 1 of the MT/RBAC foundation per Plan 1 v3
  (task 019e3c49-c1b1-75f1-9f61-e62877ef1641). Subsequent stack members
  layer on `effective_value/3` resolution, MCP tools, and UI surfaces.

  ## Why `Platform.Tenancy` and not `Platform.Orgs`?

  The `Platform.Org` namespace is the legacy single-org memory / context
  system (`Platform.Org.Context`, `Platform.Org.WikiJournalEntry`, etc.). To
  avoid name collision and to make the multi-tenant intent clear in the
  call sites that adopt it, the multi-tenant API lives under
  `Platform.Tenancy.*`.

  ## Two-tier hierarchy

    * Root org — `parent_org_id IS NULL`. Exactly one row, enforced
      at the DB level via a partial unique index.
    * Tenant orgs (Initech, Vandelay-Ind, Globex, Hooli, future tenants) —
      `parent_org_id` references the root.

  ## Scope display helpers

  Every scope colour and label comes from the `orgs` ROW: `color_hue`,
  `color_chroma`, `color_lightness` and `name`. There is no compiled list of
  org slugs anywhere in this module (task 01a14dd9 stage 2). The colour
  reaches the page through `PlatformWeb.Components.ScopeColorStyles`, keyed
  on a `data-scope` attribute carrying the slug as stored, and the label is
  the row's `name`. Adding a tenant is a row, never a deploy.

    * `scope_slug_entries/1` and `scope_color_entries/1` — the rows a page
      needs colours and labels for.
    * `css_slug/1` — the CSS-token form (`_` -> `-`) a chat section's
      `color` stores.
    * `scope_token_index/1` — that token -> the org entry behind it, for
      every org passed in, archived ones included.
    * `scope_palette/0,1` — the chat recolor palette.

  ## Email-domain admin rule (Stage 2 self-healing hook)

  `derive_role_from_email/1` is the single source of truth for the
  email-domain admin rule. The Stage 1 migration backfilled existing
  users; the Stage 2 hook in `Platform.Accounts.find_or_create_from_oidc/1`
  re-evaluates the rule on every user INSERT and on every email-change
  UPDATE so new root-org hires auto-inherit `:admin` without re-running the
  migration.

  The domain is configuration, not a literal (task 01a081c2 stage 2,
  renamed from `:admin_email_domain` to `:root_org_admin_email_domain` in
  task 01a068f6 stage 1 to drop the config.exs-level install default that
  survived that first fix). `config :platform, :root_org_admin_email_domain`
  plus `derive_role_from_email/1` are together the SINGLE SOURCE OF TRUTH
  for the rule; read the key via `root_org_admin_email_domain/0` and never
  re-hardcode a domain here. Setting `ROOT_ORG_ADMIN_EMAIL_DOMAIN=""` on an
  install disables auto-admin outright.

  > NOTHING IS LEFT IN LOCKSTEP WITH THE MIGRATION. The SQL in
  > the `priv/repo/migrations/20260519160000_*` email-domain backfill
  > is frozen install-specific history: a one-time backfill that has already
  > run everywhere, recorded in `schema_migrations` by version number only,
  > never by content. Do NOT "fix" it to match this function. Editing its
  > body changes what a future fresh `mix ecto.migrate` runs while leaving
  > the recorded history untouched, and on a fresh database it matches zero
  > rows anyway because it runs before any user exists. Reading application
  > config from a migration would bake one install's configuration into
  > another install's schema history.

  Contractors temporarily on an admin-domain address should be denylisted
  via the `roles_locked_at` column (Stage 3 of this task).

  ## Manual-override overlay (Stage 3)

  When `roles_locked_at` is non-nil on a membership row, the Stage 2
  self-healing hook treats that row as **manually managed** and does
  NOT re-evaluate the email-domain rule. Use `promote_to_admin/2` /
  `revoke_admin/2` to set the lock; clearing the lock requires a
  deliberate ops action (not exposed in this stage).

  The lock-aware entry point that the accounts hook calls is
  `apply_derived_role/1` — it consults `roles_locked_at` BEFORE
  delegating to `set_membership_role/3`. `set_membership_role/3` itself
  remains an unconditional setter, used by `promote_to_admin/2` and
  `revoke_admin/2` to forcibly set both the role and the lock.

  ## Audit pipeline

  Every `promote_to_admin/2` and `revoke_admin/2` call emits a
  `:telemetry` event `[:platform, :tenancy, :role_change]` which is
  bridged to the canonical audit store by `Platform.Audit.TelemetryHandler`.
  Subscribers can listen on `Platform.Audit.subscribe/1` (default topic
  `"audit:all"`) or on `"audit:platform.tenancy.role_change"`.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Repo
  alias Platform.Tenancy.ExternalDmAllowlistEntry
  alias Platform.Tenancy.Org
  alias Platform.Tenancy.OrgGroupClaim
  alias Platform.Tenancy.OrgMembership

  # ── Org finders ───────────────────────────────────────────────────────

  @doc "Fetch an org by id, raising on not found."
  @spec get_org!(binary()) :: Org.t() | no_return()
  def get_org!(id) do
    # Bang twin of get_org/1: documented contract is `Ecto.NoResultsError`, so
    # a malformed id raises THAT rather than `Ecto.Query.CastError`.
    if Platform.UUID.valid?(id) do
      Repo.get!(Org, id)
    else
      raise Ecto.NoResultsError, queryable: Org
    end
  end

  @doc "Fetch an org by id. Returns `nil` if not found."
  @spec get_org(binary()) :: Org.t() | nil
  def get_org(id) when is_binary(id) do
    # Reached with caller-supplied org ids from lifecycle_actions.ex:165,
    # recovery_live.ex and chat_live.ex. Malformed folds into the existing nil.
    if Platform.UUID.valid?(id), do: Repo.get(Org, id), else: nil
  end

  def get_org(_), do: nil

  @doc """
  Fetch the LIVE (non-archived) orgs named by `ids`, as an `id => %Org{}` map
  (task 019ff7ff stage 3).

  One query for a whole batch — the external-login queue resolves every row's
  group-claim suggestion through this instead of an `get_org/1` per row.

  An id that names no org, or an org whose `archived_at` is set (archived or
  deletion-scheduled — `Lifecycle` stamps both), is simply ABSENT from the
  result. That absence is what lets a caller degrade a dangling suggestion to
  `nil` rather than render a broken option. Malformed ids are dropped before
  the query, so a junk string folds into the same absence instead of raising
  `Ecto.Query.CastError`.
  """
  @spec live_orgs_by_id([binary()]) :: %{binary() => Org.t()}
  def live_orgs_by_id(ids) when is_list(ids) do
    ids
    |> Enum.filter(&(is_binary(&1) and Platform.UUID.valid?(&1)))
    |> Enum.uniq()
    |> case do
      [] ->
        %{}

      valid ->
        Org
        |> where([o], o.id in ^valid and is_nil(o.archived_at))
        |> Repo.all()
        |> Map.new(&{&1.id, &1})
    end
  end

  @doc """
  The slug of this install's root org — the org a write lands in when the
  caller named none.

  Resolution order, with NO literal default anywhere in the code:

    1. `config :platform, :root_org_slug` when it is set and non-blank
       (`config/runtime.exs` sets it from `ROOT_ORG_SLUG`). A blank value is
       treated as unset.
    2. Otherwise the slug of the structural root, `get_root_org/0`
       (`parent_org_id IS NULL`).
    3. Otherwise `nil` — a database nobody has seeded yet has no root.

  Until task 01a116de this defaulted to a hard-coded client slug, so on a
  fresh install whose root is seeded `root` it named an org that did not
  exist, and its callers treated the real root as a tenant.

  Read at RUNTIME via `Application.get_env/2`, never `compile_env/3`: the
  released image auto-updates from `:latest` and would otherwise ship whatever
  config.exs held at build time, and tests could not override the key per case.
  The config read is an ETS lookup, but step 2 is a DB query, so a render path
  should resolve this once (into an assign) rather than per row.
  """
  @spec root_org_slug() :: String.t() | nil
  def root_org_slug do
    case Application.get_env(:platform, :root_org_slug) do
      slug when is_binary(slug) ->
        if String.trim(slug) == "", do: root_org_slug_from_db(), else: slug

      _ ->
        root_org_slug_from_db()
    end
  end

  defp root_org_slug_from_db do
    case get_root_org() do
      %Org{slug: slug} -> slug
      nil -> nil
    end
  end

  @doc "Fetch an org by slug. Returns `nil` if not found."
  @spec get_org_by_slug(String.t()) :: Org.t() | nil
  def get_org_by_slug(slug) when is_binary(slug), do: Repo.get_by(Org, slug: slug)

  @doc "Fetch an org by slug, raising on not found."
  @spec get_org_by_slug!(String.t()) :: Org.t() | no_return()
  def get_org_by_slug!(slug) when is_binary(slug), do: Repo.get_by!(Org, slug: slug)

  @doc """
  Fetch this install's root org — the one org with `parent_org_id IS NULL`.

  Structural, not slug-based: `root_org_slug/0` (and every call site that
  resolves the root org through `get_org_by_slug(root_org_slug())`) still
  requires an operator to know and configure that slug for their install.
  This function needs nothing configured — the root org is definitionally
  the one with no parent, enforced by the `orgs_single_root` DB-level
  partial unique index (see `20260519143600_create_orgs.exs`), so at most
  one row can ever match.

  Returns `nil` when zero orgs match (a boot-time race before the seed
  migration has run, or a from-scratch DB nobody has seeded yet) — every
  existing `get_org_by_slug(root_org_slug())` call site this replaces
  already treats "not found" as `nil`, so callers keep the same shape.

  Raises if MORE than one org matches. That should be structurally
  impossible given the unique index, so more than one row is real data
  corruption, not a normal boot state — silently picking one of them would
  hide that rather than surface it.
  """
  @spec get_root_org() :: Org.t() | nil
  def get_root_org do
    case Repo.all(from(o in Org, where: is_nil(o.parent_org_id))) do
      [] ->
        nil

      [org] ->
        org

      orgs ->
        ids = Enum.map_join(orgs, ", ", & &1.id)

        raise "Platform.Tenancy.get_root_org/0: found #{length(orgs)} orgs with " <>
                "parent_org_id IS NULL (#{ids}) — expected at most one. The DB-level " <>
                "partial unique index should prevent this; this is data corruption."
    end
  end

  @doc "List every org (root + tenants)."
  @spec list_orgs() :: [Org.t()]
  def list_orgs, do: Repo.all(Org)

  @doc """
  List tenant orgs (excludes the root). Ordered by slug for stable display.
  """
  @spec list_tenants() :: [Org.t()]
  def list_tenants do
    Org
    |> where([o], not is_nil(o.parent_org_id))
    |> order_by([o], asc: o.slug)
    |> Repo.all()
  end

  @doc """
  List every active org, UNSCOPED: the root org plus every tenant
  whose `archived_at` is `nil`, in canonical tenant-priority order (the
  root first — see `sort_by_tenant_priority/2`).

  > #### This read has no viewer {: .error}
  >
  > It returns every non-archived org in the deployment regardless of who
  > is asking, so it is for lifecycle and data callers only. **Any
  > user-facing surface that renders org names — chips, section headers,
  > pickers — must use `list_active_tenants_for_user/1` instead.** An
  > unscoped read behind a rendered name discloses the existence and name
  > of orgs the viewer has no membership in. The `_unscoped` suffix is
  > deliberate and there is no shim under the old bare name: a viewer-less
  > caller should fail to compile, not quietly leak.

  Deletion-scheduled tenants are excluded too: scheduling also stamps
  `archived_at` (see `Platform.Tenancy.Lifecycle.schedule_org_deletion/2`),
  so the single `is_nil(archived_at)` filter hides both the archived and
  the pending-deletion states.

  The root org can never be archived — `Lifecycle` refuses it with
  `{:error, :not_deletable}` — so the root is always present.

  > #### Returned slugs are NOT limited to the seeded five {: .warning}
  >
  > This returns EVERY non-archived org, including tenants created at
  > runtime. `Org.changeset/2` accepts any slug matching
  > `^[a-z][a-z0-9_-]*$` and the query above filters only on `archived_at`,
  > so a returned slug may be arbitrary user input.
  >
  > Callers must therefore NOT assume a returned slug is known at compile
  > time (no compiled list of org slugs exists since task 01a14dd9 stage 2),
  > and must NOT feed these slugs to `String.to_existing_atom/1` — it raises
  > `ArgumentError` for any slug never compiled as an atom. Keep slugs as
  > strings end to end; see `TasksLive.active_scope_keys/1`. An earlier
  > version of this docstring
  > asserted the opposite invariant and that false claim took `/tasks` down
  > for every user in the deployment (task 019fa209).

  Contrast with `list_tenants/0`, which returns tenants only (no root) and
  every row regardless of archive state — background callers that must see
  archived tenants (org-summary walkers, preamble builder, federation tool
  surface) keep using that one. `list_active_tenants_for_user/1` is the
  viewer-scoped source for the scope-rail chips.
  """
  @spec list_active_tenants_unscoped() :: [Org.t()]
  def list_active_tenants_unscoped do
    Org
    |> where([o], is_nil(o.archived_at))
    |> Repo.all()
    |> sort_by_tenant_priority(& &1.slug)
  end

  @doc """
  List the active orgs a viewer is allowed to see (ADR-0042).

  The viewer-scoped counterpart to `list_active_tenants_unscoped/0`, which is
  unscoped and returns every non-archived org. Any surface that renders
  org **names or section headers** to a user must read through this
  function.

  > #### An empty section header is still a leak {: .warning}
  >
  > `list_active_tenants_unscoped/0` renders every org, so a sidebar grouping a
  > correctly-scoped project list by it still discloses the *existence*
  > and *name* of every foreign org as a header with a `0` count. Scoping
  > only the project read is not enough; the org read has to be scoped
  > too.

  ## Semantics

    * The membership filter is applied **in the query**
      (`o.id in subquery(viewer_org_ids_query/1)`), not after the fetch,
      so the database is the enforcement point.
    * A `nil` user — or anything without a binary `:id` — returns `[]`.
      An anonymous caller is never authorized. Mirrors
      `Platform.Tasks.list_projects_for_user/2`.
    * Root-org admins bypass the membership filter and see every
      active org. Admin status is read from the preloaded
      `:org_memberships` when they are loaded (`root_admin_preloaded?/1`,
      zero queries — the live path), else via `root_admin?/1`.
    * Archive semantics, ordering and the "slugs are arbitrary user
      input" warning are all identical to `list_active_tenants_unscoped/0`.
  """
  @spec list_active_tenants_for_user(map() | nil) :: [Org.t()]
  def list_active_tenants_for_user(%{id: user_id} = user) when is_binary(user_id) do
    Org
    |> where([o], is_nil(o.archived_at))
    |> maybe_filter_orgs_viewer(user_id, listing_root_admin?(user))
    |> Repo.all()
    |> sort_by_tenant_priority(& &1.slug)
  end

  def list_active_tenants_for_user(_user), do: []

  defp maybe_filter_orgs_viewer(query, _user_id, true = _root_admin?), do: query

  defp maybe_filter_orgs_viewer(query, user_id, false = _root_admin?) do
    where(query, [o], o.id in subquery(viewer_org_ids_query(user_id)))
  end

  defp listing_root_admin?(%{org_memberships: memberships} = user) when is_list(memberships),
    do: root_admin_preloaded?(user)

  defp listing_root_admin?(user), do: root_admin?(user)

  @doc """
  List the **inactive** tenant orgs for the recovery surface — every
  non-root org with `archived_at` set (both the purely-archived and the
  deletion-scheduled states; scheduling also stamps `archived_at`).

  The root org can never be archived, so this only ever yields tenants.
  Ordered deletion-scheduled first (soonest deadline first — the rows the
  admin most needs to act on), then the purely-archived tenants in
  canonical tenant-priority order. The recovery LiveView buckets the two
  states apart for display; the ordering here means each bucket is already
  in the right order once split.

  Read-only companion to `list_active_tenants_unscoped/0` — the lifecycle mutators
  (`archive_org/2`, `schedule_org_deletion/2`, …) live in
  `Platform.Tenancy.Lifecycle`.
  """
  @spec list_archived_tenants() :: [Org.t()]
  def list_archived_tenants do
    Org
    |> where([o], not is_nil(o.archived_at))
    |> Repo.all()
    |> Enum.sort_by(fn org ->
      {org.deletion_scheduled_at || ~U[9999-01-01 00:00:00.000000Z],
       tenant_priority_index(org.slug), org.slug}
    end)
  end

  @doc """
  Canonical TENANT ordering for UI surfaces (ADR-0042).

  Install config, read at RUNTIME on every call (never `compile_env`):
  `Application.get_env(:platform, :tenant_priority, [])`. An install sets it
  with the `TENANT_ORG_PRIORITY` env var, a comma-separated list of tenant
  slugs in display order (`config/runtime.exs` parses it with
  `parse_tenant_priority/1`). config.exs sets no default, so a fresh install
  gets `[]` (task 01a14dd9).

  This is the ordering the sidebar project picker and the project-create FAB
  agree on, rather than alphabetizing by name or by slug.

  The ROOT org is deliberately not in this list: it sorts first
  structurally (`parent_org_id IS NULL`), whatever its slug, in
  `sort_by_tenant_priority/2` and `Platform.Projects.group_by_org/1`.

  Slugs not listed (every slug, when the key is unset) get the `9_999`
  sentinel from `tenant_priority_index/1` and fall to the end in
  slug-alphabetical order, so adding a tenant without updating the list
  still produces a stable sort.
  """
  @spec tenant_priority() :: [String.t()]
  def tenant_priority, do: Application.get_env(:platform, :tenant_priority, [])

  @doc """
  Parse a `TENANT_ORG_PRIORITY` value into the `:tenant_priority` list.

  Comma-separated; each entry is trimmed, blank entries are dropped and the
  order is kept. Returns `[]` for `nil`, `""` or a value with no non-blank
  entry; `config/runtime.exs` writes the key only for a non-empty result.

      iex> Platform.Tenancy.parse_tenant_priority(" a , ,b ")
      ["a", "b"]

      iex> Platform.Tenancy.parse_tenant_priority(nil)
      []
  """
  @spec parse_tenant_priority(String.t() | nil) :: [String.t()]
  def parse_tenant_priority(value) when is_binary(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  def parse_tenant_priority(_value), do: []

  @doc """
  Index helper for `tenant_priority/0`. Returns the position of a slug in the
  canonical list, or a large sentinel for unknown slugs so they sort after
  every known tenant.
  """
  @spec tenant_priority_index(String.t()) :: integer()
  def tenant_priority_index(slug) when is_binary(slug) do
    Enum.find_index(tenant_priority(), &(&1 == slug)) || 9_999
  end

  @doc """
  List every org in canonical tenant-priority order (ADR-0042). Use this
  for any UI surface that should agree with the sidebar grouping.
  """
  @spec list_orgs_in_priority_order() :: [Org.t()]
  def list_orgs_in_priority_order do
    list_orgs() |> sort_by_tenant_priority(& &1.slug)
  end

  @doc """
  Sort an enumerable by canonical tenant priority. The accessor should
  return the org slug for an element.

  The root org sorts first STRUCTURALLY: an element that is (or carries,
  under `:org`) an `%Org{}` with `parent_org_id: nil` ranks ahead of every
  tenant, whatever its slug. The remaining elements follow
  `tenant_priority/0`, then slug-alphabetical.
  """
  @spec sort_by_tenant_priority(Enumerable.t(), (any() -> String.t())) :: list()
  def sort_by_tenant_priority(enum, slug_fn) do
    Enum.sort_by(enum, fn item ->
      slug = slug_fn.(item)
      {root_rank(item), tenant_priority_index(slug), String.downcase(slug)}
    end)
  end

  @doc """
  Sort key putting the root org first: `0` for an `%Org{}` (or a map
  carrying one under `:org`) whose `parent_org_id` is `nil`, `1` otherwise.
  """
  @spec root_rank(any()) :: 0 | 1
  def root_rank(%Org{parent_org_id: nil}), do: 0
  def root_rank(%{org: %Org{parent_org_id: nil}}), do: 0
  def root_rank(_), do: 1

  # ── Membership finders ────────────────────────────────────────────────

  @doc """
  List all memberships for a user, with the `:org` association preloaded.

  Accepts either a `%Platform.Accounts.User{}` struct or any map/struct
  carrying an `:id` field.
  """
  @spec list_user_memberships(%{:id => binary(), optional(atom()) => any()}) ::
          [OrgMembership.t()]
  def list_user_memberships(%{id: user_id}) do
    OrgMembership
    |> where([m], m.user_id == ^user_id)
    |> preload(:org)
    |> Repo.all()
  end

  @doc """
  Composable query selecting the org ids a viewer belongs to.

  This is the single definition of "orgs this viewer is a member of".
  It returns an `Ecto.Query` (not rows) so callers can drop it into a
  `subquery/1` and let the database do the filtering — the enforcement
  point stays in SQL and no unauthorized row ever lands in memory.

  Unlike `list_user_memberships/1`, which loads full structs, nothing is
  fetched here until the composing query runs.

      where: p.org_id in subquery(Tenancy.viewer_org_ids_query(user_id))

  Callers that grant root-org admins a bypass must check
  `root_admin?/1` (or `root_admin_preloaded?/1`) themselves — this query
  is membership only and knows nothing about roles.

  Prefer `scope/3` over calling this directly: `scope/3` layers the
  root-member bypass and the fail-closed `:none` case on top of this
  query. Reach for `viewer_org_ids_query/1` only when you genuinely need
  the raw membership ids.
  """
  @spec viewer_org_ids_query(binary()) :: Ecto.Query.t()
  def viewer_org_ids_query(user_id) when is_binary(user_id) do
    from(om in OrgMembership, where: om.user_id == ^user_id, select: om.org_id)
  end

  # ── Viewer visibility: one choke point ────────────────────────────────

  @typedoc """
  The resolved answer to "what is this viewer allowed to see", in org
  terms. Feed it to `scope/3`.
  """
  @type visibility :: :root_all | {:orgs, [binary()]} | :none

  @doc """
  Resolve a viewer to a `t:visibility/0` — the single answer to "which
  orgs may this viewer see".

    * A member of the **root** org at ANY role → `:root_all`. The operator's
      2026-08-05 ruling: sub-orgs are filtering mechanisms, so a root
      member sees the root's *and* every tenant's content. This is deliberately wide.
    * Otherwise, the viewer's memberships → `{:orgs, ids}`, sorted and
      deduped so the value is directly comparable in tests.
    * `nil`, anything without a binary `:id`, or a user with zero
      membership rows → `:none`.

  ## Fail closed, and why

  A fail-open default is wrong regardless of how wide the intended
  audience is, **because a deliberate wide audience and an accidental
  one are different things and only the first is a decision.** The
  historical default answer to "I don't know who you are" was "show
  them everything" (`filter_org(queryable, [])` returning the queryable
  untouched). `:none` makes the unknown-viewer case explicit and empty.

  Note the flip side, equally deliberate: `scope/3`'s job is to make
  visibility EXPLICIT, not to make it NARROW. `:root_all` returns the
  queryable untouched, on purpose.

  ## Resolution paths

  Resolves from the preloaded `:org_memberships` (with nested `:org`)
  when they are a loaded list — zero queries, and that is the live path
  since `Accounts.get_user/1` preloads them. Otherwise falls back to the
  `Repo` path. Mirrors the `root_admin_preloaded?/1` vs `root_admin?/1`
  split.

  **Resolve once per request and thread the resolved value** through to
  each `scope/3` call — do not re-call `visibility/1` per query.
  """
  @spec visibility(map() | nil) :: visibility()
  def visibility(%{org_memberships: memberships} = user) when is_list(memberships) do
    if root_member_preloaded?(user) do
      :root_all
    else
      memberships
      |> Enum.map(fn
        %OrgMembership{org_id: org_id} -> org_id
        %{org_id: org_id} -> org_id
        _ -> nil
      end)
      |> to_visibility()
    end
  end

  def visibility(%{id: user_id} = user) when is_binary(user_id) do
    if root_member?(user) do
      :root_all
    else
      user_id
      |> viewer_org_ids_query()
      |> Repo.all()
      |> to_visibility()
    end
  end

  def visibility(_user), do: :none

  defp to_visibility(org_ids) do
    case org_ids |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.sort() do
      [] -> :none
      ids -> {:orgs, ids}
    end
  end

  @doc """
  Apply a resolved `t:visibility/0` to a queryable. The one choke point
  every viewer-scoped read should go through.

      vis = Tenancy.visibility(current_user)
      Project |> Tenancy.scope(vis) |> Repo.all()

  Three clauses, no others:

    * `:root_all` — the queryable **unchanged**. Correct and intended.
    * `{:orgs, ids}` — `r.org_id in ^ids`.
    * `:none` — a query that can never match a row. **`:none` NEVER
      returns an unfiltered query.**

  ## Options

    * `:field` — the org column to filter on (default `:org_id`).
    * `:binding` — which binding to filter against. `nil` (default) is
      the first binding; `:last` targets the last (`[..., r]`); an atom
      names an `as:` binding, so a joined `projects` alias can be
      targeted directly.

  ## Scope boundary

  This answers **which orgs** only. Contexts keep owning "plus which
  specific rows" — Meetings' live-invite union, Chat's
  `chat_participants`. Do not add domain clauses here.
  """
  @spec scope(Ecto.Queryable.t(), visibility(), keyword()) :: Ecto.Queryable.t()
  def scope(queryable, visibility, opts \\ [])

  def scope(queryable, :root_all, _opts), do: queryable

  def scope(queryable, {:orgs, ids}, opts) when is_list(ids) do
    case Enum.filter(ids, &is_binary/1) do
      # An empty allow-list is "no orgs", not "all orgs".
      [] -> scope(queryable, :none, opts)
      ids -> scope_to_org_ids(queryable, ids, opts)
    end
  end

  def scope(queryable, :none, _opts) do
    where(queryable, [_r], fragment("false"))
  end

  defp scope_to_org_ids(queryable, ids, opts) do
    field = Keyword.get(opts, :field, :org_id)

    case Keyword.get(opts, :binding) do
      nil -> where(queryable, [r], field(r, ^field) in ^ids)
      :last -> where(queryable, [..., r], field(r, ^field) in ^ids)
      name when is_atom(name) -> where(queryable, [{^name, r}], field(r, ^field) in ^ids)
    end
  end

  @doc """
  Pure-function variant of `root_admin?/1` that consumes the already-
  preloaded `org_memberships` (with nested `:org`) on a user struct
  instead of hitting the DB.

  Returns `true` iff the preloaded list contains a membership with
  `role == "admin"` joined to the root org (`parent_org_id == nil`).
  Returns `false` for `nil`, unloaded associations, and any other shape.

  Used on the hot authentication path (RequireAuth plug + LiveAuth
  `on_mount`) where `Accounts.get_user/1` has already preloaded
  memberships — calling `root_admin?/1` there would issue a redundant
  query.
  """
  @spec root_admin_preloaded?(any()) :: boolean()
  def root_admin_preloaded?(%{org_memberships: memberships}) when is_list(memberships) do
    Enum.any?(memberships, &root_membership_struct?(&1, "admin"))
  end

  def root_admin_preloaded?(_), do: false

  @doc """
  Pure-function variant of `root_member?/1` — is the user a member of the
  root org at ANY role, read from the already-preloaded
  `org_memberships` (with nested `:org`)?

  Peer of `root_admin_preloaded?/1`, and deliberately a DIFFERENT
  question: root membership is the calendar/visibility rule ("any root-org
  member sees everything"), root admin is the operator bypass. A
  `role: "member"` membership on the root org is `true` here and `false`
  in `root_admin_preloaded?/1`.
  """
  @spec root_member_preloaded?(any()) :: boolean()
  def root_member_preloaded?(%{org_memberships: memberships}) when is_list(memberships) do
    Enum.any?(memberships, &root_membership_struct?(&1, :any))
  end

  def root_member_preloaded?(_), do: false

  # The ONE "is this a membership on the root org" predicate for preloaded
  # structs. `wanted` is either a role string or `:any`.
  defp root_membership_struct?(%OrgMembership{org: %Org{parent_org_id: nil}, role: role}, wanted),
    do: wanted == :any or role == wanted

  defp root_membership_struct?(_membership, _wanted), do: false

  @doc """
  Pure function — extracts the user's primary membership from an
  already-preloaded user struct. **No DB call**.

  Expects `Platform.Accounts.get_user/1` (or equivalent) to have
  preloaded `:org_memberships` with the nested `:org` so the call sites
  on the hot authentication path (RequireAuth plug, LiveAuth `on_mount`)
  can derive membership without an extra round-trip.

  Returns `%{org: %Org{}, role: :admin | :member}` for a user with at
  least one membership, picking the first membership in the preloaded
  list. Returns `nil` for:

    * a user with no memberships (`org_memberships: []`)
    * an unloaded association (`%Ecto.Association.NotLoaded{}`)
    * a `nil` user
    * any other shape

  When a user has multiple memberships (multi-tenant power user) the
  ordering is whatever the preload returned — which today is unordered.
  Downstream call sites should NOT rely on the choice; a follow-up
  stack member will add explicit org selection (Plan 3 in the MT/RBAC
  roadmap).
  """
  @spec load_membership(any()) :: %{org: Org.t(), role: :admin | :member} | nil
  def load_membership(%{org_memberships: [%OrgMembership{org: %Org{} = org, role: role} | _]})
      when is_binary(role) do
    %{org: org, role: String.to_existing_atom(role)}
  end

  def load_membership(_), do: nil

  # ── External-user marker (stack member 1, rbac-external-users) ─────────
  #
  # `external` is an ADDITIVE boolean on org_memberships, ORTHOGONAL to
  # `role` — never a role value, never touched by the email-domain
  # self-healing machinery. See `Platform.Tenancy.OrgMembership` @moduledoc.

  @doc """
  Upsert an `org_memberships` row for `{user_id, org_id}` with
  `external: true`.

  Accepts an attrs map with `:user_id` and `:org_id` (both required) and
  an optional `:role` (defaults to `"member"` — external users are
  member-level participants). If a membership already exists for the pair
  its `external` flag is flipped to `true`; the existing `role` is
  preserved unless `:role` is supplied. If none exists a new row is
  inserted at the given/default role with `external: true`.

  Idempotent — re-calling on an already-external row is a no-op write that
  still returns `{:ok, membership}`, so the pending-grant apply path (and a
  double login) can't double-provision.

  Returns `{:ok, membership}` or `{:error, changeset}`.

  ## Examples

      iex> Platform.Tenancy.mark_membership_external(%{user_id: u.id, org_id: o.id})
      {:ok, %OrgMembership{external: true, role: "member"}}
  """
  @spec mark_membership_external(%{
          :user_id => binary(),
          :org_id => binary(),
          optional(:role) => String.t()
        }) :: {:ok, OrgMembership.t()} | {:error, Ecto.Changeset.t()}
  def mark_membership_external(%{user_id: user_id, org_id: org_id} = attrs)
      when is_binary(user_id) and is_binary(org_id) do
    role = Map.get(attrs, :role, "member")

    case Repo.get_by(OrgMembership, user_id: user_id, org_id: org_id) do
      nil ->
        %OrgMembership{}
        |> OrgMembership.changeset(%{
          user_id: user_id,
          org_id: org_id,
          role: role,
          external: true
        })
        |> Repo.insert()

      %OrgMembership{external: true} = existing ->
        # Already external — idempotent no-op.
        {:ok, existing}

      %OrgMembership{} = existing ->
        existing
        |> OrgMembership.changeset(%{external: true})
        |> Repo.update()
    end
  end

  @doc """
  List the external memberships for an org (`external == true`), most
  recent first. Accepts an `%Org{}` struct or an org id string.
  """
  @spec list_external_memberships(Org.t() | binary()) :: [OrgMembership.t()]
  def list_external_memberships(%Org{id: org_id}), do: list_external_memberships(org_id)

  def list_external_memberships(org_id) when is_binary(org_id) do
    OrgMembership
    |> where([m], m.org_id == ^org_id and m.external == true)
    |> order_by([m], desc: m.inserted_at)
    |> Repo.all()
  end

  @doc """
  List the distinct users who hold at least one `external == true`
  membership (in any org) — the already-provisioned external users. Backs
  the admin add-channels surface, since `ExternalAdmission.awaiting_setup/0`
  deliberately drops provisioned users from its queue.
  """
  @spec list_external_users() :: [User.t()]
  def list_external_users do
    from(m in OrgMembership,
      join: u in User,
      on: u.id == m.user_id,
      where: m.external == true,
      order_by: [asc: u.name, asc: u.email],
      select: u
    )
    |> Repo.all()
    |> Enum.uniq_by(& &1.id)
  end

  @doc """
  Is the user an external user? Returns `true` iff they hold at least one
  membership with `external == true` (in any org).

  This is the by-user predicate downstream segregation enforcement
  (M6/M7/M8) keys off. Accepts a `%User{}` or any map/struct carrying an
  `:id`. Returns `false` for `nil` or non-user input.
  """
  @spec external_user?(any()) :: boolean()
  def external_user?(%{id: user_id}) when is_binary(user_id) do
    Repo.exists?(
      from(m in OrgMembership, where: m.user_id == ^user_id and m.external == true, select: 1)
    )
  end

  def external_user?(_), do: false

  @doc """
  The subset of `user_ids` that are external users, as a `MapSet`.

  `external_user?/1` asked once per row is a query per row, and the
  callers that need this — a rendered invitee list, a participant rail —
  ask about every row they draw on every render. This is the same
  predicate answered for a whole list in one round trip.

  Ids are not validated: `m.user_id in ^user_ids` pins a UUID column, so a
  malformed id raises `Ecto.Query.CastError` exactly as `external_user?/1`
  would. Callers pass ids they read off rows they already loaded.

  An empty list short-circuits — a `WHERE ... IN ()` query to learn
  nothing is still a round trip.
  """
  @spec external_user_ids([binary()]) :: MapSet.t(binary())
  def external_user_ids([]), do: MapSet.new()

  def external_user_ids(user_ids) when is_list(user_ids) do
    user_ids
    |> external_memberships_query()
    |> Repo.all()
    |> MapSet.new()
  end

  @doc """
  The subset of `user_ids` that are external members OF `org_id`, as a
  `MapSet` — `external_user_ids/1`'s rule narrowed to one org (task
  01a1694a). A person external in some other org but internal (or absent)
  here is not in the set.

  Same id contract as `external_user_ids/1`; an empty list short-circuits.
  """
  @spec external_member_ids(binary(), [binary()]) :: MapSet.t(binary())
  def external_member_ids(_org_id, []), do: MapSet.new()

  def external_member_ids(org_id, user_ids) when is_binary(org_id) and is_list(user_ids) do
    user_ids
    |> external_memberships_query()
    |> where([m], m.org_id == ^org_id)
    |> Repo.all()
    |> MapSet.new()
  end

  # The one statement of "an external membership" both readers share.
  defp external_memberships_query(user_ids) do
    from(m in OrgMembership,
      where: m.user_id in ^user_ids and m.external == true,
      select: m.user_id,
      distinct: true
    )
  end

  # ── Org group-claim mapping (IdP group value → org) ────────────────────
  #
  # Mapping rows live in the DATABASE, not app config: adding a client must
  # never require a deploy. `resolve_org_from_groups/1` is the safety story
  # — it refuses to guess.

  @doc """
  Every group-claim mapping, `:org` preloaded, oldest first.
  """
  @spec list_group_claims() :: [OrgGroupClaim.t()]
  def list_group_claims do
    OrgGroupClaim
    |> order_by([c], asc: c.inserted_at)
    |> Repo.all()
    |> Repo.preload(:org)
  end

  @doc """
  The group-claim mappings for one org. Accepts an `%Org{}` or an org id.
  """
  @spec list_group_claims_for_org(Org.t() | binary()) :: [OrgGroupClaim.t()]
  def list_group_claims_for_org(%Org{id: org_id}), do: list_group_claims_for_org(org_id)

  def list_group_claims_for_org(org_id) when is_binary(org_id) do
    OrgGroupClaim
    |> where([c], c.org_id == ^org_id)
    |> order_by([c], asc: c.claim_value)
    |> Repo.all()
  end

  @doc """
  Create a group-claim mapping. Returns `{:ok, claim}` or
  `{:error, changeset}` — a duplicate `claim_value` is rejected by the
  unique index, so one group value can never name two orgs.
  """
  @spec create_group_claim(map()) :: {:ok, OrgGroupClaim.t()} | {:error, Ecto.Changeset.t()}
  def create_group_claim(attrs) do
    %OrgGroupClaim{}
    |> OrgGroupClaim.changeset(attrs)
    |> Repo.insert()
  end

  @doc """
  Delete a group-claim mapping.
  """
  @spec delete_group_claim(OrgGroupClaim.t()) ::
          {:ok, OrgGroupClaim.t()} | {:error, Ecto.Changeset.t()}
  def delete_group_claim(%OrgGroupClaim{} = claim), do: Repo.delete(claim)

  @doc """
  Resolve the org named by a set of IdP group-claim values.

  Returns **exactly one** of:

    * `{:ok, %Org{}}` — one and only one DISTINCT org matched.
    * `:none` — nothing matched. There is deliberately **no fallback** to a
      default org, the first org, or the root org: a misconfigured IdP must
      not silently place a client user in another tenant.
    * `{:ambiguous, [%Org{}]}` — two or more DISTINCT orgs matched. The
      caller gets the list and must decide; picking one here is exactly how
      a client user lands in the wrong client's org.

  Two claim values mapping to the SAME org is one match, not ambiguity —
  results are deduped by org id before the count is taken.

  Input tolerance mirrors `Platform.OIDC`'s claim handling: a list of
  strings, a bare string, `nil`, or anything else. Non-binary members are
  dropped rather than raising. Values are normalized (trim + downcase) to
  the stored form before lookup.
  """
  @spec resolve_org_from_groups(term()) :: {:ok, Org.t()} | :none | {:ambiguous, [Org.t()]}
  def resolve_org_from_groups(groups) when is_binary(groups),
    do: resolve_org_from_groups([groups])

  def resolve_org_from_groups(groups) when is_list(groups) do
    values =
      groups
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&OrgGroupClaim.normalize/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case values do
      [] ->
        :none

      values ->
        orgs =
          from(c in OrgGroupClaim,
            join: o in Org,
            on: o.id == c.org_id,
            where: c.claim_value in ^values,
            select: o
          )
          |> Repo.all()
          |> Enum.uniq_by(& &1.id)

        case orgs do
          [] -> :none
          [org] -> {:ok, org}
          many -> {:ambiguous, many}
        end
    end
  end

  def resolve_org_from_groups(_), do: :none

  # ── Per-org DM allowlist (stack member 1, rbac-external-users) ─────────
  #
  # One `external_dm_allowlist_entries` row means "this user may DM anyone
  # in `allowed_org_id`". M8 consumes `may_dm_org?/2`.

  @doc """
  Allow `user` to DM anyone in `org` (per-org granularity).

  Idempotent — a duplicate `(user, org)` pair does not error and leaves a
  single row (upsert via the unique index). Accepts `%User{}`/`%Org{}`
  structs or bare id strings for either argument.

  Returns `{:ok, entry}` or `{:error, changeset}`.
  """
  @spec allow_dm(map() | binary(), map() | binary()) ::
          {:ok, ExternalDmAllowlistEntry.t()} | {:error, Ecto.Changeset.t()}
  def allow_dm(user, org) do
    user_id = id_of(user)
    org_id = id_of(org)

    %ExternalDmAllowlistEntry{}
    |> ExternalDmAllowlistEntry.changeset(%{user_id: user_id, allowed_org_id: org_id})
    |> Repo.insert(
      on_conflict: :nothing,
      conflict_target: [:user_id, :allowed_org_id]
    )
    |> case do
      # on_conflict: :nothing returns a struct with a nil id when the row
      # already existed — re-read the canonical row so callers always get a
      # persisted entry.
      {:ok, %ExternalDmAllowlistEntry{id: nil}} ->
        {:ok, Repo.get_by!(ExternalDmAllowlistEntry, user_id: user_id, allowed_org_id: org_id)}

      other ->
        other
    end
  end

  @doc """
  May `user` DM members of `org`? Returns a boolean — the exact existence
  check M8 issues. Accepts structs or bare id strings.
  """
  @spec may_dm_org?(map() | binary(), map() | binary()) :: boolean()
  def may_dm_org?(user, org) do
    user_id = id_of(user)
    org_id = id_of(org)

    if is_binary(user_id) and is_binary(org_id) do
      Repo.exists?(
        from(e in ExternalDmAllowlistEntry,
          where: e.user_id == ^user_id and e.allowed_org_id == ^org_id,
          select: 1
        )
      )
    else
      false
    end
  end

  @doc """
  List the orgs `user` may DM (as `%Org{}` structs), oldest allow first.
  Accepts a `%User{}`/struct with `:id` or a bare user id string.
  """
  @spec list_dm_allowlist(map() | binary()) :: [Org.t()]
  def list_dm_allowlist(user) do
    user_id = id_of(user)

    from(e in ExternalDmAllowlistEntry,
      join: o in Org,
      on: o.id == e.allowed_org_id,
      where: e.user_id == ^user_id,
      order_by: [asc: e.inserted_at],
      select: o
    )
    |> Repo.all()
  end

  @doc """
  Revoke `user`'s DM access to `org`. Idempotent — revoking a
  non-existent entry is a no-op. Returns `{:ok, count}` where `count` is
  the number of rows deleted (0 or 1).
  """
  @spec revoke_dm(map() | binary(), map() | binary()) :: {:ok, non_neg_integer()}
  def revoke_dm(user, org) do
    user_id = id_of(user)
    org_id = id_of(org)

    {count, _} =
      from(e in ExternalDmAllowlistEntry,
        where: e.user_id == ^user_id and e.allowed_org_id == ^org_id
      )
      |> Repo.delete_all()

    {:ok, count}
  end

  # Extract an id from a struct/map (`%{id: ...}`) or pass through a bare
  # id string.
  defp id_of(%{id: id}) when is_binary(id), do: id
  defp id_of(id) when is_binary(id), do: id
  defp id_of(_), do: nil

  # ── Role helpers ──────────────────────────────────────────────────────

  @doc """
  Is the user a root-org admin?

  Returns `true` only if there is a membership row with `role == "admin"`
  joined to the root org (`parent_org_id IS NULL`). Sub-org admins return
  `false` from this check — they're admins of their tenant, not of the
  root.

  Returns `false` for `nil` or any non-user input.
  """
  @spec root_admin?(any()) :: boolean()
  def root_admin?(%{id: user_id}) when is_binary(user_id) do
    Repo.exists?(root_membership_query(user_id, "admin"))
  end

  def root_admin?(_), do: false

  @doc """
  The display name of the install's first root-org admin (earliest
  membership), or nil when there is none or it has no name. The Voice tab
  names the person who can connect an AI (task 01a23353).
  """
  @spec root_admin_name() :: String.t() | nil
  def root_admin_name do
    from(m in OrgMembership,
      join: u in User,
      on: u.id == m.user_id,
      where: m.role == "admin" and m.org_id in subquery(root_org_ids_query()),
      order_by: [asc: m.inserted_at, asc: m.id],
      limit: 1,
      select: u.name
    )
    |> Repo.one()
    |> case do
      name when is_binary(name) and name != "" -> name
      _ -> nil
    end
  end

  @doc """
  Is the user a member of the root org at ANY role?

  Distinct from `root_admin?/1` and both are legitimate: root membership
  is the visibility rule ("any root-org member sees everything" — it is
  what makes `visibility/1` return `:root_all`), root admin is the
  operator bypass. A `role: "member"` on the root org answers `true`
  here and `false` to `root_admin?/1`.

  Returns `false` for `nil` or any non-user input.
  """
  @spec root_member?(any()) :: boolean()
  def root_member?(%{id: user_id}) when is_binary(user_id) do
    Repo.exists?(root_membership_query(user_id, :any))
  end

  def root_member?(_), do: false

  @doc """
  A query selecting the `user_id` of every root-org membership, at any role.

  The query form of `root_member?/1`, for callers that need the whole set
  (for example a picker of users eligible to own an install-managed agent)
  rather than a yes/no for one user. Built on the same root-org predicate as
  `root_admin?/1` and `root_member?/1`, so the definition of the root org is
  still written once, here. It does not filter archived users; callers that
  need only live users add that themselves.
  """
  @spec root_member_ids_query() :: Ecto.Query.t()
  def root_member_ids_query do
    from(m in OrgMembership,
      where: m.org_id in subquery(root_org_ids_query()),
      select: m.user_id
    )
  end

  # The ONE "which org is the root org" predicate, in query form.
  # `root_admin?/1`, `root_member?/1` and `root_member_ids_query/0` all
  # compose it so the definition of root is written exactly once.
  defp root_org_ids_query do
    from(o in Org, where: is_nil(o.parent_org_id), select: o.id)
  end

  defp root_membership_query(user_id, wanted_role) do
    query =
      from(m in OrgMembership,
        where: m.user_id == ^user_id and m.org_id in subquery(root_org_ids_query()),
        select: 1
      )

    case wanted_role do
      :any -> query
      role when is_binary(role) -> where(query, [m], m.role == ^role)
    end
  end

  @doc """
  Is the user a member of the given org? Accepts either an org id (UUID
  string) or a slug. Slug match is tried first, then UUID.

  Strings that match neither a known slug nor the UUID-string shape
  return `false` (rather than blowing up on an Ecto cast error). UUIDs
  that don't reference a real org also return `false`.

  Returns `false` for unknown users, unknown orgs, or non-string input.
  """
  @spec member_of?(any(), String.t()) :: boolean()
  def member_of?(%{id: _} = user, org_id_or_slug) when is_binary(org_id_or_slug) do
    case get_org_by_slug(org_id_or_slug) do
      %Org{id: org_id} -> member_of_by_id?(user, org_id)
      nil -> if uuid?(org_id_or_slug), do: member_of_by_id?(user, org_id_or_slug), else: false
    end
  end

  def member_of?(_, _), do: false

  defp member_of_by_id?(%{id: user_id}, org_id)
       when is_binary(user_id) and is_binary(org_id) do
    query =
      from(m in OrgMembership,
        where: m.user_id == ^user_id and m.org_id == ^org_id,
        select: 1
      )

    Repo.exists?(query)
  end

  defp member_of_by_id?(_, _), do: false

  @doc """
  Is the user an ADMIN of this specific org, as a non-external member?

  True iff an `org_memberships` row for `(user, org_id)` has `role == "admin"`
  AND `external == false`. Nothing else confers it:

    * an external admin (`role: "admin", external: true`) is not an org admin;
    * a root-org admin (`root_admin?/1`) who holds no admin row in THIS org is
      not an org admin of it — there is no root bypass here, by design (task
      01a0cf21 stage 1, where the requester settled mail-account management
      as org-admins-only).

  Takes an org id (UUID string) only, not a slug. Returns `false` for unknown
  users, unknown orgs, non-UUID ids, or non-string input — never raises.
  """
  @spec org_admin?(any(), any()) :: boolean()
  def org_admin?(%{id: user_id}, org_id) when is_binary(user_id) and is_binary(org_id) do
    internal_membership_exists?(user_id, org_id, "admin")
  end

  def org_admin?(_, _), do: false

  @doc """
  Is the user a NON-EXTERNAL member of this org, at any role?

  True iff an `org_memberships` row for `(user, org_id)` has
  `external == false`. Unlike `member_of?/2` this excludes external users, and
  takes an org id (UUID string) only. Returns `false` for anything it cannot
  resolve — never raises.
  """
  @spec internal_member?(any(), any()) :: boolean()
  def internal_member?(%{id: user_id}, org_id) when is_binary(user_id) and is_binary(org_id) do
    internal_membership_exists?(user_id, org_id, :any)
  end

  def internal_member?(_, _), do: false

  @doc """
  A query selecting the distinct ids of users holding a NON-EXTERNAL
  membership (any role) in any of `org_ids` — `internal_member?/2`'s rule
  for a set of orgs, as a query a caller composes with `subquery/1` rather
  than joining `org_memberships` itself (task 01a199e4 stage 1).

  Ids that are not UUIDs are dropped, so a malformed id selects nothing
  instead of raising a cast error; an empty list selects nothing.
  """
  @spec internal_member_ids_query([binary()]) :: Ecto.Query.t()
  def internal_member_ids_query(org_ids) when is_list(org_ids) do
    org_ids = Enum.filter(org_ids, &uuid?/1)

    from(m in OrgMembership,
      where: m.org_id in ^org_ids and m.external == false,
      select: m.user_id,
      distinct: true
    )
  end

  defp internal_membership_exists?(user_id, org_id, role) do
    if uuid?(user_id) and uuid?(org_id) do
      query =
        from(m in OrgMembership,
          where: m.user_id == ^user_id and m.org_id == ^org_id and m.external == false,
          select: 1
        )

      query =
        case role do
          :any -> query
          role when is_binary(role) -> where(query, [m], m.role == ^role)
        end

      Repo.exists?(query)
    else
      false
    end
  end

  # Platform.UUID.valid?/1, NOT a bare Ecto.UUID.cast/1. `member_of?/2`
  # resolves an org SLUG or a uuid, and its uuid branch pins the ORIGINAL
  # value (`where: o.id == ^org_id`) against Org's strict UUIDv7 key. A bare
  # cast accepts any 16-byte binary, so a 16-character org slug took the uuid
  # branch and raised inside Repo — RAISE-exposed despite looking guarded.
  defp uuid?(s), do: Platform.UUID.valid?(s)

  @doc """
  Classify an org as `:root` or `:tenant` based on `parent_org_id`.
  """
  @spec tier(Org.t()) :: :root | :tenant
  def tier(%Org{parent_org_id: nil}), do: :root
  def tier(%Org{}), do: :tenant

  # ── Org creation ──────────────────────────────────────────────────────
  #
  # Task 019ffe9d stage 1. Implemented alongside the lifecycle writes in
  # `Platform.Tenancy.Lifecycle`; delegated here so callers use the natural
  # context API. Root-admin only, like every other org write.

  @doc "See `Platform.Tenancy.Lifecycle.create_org/2`."
  defdelegate create_org(actor, attrs), to: Platform.Tenancy.Lifecycle

  # ── Org lifecycle (archive / schedule-deletion / restore) ─────────────
  #
  # Task 019f4eaa stage 3. Implemented in `Platform.Tenancy.Lifecycle`
  # (which also owns the provenance-aware cascade over child projects and
  # chat_spaces); delegated here so callers use the natural context API.
  # All four require a root-admin actor and refuse the root org.

  @doc "See `Platform.Tenancy.Lifecycle.archive_org/2`."
  defdelegate archive_org(actor, org), to: Platform.Tenancy.Lifecycle

  @doc "See `Platform.Tenancy.Lifecycle.unarchive_org/2`."
  defdelegate unarchive_org(actor, org), to: Platform.Tenancy.Lifecycle

  @doc "See `Platform.Tenancy.Lifecycle.schedule_org_deletion/2`."
  defdelegate schedule_org_deletion(actor, org), to: Platform.Tenancy.Lifecycle

  @doc "See `Platform.Tenancy.Lifecycle.cancel_org_deletion/2`."
  defdelegate cancel_org_deletion(actor, org), to: Platform.Tenancy.Lifecycle

  @doc """
  Fetch the parent org for a tenant. Returns `nil` for the root.
  """
  @spec parent_org(Org.t()) :: Org.t() | nil
  def parent_org(%Org{parent_org_id: nil}), do: nil
  def parent_org(%Org{parent_org_id: parent_id}), do: Repo.get(Org, parent_id)

  # ── Inheritance resolver ──────────────────────────────────────────────

  # Maximum number of org ancestors we'll walk before giving up. The
  # current two-tier design only ever needs 1 step (tenant → root), but
  # the resolver is written to support arbitrary depth for future use,
  # so we cap at 16 as a defensive guard against a corrupt
  # parent_org_id cycle (FK design prevents this, but belt + braces).
  @effective_value_max_depth 16

  @doc """
  Inheritance resolver. Walks the `parent_org_id` chain upward from
  `org` to find where `key` is defined and returns a tagged tuple
  describing the resolution outcome.

  Storage-agnostic via the required `:lookup_fn` opt — a 2-arity
  function `(org, key) -> {:ok, value} | :error` the caller provides.
  This keeps the resolver decoupled from the underlying store; Skills,
  Context, Memory, and Prompts each pass their own lookup function over
  their own table.

  ## Return shapes

    * `{:defined_here, value}` — `org` has its own value for `key` and
      no ancestor defines it (or this is the root org).
    * `{:overridden, value, parent_value}` — `org` has its own value
      AND the nearest ancestor that defines `key` has a different (or
      same — caller decides what "shadow" means) value, surfaced as
      `parent_value`. Useful for an "overrides root default" pill.
    * `{:inherited, source_org, value}` — `org` does not define `key`,
      but an ancestor does; `source_org` is the nearest ancestor that
      defines it and `value` is that ancestor's value.
    * `{:defined_here, default}` — no org in the chain defines `key`,
      so the caller's `default` applies. We tag this as `:defined_here`
      (with the default substituted) so call sites can render
      "no inheritance" uniformly with the genuine `:defined_here` case.

  ## Safety

  Walks at most `#{@effective_value_max_depth}` ancestors before
  bailing out and treating the chain as "no ancestor defines it".
  Protects against a malformed `parent_org_id` cycle that bypasses the
  FK design.

  ## Example

      iex> lookup = fn org, :skill -> Map.fetch(skills_by_org_id, org.id) end
      iex> Tenancy.effective_value(initech, :skill, "fallback", lookup_fn: lookup)
      {:inherited, %Org{slug: "acme"}, "acme-default-skill"}

  """
  @spec effective_value(Org.t(), term(), term(), keyword()) ::
          {:defined_here, term()}
          | {:overridden, term(), term()}
          | {:inherited, Org.t(), term()}
  def effective_value(%Org{} = org, key, default, opts) do
    lookup_fn = Keyword.fetch!(opts, :lookup_fn)

    case lookup_fn.(org, key) do
      {:ok, own_value} ->
        case find_ancestor_value(org, key, lookup_fn, @effective_value_max_depth) do
          {:ok, _source, parent_value} -> {:overridden, own_value, parent_value}
          :error -> {:defined_here, own_value}
        end

      :error ->
        case find_ancestor_value(org, key, lookup_fn, @effective_value_max_depth) do
          {:ok, source_org, value} -> {:inherited, source_org, value}
          :error -> {:defined_here, default}
        end
    end
  end

  # Walks the parent chain starting from `org`'s parent (NOT `org`
  # itself), returning the first ancestor that defines `key`. Returns
  # `:error` if the chain ends (root reached) or the depth budget runs
  # out (cycle defense).
  defp find_ancestor_value(_org, _key, _lookup_fn, 0), do: :error
  defp find_ancestor_value(%Org{parent_org_id: nil}, _key, _lookup_fn, _depth), do: :error

  defp find_ancestor_value(%Org{parent_org_id: parent_id}, key, lookup_fn, depth) do
    case Repo.get(Org, parent_id) do
      nil ->
        :error

      %Org{} = parent ->
        case lookup_fn.(parent, key) do
          {:ok, value} -> {:ok, parent, value}
          :error -> find_ancestor_value(parent, key, lookup_fn, depth - 1)
        end
    end
  end

  # ── Scope display (row-driven) ────────────────────────────────────────
  #
  # There is no compiled map of org slugs here (task 01a14dd9 stage 2, the
  # FOLLOW-UP named by task 01a116de). A scope's colour and label are read off
  # its `orgs` row; see "Scope display helpers" in the moduledoc.

  # NOT a literal. `Platform.Tenancy.ScopeColor` is where the colour
  # constants live and this is the third of three readers; it used to be a
  # `0.15` here, a `0.15` in `ScopeColorStyles`, a `0.15` in
  # `AdminOrgsLive` — and a `0.16` as the `orgs.color_chroma` column
  # default, which is the one that won. Task 01a09287 stage 5.
  @default_chroma Platform.Tenancy.ScopeColor.default_chroma()

  @doc """
  The scope rail's source rows: one entry per ACTIVE org the viewer belongs
  to, in canonical tenant-priority order.

  Replaces the `Tasks.scope_keys/0` allowlist intersection that used to feed
  the rail (task 01a09287 stage 2). The allowlist existed to make atom
  conversion safe; entries are STRINGS end to end, so no conversion — and no
  allowlist — is needed. Adding a tenant is a row, not a deploy.

      [%{slug: "globex", label: "Globex", hue: 162, chroma: 0.15, lightness: 0.7}, ...]

  `label` is the org's own `name`: the row carries the name an admin typed,
  and no compiled map of org names exists. `hue` is `nil` when the org has no colour set (the
  caller decides the fallback); `chroma` falls back to #{@default_chroma},
  the mid-range value `Platform.Tenancy.ScopeColor` is tuned around.
  `lightness` is the org's fill lightness, or `nil` for the solver's
  default; only the six shipped orgs carry one (task 01a09333-d374 stage 5).

  > #### Never convert a slug to an atom {: .error}
  >
  > `String.to_existing_atom/1` on an org slug 500'd `/tasks` for every
  > user (task 019fa209) — it runs in `mount/3`, and the atom exists for the
  > six compiled orgs and does not for the seventh. That failure is
  > invisible against a seeded database. Keep this pipeline on binaries.
  """
  @spec scope_slug_entries(map() | nil) :: [
          %{
            slug: String.t(),
            label: String.t(),
            hue: integer() | nil,
            chroma: float(),
            lightness: float() | nil
          }
        ]
  def scope_slug_entries(viewer) do
    viewer
    |> list_active_tenants_for_user()
    |> Enum.map(&scope_entry/1)
  end

  @doc """
  The orgs whose scope COLOUR a page may need: every active org the viewer
  can see anywhere, in the same entry shape as `scope_slug_entries/1`.

  Feeds `PlatformWeb.Components.ScopeColorStyles`, and is deliberately wider
  than `scope_slug_entries/1`, which is the Tasks rail's list: that one
  narrows a root member who is not an admin to the orgs they belong to,
  while chat shows every root member every org's channels (`visibility/1`
  is `:root_all` for them), with a scope chip in the channel header and
  the rail drawer. Since task 01a09333-d374 stage 5 a chip's colour comes
  ONLY from a rule this list emits, so a colour list narrower than the
  chip's reach renders those chips uncoloured. Before stage 5 the six
  shipped orgs hid that gap behind per-slug CSS classes.

  Emitting an org the viewer can already see names nothing new: the rule
  carries the org's slug and colour, both already on screen for them.

  The ROOT org is always in the list, whatever the viewer's visibility
  (task 01a116de, gate-fix stage). Its section and header pill reach
  viewers who are not root members (an internal tenant member sees every
  workspace channel, the root's included), and since stage 3 the root's
  dot and pill are coloured only through this var path, with no compiled
  class to fall back on. The root's colour is the install's own, not a
  tenant's, so emitting it discloses nothing. The root is resolved
  structurally (`parent_org_id IS NULL`), never by slug. Other tenants are
  still emitted only to viewers who can see them.
  """
  @spec scope_color_entries(map() | nil) :: [
          %{
            slug: String.t(),
            label: String.t(),
            hue: integer() | nil,
            chroma: float(),
            lightness: float() | nil
          }
        ]
  def scope_color_entries(viewer) do
    visible =
      Org
      |> where([o], is_nil(o.archived_at))
      |> scope(visibility(viewer), field: :id)
      |> Repo.all()

    root = Repo.all(from(o in Org, where: is_nil(o.parent_org_id) and is_nil(o.archived_at)))

    (visible ++ root)
    |> Enum.uniq_by(& &1.id)
    |> sort_by_tenant_priority(& &1.slug)
    |> Enum.map(&scope_entry/1)
  end

  defp scope_entry(%Org{} = org) do
    %{
      slug: org.slug,
      label: org.name,
      hue: org.color_hue,
      chroma: org.color_chroma || @default_chroma,
      lightness: org.color_lightness
    }
  end

  @doc """
  The CSS-token form of an org slug: lowercased, `_` -> `-`.

  It is what a chat section's `color` column stores (`Platform.Chat.Sidebar`
  seeds it with the same rule), so `css_slug(org.slug) == section.color` is
  how a section's colour token is matched back to the org whose colour it
  wears. `nil` for anything that is not a binary.
  """
  @spec css_slug(String.t() | nil) :: String.t() | nil
  def css_slug(slug) when is_binary(slug),
    do: slug |> String.downcase() |> String.replace("_", "-")

  def css_slug(_), do: nil

  @doc """
  Every org in `orgs` keyed by its `css_slug/1` token, as a
  `scope_color_entries/1`-shaped entry plus `:token` and `:archived?`.

  ARCHIVED ORGS ARE INCLUDED on purpose. A section of an active org may wear
  the token of an org that has since been archived, and that section still
  has to render the archived org's colour; `scope_color_entries/1` is active
  orgs only, so it cannot answer for it.

  Pure: pass the rows you already loaded (`Platform.Tenancy.list_orgs/0`).
  When two slugs share a token (`a_b` and `a-b`), the first in `orgs` wins.
  """
  @spec scope_token_index([Org.t()]) :: %{String.t() => map()}
  def scope_token_index(orgs) when is_list(orgs) do
    Enum.reduce(orgs, %{}, fn %Org{} = org, acc ->
      entry =
        org
        |> scope_entry()
        |> Map.merge(%{token: css_slug(org.slug), archived?: not is_nil(org.archived_at)})

      Map.put_new(acc, entry.token, entry)
    end)
  end

  @doc """
  The chat section recolor palette: one entry per NON-ARCHIVED org that has a
  `color_hue`, in canonical tenant-priority order (root first).

  Each entry is `%{token: css_slug(slug), slug: slug, name: name}`. `token` is
  the value a recolor writes onto `channel_sections.color`; `slug` is the
  `data-scope` that colours the swatch.

  This is the ONE list. The chat rail renders it and `ChatLive` validates an
  inbound recolor token against it server-side, so a forged payload carrying
  any other string is refused. A section's own org token is always allowed
  as well (an org with no colour can still be put back on its own token);
  that is the caller's addition, not this list's.

  `scope_palette/0` reads the rows; `scope_palette/1` takes rows already
  loaded.
  """
  @spec scope_palette() :: [%{token: String.t(), slug: String.t(), name: String.t()}]
  def scope_palette, do: scope_palette(list_orgs())

  @spec scope_palette([Org.t()]) :: [%{token: String.t(), slug: String.t(), name: String.t()}]
  def scope_palette(orgs) when is_list(orgs) do
    orgs
    |> Enum.filter(&(is_nil(&1.archived_at) and is_integer(&1.color_hue)))
    |> sort_by_tenant_priority(& &1.slug)
    |> Enum.map(&%{token: css_slug(&1.slug), slug: &1.slug, name: &1.name})
    |> Enum.uniq_by(& &1.token)
  end

  # ── Email-domain admin rule (Stage 2 self-healing hook) ──────────────

  @doc """
  The email domain whose addresses are auto-promoted to admin on the root
  org, or `nil` when auto-admin is switched off.

  No hardcoded fallback anywhere in `config.exs` — an install that never
  sets `ROOT_ORG_ADMIN_EMAIL_DOMAIN` gets `nil` and nobody is
  auto-admined by domain. (`config/test.exs` pins a fixture domain so the
  existing test suite keeps behaving exactly as before — that is a
  per-environment convenience override, not a shared/production default.)

  `config/runtime.exs` overrides this key from `ROOT_ORG_ADMIN_EMAIL_DOMAIN`
  per install, and a BLANK value there is honoured rather than skipped:
  `ROOT_ORG_ADMIN_EMAIL_DOMAIN=""` means nobody is auto-admined even if the
  environment (e.g. dev/test) otherwise pins a default. This function
  collapses unset and blank to the same `nil` so callers have one case to
  handle.

  Until task 01a081c2 the domain was a literal compiled into this module, so
  one install's email addresses were automatically admins on any other
  install of Burrow. Renamed from `:admin_email_domain` (task 01a068f6 stage 1) to make
  the "root org" scope explicit and to shed the config.exs-level install
  default that survived that first fix — a fresh install that never touched
  `ADMIN_EMAIL_DOMAIN` still auto-admined that install's addresses.

  Read at RUNTIME via `Application.get_env/3`, never `compile_env/3`: the
  released image auto-updates from `:latest` and would otherwise ship whatever
  config.exs held at build time, and tests could not override the key per case.
  """
  @spec root_org_admin_email_domain() :: String.t() | nil
  def root_org_admin_email_domain do
    case Application.get_env(:platform, :root_org_admin_email_domain) do
      domain when is_binary(domain) ->
        case String.trim(domain) do
          "" -> nil
          trimmed -> trimmed
        end

      _ ->
        nil
    end
  end

  @doc """
  Single source of truth for the email-domain admin rule.

  Returns `:admin` when `email`'s host equals `root_org_admin_email_domain/0`,
  compared case-insensitively on the whole `"@" <> domain` suffix.
  `:member` otherwise. Nil, empty, and non-binary input return `:member`.

  **When no domain is configured, EVERY input returns `:member`.** Unset or
  blank means nobody is auto-admined, never everybody and never an
  install-specific fallback. The failure this guards is a config-less install silently
  promoting every user who logs in.

  `String.ends_with?/2` on `"@" <> domain`, not a runtime-built regex: a
  regex would recompile on every call, and a metacharacter in a config value
  would change the match semantics. The string comparison is exactly the old
  anchored regex on the cases that matter: the suffix must start at an `@`,
  so a subdomain in the middle and a domain in the local part both miss.

  ## Examples

      # With :root_org_admin_email_domain set to "acme.test"
      iex> Platform.Tenancy.derive_role_from_email("alice@acme.test")
      :admin

      # Host comparison is case-insensitive
      iex> Platform.Tenancy.derive_role_from_email("ALICE@ACME.TEST")
      :admin

      # A subdomain is not the configured domain
      iex> Platform.Tenancy.derive_role_from_email("alice@us.acme.test")
      :member

      # The domain in the local part is not the host
      iex> Platform.Tenancy.derive_role_from_email("acme.test@gmail.com")
      :member

      iex> Platform.Tenancy.derive_role_from_email(nil)
      :member
  """
  @spec derive_role_from_email(any()) :: :admin | :member
  def derive_role_from_email(email) when is_binary(email) and email != "" do
    case root_org_admin_email_domain() do
      nil ->
        :member

      domain ->
        if String.ends_with?(String.downcase(email), "@" <> String.downcase(domain)),
          do: :admin,
          else: :member
    end
  end

  def derive_role_from_email(_), do: :member

  @doc """
  Upsert an `org_memberships` row for `{user_id, org_id}` to the given
  role. `org_slug` (atom or string) is required; there is no default org.

  Idempotent: re-calling with the same role on an existing row is a no-op
  and still returns `{:ok, membership}`. A role change updates the
  existing row in place.

  Returns `{:error, :org_not_found}` if the slug doesn't resolve, and
  `{:error, changeset}` for any DB-level rejection (invalid role, FK
  violation, …).

  ## Examples

      iex> {:ok, _membership} = Platform.Tenancy.set_membership_role(user, :acme, :admin)
      iex> {:ok, _membership} = Platform.Tenancy.set_membership_role(user, :acme, :admin)
      # ^ second call is a no-op idempotent return

      iex> Platform.Tenancy.set_membership_role(user, "definitely-not-a-real-slug", :admin)
      {:error, :org_not_found}
  """
  @spec set_membership_role(
          %{:id => binary(), optional(atom()) => any()},
          atom() | String.t(),
          :admin | :member
        ) ::
          {:ok, OrgMembership.t()} | {:error, :org_not_found} | {:error, Ecto.Changeset.t()}
  def set_membership_role(%{id: user_id}, org_slug, role)
      when is_binary(user_id) and role in [:admin, :member] do
    slug_str = normalize_slug(org_slug)
    role_str = Atom.to_string(role)

    case get_org_by_slug(slug_str) do
      nil ->
        {:error, :org_not_found}

      %Org{id: org_id} ->
        upsert_membership(user_id, org_id, role_str)
    end
  end

  def set_membership_role(_, _, _), do: {:error, :invalid_input}

  defp normalize_slug(slug) when is_atom(slug), do: Atom.to_string(slug)
  defp normalize_slug(slug) when is_binary(slug), do: slug

  defp upsert_membership(user_id, org_id, role_str) do
    case Repo.get_by(OrgMembership, user_id: user_id, org_id: org_id) do
      nil ->
        %OrgMembership{}
        |> OrgMembership.changeset(%{user_id: user_id, org_id: org_id, role: role_str})
        |> Repo.insert()

      %OrgMembership{role: ^role_str} = existing ->
        # Idempotent: same role, no write.
        {:ok, existing}

      %OrgMembership{} = existing ->
        existing
        |> OrgMembership.changeset(%{role: role_str})
        |> Repo.update()
    end
  end

  # ── Manual-override overlay (Stage 3) ────────────────────────────────

  @doc """
  Lock-aware caller used by `Platform.Accounts.find_or_create_from_oidc/1`.

  If a membership row exists for `{user, root org}` AND its `roles_locked_at`
  is non-nil, this is a no-op and returns `{:ok, existing}` — the manual
  grant wins over BOTH the email-domain rule and the bootstrap-admin
  fallback below. Otherwise the email-domain rule is evaluated and the row
  is upserted via `set_membership_role/3`.

  Root org resolution is structural (`get_root_org/0`, `parent_org_id IS
  NULL`), not slug-based — no operator has to configure `ROOT_ORG_SLUG` just
  to make login work.

  ## Bootstrap-admin fallback

  When no membership row exists yet for `{user, root_org}` AND the root org
  currently has zero memberships at all (checked with a `count()` against
  `org_memberships`, not a cache), the derived role is forced to `:admin`
  regardless of what `derive_role_from_email/1` says. A brand-new install
  has no admin and no way to call `promote_to_admin/2` without one — this is
  how the FIRST person to log in on a fresh root org gets in.

  This is permanently inert once any membership exists on the org: the next
  user to land (any email) is evaluated by the ordinary domain rule (or
  `:member`), never by this fallback again. A long-running install's root org
  already has memberships, so this branch never fires there.

  This is the function the accounts hook should call. `set_membership_role/3`
  remains the unconditional setter for `promote_to_admin/2` /
  `revoke_admin/2`.
  """
  @spec apply_derived_role(%{:id => binary(), :email => any(), optional(atom()) => any()}) ::
          {:ok, OrgMembership.t() | :noop}
          | {:error, :org_not_found}
          | {:error, Ecto.Changeset.t()}
  def apply_derived_role(%{id: user_id, email: email} = user) when is_binary(user_id) do
    case get_root_org() do
      nil ->
        {:error, :org_not_found}

      %Org{id: org_id, slug: org_slug} ->
        case Repo.get_by(OrgMembership, user_id: user_id, org_id: org_id) do
          %OrgMembership{roles_locked_at: %DateTime{}} = locked ->
            # Manual grant wins — skip evaluation entirely.
            {:ok, locked}

          nil ->
            role = derive_role_for_first_membership(org_id, email)
            set_membership_role(user, org_slug, role)

          _existing ->
            role = derive_role_from_email(email)
            set_membership_role(user, org_slug, role)
        end
    end
  end

  def apply_derived_role(_), do: {:error, :invalid_input}

  # Bootstrap-admin fallback: the FIRST membership ever written on an
  # otherwise-empty root org is force-admined, independent of the
  # email-domain rule. Guarded by a live COUNT (not a flag or a cache) so
  # it is provably a no-op the moment any membership exists — including a
  # second brand-new user landing microseconds after the first.
  defp derive_role_for_first_membership(org_id, email) do
    if Repo.aggregate(from(m in OrgMembership, where: m.org_id == ^org_id), :count) == 0 do
      :admin
    else
      derive_role_from_email(email)
    end
  end

  @doc """
  Promote `user` to `:admin` on the root org and set `roles_locked_at`
  so the email-domain rule no longer overrides this row.

  Use for collaborators outside the admin email domain who should hold admin (e.g. a partner
  engineer who needs full operator access despite an external email).

  ## Idempotency

  Re-calling on a row that is already `{role: :admin, roles_locked_at: <non-nil>}`
  is a no-op and returns `{:ok, membership}` without a DB write. Calling
  on a `:member`-with-lock row promotes AND refreshes the lock timestamp.

  ## Options

    * `:org_slug` — an explicit override, resolved by slug. Defaults to
      the install's root org resolved structurally via
      `Platform.Tenancy.get_root_org/0` (`parent_org_id IS NULL`), not by
      slug.
    * `:actor_id` — UUID of the user/agent making the change. Defaults to
      `nil` and `actor_type` defaults to `"system"`.
    * `:actor_type` — one of `Platform.Audit.Event.actor_types/0`. Defaults
      to `"system"` when no `:actor_id` is given, `"user"` otherwise.
    * `:reason` — free-form audit string. Defaults to `nil`.

  ## Audit

  Emits `[:platform, :tenancy, :role_change]` telemetry with action
  `"promote_to_admin"`, which the `Audit.TelemetryHandler` bridges into a
  persisted `Platform.Audit.Event` and broadcasts on PubSub. See the
  `## Audit pipeline` section in the module `@moduledoc`.
  """
  @spec promote_to_admin(
          %{:id => binary(), optional(atom()) => any()},
          keyword()
        ) ::
          {:ok, OrgMembership.t()} | {:error, :org_not_found} | {:error, Ecto.Changeset.t()}
  def promote_to_admin(user, opts \\ []), do: set_managed_role(user, :admin, opts)

  @doc """
  Revoke admin on `user`'s root-org membership — sets `role: :member` AND
  `roles_locked_at` so the email-domain rule cannot re-promote them on
  the next OIDC refresh.

  Use for contractors on the admin email domain who should NOT have admin.

  ## Idempotency

  Re-calling on a row that is already `{role: :member, roles_locked_at: <non-nil>}`
  is a no-op. Calling on `:admin` demotes AND sets the lock.

  ## Options

  Same shape as `promote_to_admin/2` — see there for details.

  ## Audit

  Emits `[:platform, :tenancy, :role_change]` telemetry with action
  `"revoke_admin"`.
  """
  @spec revoke_admin(
          %{:id => binary(), optional(atom()) => any()},
          keyword()
        ) ::
          {:ok, OrgMembership.t()} | {:error, :org_not_found} | {:error, Ecto.Changeset.t()}
  def revoke_admin(user, opts \\ []), do: set_managed_role(user, :member, opts)

  # Core implementation for promote_to_admin / revoke_admin. Force-sets
  # both `role` and `roles_locked_at` on the user's root-org membership row
  # and emits an audit event. Idempotent on already-target rows.
  # Binds only `user_id` (task 01a01041 stage 2): the `= user` binding was
  # unused — the body reaches the membership row through `user_id` alone
  # (`Repo.get_by(OrgMembership, user_id: user_id, …)`, the audit event's
  # `user_id:` field, and `write_managed_membership/5`), and never touches
  # another field of the struct. Dropped rather than underscore-prefixed.
  defp set_managed_role(%{id: user_id}, target_role, opts)
       when is_binary(user_id) and target_role in [:admin, :member] do
    role_str = Atom.to_string(target_role)
    now = DateTime.utc_now()

    case resolve_managed_org(opts) do
      nil ->
        {:error, :org_not_found}

      %Org{id: org_id} ->
        existing = Repo.get_by(OrgMembership, user_id: user_id, org_id: org_id)

        case write_managed_membership(existing, user_id, org_id, role_str, now) do
          {:ok, membership, from_role} ->
            emit_role_change_audit(
              user_id: user_id,
              membership: membership,
              from_role: from_role,
              to_role: role_str,
              action: managed_action_name(target_role),
              opts: opts
            )

            {:ok, membership}

          {:error, _} = err ->
            err
        end
    end
  end

  defp set_managed_role(_, _, _), do: {:error, :invalid_input}

  # An explicit `:org_slug` opt is a real override (e.g. granting admin on
  # a specific non-root tenant) and is resolved by slug, same as before.
  # With no opt, resolve the install's root org structurally
  # (`get_root_org/0`, `parent_org_id IS NULL`) instead of through
  # `root_org_slug/0` — a renamed or freshly-seeded root org has no fixed
  # slug value an operator must know to configure.
  defp resolve_managed_org(opts) do
    case Keyword.fetch(opts, :org_slug) do
      {:ok, slug} -> get_org_by_slug(normalize_slug(slug))
      :error -> get_root_org()
    end
  end

  defp managed_action_name(:admin), do: "promote_to_admin"
  defp managed_action_name(:member), do: "revoke_admin"

  # No row → insert with role + lock.
  defp write_managed_membership(nil, user_id, org_id, role_str, now) do
    %OrgMembership{}
    |> OrgMembership.changeset(%{
      user_id: user_id,
      org_id: org_id,
      role: role_str,
      roles_locked_at: now
    })
    |> Repo.insert()
    |> case do
      {:ok, m} -> {:ok, m, nil}
      {:error, _} = err -> err
    end
  end

  # Row exists, already at target role AND locked → no-op (idempotent).
  defp write_managed_membership(
         %OrgMembership{role: same, roles_locked_at: %DateTime{}} = existing,
         _user_id,
         _org_id,
         same,
         _now
       ) do
    {:ok, existing, same}
  end

  # Row exists, target role but no lock → set the lock only (write).
  defp write_managed_membership(
         %OrgMembership{role: same, roles_locked_at: nil} = existing,
         _user_id,
         _org_id,
         same,
         now
       ) do
    existing
    |> OrgMembership.changeset(%{roles_locked_at: now})
    |> Repo.update()
    |> case do
      {:ok, m} -> {:ok, m, same}
      {:error, _} = err -> err
    end
  end

  # Row exists, role differs (or no lock) → set both.
  defp write_managed_membership(
         %OrgMembership{role: from_role} = existing,
         _user_id,
         _org_id,
         role_str,
         now
       ) do
    existing
    |> OrgMembership.changeset(%{role: role_str, roles_locked_at: now})
    |> Repo.update()
    |> case do
      {:ok, m} -> {:ok, m, from_role}
      {:error, _} = err -> err
    end
  end

  # Emit telemetry on the canonical audit pipeline. The
  # `Audit.TelemetryHandler` persists to `audit_events` and broadcasts to
  # PubSub. Registered in @events on that handler so it actually flows.
  defp emit_role_change_audit(
         user_id: user_id,
         membership: %OrgMembership{} = membership,
         from_role: from_role,
         to_role: to_role,
         action: action,
         opts: opts
       ) do
    actor_id = Keyword.get(opts, :actor_id)

    actor_type =
      Keyword.get(opts, :actor_type, if(actor_id, do: "user", else: "system"))

    reason = Keyword.get(opts, :reason)

    :telemetry.execute(
      [:platform, :tenancy, :role_change],
      %{system_time: System.system_time()},
      %{
        actor_id: actor_id,
        actor_type: actor_type,
        action: action,
        resource_type: "org_membership",
        resource_id: membership.id,
        target_user_id: user_id,
        org_id: membership.org_id,
        from_role: from_role,
        to_role: to_role,
        # ISO 8601 string (not a DateTime struct) because the audit
        # handler's JSON-safe coercion can't traverse arbitrary structs.
        locked_at: iso_or_nil(membership.roles_locked_at),
        reason: reason
      }
    )

    :ok
  end

  defp iso_or_nil(%DateTime{} = dt), do: DateTime.to_iso8601(dt)
  defp iso_or_nil(_), do: nil
end
