defmodule Platform.Responsibilities do
  @moduledoc """
  Context module for the responsibilities registry (ADR-0041 M1 stage 2).

  A "responsibility" is a declarative record of something the platform
  fulfills automatically — a cron job, an event-topic subscription, a
  chat-pattern reaction, or a webhook endpoint — bound to a feature
  (e.g. `meetings.summarize`).

  This module is the CRUD + lookup surface around `Platform.Responsibilities.Responsibility`.
  Later milestones add:

    * the `Provider` behaviour (M1 stage 3) — feature modules implement
      `register/0` returning the attribute maps they want persisted;
    * the `Registry` GenServer (M1 stage 4) — runs `register_all/1` at
      boot to idempotently upsert each provider's declared rows;
    * the M6 router — queries this table via `get_by_trigger/1` /
      `get_by_key/1` to dispatch events to the right provider.

  ## `upsert_by_key/1` contract — declared content vs operator state

  `upsert_by_key/1` is the workhorse for boot-time idempotent
  registration. It replaces the **declared content** fields (everything
  a provider can sensibly redeclare in source) on conflict, but
  deliberately **preserves** two operator-territory fields across
  upserts:

    * `enabled` — operators toggle this via the M7 admin UI to kill or
      revive a responsibility without a code change. Declared rows
      always come back enabled-by-default at first insert; on
      subsequent upserts the operator's value wins.
    * `id` — the upserted row keeps its original UUIDv7 so foreign-key
      references from later milestones stay intact.

  Mutable-via-upsert fields (replaced on conflict, declared rows win):
  `feature`, `trigger_kind`, `trigger_config`, `scope`,
  `context_provided`, `output_contract`, `default_prompt_template`,
  `cost_profile`, `metadata`, `updated_at`.

  **One exception, `trigger_config["operator_set"] == true`.** A stored
  `trigger_config` carrying that marker is KEPT on conflict; the declared
  value is discarded. This is the ONE way an operator's schedule survives
  a deploy (task 01a0e882 stage 2). Only operator writes set it
  (`set_cron_cadence/4` via `Platform.Responsibilities.GoalCadence`); a
  row without the marker is replaced exactly as before.
  """

  import Ecto.Query

  alias Platform.Audit
  alias Platform.Repo
  alias Platform.Responsibilities.{GoalCadence, Responsibility}
  alias Platform.Tenancy

  @typedoc "One of the `trigger_kind` atoms accepted by `get_by_trigger/1`."
  @type trigger_kind :: :cron | :event_topic | :chat_pattern | :webhook

  # Mutable-on-upsert: everything a provider can declare in source.
  # NOT in this list: `:id`, `:key` (conflict_target), `:enabled`
  # (operator-set), `:inserted_at` (only set on first insert).
  # `trigger_config` is replaced UNLESS the stored value carries
  # `"operator_set": true`; see `upsert_on_conflict/0`, which must set
  # exactly these fields.
  @upsert_replace_fields ~w(feature trigger_kind trigger_config scope
                            context_provided output_contract
                            default_prompt_template cost_profile metadata
                            updated_at)a

  @changed_topic "responsibilities:changed"
  @cadence_event_type "platform.responsibilities.cadence_changed"
  @goal_heartbeat_key "agents.goal_heartbeat"

  @doc "List all responsibilities ordered ascending by key."
  @spec list_responsibilities() :: [Responsibility.t()]
  def list_responsibilities do
    Repo.all(from(r in Responsibility, order_by: [asc: r.key]))
  end

  @doc """
  List responsibilities scoped to a single feature, ordered ascending
  by key. Empty list when no rows match — feature filters that miss
  are not an error.
  """
  @spec list_by_feature(String.t()) :: [Responsibility.t()]
  def list_by_feature(feature) when is_binary(feature) do
    Repo.all(from(r in Responsibility, where: r.feature == ^feature, order_by: [asc: r.key]))
  end

  @doc "Get a responsibility by id. Returns `nil` if not found."
  @spec get(String.t()) :: Responsibility.t() | nil
  def get(id) when is_binary(id) do
    Repo.get(Responsibility, id)
  end

  @doc """
  Primary lookup the M6 router uses to resolve a `<feature>.<verb>`
  key to its responsibility row. Returns `nil` if no row matches.
  """
  @spec get_by_key(String.t()) :: Responsibility.t() | nil
  def get_by_key(key) when is_binary(key) do
    Repo.get_by(Responsibility, key: key)
  end

  @doc """
  Return every enabled responsibility whose `trigger_kind` matches the
  supplied atom. Pre-filter used by the M6 router so it never even
  considers disabled rows. Ordered by key for deterministic dispatch
  ordering (matters for chat_pattern collisions).
  """
  @spec get_by_trigger(trigger_kind()) :: [Responsibility.t()]
  def get_by_trigger(kind) when kind in [:cron, :event_topic, :chat_pattern, :webhook] do
    kind_str = Atom.to_string(kind)

    Repo.all(
      from(r in Responsibility,
        where: r.trigger_kind == ^kind_str and r.enabled == true,
        order_by: [asc: r.key]
      )
    )
  end

  @doc "Create a new responsibility. Validates via `Responsibility.changeset/2`."
  @spec create_responsibility(map()) ::
          {:ok, Responsibility.t()} | {:error, Ecto.Changeset.t()}
  def create_responsibility(attrs) do
    %Responsibility{}
    |> Responsibility.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Update an existing responsibility."
  @spec update_responsibility(Responsibility.t(), map()) ::
          {:ok, Responsibility.t()} | {:error, Ecto.Changeset.t()}
  def update_responsibility(%Responsibility{} = responsibility, attrs) do
    responsibility
    |> Responsibility.changeset(attrs)
    |> Repo.update()
  end

  @doc "Delete a responsibility."
  @spec delete_responsibility(Responsibility.t()) ::
          {:ok, Responsibility.t()} | {:error, Ecto.Changeset.t()}
  def delete_responsibility(%Responsibility{} = responsibility) do
    Repo.delete(responsibility)
  end

  @doc """
  Idempotently insert-or-update a responsibility row keyed on `:key`.

  Used by the boot-time provider registration path (M1 stage 3+). On
  conflict with an existing row's `key`, replaces every declared
  content field listed in `@upsert_replace_fields` but **preserves**
  the operator-set `enabled` flag and the original `id`. See the
  moduledoc for the full rationale.

  Returns `{:ok, %Responsibility{}}` on success or
  `{:error, %Ecto.Changeset{}}` if the attrs failed validation. The
  returned struct carries the post-write field values (Postgres
  `RETURNING *` via `returning: true`), so callers can rely on `id`
  being the persisted UUIDv7 whether the row was inserted fresh or
  found by conflict.
  """
  @spec upsert_by_key(map()) :: {:ok, Responsibility.t()} | {:error, Ecto.Changeset.t()}
  def upsert_by_key(attrs) when is_map(attrs) do
    changeset = Responsibility.changeset(%Responsibility{}, attrs)

    if changeset.valid? do
      Repo.insert(changeset,
        on_conflict: upsert_on_conflict(),
        conflict_target: :key,
        returning: true
      )
    else
      # Surface the validation error without round-tripping to Postgres.
      {:error, %{changeset | action: :insert}}
    end
  end

  # `{:replace, @upsert_replace_fields}` with ONE difference:
  # `trigger_config` keeps the stored value when it carries the operator
  # marker. `upsert_replace_fields/0` (test-visible) pins that this set
  # list and the attribute name the same fields.
  defp upsert_on_conflict do
    from(r in Responsibility,
      update: [
        set: [
          feature: fragment("EXCLUDED.feature"),
          trigger_kind: fragment("EXCLUDED.trigger_kind"),
          trigger_config:
            fragment(
              "CASE WHEN ?->>'operator_set' = 'true' THEN ? ELSE EXCLUDED.trigger_config END",
              r.trigger_config,
              r.trigger_config
            ),
          scope: fragment("EXCLUDED.scope"),
          context_provided: fragment("EXCLUDED.context_provided"),
          output_contract: fragment("EXCLUDED.output_contract"),
          default_prompt_template: fragment("EXCLUDED.default_prompt_template"),
          cost_profile: fragment("EXCLUDED.cost_profile"),
          metadata: fragment("EXCLUDED.metadata"),
          updated_at: fragment("EXCLUDED.updated_at")
        ]
      ]
    )
  end

  @doc false
  # Test seam: the fields `upsert_by_key/1` overwrites on conflict, read
  # from the on_conflict query itself so a field added to one list and not
  # the other is caught.
  @spec upsert_replace_fields() :: {[atom()], [atom()]}
  def upsert_replace_fields do
    %Ecto.Query{updates: [%{expr: [set: set]}]} = upsert_on_conflict()
    {Enum.sort(@upsert_replace_fields), set |> Keyword.keys() |> Enum.sort()}
  end

  # ── operator cadence writes (task 01a0e882 stage 2) ────────────────────────

  @doc """
  Set how often agents check progress on their goal: the cadence of the
  per-install `agents.goal_heartbeat` row. See `set_cron_cadence/4`.
  """
  @spec set_goal_heartbeat_cadence(any(), GoalCadence.cadence(), keyword()) ::
          {:ok, Responsibility.t() | :unchanged}
          | {:error, :forbidden | :not_found | :bad_hour | :bad_cadence | term()}
  def set_goal_heartbeat_cadence(actor, cadence, opts \\ []) do
    set_cron_cadence(actor, @goal_heartbeat_key, cadence, opts)
  end

  @doc """
  The `agents.goal_heartbeat` row's cadence as `GoalCadence.from_row/1`
  reads it; hourly when the row does not exist.
  """
  @spec goal_heartbeat_cadence() :: GoalCadence.reading()
  def goal_heartbeat_cadence do
    case get_by_key(@goal_heartbeat_key) do
      %Responsibility{} = row -> GoalCadence.from_row(row)
      nil -> %{cadence: :hourly, hour_utc: nil}
    end
  end

  @doc """
  Operator write of a cron responsibility's cadence.

  Admin-only, enforced HERE so every caller is gated:
  `Platform.Tenancy.root_admin?/1` or `{:error, :forbidden}`. `opts[:hour_utc]`
  is required for `:daily`.

  Inside one transaction the row is locked `FOR UPDATE`, the current
  cadence read with `GoalCadence.from_row/1`, and when it already equals
  the requested one the call returns `{:ok, :unchanged}` with no write
  and no audit row. Otherwise the row update and one
  `platform.responsibilities.cadence_changed` audit row (old and new
  cadence, hour, expression, enabled) commit together or not at all.

  `:off` sets `enabled: false` and leaves the expression and the prompt
  alone, so `get_by_trigger(:cron)` drops the row and no tick reaches it.

  Only AFTER the commit, and only on a real change, broadcasts
  `{:responsibilities_changed, :cron}` on `"responsibilities:changed"`,
  which `Platform.Responsibilities.Router` consumes to reload without a
  restart. Broadcasting inside the transaction would let the Router
  re-read the pre-commit row.
  """
  @spec set_cron_cadence(any(), String.t(), GoalCadence.cadence(), keyword()) ::
          {:ok, Responsibility.t() | :unchanged}
          | {:error, :forbidden | :not_found | :bad_hour | :bad_cadence | term()}
  def set_cron_cadence(actor, key, cadence, opts \\ []) when is_binary(key) do
    hour_utc = Keyword.get(opts, :hour_utc)

    with :ok <- authorize_cadence_write(actor),
         {:ok, _} <- GoalCadence.to_trigger(cadence, hour_utc) do
      result =
        Repo.transaction(fn ->
          row =
            Repo.one(from(r in Responsibility, where: r.key == ^key, lock: "FOR UPDATE")) ||
              Repo.rollback(:not_found)

          write_cadence(actor, row, cadence, hour_utc)
        end)

      case result do
        {:ok, :unchanged} ->
          {:ok, :unchanged}

        {:ok, %Responsibility{} = updated} ->
          Phoenix.PubSub.broadcast(
            Platform.PubSub,
            @changed_topic,
            {:responsibilities_changed, :cron}
          )

          {:ok, updated}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp authorize_cadence_write(actor) do
    if Tenancy.root_admin?(actor), do: :ok, else: {:error, :forbidden}
  end

  defp write_cadence(actor, %Responsibility{} = row, cadence, hour_utc) do
    old = GoalCadence.from_row(row)
    new = %{cadence: cadence, hour_utc: if(cadence == :daily, do: hour_utc)}

    if old == new do
      :unchanged
    else
      {:ok, attrs} = GoalCadence.to_trigger(cadence, hour_utc, row.trigger_config)

      with {:ok, updated} <- update_responsibility(row, attrs),
           {:ok, _event} <- Audit.record(cadence_audit_attrs(actor, row, updated, old, new)) do
        updated
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end
  end

  defp cadence_audit_attrs(actor, before, updated, old, new) do
    %{
      event_type: @cadence_event_type,
      action: "responsibility_cadence_changed",
      actor_id: actor.id,
      actor_type: "user",
      resource_type: "responsibility",
      resource_id: before.id,
      metadata: %{
        "key" => before.key,
        "old_cadence" => Atom.to_string(old.cadence),
        "new_cadence" => Atom.to_string(new.cadence),
        "old_hour_utc" => old.hour_utc,
        "new_hour_utc" => new.hour_utc,
        "old_expression" => expression_of(before),
        "new_expression" => expression_of(updated),
        "old_enabled" => before.enabled,
        "new_enabled" => updated.enabled
      }
    }
  end

  defp expression_of(%Responsibility{trigger_config: config}) when is_map(config) do
    Map.get(config, "expression") || Map.get(config, :expression)
  end

  defp expression_of(_), do: nil

  @doc """
  Register every responsibility declared by `provider_module` (M1 stage 3).

  Validates that the supplied module is loaded and implements the
  `Platform.Responsibilities.Provider` `register/0` callback, then calls
  it and pipes each returned attribute map through `upsert_by_key/1`.

  Fail-fast: the first upsert failure short-circuits and returns
  `{:error, {provider_module, reason}}`. `register_all/1` is the
  caller you want at boot when "one bad provider must not poison the
  others" — this single-module variant is the building block.

  Failure tags:

    * `:module_not_loaded` — `Code.ensure_loaded?/1` returned false;
    * `:not_a_provider` — module exists but doesn't export `register/0`;
    * `{:invalid_attrs, %Ecto.Changeset{}}` — `register/0` returned a
      map that failed validation;
    * `{:bad_return, term}` — `register/0` returned something other than
      a list.

  `opts`:

    * `:metadata` — a map merged into every declared row's `metadata`
      before the upsert. The Registry passes
      `%{"contributed_by" => inspect(extension)}` for an extension's
      handlers (task 01a22de1 stage 4). `metadata` is replaced on conflict,
      so the stamp follows the row's key at every boot.
  """
  @spec register(module(), keyword()) ::
          {:ok, [Responsibility.t()]} | {:error, {module(), term()}}
  def register(provider_module, opts \\ []) when is_atom(provider_module) do
    stamp = Keyword.get(opts, :metadata, %{})

    with :ok <- ensure_provider(provider_module),
         attrs_list when is_list(attrs_list) <- safe_register(provider_module) do
      upsert_each(provider_module, Enum.map(attrs_list, &stamp_metadata(&1, stamp)), [])
    else
      {:error, reason} -> {:error, {provider_module, reason}}
      other -> {:error, {provider_module, {:bad_return, other}}}
    end
  end

  @doc """
  Register every provider in `provider_modules`, aggregating results.

  Per-provider failures are **collected into `:errors`** rather than
  short-circuiting — a single bad provider must not prevent the rest
  from registering (ADR-0041 M1 boot-safety requirement). The return is
  always `{:ok, %{ok: [...], errors: [...]}}`; this function never
  raises and never returns `{:error, _}`.

    * `:ok` — flat list of `%Responsibility{}` rows successfully
      upserted across every provider, in input order.
    * `:errors` — list of `{provider_module, reason}` tuples for every
      provider that failed, using the same tags `register/1` returns.

  Duplicate-key semantics: when two providers declare the same `key`,
  the second writer wins because each call goes through
  `upsert_by_key/1`'s `ON CONFLICT (key) DO UPDATE` path.
  """
  @spec register_all([module()]) ::
          {:ok, %{ok: [Responsibility.t()], errors: [{module(), term()}]}}
  def register_all(provider_modules) when is_list(provider_modules) do
    {oks, errors} =
      Enum.reduce(provider_modules, {[], []}, fn mod, {ok_acc, err_acc} ->
        case register(mod) do
          {:ok, rows} -> {ok_acc ++ rows, err_acc}
          {:error, {^mod, _reason} = err} -> {ok_acc, [err | err_acc]}
        end
      end)

    {:ok, %{ok: oks, errors: Enum.reverse(errors)}}
  end

  # ── prompt-template audit (task 01a0a74d stage 3) ──────────────────────────

  @typedoc """
  Verdict for one responsibility's declared `default_prompt_template`.

  Mirrors the taxonomy `Router.render_default_template/2` already produces
  per fire, minus the context: `:none` is the router's `{:absent, :legacy}`
  (the key never named a template), `{:missing, slug}` is
  `{:absent, {:template_missing, slug}}`, `{:blank, slug}` is
  `{:absent, {:template_blank, slug}}`. Deliberately the SAME words, so a
  boot-time verdict and a per-fire log line about the same key read as the
  same finding rather than as two problems.

  `{:blank, slug}` is decided on the STORED body here, where the router
  decides it on the RENDERED body. A row whose content is non-blank but
  renders blank for some particular context cannot be known before the
  fire, so this is the strictly weaker check — it catches the row that is
  empty for everyone, which is the one knowable with zero fires.
  """
  @type prompt_template_verdict ::
          :resolved | :none | {:missing, String.t()} | {:blank, String.t()}

  @typedoc "One `prompt_template_audit/0` row."
  @type prompt_template_audit_entry :: %{
          key: String.t(),
          trigger_kind: String.t() | nil,
          slug: String.t() | nil,
          status: prompt_template_verdict()
        }

  @doc """
  Audit every persisted responsibility's `default_prompt_template` against
  the `prompt_templates` table (task `01a0a74d` stage 3, acceptance item 5).

  Returns one entry per responsibility key, sorted by key. This is the
  single read that `Registry`'s boot-time audit, the
  `mix responsibilities.prompt_audit` task and the `/admin/prompts`
  declared-but-unbacked row all go through — it is public precisely so
  those three cannot drift into three different definitions of "orphan".

  The gap this closes: everything the router knows about a missing template
  it learns per FIRE and writes to a log. A cron key that fires once a day
  at 23:00 UTC announces its own breakage once a day, into a container log,
  after the agent has already received an empty prompt. The same fact is
  knowable at registration time with zero fires, because the slug is
  declared in source.

  Never raises: a caller may be a boot path running against a database whose
  `prompt_templates` rows are not seeded yet (every fresh test database
  before `seed_defaults/0`), and an audit that took the app down would be a
  worse defect than the one it reports.
  """
  @spec prompt_template_audit() :: [prompt_template_audit_entry()]
  def prompt_template_audit do
    prompt_template_audit(list_responsibilities())
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Audit an explicit list of responsibilities.

  Same contract as `prompt_template_audit/0`; takes the rows rather than
  reading them so `Registry.do_register/1` can audit exactly what it just
  registered instead of issuing a second query whose answer could differ.
  """
  @spec prompt_template_audit([Responsibility.t()]) :: [prompt_template_audit_entry()]
  def prompt_template_audit(responsibilities) when is_list(responsibilities) do
    responsibilities
    |> Enum.map(fn %Responsibility{} = r ->
      %{
        key: r.key,
        trigger_kind: r.trigger_kind,
        slug: r.default_prompt_template,
        status: prompt_template_status(r.default_prompt_template)
      }
    end)
    |> Enum.sort_by(& &1.key)
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  # `trigger_kind` values that fire with nobody watching. Kept as a list
  # rather than `== "cron"` so a future unattended trigger is a one-word
  # change at the place the rule is stated.
  @unattended_triggers ~w(cron)

  @doc """
  Whether a responsibility with this `trigger_kind` fires with nobody
  watching (a clock), as opposed to behind a human event.

  The one rule both `mix responsibilities.prompt_audit` (which fails only on
  an unattended key with a missing or blank template) and the Registry's
  boot audit (which logs such a key at error level and any other at warning)
  apply.
  """
  @spec unattended_trigger?(String.t() | nil) :: boolean()
  def unattended_trigger?(trigger_kind), do: trigger_kind in @unattended_triggers

  @doc """
  The subset of `prompt_template_audit/1` whose verdict is a defect —
  `{:missing, slug}` or `{:blank, slug}`.

  `:none` is NOT a defect and is excluded: a responsibility that names no
  template is a legacy-path key, which is a different (and deliberate)
  state. Folding it in here would make the orphan list permanently
  non-empty and therefore permanently ignored.
  """
  @spec prompt_template_orphans([prompt_template_audit_entry()]) ::
          [prompt_template_audit_entry()]
  def prompt_template_orphans(entries) when is_list(entries) do
    Enum.filter(entries, fn
      %{status: {:missing, _}} -> true
      %{status: {:blank, _}} -> true
      _ -> false
    end)
  end

  defp prompt_template_status(slug) when is_binary(slug) do
    case String.trim(slug) do
      "" ->
        :none

      slug ->
        case Platform.Orchestration.PromptTemplates.get_template_by_slug(slug) do
          nil -> {:missing, slug}
          %{content: content} when is_binary(content) -> blank_or_resolved(content, slug)
          _ -> {:blank, slug}
        end
    end
  end

  defp prompt_template_status(_), do: :none

  defp blank_or_resolved(content, slug) do
    if String.trim(content) == "", do: {:blank, slug}, else: :resolved
  end

  # ── register/1 helpers ─────────────────────────────────────────────────────

  defp ensure_provider(mod) do
    cond do
      not Code.ensure_loaded?(mod) -> {:error, :module_not_loaded}
      not function_exported?(mod, :register, 0) -> {:error, :not_a_provider}
      true -> :ok
    end
  end

  defp safe_register(mod) do
    mod.register()
  end

  defp stamp_metadata(attrs, stamp) when map_size(stamp) == 0, do: attrs

  defp stamp_metadata(attrs, stamp) when is_map(attrs) do
    key = if Map.has_key?(attrs, "metadata"), do: "metadata", else: :metadata
    Map.update(attrs, key, stamp, &Map.merge(&1 || %{}, stamp))
  end

  defp stamp_metadata(attrs, _stamp), do: attrs

  defp upsert_each(_mod, [], acc), do: {:ok, Enum.reverse(acc)}

  defp upsert_each(mod, [attrs | rest], acc) do
    case upsert_by_key(attrs) do
      {:ok, row} -> upsert_each(mod, rest, [row | acc])
      {:error, %Ecto.Changeset{} = cs} -> {:error, {mod, {:invalid_attrs, cs}}}
    end
  end

  # ── Runtime dispatch surface (ADR-0044 stage 2) ────────────────────────────
  #
  # `fire/2` is the one-shot dispatch API call sites use to hand an event
  # off to whichever agent currently holds the responsibility. It is a
  # thin delegate to `Platform.Responsibilities.Router.fire/2` — the
  # canonical runtime dispatch surface stood up in ADR-0041 M6.
  #
  # The progressive-enhancement contract (ADR-0044) is unchanged:
  # unfilled responsibilities and unseeded keys are valid steady
  # states, not failures, and call sites may invoke `fire/2` from
  # within lifecycle transitions (plan-submit hook, stage-complete
  # hook) without treating either as an error.
  #
  # What changed (ADR-0046 member 1, stage 2): this function used to
  # express that contract by *laundering* every Router outcome into a
  # flat `:ok`. That made a genuine dispatch failure indistinguishable
  # from "nobody home" at every call site — the bug ADR-0046 line 79-83
  # names explicitly. The normalisation is gone. `fire/2` now returns
  # the Router result verbatim and callers decide, with `outcome/1`
  # below as the single shared mapping onto the ADR's
  # `complete | not_applicable | failed` vocabulary.
  #
  # The progressive-enhancement guarantee is preserved by the *shape*
  # instead: both "nothing to do" states stay in the ok channel
  # (`{:ok, :unfilled}`, `{:ok, :unknown_responsibility}`), so a caller
  # that only cares about "did this blow up" can still match `{:ok, _}`.

  @typedoc """
  Every value `fire/2` can return.

  The `Router.fire_trigger/3` union plus `{:ok, :unknown_responsibility}`,
  which only the key-lookup layer (`Router.fire/2`) can produce.
  """
  @type fire_result ::
          Platform.Responsibilities.Router.fire_outcome() | {:ok, :unknown_responsibility}

  @doc """
  Fire a responsibility trigger by canonical key.

  Delegates to `Platform.Responsibilities.Router.fire/2`. Accepts either
  the canonical dotted string key (`"architecture.review_plan"`) or an
  atom shorthand (`:architecture_review_plan`) — the Router
  canonicalises atom shorthands by replacing the first underscore with
  a dot.

  ## Return contract

  The Router result, verbatim — see `t:fire_result/0`:

    * `{:ok, :dispatched}` — an assignee was resolved and the dispatch
      was handed off. On the native path this means the handoff was
      accepted, not that the agent responded (see
      `Platform.Responsibilities.Router` moduledoc, "Honesty limit").
    * `{:ok, :unfilled}` — the row exists but no agent holds it.
    * `{:ok, :placeholder}` — the row declares
      `metadata["dispatch"] == "inert"` and is deliberately not
      dispatchable yet; nothing was attempted.
    * `{:ok, :no_measurement}` — a native assignee's provider refused
      `build_prompt/1` with `{:no_measurement, reason}` (see
      `Platform.Responsibilities.Router.dispatch_native/6`); there was
      nothing to do, so the native hand-off was skipped entirely.
    * `{:ok, :unknown_responsibility}` — no row is seeded for the key.
    * `{:ok, :handled}` — an assignee was resolved and the provider did
      the whole job server-side in `gather_context/2` (today only
      `ux.friction_watch`); nothing was dispatched.
    * `{:error, term}` — an assignee existed and the dispatch failed.

  The three middle values are progressive-enhancement states, NOT
  failures; `{:error, _}` is a real failure. Use `outcome/1` to collapse
  them onto the ADR-0046 vocabulary rather than re-deriving the mapping.

  Before ADR-0046 member 1 stage 2 this function returned a flat `:ok`
  for the first three cases, so a failed dispatch was invisible to every
  caller. Call sites that only need "did this blow up" can match
  `{:ok, _}`.

  `fire/2` still never raises — the Router's internal
  `try/rescue/catch :exit` envelope converts dispatch crashes into
  `{:error, _}`. Call sites hooking `fire/2` from a lifecycle transition
  (`Platform.Tasks.submit_plan_for_review/1`,
  `Platform.Tasks.PlanEngine.after_stage_completed/1`) should keep their
  belt-and-braces wrap regardless: those run inside Ecto transactions
  where a raise rolls back a validation update.
  """
  @spec fire(atom() | binary(), map()) :: fire_result()
  def fire(key, trigger_meta \\ %{}) when is_map(trigger_meta) do
    Platform.Responsibilities.Router.fire(key, trigger_meta)
  end

  @doc """
  Map a `fire/2` result onto the ADR-0046 per-step outcome vocabulary.

  `docs/decisions/0046-design-and-architecture-phases-in-planning.md:77-83`
  defines three per-step outcomes and requires that `not_applicable` and
  `failed` are never conflated:

      iex> Platform.Responsibilities.outcome({:ok, :dispatched})
      :complete
      iex> Platform.Responsibilities.outcome({:ok, :handled})
      :complete
      iex> Platform.Responsibilities.outcome({:ok, :unfilled})
      :not_applicable
      iex> Platform.Responsibilities.outcome({:ok, :placeholder})
      :not_applicable
      iex> Platform.Responsibilities.outcome({:ok, :no_measurement})
      :not_applicable
      iex> Platform.Responsibilities.outcome({:ok, :unknown_responsibility})
      :not_applicable
      iex> Platform.Responsibilities.outcome({:error, {:dispatch_failed, :timeout}})
      :failed

  ## Why this lives here

  Every member of the ADR-0046 stack needs this mapping. If each derives
  it independently, one of them will eventually map `:unfilled` onto
  `:failed` (or the reverse) and re-open the bug this contract closes.
  This is the single shared surface — import it, do not re-implement it.

  ## No catch-all clause, on purpose

  There is deliberately no `def outcome(_), do: :failed`. An unrecognised
  shape means the fire contract grew a value this mapping has not
  considered, and a `FunctionClauseError` at the call site is the correct,
  loud answer — a silent mis-map into `:failed` would report a failure for
  a step that may have succeeded.

  **Consequence for transaction call sites:** because this function CAN
  raise, do not invoke it unguarded from inside an Ecto transaction. The
  hooks at `Platform.Tasks.fire_architecture_review_plan/1` and
  `Platform.Tasks.PlanEngine.after_stage_completed/1` run inside
  `evaluate_validation/2`'s transaction, where a raise rolls back the
  validation update. Call `outcome/1` outside the transaction, or wrap it
  in the same `try/rescue` envelope those hooks already use for `fire/2`.
  """
  @spec outcome(term()) :: :complete | :not_applicable | :failed
  def outcome({:ok, :dispatched}), do: :complete
  # The provider did the whole job server-side (`{:handled, _}` from
  # `gather_context/2`, task 01a1af00 stage 2): the step completed.
  def outcome({:ok, :handled}), do: :complete
  def outcome({:ok, :unfilled}), do: :not_applicable
  # A declared-inert row (`metadata["dispatch"] == "inert"`) never
  # reached a dispatch, so the step did not fail — there was nothing
  # applicable to do. Mapping it to `:failed` would report a broken step
  # for a key the codebase deliberately has not finished.
  def outcome({:ok, :placeholder}), do: :not_applicable
  # A row whose contributing extension is no longer registered (task
  # 01a22de1 stage 4): skipped before any dispatch, nothing to do.
  def outcome({:ok, :contributor_absent}), do: :not_applicable
  # A row whose feature is retired (task 01a22de1 stage 5): never dispatched.
  def outcome({:ok, :retired}), do: :not_applicable
  # A native provider refusal that means "nothing to do" (currently only
  # `AgentsGoalHeartbeat`'s `:no_measurement`) skipped the dispatch
  # entirely — not a failure, and distinct from `:unfilled` because an
  # assignee DID exist.
  def outcome({:ok, :no_measurement}), do: :not_applicable
  def outcome({:ok, :unknown_responsibility}), do: :not_applicable
  def outcome({:error, _reason}), do: :failed
end
