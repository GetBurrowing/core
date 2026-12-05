defmodule Platform.Updates.HoldNotices do
  @moduledoc """
  The held-update notice (task 01a24683 stage 2): one Inbox row, plus a push,
  to each root-org admin (`Platform.Accounts.install_admins/0`) when the host
  updater holds a release, then the same rows changed in place as the hold
  moves. Members get nothing.

  `Platform.Updates.HoldWatcher.sweep/1` calls `deliver/2` with what
  `Platform.Updates.Holds.observe/2` returned:

    * **Send once per release.** The open hold is notified only by the sweep
      that wins `UPDATE update_holds SET notified_at = now WHERE id = ? AND
      notified_at IS NULL`. Together with the unique `release_digest`, a
      sweep every few minutes never sends again, and two watchers on a
      clustered install cannot both send. The open hold is checked on every
      sweep, not only the one that opened it, so a hold opened by a sweep
      that died before sending is still sent by the next one.
    * **Change in place.** A changed hold (and, when a new hold opens, every
      earlier notified hold, which the new one has replaced) gets its words
      recomputed from `Platform.Updates.HoldCopy`; the rows are rewritten
      through `Platform.Inbox.update_by_source/3` only when they read
      differently. Nothing is inserted, and a dismissed row stays dismissed.

  An admin added after a notice went out is not sent it. A failed delivery
  is not retried: the Updates page is the record.
  """

  import Ecto.Query

  require Logger

  alias Platform.Accounts
  alias Platform.Inbox
  alias Platform.Repo
  alias Platform.Updates.Hold
  alias Platform.Updates.HoldCopy
  alias Platform.Updates.Holds

  @kind "update_held"
  @source_type "update_hold"

  @doc "The Inbox kind of the notice."
  @spec kind() :: String.t()
  def kind, do: @kind

  @doc "The Inbox source type of the notice (its source id is the hold id)."
  @spec source_type() :: String.t()
  def source_type, do: @source_type

  @doc """
  Act on one `Holds.observe/2` result at `now`: rewrite the notices of
  changed holds, then send the open hold's notice if no sweep has yet.
  Returns the number of admins sent a new notice.
  """
  @spec deliver(Holds.result(), DateTime.t()) :: non_neg_integer()
  def deliver(result, %DateTime{} = now) do
    result |> holds_to_refresh() |> Enum.each(&refresh/1)

    case Holds.current() do
      %Hold{} = hold -> notify_once(hold, now)
      nil -> 0
    end
  end

  defp holds_to_refresh({:changed, holds}), do: holds

  # A new hold resolves every other open hold as replaced, and observe/2
  # reports only the new one, so re-read the earlier notified holds.
  defp holds_to_refresh({:opened, %Hold{id: id}}) do
    Repo.all(from(h in Hold, where: h.id != ^id and not is_nil(h.notified_at)))
  end

  defp holds_to_refresh(_unchanged), do: []

  defp notify_once(%Hold{id: id} = hold, now) do
    case Repo.update_all(
           from(h in Hold, where: h.id == ^id and is_nil(h.notified_at)),
           set: [notified_at: now, updated_at: now]
         ) do
      {1, _} -> send_notice(hold)
      {0, _} -> 0
    end
  end

  defp send_notice(%Hold{} = hold) do
    %{title: title, body: body} = HoldCopy.notice(hold)

    Accounts.install_admins()
    |> Enum.count(fn %{id: admin_id} ->
      case Inbox.emit(%{
             user_id: admin_id,
             kind: @kind,
             source_type: @source_type,
             source_id: hold.id,
             title: title,
             body: body,
             url: HoldCopy.notice_url()
           }) do
        {:ok, _item} ->
          true

        {:error, reason} ->
          reason = if is_atom(reason), do: reason, else: :invalid
          Logger.warning("[Updates.HoldNotices] notice not sent error=#{reason}")
          false
      end
    end)
  end

  defp refresh(%Hold{id: id} = hold) do
    copy = HoldCopy.notice(hold)

    if Inbox.source_copy_differs?(@source_type, id, copy) do
      {:ok, _count} = Inbox.update_by_source(@source_type, id, copy)
    end

    :ok
  end
end
