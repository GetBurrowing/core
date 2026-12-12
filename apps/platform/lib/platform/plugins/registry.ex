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
    * `:plugin_api` — the plugin API version the plugin declared at its last
      successful load (`plugin_api/0`, 1 when omitted; `Platform.Plugins.Api`),
      and `:api_warnings`, one `Uses <thing>, which the next plugin API
      removes.` line per deprecated thing it uses (empty when none);
    * `:on_since` — when the plugin last came on: kept across reloads and
      restarts of core, reset when it comes back on after being off
      (`Platform.Plugins.Jobs` runs none of its jobs' times before it);
    * `:last_changed_by` — who last changed the plugin's files, when known;
    * `:page_access` — `%{permission:, guest_admissible:}` of the plugin's
      first live page, set at each successful load and kept while it is off
      (`Platform.Plugins.page_access/1`), else `nil`.

  Status is kept behind `put_status/2`, `status/1` and `statuses/0` alone.
  It is held in `:persistent_term` for this boot AND written through to
  `Platform.Plugins.Store` (plugin `_core`, collection `plugin_status`, one
  record per plugin), so the next boot knows a plugin's last successful load
  (`:loaded_at`, `:core_commit`, `:version`) even when it now fails: that is
  how "Worked on the previous version" is knowable. `status/1` falls back to
  the stored record for a plugin this boot has not seen yet; `statuses/0`
  lists only the plugins this boot's loader has seen. Persisting is
  best-effort: a database error is logged and never reaches the loader, so
  it can never stop the boot.

  ## Fingerprint

  `fingerprint/1` is the SHA-256 of the plugin folder (sorted relative
  paths and contents) recorded at the plugin's last successful load on this
  node, cleared when it is switched off. A cluster peer compares it with
  its own folder to decide whether a load has anything to do
  (`Platform.Plugins.Cluster`).

  ## Scope (test seam)

  A loader started with `registry_scope: scope` keeps its own active list,
  status, bytecode, process and fingerprint maps under keys that carry
  `scope`, so a second loader in the same VM can stand in for another
  node's loader in a test. Module code is still one per VM. Only the
  unscoped (default) list feeds `Platform.Extensions.list/0`, and a scoped
  registry neither writes nor reads the stored status row. Production
  never sets a scope.
  """

  require Logger

  alias Platform.Plugins.Store

  @scope_key {__MODULE__, :scope}

  @doc false
  # Test seam (see "Scope"): this process reads and writes `scope`'s maps.
  def put_scope(scope), do: Process.put(@scope_key, scope)

  @doc false
  # Runs `fun` in the caller with `scope`'s maps, then restores the previous scope.
  def with_scope(scope, fun) when is_function(fun, 0) do
    previous = Process.get(@scope_key)
    Process.put(@scope_key, scope)

    try do
      fun.()
    after
      if previous, do: Process.put(@scope_key, previous), else: Process.delete(@scope_key)
    end
  end

  defp key(base) do
    case Process.get(@scope_key) do
      nil -> {__MODULE__, base}
      scope -> {__MODULE__, base, scope}
    end
  end

  @doc "The extension modules of the plugins that are on, in load order."
  @spec active() :: [module()]
  def active, do: Enum.map(active_entries(), fn {_name, module} -> module end)

  @doc "`[{name, module}]` for the plugins that are on, in load order."
  @spec active_entries() :: [{String.t(), module()}]
  def active_entries, do: :persistent_term.get(key(:active), [])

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

    :persistent_term.put(key(:active), entries)
  end

  @doc false
  def drop_active(name) do
    entries = active_entries()

    if List.keymember?(entries, name, 0),
      do: :persistent_term.put(key(:active), List.keydelete(entries, name, 0))

    :ok
  end

  @doc "Every plugin's status, sorted by name."
  @spec statuses() :: [map()]
  def statuses,
    do: :persistent_term.get(key(:status), %{}) |> Map.values() |> Enum.sort_by(& &1.name)

  @doc """
  Plugin `name`'s status: this boot's, else the one stored by an earlier
  boot (with `:module` nil and `:stored?` true), else nil.
  """
  @spec status(String.t()) :: map() | nil
  def status(name) do
    case Map.get(:persistent_term.get(key(:status), %{}), name) do
      nil -> stored_status(name)
      status -> status
    end
  end

  @doc false
  def put_status(name, status) when is_map(status) do
    status = Map.delete(status, :stored?)
    :ok = put_status_local(name, status)
    persist(name, status)
    :ok
  end

  @doc false
  # `put_status/2` for this node's `:persistent_term` only: never writes the
  # stored row. A cluster peer uses it to take another node's
  # `:last_changed_by` (`Platform.Plugins.Loader.peer_mark_changed/3`): the
  # answering node has already stored the row, and every node shares it.
  def put_status_local(name, status) when is_map(status) do
    status = Map.delete(status, :stored?)

    :persistent_term.put(
      key(:status),
      Map.put(:persistent_term.get(key(:status), %{}), name, status)
    )

    :ok
  end

  @status_collection "plugin_status"

  # A scoped (test stand-in) registry neither writes nor reads the stored
  # row: it would share it with the default scope in one database.
  defp persist(name, status) do
    if Process.get(@scope_key), do: :ok, else: do_persist(name, status)
  end

  defp do_persist(name, status) do
    case Store.put(Store.core_plugin(), @status_collection, name, encode(status)) do
      {:ok, _} -> :ok
      error -> Logger.warning("[Plugins] could not store #{name}'s status: #{inspect(error)}")
    end
  rescue
    error -> log_store_error(name, error)
  catch
    _kind, reason -> log_store_error(name, reason)
  end

  defp stored_status(name) do
    if Process.get(@scope_key), do: nil, else: do_stored_status(name)
  end

  defp do_stored_status(name) do
    case Store.get(Store.core_plugin(), @status_collection, name) do
      {:ok, %{body: body}} -> decode(name, body)
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  # A test without a database checkout lands here; so does a down database.
  defp log_store_error(name, error) do
    Logger.debug("[Plugins] could not store #{name}'s status: #{inspect(error, limit: 5)}")
    :ok
  end

  @doc false
  # The JSON body a status is stored as.
  def encode(status) do
    %{
      "name" => status[:name],
      "status" => to_string(status[:status] || :off),
      "module" => status[:module] && inspect(status[:module]),
      "reason" => status[:reason],
      "error" => status[:error],
      "last_error" =>
        case status[:last_error] do
          {reason, text} -> %{"reason" => reason, "text" => text}
          _ -> nil
        end,
      "version" => status[:version],
      "plugin_api" => status[:plugin_api],
      "api_warnings" => List.wrap(status[:api_warnings]),
      "loaded_at" => iso(status[:loaded_at]),
      "on_since" => iso(status[:on_since]),
      "attempted_at" => iso(status[:attempted_at]),
      "core_commit" => status[:core_commit],
      "last_changed_by" => status[:last_changed_by],
      "page_access" =>
        case status[:page_access] do
          %{permission: permission} = access when is_binary(permission) ->
            %{"permission" => permission, "guest_admissible" => access[:guest_admissible] == true}

          _ ->
            nil
        end
    }
  end

  @doc false
  # A stored status, as the loader keeps it. `:module` is nil: an earlier
  # boot's module is not loaded in this one.
  def decode(name, body) when is_map(body) do
    %{
      name: name,
      status: if(body["status"] == "on", do: :on, else: :off),
      module: nil,
      reason: body["reason"],
      error: body["error"],
      last_error:
        case body["last_error"] do
          %{"reason" => reason, "text" => text} -> {reason, text}
          _ -> nil
        end,
      version: body["version"],
      plugin_api:
        case body["plugin_api"] do
          version when is_integer(version) and version > 0 -> version
          _ -> nil
        end,
      api_warnings: Enum.filter(List.wrap(body["api_warnings"]), &is_binary/1),
      loaded_at: from_iso(body["loaded_at"]),
      on_since: from_iso(body["on_since"]),
      attempted_at: from_iso(body["attempted_at"]),
      core_commit: body["core_commit"],
      last_changed_by: body["last_changed_by"],
      page_access:
        case body["page_access"] do
          %{"permission" => permission} = access when is_binary(permission) ->
            %{permission: permission, guest_admissible: access["guest_admissible"] == true}

          _ ->
            nil
        end,
      stored?: true
    }
  end

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(_), do: nil

  defp from_iso(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _offset} -> at
      _ -> nil
    end
  end

  defp from_iso(_), do: nil

  @doc false
  def beams(name), do: Map.get(:persistent_term.get(key(:beams), %{}), name, [])

  @doc false
  def put_beams(name, beams),
    do:
      :persistent_term.put(
        key(:beams),
        Map.put(:persistent_term.get(key(:beams), %{}), name, beams)
      )

  @doc false
  def children_pid(name), do: Map.get(:persistent_term.get(key(:children), %{}), name)

  @doc false
  def put_children_pid(name, pid) do
    map = :persistent_term.get(key(:children), %{})
    map = if pid, do: Map.put(map, name, pid), else: Map.delete(map, name)
    :persistent_term.put(key(:children), map)
  end

  @doc "The fingerprint of plugin `name`'s folder at its last successful load on this node, else nil."
  @spec fingerprint(String.t()) :: String.t() | nil
  def fingerprint(name), do: Map.get(:persistent_term.get(key(:fingerprint), %{}), name)

  @doc false
  def put_fingerprint(name, fingerprint) do
    map = :persistent_term.get(key(:fingerprint), %{})

    map =
      if fingerprint, do: Map.put(map, name, fingerprint), else: Map.delete(map, name)

    :persistent_term.put(key(:fingerprint), map)
  end

  @doc false
  def forget(name) do
    drop_active(name)
    put_children_pid(name, nil)
    put_fingerprint(name, nil)
    :persistent_term.put(key(:beams), Map.delete(:persistent_term.get(key(:beams), %{}), name))
    :persistent_term.put(key(:status), Map.delete(:persistent_term.get(key(:status), %{}), name))

    try do
      unless Process.get(@scope_key),
        do: Store.delete(Store.core_plugin(), @status_collection, name)
    rescue
      _ -> :ok
    catch
      _, _ -> :ok
    end

    :ok
  end
end
