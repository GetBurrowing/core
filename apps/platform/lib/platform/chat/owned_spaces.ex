defmodule Platform.Chat.OwnedSpaces do
  @moduledoc """
  Background spaces keyed by an owner (task 01a246e2 stages 1-2).

  A background space is a `chat_spaces` row of kind `"background"` that some
  owner mints for its own work, keyed by `(owner, owner_key)`. `owner` is an
  opaque string chosen by the caller (`Platform.Plugins.Spaces` uses
  `"plugin:<folder name>"`); `owner_key` is the owner's own key for the item,
  1 to 200 bytes. The partial unique index `chat_spaces_owner_key_index` keeps
  the pair unique.

  This module is the storage side and lives in the Chat context because the
  rows are Chat's: every query on `chat_spaces` / `chat_participants` for an
  owned space is here, so a second owner (not a plugin) reuses it instead of
  copying it. Callers name an owner string and never Chat's schemas.

  ## Functions

    * `get_or_create/3` - one `INSERT ... ON CONFLICT DO NOTHING` against the
      unique index, then a read by `(owner, owner_key)`. Concurrent callers for
      the same key all get the same row. An archived row for the key is
      un-archived and returned: get-or-create means "a live space for this
      key". The attributes (`:name`, `:org_id`, `:metadata`) apply only when
      the row is created.
    * `get/2`, `archive/2`, `archive_all/1`, `count/1`, `count_by_owner/1`.
    * `list/2` - keyset-paginated on `owner_key`.
    * `ensure_system_participant/3` - a `"system"` author row for the owner.

  ## Creation has no people side effects

  `get_or_create/3` does not go through `Platform.Chat.create_space/1`: that
  function attaches the historian, seats a channel creator as admin and
  broadcasts `{:space_created, space}` on the global spaces topic every
  connected chat session listens to. A background space does none of that,
  and archive / un-archive are plain `UPDATE`s with no lifecycle broadcast.
  People surfaces leave the kind out through `Platform.Chat.PeopleVisible`.

  Hidden is a people-surface rule, NOT a security boundary: any code running
  in core can read or write any background space.
  """

  import Ecto.Query, warn: false

  alias Platform.Chat
  alias Platform.Chat.{Participant, Space}
  alias Platform.Repo

  @kind "background"
  @default_limit 50
  @max_limit 200

  @type space :: Space.t()

  @doc "The space kind every owned space has."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc """
  A live background space for `owner` and `key`, created with `attrs`
  (`:name`, `:org_id`, `:metadata`) if missing and un-archived if archived.

  Returns `{:error, :archived_with_org}` for a row archived as part of an org
  archive or scheduled deletion (reviving it would fight the org lifecycle),
  and `{:error, changeset}` for an invalid key or an archived org.
  """
  @spec get_or_create(String.t(), String.t(), map()) ::
          {:ok, Space.t()} | {:error, :archived_with_org | Ecto.Changeset.t()}
  def get_or_create(owner, key, attrs) when is_binary(owner) and is_binary(key) do
    changeset =
      %Space{kind: @kind, owner: owner, owner_key: key}
      |> Space.changeset(%{
        kind: @kind,
        name: Map.get(attrs, :name),
        org_id: Map.get(attrs, :org_id),
        metadata: Map.get(attrs, :metadata) || %{}
      })
      |> Platform.Tenancy.Lifecycle.guard_org_active()

    with {:ok, _maybe_inserted} <-
           Repo.insert(changeset,
             on_conflict: :nothing,
             conflict_target: {:unsafe_fragment, "(owner, owner_key) WHERE owner IS NOT NULL"}
           ) do
      owner |> by_key(key) |> Repo.one!() |> revive()
    end
  end

  defp revive(%Space{archived_at: nil} = space), do: {:ok, space}

  defp revive(%Space{archived_cascade_org_id: nil, deletion_scheduled_at: nil} = space) do
    from(s in Space, where: s.id == ^space.id and not is_nil(s.archived_at))
    |> Repo.update_all(set: [archived_at: nil, updated_at: DateTime.utc_now()])

    {:ok, Repo.get!(Space, space.id)}
  end

  defp revive(%Space{}), do: {:error, :archived_with_org}

  @doc "The background space for `owner` and `key`, archived or not, or nil."
  @spec get(String.t(), String.t()) :: Space.t() | nil
  def get(owner, key) when is_binary(owner) and is_binary(key),
    do: owner |> by_key(key) |> Repo.one()

  defp by_key(owner, key) do
    from(s in Space, where: s.owner == ^owner and s.owner_key == ^key and s.kind == @kind)
  end

  @doc """
  One page of `owner`'s background spaces, ordered by `owner_key`.

  Options: `:limit` (default #{@default_limit}, max #{@max_limit}), `:after`
  (the `next` cursor of the previous page), `:archived` (`false`, the default,
  for live spaces; `true` for archived ones).
  """
  @spec list(String.t(), keyword()) :: %{spaces: [Space.t()], next: String.t() | nil}
  def list(owner, opts \\ []) do
    limit = opts |> Keyword.get(:limit, @default_limit) |> clamp(@max_limit)
    rows = owner |> list_query(opts) |> limit(^(limit + 1)) |> Repo.all()
    {page, rest} = Enum.split(rows, limit)
    next = if rest != [], do: List.last(page).owner_key

    %{spaces: page, next: next}
  end

  @doc false
  # The query `list/2` runs, without its limit; public so the index test can
  # EXPLAIN exactly what is executed.
  @spec list_query(String.t(), keyword()) :: Ecto.Query.t()
  def list_query(owner, opts \\ []) when is_binary(owner) do
    query =
      from(s in Space,
        where: s.owner == ^owner and s.kind == @kind,
        order_by: [asc: s.owner_key]
      )

    query =
      if Keyword.get(opts, :archived, false),
        do: where(query, [s], not is_nil(s.archived_at)),
        else: where(query, [s], is_nil(s.archived_at))

    case Keyword.get(opts, :after) do
      cursor when is_binary(cursor) -> where(query, [s], s.owner_key > ^cursor)
      _ -> query
    end
  end

  @doc """
  Archives `owner`'s space for `key` (an `UPDATE`, never a delete; messages
  are kept). Returns `{:ok, space}`, or `{:error, :not_found}`. Archiving an
  archived space returns it unchanged.
  """
  @spec archive(String.t(), String.t()) :: {:ok, Space.t()} | {:error, :not_found}
  def archive(owner, key) when is_binary(owner) and is_binary(key) do
    now = DateTime.utc_now()

    owner
    |> by_key(key)
    |> where([s], is_nil(s.archived_at))
    |> Repo.update_all(set: [archived_at: now, updated_at: now])

    case owner |> by_key(key) |> Repo.one() do
      nil -> {:error, :not_found}
      space -> {:ok, space}
    end
  end

  @doc """
  Archives every live background space of `owner` (`UPDATE ... SET
  archived_at`, never a delete) and returns how many it archived.
  """
  @spec archive_all(String.t()) :: non_neg_integer()
  def archive_all(owner) when is_binary(owner) do
    now = DateTime.utc_now()

    {count, _} =
      from(s in Space,
        where: s.owner == ^owner and s.kind == @kind and is_nil(s.archived_at)
      )
      |> Repo.update_all(set: [archived_at: now, updated_at: now])

    count
  end

  @doc "How many live (non-archived) background spaces `owner` has."
  @spec count(String.t()) :: non_neg_integer()
  def count(owner) when is_binary(owner) do
    from(s in Space,
      where: s.owner == ^owner and s.kind == @kind and is_nil(s.archived_at),
      select: count(s.id)
    )
    |> Repo.one()
  end

  @doc """
  Live background space counts for every owner starting with `prefix`, in one
  grouped query: `%{"plugin:summaries" => 3}`. Owners with none are absent.
  """
  @spec count_by_owner(String.t()) :: %{String.t() => pos_integer()}
  def count_by_owner(prefix) when is_binary(prefix) do
    pattern = escape_like(prefix) <> "%"

    from(s in Space,
      where: like(s.owner, ^pattern) and s.kind == @kind and is_nil(s.archived_at),
      group_by: s.owner,
      select: {s.owner, count(s.id)}
    )
    |> Repo.all()
    |> Map.new()
  end

  @doc """
  Every owner starting with `prefix` that has a LIVE background space where
  agent `agent_id` holds a seat, sorted, in one query that starts from the
  agent's own participant rows (task 01a249a1 stage 3). It never loads a
  space. A malformed `agent_id` owns no seat and returns `[]`.
  """
  @spec owners_seating_agent(String.t(), String.t() | nil) :: [String.t()]
  def owners_seating_agent(prefix, agent_id) when is_binary(prefix) do
    if is_binary(agent_id) and Platform.UUID.valid?(agent_id) do
      owners_seating_agent_query(prefix, agent_id) |> Repo.all()
    else
      []
    end
  end

  @doc false
  # The query `owners_seating_agent/2` runs; public so a test can read it.
  @spec owners_seating_agent_query(String.t(), String.t()) :: Ecto.Query.t()
  def owners_seating_agent_query(prefix, agent_id) when is_binary(prefix) do
    pattern = escape_like(prefix) <> "%"

    from(p in Participant,
      join: s in Space,
      on: s.id == p.space_id,
      where:
        p.participant_type == "agent" and p.participant_id == ^agent_id and
          s.kind == @kind and like(s.owner, ^pattern) and is_nil(s.archived_at),
      distinct: true,
      order_by: [asc: s.owner],
      select: s.owner
    )
  end

  defp escape_like(text), do: String.replace(text, ~r/([\\%_])/, "\\\\\\1")

  @doc """
  The `"system"` participant `participant_id` of `space`, added with `attrs`
  (`:display_name`) when missing. Idempotent per `(space, participant_id)`.
  """
  @spec ensure_system_participant(Space.t(), String.t(), map()) ::
          {:ok, Participant.t()} | {:error, term()}
  def ensure_system_participant(%Space{kind: @kind} = space, participant_id, attrs)
      when is_binary(participant_id) do
    case Repo.get_by(Participant,
           space_id: space.id,
           participant_type: "system",
           participant_id: participant_id
         ) do
      %Participant{} = p ->
        {:ok, p}

      nil ->
        Chat.add_participant(space.id, %{
          participant_type: "system",
          participant_id: participant_id,
          display_name: Map.get(attrs, :display_name),
          attention_mode: "mention",
          joined_at: DateTime.utc_now()
        })
    end
  end

  defp clamp(n, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_n, _max), do: @default_limit
end
