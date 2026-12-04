defmodule Platform.Plugins.Registry do
  @moduledoc """
  Which runtime plugins are on, and the status of every plugin the loader
  has seen (ADR 0065).

  The active list lives in `:persistent_term`, because
  `Platform.Extensions.list/0` reads it on every call and it changes only
  when a plugin loads, reloads or is switched off. Only
  `Platform.Plugins.Loader` writes here.

  ## Status

  One map per plugin directory:

    * `:name`, `:status` (`:on` | `:off`), `:module` (the extension module
      while on);
    * `:reason` — one line when off (`"Failed to compile"`, `"Name clashes
      with core"`, ...), and `:error`, the full error text with paths
      relative to the plugin folder;
    * `:version` (from the optional `version/0`), `:loaded_at` (the last
      successful load), `:core_commit` (the core build commit that load ran
      on), `:attempted_at`;
    * `:last_error` — `{reason, text}` of a failed RELOAD of a plugin that
      kept its previous version running, else `nil`;
    * `:last_changed_by` — who last changed the plugin's files, when known.

  Status is kept behind `put_status/2` and `statuses/0` alone, so the store
  that persists it can change without touching the loader.
  """

  @active {__MODULE__, :active}
  @status {__MODULE__, :status}
  @beams {__MODULE__, :beams}
  @children {__MODULE__, :children}

  @doc "The extension modules of the plugins that are on, in load order."
  @spec active() :: [module()]
  def active, do: Enum.map(active_entries(), fn {_name, module} -> module end)

  @doc "`[{name, module}]` for the plugins that are on, in load order."
  @spec active_entries() :: [{String.t(), module()}]
  def active_entries, do: :persistent_term.get(@active, [])

  @doc "The extension module of plugin `name` while it is on, else nil."
  @spec active_module(String.t()) :: module() | nil
  def active_module(name) do
    Enum.find_value(active_entries(), fn {n, module} -> if n == name, do: module end)
  end

  @doc false
  def put_active(name, module) do
    entries = active_entries()

    entries =
      if List.keymember?(entries, name, 0),
        do: List.keyreplace(entries, name, 0, {name, module}),
        else: entries ++ [{name, module}]

    :persistent_term.put(@active, entries)
  end

  @doc false
  def drop_active(name) do
    entries = active_entries()

    if List.keymember?(entries, name, 0),
      do: :persistent_term.put(@active, List.keydelete(entries, name, 0))

    :ok
  end

  @doc "Every plugin's status, sorted by name."
  @spec statuses() :: [map()]
  def statuses, do: :persistent_term.get(@status, %{}) |> Map.values() |> Enum.sort_by(& &1.name)

  @doc "Plugin `name`'s status, or nil."
  @spec status(String.t()) :: map() | nil
  def status(name), do: Map.get(:persistent_term.get(@status, %{}), name)

  @doc false
  def put_status(name, status) when is_map(status) do
    :persistent_term.put(@status, Map.put(:persistent_term.get(@status, %{}), name, status))
  end

  @doc false
  def beams(name), do: Map.get(:persistent_term.get(@beams, %{}), name, [])

  @doc false
  def put_beams(name, beams),
    do: :persistent_term.put(@beams, Map.put(:persistent_term.get(@beams, %{}), name, beams))

  @doc false
  def children_pid(name), do: Map.get(:persistent_term.get(@children, %{}), name)

  @doc false
  def put_children_pid(name, pid) do
    map = :persistent_term.get(@children, %{})
    map = if pid, do: Map.put(map, name, pid), else: Map.delete(map, name)
    :persistent_term.put(@children, map)
  end

  @doc false
  def forget(name) do
    drop_active(name)
    put_children_pid(name, nil)
    :persistent_term.put(@beams, Map.delete(:persistent_term.get(@beams, %{}), name))
    :persistent_term.put(@status, Map.delete(:persistent_term.get(@status, %{}), name))
    :ok
  end
end
