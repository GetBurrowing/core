defmodule Platform.Rollup.Limits do
  @moduledoc """
  Limits a location admin sets on what this install's rollup feed carries
  (ADR 0062, task 01a23287 stage 1; format in `docs/federation/rollup-feed-v1.md`).

  A limit narrows the feed; it never widens it. The always-excluded classes
  (direct and group messages, execution, system and meeting spaces,
  transcripts, the vault, private notes, people private pages, product
  docs, files, mail and calendar, user accounts) are not limits: they are
  outside `Platform.Rollup.Feed`'s allow-list and no setting here can add
  them back.

  ## Who may set one

  `set/3` and `clear/2` take the acting user and refuse anyone who is not an
  install admin (`Platform.Tenancy.root_admin?/1`, an internal `admin`
  membership in the root org) with `{:error, :forbidden}`. In this slice a
  LOCATION admin limits its own install; limits pushed down by headquarters
  are later work. Enterprise means the contract decides who may limit; this
  module only enforces that the setter administers the install.

  ## What headquarters sees

  Every ACTIVE limit travels in the feed header as `category`, `target_id`,
  `set_by.display_name` and `set_at` (`header_entries/0`). Never a space
  name, never the content it withholds: a limited space is only its id.

  ## History

  `clear/2` stamps `cleared_at` and keeps the row, so the feed can tell a
  newly limited target (emit tombstones) from a newly cleared one (resend
  what it had withheld). Both are read through `changed_since/2`.
  """

  import Ecto.Query

  alias Platform.Accounts.User
  alias Platform.Chat
  alias Platform.Repo
  alias Platform.Rollup.RollupLimit
  alias Platform.Tenancy

  @type actor :: User.t() | map() | nil

  @doc """
  Set a limit. `category` is `"space"` (with `target_id` = the id of a
  channel the feed would otherwise carry) or `"messages"`, `"journal"` or
  `"pages"` (with `target_id` nil).

  Idempotent: setting a limit that is already active returns the existing
  row. Returns `{:error, :forbidden}` for a non-admin,
  `{:error, :not_a_channel}` for a space the feed never carries, or
  `{:error, changeset}` for a bad category or target.
  """
  @spec set(actor(), String.t(), binary() | nil) ::
          {:ok, RollupLimit.t()} | {:error, :forbidden | :not_a_channel | Ecto.Changeset.t()}
  def set(actor, category, target_id \\ nil) do
    with :ok <- authorize(actor),
         {:ok, target_id} <- check_target(category, target_id),
         %Ecto.Changeset{valid?: true} = changeset <- new_changeset(actor, category, target_id) do
      # Only a valid changeset reaches the lookup, so its `where:` clauses
      # see a known category and a nil or already-cast target id.
      case active_row(category, target_id) do
        %RollupLimit{} = existing -> {:ok, existing}
        nil -> Repo.insert(changeset)
      end
    else
      %Ecto.Changeset{} = invalid -> {:error, invalid}
      {:error, _} = error -> error
    end
  end

  defp new_changeset(actor, category, target_id) do
    RollupLimit.create_changeset(%{
      category: category,
      target_id: target_id,
      set_by_user_id: actor.id,
      set_at: DateTime.utc_now()
    })
  end

  @doc """
  Clear an active limit, by row or id. Clearing an already-cleared limit is a
  no-op that returns the row. `{:error, :forbidden}` for a non-admin,
  `{:error, :not_found}` for an unknown id.
  """
  @spec clear(actor(), RollupLimit.t() | binary()) ::
          {:ok, RollupLimit.t()} | {:error, :forbidden | :not_found}
  def clear(actor, limit_or_id) do
    with :ok <- authorize(actor),
         %RollupLimit{} = limit <- fetch(limit_or_id) do
      case limit.cleared_at do
        nil -> limit |> RollupLimit.clear_changeset(DateTime.utc_now()) |> Repo.update()
        _ -> {:ok, limit}
      end
    else
      {:error, _} = error -> error
      nil -> {:error, :not_found}
    end
  end

  @doc "The spaces the feed may carry (`Platform.Chat.rollup_eligible_spaces_query/0`): the channels a space limit can target."
  @spec eligible_spaces() :: [struct()]
  def eligible_spaces, do: Repo.all(Chat.rollup_eligible_spaces_query())

  @doc "Every active limit, oldest first."
  @spec active() :: [RollupLimit.t()]
  def active do
    from(l in RollupLimit, where: is_nil(l.cleared_at), order_by: [asc: l.set_at, asc: l.id])
    |> Repo.all()
  end

  @doc """
  Limits whose state changed in `(from, to]`: `newly_set` were set in the
  window and are still active; `newly_cleared` were cleared in the window. A
  `nil` lower bound means "since the beginning", and then nothing counts as
  newly set or cleared: a first feed has sent nothing to retract or resend.
  """
  @spec changed_since(DateTime.t() | nil, DateTime.t()) :: %{
          newly_set: [RollupLimit.t()],
          newly_cleared: [RollupLimit.t()]
        }
  def changed_since(nil, _to), do: %{newly_set: [], newly_cleared: []}

  def changed_since(%DateTime{} = from, %DateTime{} = to) do
    newly_set =
      from(l in RollupLimit,
        where: is_nil(l.cleared_at) and l.set_at > ^from and l.set_at <= ^to,
        order_by: [asc: l.set_at, asc: l.id]
      )
      |> Repo.all()

    newly_cleared =
      from(l in RollupLimit,
        where: l.cleared_at > ^from and l.cleared_at <= ^to,
        order_by: [asc: l.cleared_at, asc: l.id]
      )
      |> Repo.all()

    %{newly_set: newly_set, newly_cleared: newly_cleared}
  end

  @doc """
  The feed header's `limits` array: one map per active limit with
  `category`, `target_id`, `set_by` (`display_name` only) and `set_at`
  (ISO 8601). Deliberately no space name and no content.
  """
  @spec header_entries() :: [map()]
  def header_entries do
    limits = active()
    names = setter_names(limits)

    Enum.map(limits, fn l ->
      %{
        "category" => l.category,
        "target_id" => l.target_id,
        "set_by" => %{"display_name" => Map.get(names, l.set_by_user_id)},
        "set_at" => DateTime.to_iso8601(l.set_at)
      }
    end)
  end

  defp setter_names(limits) do
    ids = limits |> Enum.map(& &1.set_by_user_id) |> Enum.reject(&is_nil/1) |> Enum.uniq()

    from(u in User, where: u.id in ^ids, select: {u.id, u.name})
    |> Repo.all()
    |> Map.new()
  end

  defp authorize(%{id: id} = actor) when is_binary(id) do
    if Tenancy.root_admin?(actor), do: :ok, else: {:error, :forbidden}
  end

  defp authorize(_), do: {:error, :forbidden}

  # A space target is cast here (it can arrive from a LiveView event) and
  # must be a channel the feed carries; the cast id replaces the raw one.
  defp check_target("space", target_id) when is_binary(target_id) do
    case Platform.UUID.cast(target_id) do
      {:ok, id} ->
        eligible? =
          Chat.rollup_eligible_spaces_query()
          |> where([s], s.id == ^id)
          |> Repo.exists?()

        if eligible?, do: {:ok, id}, else: {:error, :not_a_channel}

      :error ->
        {:error, :not_a_channel}
    end
  end

  # Any other non-nil target is refused by the changeset before a lookup.
  defp check_target(_category, target_id), do: {:ok, target_id}

  defp active_row(category, nil) do
    from(l in RollupLimit,
      where: l.category == ^category and is_nil(l.target_id) and is_nil(l.cleared_at)
    )
    |> Repo.one()
  end

  defp active_row(category, target_id) do
    from(l in RollupLimit,
      where: l.category == ^category and l.target_id == ^target_id and is_nil(l.cleared_at)
    )
    |> Repo.one()
  end

  defp fetch(%RollupLimit{id: id}), do: fetch(id)

  defp fetch(id) when is_binary(id) do
    case Platform.UUID.cast(id) do
      {:ok, id} -> Repo.get(RollupLimit, id)
      :error -> nil
    end
  end

  defp fetch(_), do: nil
end
