defmodule Platform.Updates.Holds do
  @moduledoc """
  Core's record of a release the host updater is holding (task 01a24683
  stage 1).

  The updater holds a release that crosses an irreversible migration
  (`last_result` `held_irreversible`) and waits for an admin to press Update
  now. Everything here is derived from the status.json it already writes, as
  normalized by `Platform.Updates.status/0`; nothing changes when the updater
  holds or crosses.

  `observe/2` is the only writer and `Platform.Updates.HoldWatcher` its only
  caller. Rules, for a status whose `available.digest` is `D`:

    * `held_irreversible` opens a hold for `D` (once: `release_digest` is
      unique and the insert does nothing on conflict) and resolves any other
      open hold as `replaced`.
    * An open hold for `D` stays open while `available.digest == D` and
      `last_result` is `held_irreversible`, `checked`,
      `deferred_meeting_live`, `refused` or `no_release_on_channel`.
    * `refused` with `last_request.reason == "dump_failed"` sets `last_try`
      to `backup_failed`; `failed_rollback_blocked` sets it to
      `update_failed`. `last_try_at` is the status's `last_checked_at`.
    * `ok` or `up_to_date` resolves every open hold as `applied`.
    * `:not_installed` and `{:error, _}` change nothing. So does any other
      result: no rule says what it would mean for the hold.

  Every observation of the open hold for `D` also records the status's
  `auto_update`, so a reader can see it flip.
  """

  import Ecto.Query

  alias Platform.Repo
  alias Platform.Updates.Hold

  @keep_open ~w(held_irreversible checked deferred_meeting_live refused no_release_on_channel)
  @applied ~w(ok up_to_date)

  @type result :: {:opened, Hold.t()} | {:changed, [Hold.t()]} | :unchanged

  @doc """
  Apply one status observation at `now`. Returns `{:opened, hold}` when a
  hold row was created, `{:changed, holds}` when existing holds changed, and
  `:unchanged` otherwise.
  """
  @spec observe(Platform.Updates.status() | :not_installed | {:error, term()}, DateTime.t()) ::
          result()
  def observe(%{last_result: result} = status, %DateTime{} = now) do
    now = to_usec(now)

    {:ok, outcome} =
      Repo.transaction(fn -> apply_result(result, status, now) end)

    outcome
  end

  def observe(_not_a_status, _now), do: :unchanged

  @doc "The open hold (the newest, should there be more than one), or nil."
  @spec current() :: Hold.t() | nil
  def current do
    Hold
    |> where([h], is_nil(h.resolution))
    |> order_by([h], desc: h.held_since, desc: h.id)
    |> limit(1)
    |> Repo.one()
  end

  @typedoc "Where one hold stands, for a reader outside this context."
  @type state :: %{open?: boolean(), last_try: String.t() | nil, resolution: String.t() | nil}

  @doc """
  The holds with these ids, keyed by id: `%{open?, last_try, resolution}`.
  One query; ids with no hold get no entry. Readers in other contexts (the
  Inbox's notice rows) call this instead of querying the schema.
  """
  @spec states_for([Ecto.UUID.t()]) :: %{Ecto.UUID.t() => state()}
  def states_for([]), do: %{}

  def states_for(ids) when is_list(ids) do
    ids = Enum.uniq(ids)

    Hold
    |> where([h], h.id in ^ids)
    |> select([h], {h.id, %{resolution: h.resolution, last_try: h.last_try}})
    |> Repo.all()
    |> Map.new(fn {id, state} -> {id, Map.put(state, :open?, is_nil(state.resolution))} end)
  end

  defp apply_result("held_irreversible", status, now) do
    case digest(status) do
      nil ->
        :unchanged

      digest ->
        opened = open(digest, status, now)
        replaced = resolve(open_except(digest), "replaced", now)
        touched = touch(open_for(digest), status, now, %{})

        case opened do
          %Hold{} = hold -> {:opened, hold}
          nil -> changed(replaced ++ touched)
        end
    end
  end

  defp apply_result(result, _status, now) when result in @applied do
    changed(resolve(open_all(), "applied", now))
  end

  defp apply_result("failed_rollback_blocked", status, now) do
    with_open_for_digest(status, fn hold ->
      touch(hold, status, now, %{last_try: "update_failed", last_try_at: tried_at(status, now)})
    end)
  end

  defp apply_result("refused", status, now) do
    extra =
      case status do
        %{last_request: %{reason: "dump_failed"}} ->
          %{last_try: "backup_failed", last_try_at: tried_at(status, now)}

        _ ->
          %{}
      end

    with_open_for_digest(status, &touch(&1, status, now, extra))
  end

  defp apply_result(result, status, now) when result in @keep_open do
    with_open_for_digest(status, &touch(&1, status, now, %{}))
  end

  defp apply_result(_result, _status, _now), do: :unchanged

  defp with_open_for_digest(status, fun) do
    case digest(status) do
      nil -> :unchanged
      digest -> digest |> open_for() |> fun.() |> changed()
    end
  end

  # insert_all so the conflict is visible: a client-generated id is set on
  # the struct `Repo.insert` returns whether or not a row was written.
  defp open(digest, status, now) do
    row = %{
      id: Platform.Types.UUIDv7.generate(),
      release_digest: digest,
      pending_irreversible: status.pending_irreversible || [],
      held_since: now,
      auto_update: status.auto_update,
      inserted_at: now,
      updated_at: now
    }

    case Repo.insert_all(Hold, [row],
           on_conflict: :nothing,
           conflict_target: :release_digest,
           returning: true
         ) do
      {1, [%Hold{} = hold]} -> hold
      {0, []} -> nil
    end
  end

  # Updates the open hold (or nothing) with `extra` plus the status's
  # auto_update, and only when something differs. Returns the changed holds.
  defp touch(nil, _status, _now, _extra), do: []

  defp touch(%Hold{} = hold, status, _now, extra) do
    attrs =
      case status.auto_update do
        value when is_boolean(value) -> Map.put(extra, :auto_update, value)
        _ -> extra
      end

    changed? = Enum.any?(attrs, fn {key, value} -> Map.fetch!(hold, key) != value end)

    if changed? do
      [hold |> Hold.changeset(attrs) |> Repo.update!()]
    else
      []
    end
  end

  defp resolve(holds, resolution, now) do
    Enum.map(holds, fn hold ->
      hold |> Hold.changeset(%{resolution: resolution, resolved_at: now}) |> Repo.update!()
    end)
  end

  defp open_query, do: where(Hold, [h], is_nil(h.resolution))

  defp open_all, do: open_query() |> lock("FOR UPDATE") |> Repo.all()

  defp open_except(digest),
    do:
      open_query() |> where([h], h.release_digest != ^digest) |> lock("FOR UPDATE") |> Repo.all()

  defp open_for(digest),
    do:
      open_query() |> where([h], h.release_digest == ^digest) |> lock("FOR UPDATE") |> Repo.one()

  defp changed([]), do: :unchanged
  defp changed(holds), do: {:changed, holds}

  defp digest(%{available: %{digest: digest}}) when is_binary(digest) and digest != "", do: digest
  defp digest(_status), do: nil

  defp tried_at(%{last_checked_at: at}, now) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, datetime, _offset} -> to_usec(datetime)
      _ -> now
    end
  end

  defp tried_at(_status, now), do: now

  defp to_usec(%DateTime{} = datetime) do
    datetime
    |> DateTime.shift_zone!("Etc/UTC")
    |> then(fn %DateTime{microsecond: {us, _}} = dt -> %{dt | microsecond: {us, 6}} end)
  end
end
