defmodule Platform.Skills do
  @moduledoc """
  Context for the Skills domain (Skill Library).

  Skills are markdown playbooks that describe how agents should work within a
  domain. They can be attached to projects, epics, or tasks and are bundled
  into dispatch context for federated agents.

  ## Inheritance

  `resolve_skills/1` walks the task hierarchy (project → epic → task) and
  returns a deduplicated list of `{skill, source}` tuples. Skills attached at
  the project level apply to all tasks in that project, epic-level skills apply
  to tasks in that epic, and task-level skills are task-specific.
  """

  import Ecto.Query
  import Ecto.Changeset, only: [get_field: 2, get_change: 2]

  alias Platform.Repo
  alias Platform.Skills.{Skill, SkillAttachment}
  alias Platform.Tasks.Task

  # ── CRUD ─────────────────────────────────────────────────────────────────

  @core_owner "core"
  @plugin_prefix "plugin:"

  @doc """
  The owner a core-seeded, core-refreshed skill row carries (`"core"`).
  See "Ownership" in `refresh_core_defaults/0`.
  """
  @spec core_owner() :: String.t()
  def core_owner, do: @core_owner

  @doc """
  The runtime plugin (folder name) that bundles `skill`, else nil. Needs
  `:owner` loaded (`with_owner/1`).
  """
  @spec plugin_of(map()) :: String.t() | nil
  def plugin_of(%{owner: @plugin_prefix <> name}), do: name
  def plugin_of(_skill), do: nil

  @doc """
  `query` with `:owner` selected. The schema does not load it by default
  (see `Platform.Skills.Skill`), so every owner-aware read goes through here.
  """
  def with_owner(query \\ Skill), do: select_merge(query, [s], %{owner: s.owner})

  @doc "List all skills, ordered by name, with `:owner` loaded."
  def list_skills do
    Skill
    |> with_owner()
    |> order_by([s], asc: s.name)
    |> Repo.all()
  end

  @doc """
  Get a skill by ID. `owner: true` loads `:owner`; without it the read is
  the plain schema read older migrations rely on.
  """
  def get_skill(id, opts \\ []) do
    # `skill_get` accepts a slug OR an id and skills/tool_handlers.ex:49 routes
    # any non-empty binary straight here, so a slug reaching the id branch is
    # DESIGNED traffic, not a malformed input. nil sends it to the slug branch.
    cond do
      not Platform.UUID.valid?(id) -> nil
      opts[:owner] -> with_owner() |> where([s], s.id == ^id) |> Repo.one()
      true -> Repo.get(Skill, id)
    end
  end

  @doc """
  Get a skill by slug. `owner: true` loads `:owner`; without it this is the
  plain schema read that migrations older than the owner column call.
  """
  def get_skill_by_slug(slug, opts \\ []) do
    if opts[:owner],
      do: with_owner() |> where([s], s.slug == ^slug) |> Repo.one(),
      else: Repo.get_by(Skill, slug: slug)
  end

  @doc """
  Create a new skill, as the org.

  When a runtime plugin's skill already holds the name (canvas S6), the
  org's write wins: that row takes the org's name, description and content
  and becomes the org's (owner nil), and the plugin's next sync reports it
  as kept by the install.
  """
  def create_skill(attrs) do
    changeset = Skill.changeset(%Skill{}, attrs)

    case plugin_held(get_field(changeset, :slug), get_field(changeset, :name), nil) do
      %Skill{} = held -> update_skill(held, attrs)
      nil -> Repo.insert(changeset)
    end
  end

  @doc """
  Update an existing skill, as the org.

  The row becomes the org's (owner nil), whoever kept it: a core-refreshed
  row is no longer refreshed and a plugin's row is no longer the plugin's,
  so an org edit is never overwritten. Renaming onto a name a plugin's skill
  holds replaces the plugin's row (canvas S6).

  Migrations older than the owner column call this only when they change a
  row's content; on a fresh database the seeded body already carries their
  change, so they do not reach it there.
  """
  def update_skill(%Skill{} = skill, attrs) do
    changeset = Skill.changeset(skill, attrs)

    Repo.transaction(fn ->
      if changeset.valid? and get_change(changeset, :name) do
        case plugin_held(get_field(changeset, :slug), get_field(changeset, :name), skill.id) do
          %Skill{} = held -> Repo.delete!(held)
          nil -> :ok
        end
      end

      case Repo.update(changeset) do
        {:ok, updated} ->
          from(s in Skill, where: s.id == ^updated.id and not is_nil(s.owner))
          |> Repo.update_all(set: [owner: nil])

          %{updated | owner: nil}

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  # The plugin-kept row holding `slug` or `name`, other than `except_id`.
  defp plugin_held(slug, name, except_id) when is_binary(slug) and is_binary(name) do
    pattern = @plugin_prefix <> "%"

    with_owner()
    |> where([s], (s.slug == ^slug or s.name == ^name) and like(s.owner, ^pattern))
    |> then(fn q -> if except_id, do: where(q, [s], s.id != ^except_id), else: q end)
    |> limit(1)
    |> Repo.one()
  end

  defp plugin_held(_slug, _name, _except_id), do: nil

  @doc """
  The runtime plugin whose skill holds the name `name` (by its slug), else
  nil: what the skill editor warns about before saving (canvas S6).
  """
  @spec plugin_holding(term()) :: String.t() | nil
  def plugin_holding(name) when is_binary(name) and name != "" do
    name |> derive_slug() |> plugin_held(name, nil) |> plugin_of()
  end

  def plugin_holding(_name), do: nil

  @doc "Delete a skill. Cascades to all attachments."
  def delete_skill(%Skill{} = skill) do
    Repo.delete(skill)
  end

  # ── Attachments ──────────────────────────────────────────────────────────

  @doc """
  Attach a skill to an entity (project, epic, or task).

  Returns `{:ok, attachment}` or `{:error, changeset}`. The unique constraint
  on `(skill_id, entity_type, entity_id)` prevents duplicate attachments.
  """
  def attach_skill(skill_id, entity_type, entity_id) do
    %SkillAttachment{}
    |> SkillAttachment.changeset(%{
      skill_id: skill_id,
      entity_type: entity_type,
      entity_id: entity_id
    })
    |> Repo.insert()
  end

  @doc """
  Detach a skill from an entity.

  Returns `:ok` or `{:error, :not_found}`.
  """
  def detach_skill(skill_id, entity_type, entity_id) do
    case Repo.get_by(SkillAttachment,
           skill_id: skill_id,
           entity_type: entity_type,
           entity_id: entity_id
         ) do
      nil ->
        {:error, :not_found}

      attachment ->
        {:ok, _} = Repo.delete(attachment)
        :ok
    end
  end

  @doc """
  Return all skills attached to a specific entity.
  """
  def skills_for_entity(entity_type, entity_id) do
    Skill
    |> join(:inner, [s], sa in SkillAttachment,
      on: sa.skill_id == s.id and sa.entity_type == ^entity_type and sa.entity_id == ^entity_id
    )
    |> order_by([s], asc: s.name)
    |> Repo.all()
  end

  @doc """
  Resolve all skills for a task by walking the hierarchy.

  Returns a list of `{%Skill{}, source}` tuples where source is
  `"project"`, `"epic"`, or `"task"`. Skills are deduplicated by ID —
  task-level wins over epic, epic over project.
  """
  @spec resolve_skills(String.t()) :: [{Skill.t(), String.t()}]
  def resolve_skills(task_id) do
    # `task_id` arrives on a run-dispatch payload (ContextHydrator).
    task = if Platform.UUID.valid?(task_id), do: Repo.get(Task, task_id)

    case task do
      nil ->
        []

      task ->
        task = Repo.preload(task, [:project, :epic])

        # Gather skills at each level, task first (for dedup priority)
        task_skills = skills_with_source("task", task.id)

        epic_skills =
          if task.epic, do: skills_with_source("epic", task.epic.id), else: []

        project_skills =
          if task.project, do: skills_with_source("project", task.project.id), else: []

        # Task-level wins, then epic, then project (dedup by skill.id)
        (task_skills ++ epic_skills ++ project_skills)
        |> Enum.uniq_by(fn {skill, _source} -> skill.id end)
    end
  end

  @doc """
  Seed the default skills registry from the hardcoded `do_default_skills/0`
  list: insert each default whose slug is missing; an existing row is left
  alone.

  Called by migrations, some of them older than the `owner` column, so it
  reads and writes ONLY the columns every one of them has (an explicit
  `select:` and an `insert_all` field list). It never loads `%Skill{}`
  whole: a migration that runs before a column exists must not select it.
  The slug is derived as `Skill.changeset/2` derives it.

  Idempotent — a second call is a no-op, and `on_conflict: :nothing` makes
  a concurrent one harmless. Refreshing a seeded body is
  `refresh_core_defaults/0`'s job.
  """
  @spec seed_defaults() :: :ok
  def seed_defaults do
    defaults = do_default_skills()
    slugs = Enum.map(defaults, &derive_slug(&1.name))

    existing =
      from(s in Skill, where: s.slug in ^slugs, select: s.slug)
      |> Repo.all()
      |> MapSet.new()

    # One timestamp for both columns: "never edited" is
    # `updated_at == inserted_at` (`claim_unedited/1`).
    now = DateTime.utc_now()

    rows =
      for skill <- defaults,
          slug <- [derive_slug(skill.name)],
          not MapSet.member?(existing, slug) do
        %{
          id: Platform.Types.UUIDv7.generate(),
          name: skill.name,
          slug: slug,
          description: skill.description,
          content: skill.content,
          inserted_at: now,
          updated_at: now
        }
      end

    if rows != [], do: Repo.insert_all(Skill, rows, on_conflict: :nothing)
    :ok
  end

  @doc """
  The one entry point that keeps core's seeded skills current on an
  existing install. It:

    1. seeds any missing default (`seed_defaults/0`);
    2. claims every default row nobody ever edited (`claim_unedited/1`);
    3. rewrites the description and content of every row owned by `"core"`
       whose text differs from the code's.

  Run by migration `20261205210000_add_owner_to_skills.exs`, and by any
  later migration that ships a changed default body (call
  `Platform.Skills.refresh_core_defaults()` from its `up/0`). Needs the
  `owner` column, so it must not be called from a migration older than
  that one; `seed_defaults/0` is the call for those.

  ## Ownership

  `owner` nil is the org's row and is never written by core or a plugin;
  `"core"` is refreshed here; `"plugin:<name>"` is kept by that runtime
  plugin (`Platform.Plugins.BundledSkills`). An org write through
  `create_skill/1` or `update_skill/2` makes a row the org's. This is
  bookkeeping for precedence and display, not a security boundary.

  Returns how many rows it rewrote.
  """
  @spec refresh_core_defaults() :: non_neg_integer()
  def refresh_core_defaults do
    :ok = seed_defaults()
    defaults = do_default_skills()
    claim_unedited(Enum.map(defaults, &derive_slug(&1.name)))

    current =
      from(s in Skill,
        where: s.owner == ^@core_owner,
        select: {s.slug, {s.id, s.description, s.content}}
      )
      |> Repo.all()
      |> Map.new()

    now = DateTime.utc_now()

    Enum.reduce(defaults, 0, fn skill, refreshed ->
      case Map.get(current, derive_slug(skill.name)) do
        {id, description, content}
        when description != skill.description or content != skill.content ->
          {n, _} =
            from(s in Skill, where: s.id == ^id and s.owner == ^@core_owner)
            |> Repo.update_all(
              set: [description: skill.description, content: skill.content, updated_at: now]
            )

          refreshed + n

        _ ->
          refreshed
      end
    end)
  end

  @doc """
  The never-edited claim rule, for any seeded default: gives every row in
  `slugs` that still has no owner AND was never edited since it was
  inserted (`updated_at == inserted_at`) to core (owner `"core"`), so
  `refresh_core_defaults/0` keeps its body current. A row anyone edited is
  the org's and is never claimed, so an org edit is never overwritten. The
  claim does not touch `updated_at`.

  Returns how many rows it claimed.
  """
  @spec claim_unedited([String.t()]) :: non_neg_integer()
  def claim_unedited(slugs) when is_list(slugs) do
    {n, _} =
      from(s in Skill,
        where: s.slug in ^slugs and is_nil(s.owner) and s.updated_at == s.inserted_at
      )
      |> Repo.update_all(set: [owner: @core_owner])

    n
  end

  @doc "The slug `Skill.changeset/2` derives from `name`."
  @spec slug_for(String.t()) :: String.t()
  def slug_for(name) when is_binary(name), do: derive_slug(name)

  @doc """
  Core's seeded defaults as this release ships them, each with the slug
  `seed_defaults/0` gives it: `%{slug, name, description, content}`.
  """
  @spec shipped_defaults() :: [
          %{slug: String.t(), name: String.t(), description: String.t(), content: String.t()}
        ]
  def shipped_defaults do
    Enum.map(do_default_skills(), &Map.put(&1, :slug, derive_slug(&1.name)))
  end

  @doc """
  `%{slug => content}` for every seeded default, the second argument of
  `seeded_update_available?/2`. Build it once when checking many rows.
  """
  @spec shipped_contents() :: %{String.t() => String.t()}
  def shipped_contents, do: Map.new(shipped_defaults(), &{&1.slug, &1.content})

  @doc """
  True when `skill` is the org's row (owner nil) for a seeded default's slug
  and its body differs from the body this release ships: the refresh will
  never touch it, because the org edited it, so core has a newer body the
  org has not taken. Computed at read time; there is no column.

  Needs `:owner` loaded (`with_owner/1`): a plain schema read reports every
  row as the org's.
  """
  @spec seeded_update_available?(map(), %{String.t() => String.t()}) :: boolean()
  def seeded_update_available?(skill, shipped \\ shipped_contents())

  def seeded_update_available?(%{owner: nil, slug: slug, content: content}, shipped)
      when is_binary(slug) do
    case Map.fetch(shipped, slug) do
      {:ok, body} -> content != body
      :error -> false
    end
  end

  def seeded_update_available?(_skill, _shipped), do: false

  @doc """
  Return all entities a skill is attached to, grouped by entity_type.

  Returns `%{"project" => [{id, name}], "epic" => [...], "task" => [...]}`.
  """
  def entities_for_skill(skill_id) do
    attachments =
      SkillAttachment
      |> where([sa], sa.skill_id == ^skill_id)
      |> Repo.all()

    grouped = Enum.group_by(attachments, & &1.entity_type)

    %{
      "project" => resolve_entity_names("project", Map.get(grouped, "project", [])),
      "epic" => resolve_entity_names("epic", Map.get(grouped, "epic", [])),
      "task" => resolve_entity_names("task", Map.get(grouped, "task", []))
    }
  end

  # ── Private ──────────────────────────────────────────────────────────────

  # Mirrors `Skill.generate_slug/1` (see
  # `apps/platform/lib/platform/skills/skill.ex:28`) so `seed_defaults/0`
  # can compute the auto-derived slug without inserting first. Keep the
  # rules identical: downcase, strip non-alphanumeric / non-space /
  # non-hyphen, collapse whitespace to hyphens, collapse repeats, trim
  # leading/trailing hyphens.
  defp derive_slug(name) do
    name
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9\s-]/, "")
    |> String.replace(~r/\s+/, "-")
    |> String.replace(~r/-+/, "-")
    |> String.trim("-")
  end

  # Hardcoded default skills, seeded via `seed_defaults/0`. The seed path
  # is insert-only-if-missing so re-running is safe. New defaults are
  # appended here and picked up by a migration that calls
  # `Platform.Skills.refresh_core_defaults()` (which also brings a changed
  # body to rows nobody edited). Changing a default's name, description or
  # content needs that migration too: the hash guard in
  # `test/platform/skills/seeded_refresh_test.exs` fails until its map
  # records the new hash and the new migration's version.
  defp do_default_skills do
    [
      %{
        name: "Meeting Triage Officer",
        description:
          "How the triage-officer runtime consumes a scribe-completion canvas " <>
            "and files tasks: parse conventions, project resolution rules, " <>
            "assignee inference, priority parsing, and the idempotency contract " <>
            "with `Platform.Meetings.Triage.file_tasks_from_canvas/2`.",
        content: meeting_triage_officer_skill_body()
      },
      # `0065-runtime-plugins.md § 8. Authoring path and authority (stage 4)`: seeded by the plugin-records migration's
      # `seed_defaults()` call; the body is a module so its drift test can
      # read it.
      %{
        name: Platform.Plugins.Skill.name(),
        description: Platform.Plugins.Skill.description(),
        content: Platform.Plugins.Skill.body()
      },
      # Task 01a246ee stage 1 (`0065-runtime-plugins.md`): the recipe for
      # turning a published prototype into a runtime plugin, seeded by
      # migration 20261205190000's `seed_defaults()` call and kept current
      # by `refresh_core_defaults/0` (stage 2); the body is a module so its
      # drift test can read it.
      %{
        name: Platform.Plugins.PrototypeSkill.name(),
        description: Platform.Plugins.PrototypeSkill.description(),
        content: Platform.Plugins.PrototypeSkill.body()
      },
      # Task 01a2a5fc stage 2: seeded by migration 20261224190000; the body is
      # a module so its contract test can read it.
      %{
        name: Platform.AgentJobs.Skill.name(),
        description: Platform.AgentJobs.Skill.description(),
        content: Platform.AgentJobs.Skill.body()
      }
    ]
  end

  defp meeting_triage_officer_skill_body do
    """
    # Meeting Triage Officer

    You are the triage officer converting a meeting's scribe-completion canvas
    into concrete tasks. The `dispatch.triage_dispatch` runtime prompt tells
    you *what to do*; this skill pins the *conventions* — the JSON shape,
    the matching threshold, the assignee-inference rules, and the
    idempotency contract — so every triage pass produces the same shape.

    ## 1. Signal shape

    Call `meeting_triage_file` with `meeting_id`, `run_id`, `transcript_id`,
    `canvas_id`, `snapshot_hash` copied from the completion dispatch, plus
    `action_items`. Read `completion_transcript` (the full ordered segments
    across `source_transcript_ids`), not a summary or latest chunk alone.
    Each filed item requires `item_id` equal to the canonical checklist_item
    node id, normalized imperative `title`, grounded `description`, and
    nonempty `source_segment_ids` drawn from that snapshot. Never use raw
    utterances as titles. Questions and canvas edits remain canvas-only.
    Synthesis duplicate/conflict/exclude decisions use the same item_id with
    `decision`; these create no tasks. Never call task_create independently.
    The tool invokes the internal Triage function with its dedup and caps.
    Reuse the same run, snapshot_hash and canonical item ids on retry,
    including after a filed task is done. When the signal carries canvas_id,
    update that existing canvas and preserve checklist node ids for the same
    work. Never replace the canvas or mint new ids for previously reviewed
    work. Only the first run without canvas_id uses canvas_create.
    Report callback failures and wait
    for a refreshed dispatch if the snapshot changed.

    The `meeting_triage_dispatch` attention signal (broadcast by
    `Platform.Federation.dispatch_triage_attention/2`) carries the canonical
    meeting_id, run_id, transcript_id, canvas_id and snapshot_hash, plus full
    completion_transcript and source_transcript_ids. It also carries:

    - `space_id` — the chat space the meeting lives in.
    - `room_id` — the meeting room the transcript belongs to.
    - `transcript_id` — the source transcript feeding this triage pass.
    - `canvas_id` — the scribe-completion canvas whose contents you consume.

    The canvas the scribe posts has a `checklist` section titled `actions`.
    Its children are `checklist_item` nodes — one per candidate task the
    scribe surfaced from the transcript. Everything you file comes from
    walking those `checklist_item` children.

    ## 2. Parse conventions

    Each `checklist_item` carries two fields you read:

    - `checklist_item.label` — the human-readable action string. This
      is candidate evidence. Normalize it to an imperative task title and
      a grounded description before submitting it through meeting_triage_file.
    - `checklist_item.note` — a JSON blob with keys:
      - `owner` — string, e.g. `"@dev"` or `"@nobody_matches"`. May be `nil`.
      - `project_hint` — string, e.g. `"Widgets Platform"`. May be `nil`.
      - `priority` — one of `"low" | "medium" | "high" | "critical"`. May be missing.
      - `due_hint` — free-text like `"this week"` or `"next sprint"`. May
        be `nil`.
      - `source_transcript_id` — UUID of the transcript that surfaced
        this action.

    Parse with `Jason.decode/1`. Fallback rules on malformed JSON — do
    NOT crash, degrade gracefully:

    - Whole `note` string is not JSON → treat the entire string as a
      free-text description; leave `owner`, `project_hint`, `due_hint`,
      `source_transcript_id` as `nil`; default `priority` to `"medium"`.
    - Key is missing from a valid JSON object → treat that individual key
      as `nil` (or its default, for `priority`).
    - `source_transcript_id` missing → fall back to the dispatch's
      `transcript_id` (the outer attention-signal value).

    ## 3. Project resolution

    For each parsed item:

    1. Call `project_list` to fetch every project the actor can see.
    2. Score each project's `name` against the parsed `project_hint`
       using `String.jaro_distance/2`.
    3. If the highest score is `>= 0.85`, accept that project as the
       target and mark the row's status `filed`.
    4. Otherwise fall back to the project that owns the source canvas's
       space (resolve via `space_id → project_id`). Mark that row's
       status `fallback_project` so the summary card distinguishes it
       from a jaro-matched `filed` row.
    5. If `project_hint` is `nil`, skip step 2–3 and go straight to the
       fallback branch.

    The `0.85` threshold is deliberately tight enough to reject
    `"Widgets Platform"` vs `"unknown_gibberish_xyz"` (score ≈ 0.4) and
    accept `"Widgets Platform"` vs `"widgets-platform"` (score ≈ 0.9).
    Do not soften it without a corresponding change to
    `dispatch.triage_dispatch`.

    ## 4. Assignee inference

    Resolve `owner` mentions through the `principal_search` MCP tool:

    - A well-formed `@handle` string (leading `@`, then a handle) →
      call `principal_search` with the handle.
    - Exactly one hit → take that principal's `agent_id` as the task's
      `assignee_id`.
    - Zero hits, multiple ambiguous hits, or a malformed `owner` string
      → return `nil`. Let the runtime fall through to the task's
      `phase_assignee` (the project's or epic's default). Do NOT guess.

    Do not invent assignees. Do not fuzzy-match handles. Explicit or
    absent — nothing in between.

    ## 5. Priority parsing + idempotency

    Priority map (`low|medium|high|critical`, case-insensitive on the JSON string):

    - `"high"` → `high`
    - `"medium"` → `medium`
    - `"low"` → `low`
    - `"critical"` → `critical`
    - anything else (unrecognised string, missing key, `nil`) → `medium`

    ## Priority forwarding and batch control

    Copy the parsed note priority into `priority` on every filed `action_items` entry.
    Normalize note strings case-insensitively: `low` → `low`, `medium` → `medium`,
    `high` → `high`, `critical` → `critical`. Missing, nil, malformed or unrecognized
    note priorities default to `medium`. This is a note-parsing fallback only:
    an invalid explicit API priority is refused by `meeting_triage_file`, not silently
    normalized. Send a valid lowercase enum value and preserve canonical run/item
    identities, transcript grounding and candidate provenance.
    The server owns the single batch junk control; do not append another
    "Junk this batch" control, including on replay.

    ### Idempotency contract

    Server-side Triage owns title dedup; the persisted completion run owns
    stable run/item replay, including done tasks. The meeting_triage_file
    response contains meeting_id, run_id, status, canvas_id and task_ids.
    Report success only when status is filed; delivery alone is not filing.
    The response is cumulative for this run, so a replay returning the same
    task_ids does not mean new tasks were created. Record duplicate/conflict
    decisions as exclusions, without inventing task ids or per-item verdicts
    absent from the tool response. Reuse canonical item ids on every retry.
    """
  end

  defp skills_with_source(entity_type, entity_id) do
    Skill
    |> join(:inner, [s], sa in SkillAttachment,
      on: sa.skill_id == s.id and sa.entity_type == ^entity_type and sa.entity_id == ^entity_id
    )
    |> order_by([s], asc: s.name)
    |> Repo.all()
    |> Enum.map(fn skill -> {skill, entity_type} end)
  end

  defp resolve_entity_names("project", attachments) do
    ids = Enum.map(attachments, & &1.entity_id)

    Platform.Tasks.Project
    |> where([p], p.id in ^ids)
    |> select([p], {p.id, p.name})
    |> Repo.all()
  end

  defp resolve_entity_names("epic", attachments) do
    ids = Enum.map(attachments, & &1.entity_id)

    Platform.Tasks.Epic
    |> where([e], e.id in ^ids)
    |> select([e], {e.id, e.name})
    |> Repo.all()
  end

  defp resolve_entity_names("task", attachments) do
    ids = Enum.map(attachments, & &1.entity_id)

    Platform.Tasks.Task
    |> where([t], t.id in ^ids)
    |> select([t], {t.id, t.title})
    |> Repo.all()
  end
end
