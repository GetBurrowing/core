defmodule Platform.Plugins.Removal do
  @moduledoc """
  What core cleans up when a runtime plugin is switched off (task 01a246e2
  stage 1, ADR 0065).

  `removed/1` archives every live background space the plugin owns
  (`Platform.Plugins.Spaces`). It is an `UPDATE ... SET archived_at`, never a
  delete: the spaces and their messages stay, and the plugin's next
  `Platform.Plugins.Spaces.get_or_create/3` for a key revives that key's space.

  Called from `Platform.Plugins.Loader.unload/1`, the explicit switch-off,
  which is the only removal core has today. A failed load that leaves a plugin
  Off does NOT archive anything. Idempotent: `Platform.Plugins.Cluster` runs
  the unload on every node, and the second node finds nothing left to archive.

  Archiving is bookkeeping, not a security boundary: a runtime plugin runs
  with core's full authority.
  """

  import Ecto.Query, warn: false

  require Logger

  alias Platform.Chat.Space
  alias Platform.Plugins.{Loader, Spaces}
  alias Platform.Repo

  @doc """
  Archives every non-archived background space of plugin `name` and returns
  how many it archived (0 when there were none, or when they were already
  archived).
  """
  @spec removed(String.t()) :: non_neg_integer()
  def removed(name) when is_binary(name) do
    owner = Spaces.owner(name)
    now = DateTime.utc_now()

    {count, _} =
      from(s in Space,
        where: s.owner == ^owner and s.kind == "background" and is_nil(s.archived_at)
      )
      |> Repo.update_all(set: [archived_at: now, updated_at: now])

    count
  end

  @doc """
  `removed/1` for the switch-off path: a database failure is logged and
  reported as 0 instead of failing the switch-off, because stopping the
  plugin's code matters more than the bookkeeping, and a later switch-off
  archives what this one missed. A name that is not a valid plugin folder
  name owns no spaces and returns 0.
  """
  @spec on_unload(term()) :: non_neg_integer()
  def on_unload(name) do
    if Loader.valid_name?(name), do: removed(name), else: 0
  rescue
    error ->
      # First line only: the full text of a connection error is a page long.
      reason = error |> Exception.message() |> String.split("\n", parts: 2) |> hd()
      Logger.warning("[Plugins.Removal] archiving #{name}'s spaces failed: #{reason}")
      0
  end
end
