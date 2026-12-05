defmodule Platform.Plugins.Loader do
  @moduledoc """
  Compiles runtime plugins from the plugins directory into the running
  release and switches each one on or off (ADR 0065).

  ## The failure rule: a plugin can never stop the boot

  For each subdirectory `<name>` of `Platform.Plugins.Config.plugins_dir/0`:

    1. `<name>` must match `~r/^[a-z][a-z0-9_]{0,31}$/`;
    2. every `lib/**/*.ex` is parsed and every `defmodule` must sit inside
       `Plugins.<CamelName>`. This runs BEFORE anything is compiled, so a
       plugin cannot redefine a core module by declaring it. It is a guard
       against a mistake, not a security boundary (ADR 0065, "What a plugin
       can reach");
    3. the files are compiled with `Kernel.ParallelCompiler.compile/2`;
    4. exactly one compiled module implements `Platform.Extension`, it
       implements every callback in `Platform.Plugins.Contract.required_callbacks/0`
       and none that is build-time only;
    5. `Platform.Extensions.validate/1` passes over the built-in modules, the
       plugins already on, and this one;
    5a. the plugin's stored records are upgraded to its collections'
       versions (`Platform.Plugins.Store.upgrade_collections/2`), one
       transaction per collection; a failing step switches it off with
       `Data upgrade failed: <collection> version N -> N+1`;
    6. the plugin's `children/0`, if any, start under `Platform.Plugins.Supervisor`;
    7. the plugin is added to `Platform.Plugins.Registry`'s active list.

  Any step that fails, raises, throws or exits switches that plugin OFF with
  a one-line reason and the full error text (paths relative to the plugin
  folder, never the volume path), purges every module it compiled, and the
  loader moves on to the next plugin. `init/1` never returns an error.

  ## Reload swaps only on success

  `reload/2` compiles the new version over the running one. If any step
  fails, the previous version stays on: its modules are loaded back from the
  bytecode kept at its last successful load, and if putting them back ended
  its processes (a process holding a fun of the replaced code is ended by
  the purge), they are started again. The failure is returned to the caller
  and kept as `:last_error`.

  ## Peers

  `call_peer_sync/4` is what another node of the cluster calls on this one
  after it loaded or switched off a plugin (`Platform.Plugins.Cluster`). It
  runs inside this process, so it cannot race a local load, and inside the
  same guard as every load: a raise becomes `{:off, reason}` for this node
  only. A load acts only when this node has the plugin's files and their
  fingerprint differs from the one recorded at the plugin's last
  successful load here; a node without the files keeps whatever state it
  had and records nothing.
  """

  use GenServer

  require Logger

  alias Platform.Plugins.Config
  alias Platform.Plugins.Contract
  alias Platform.Plugins.Namespace
  alias Platform.Plugins.Registry

  @name_pattern ~r/^[a-z][a-z0-9_]{0,31}$/
  @topic "plugins"
  @call_timeout 120_000

  @type failure :: {:error, String.t(), String.t()}

  # ── Process ──────────────────────────────────────────────────────────

  @doc false
  # `:name` (default `__MODULE__`; nil for none), `:dir` and
  # `:registry_scope` are test seams: a second, unnamed loader with its own
  # directory and registry scope stands in for another node's loader.
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  def init(opts) do
    if scope = Keyword.get(opts, :registry_scope), do: Registry.put_scope(scope)
    dir = Keyword.get_lazy(opts, :dir, &Config.plugins_dir/0)

    try do
      load_all(dir)
    rescue
      error -> Logger.error("[Plugins] loading plugins raised: " <> Exception.message(error))
    catch
      kind, reason -> Logger.error("[Plugins] loading plugins #{kind}: #{inspect(reason)}")
    end

    # A loader given `:dir` (test seam) answers peers from that directory,
    # `nil` meaning plugins off; the application's loader reads the
    # configured directory on each call.
    {:ok, %{dir: Keyword.fetch(opts, :dir)}}
  end

  @impl true
  def handle_call({:reload, name}, _from, state),
    do: {:reply, guarded(fn -> reload(Config.plugins_dir(), name) end), state}

  def handle_call({:unload, name}, _from, state),
    do: {:reply, guarded(fn -> unload(name) end), state}

  def handle_call({:mark_changed, name, by}, _from, state),
    do: {:reply, guarded(fn -> mark_changed(name, by) end), state}

  def handle_call({:peer_mark_changed, name, by}, _from, state),
    do: {:reply, guarded(fn -> local_mark_changed(name, by) end), state}

  def handle_call({:peer_sync, name, action, fingerprint}, _from, state) do
    dir =
      case state do
        %{dir: {:ok, dir}} -> dir
        _ -> Config.plugins_dir()
      end

    reply =
      case guarded(fn -> peer_sync(dir, name, action, fingerprint) end) do
        {:error, reason, _text} ->
          {:off, off_detail(name, reason)}

        outcome ->
          outcome
      end

    {:reply, reply, state}
  end

  @doc """
  The PubSub topic `{:plugin_changed, name, :reloaded | :off | :changed_by}`
  is broadcast on. `:changed_by` follows a tool call that recorded who last
  changed the plugin (`Platform.Plugins.Tools`); a subscriber that does not
  care about it must ignore it.
  """
  @spec topic() :: String.t()
  def topic, do: @topic

  @doc "Reloads plugin `name` in the running loader process (see `reload/2`)."
  @spec call_reload(String.t()) :: {:ok, module()} | failure()
  def call_reload(name), do: GenServer.call(__MODULE__, {:reload, name}, @call_timeout)

  @doc "Switches plugin `name` off in the running loader process (see `unload/1`)."
  @spec call_unload(String.t()) :: :ok | failure()
  def call_unload(name), do: GenServer.call(__MODULE__, {:unload, name}, @call_timeout)

  @doc """
  Records who last changed plugin `name`'s files (`by` is
  `%{"agent", "for", "at", ...}`) in its status, through the running loader
  process so it cannot race a load. Runs in the caller when no loader runs
  on this node.
  """
  @spec call_mark_changed(String.t(), map()) :: :ok | failure()
  def call_mark_changed(name, by) do
    if Process.whereis(__MODULE__),
      do: GenServer.call(__MODULE__, {:mark_changed, name, by}, @call_timeout),
      else: guarded(fn -> mark_changed(name, by) end)
  end

  @doc """
  What another node calls on this one after it recorded who changed plugin
  `name` (`Platform.Plugins.Cluster.mark_changed_on_peers/3`). Runs in this
  node's loader process, so it cannot race a load. When this boot's loader
  has seen the plugin, sets only `:last_changed_by` on its status, in this
  node's memory alone: the answering node already stored the row. When it
  has not, does nothing (`:not_seen`): no status is created and the store is
  neither read nor written. Returns `:ok`, `:not_seen`, a guarded
  `{:error, reason, text}`, or `{:unreachable, :no_loader}` when no loader
  runs on this node.

  `opts` is a test seam: `:server` names the loader process to call.
  """
  @spec peer_mark_changed(String.t(), map(), keyword()) ::
          :ok | :not_seen | failure() | {:unreachable, :no_loader}
  def peer_mark_changed(name, by, opts \\ []) when is_binary(name) and is_map(by) do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:peer_mark_changed, name, by}, @call_timeout)
  catch
    :exit, {:noproc, _} -> {:unreachable, :no_loader}
  end

  # The peer's side of peer_mark_changed/3; runs inside the loader process.
  defp local_mark_changed(name, by) do
    case Enum.find(Registry.statuses(), &(&1.name == name)) do
      nil -> :not_seen
      status -> Registry.put_status_local(name, Map.put(status, :last_changed_by, by))
    end
  end

  @doc """
  What another node calls on this one after it loaded (`:load`) or switched
  off (`:unload`) plugin `name`; `fingerprint` is the caller's fingerprint
  of its own folder. Runs in this node's loader process. Returns one of

    * `{:on, version}` — loaded (or reloaded) here;
    * `{:off, %{reason, previous_version_kept, version}}` — the load failed
      here (a running previous version stays on), or the plugin was
      switched off here by `:unload`;
    * `{:unchanged, :same_fingerprint}` — the files here are the ones it
      last loaded from;
    * `{:unchanged, :not_on}` — `:unload` of a plugin that is not on here;
    * `{:skipped, :no_files}` — this node has no files for it: nothing is
      switched off and nothing is recorded;
    * `{:skipped, :plugins_off}` — runtime plugins are off on this node;
    * `{:unreachable, :no_loader}` — no loader runs on this node.

  `opts` is a test seam: `:server` names the loader process to call.
  """
  @spec call_peer_sync(String.t(), :load | :unload, String.t() | nil, keyword()) :: tuple()
  def call_peer_sync(name, action, fingerprint, opts \\ []) when action in [:load, :unload] do
    server = Keyword.get(opts, :server, __MODULE__)
    GenServer.call(server, {:peer_sync, name, action, fingerprint}, @call_timeout)
  catch
    :exit, {:noproc, _} -> {:unreachable, :no_loader}
  end

  @doc false
  # The peer action itself; runs inside the loader process (see call_peer_sync/4).
  def peer_sync(nil, _name, _action, _fingerprint), do: {:skipped, :plugins_off}
  def peer_sync("", _name, _action, _fingerprint), do: {:skipped, :plugins_off}

  def peer_sync(dir, name, :load, caller_fingerprint) do
    plugin_dir = if valid_name?(name), do: Path.join(dir, name)
    mine = plugin_dir && File.dir?(plugin_dir) && fingerprint(plugin_dir)

    cond do
      # No files here (no folder, or an empty one): keep whatever this node
      # had, record nothing. A node-local folder is not a reason to go off.
      mine in [nil, false] ->
        {:skipped, :no_files}

      mine == Registry.fingerprint(name) and Registry.active_module(name) != nil ->
        {:unchanged, :same_fingerprint}

      true ->
        if caller_fingerprint && caller_fingerprint != mine,
          do: Logger.info("[Plugins] #{name}: this node's files differ from the caller's")

        case reload(dir, name) do
          {:ok, _module} -> {:on, (Registry.status(name) || %{})[:version]}
          {:error, reason, _text} -> {:off, off_detail(name, reason)}
        end
    end
  end

  def peer_sync(_dir, name, :unload, _fingerprint) do
    if Registry.active_module(name) do
      :ok = unload(name)
      {:off, %{reason: "Switched off", previous_version_kept: false, version: nil}}
    else
      {:unchanged, :not_on}
    end
  end

  defp off_detail(name, reason) do
    kept? = Registry.active_module(name) != nil

    %{
      reason: reason,
      previous_version_kept: kept?,
      version: if(kept?, do: (Registry.status(name) || %{})[:version])
    }
  end

  @doc """
  The fingerprint of a plugin folder: the lowercase hex SHA-256 over every
  regular file's path relative to the folder and its contents, in path
  order. `nil` when the folder holds no file. Symbolic links are skipped.
  """
  @spec fingerprint(String.t()) :: String.t() | nil
  def fingerprint(plugin_dir) when is_binary(plugin_dir) do
    files =
      plugin_dir
      |> Path.join("**")
      |> Path.wildcard(match_dot: true)
      |> Enum.filter(&regular_file?/1)
      |> Enum.map(&{Path.relative_to(&1, plugin_dir), &1})
      |> Enum.sort()

    if files == [] do
      nil
    else
      files
      |> Enum.reduce(:crypto.hash_init(:sha256), fn {rel, full}, acc ->
        content = File.read!(full)

        acc
        |> :crypto.hash_update(<<byte_size(rel)::64, rel::binary>>)
        |> :crypto.hash_update(<<byte_size(content)::64, content::binary>>)
      end)
      |> :crypto.hash_final()
      |> Base.encode16(case: :lower)
    end
  end

  defp regular_file?(path) do
    match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))
  end

  defp guarded(fun) do
    fun.()
  rescue
    error -> {:error, "Crashed while loading", Exception.format(:error, error, __STACKTRACE__)}
  catch
    kind, reason -> {:error, "Crashed while loading", Exception.format(kind, reason)}
  end

  # ── Loading ──────────────────────────────────────────────────────────

  @doc """
  Loads every plugin under `dir`, in name order. `nil` (plugins off) reads
  nothing and records nothing. Returns `[{name, :on | :off}]`.

  The directory is created first when it is missing (a fresh install has
  none), and nothing is created inside it. When it cannot be created or
  read (for example a read-only data volume) one warning names the reason
  and nothing is loaded; this never raises and never stops the boot.

  `opts` is a test seam: `:mkdir` replaces `File.mkdir_p/1`.
  """
  @spec load_all(String.t() | nil, keyword()) :: [{String.t(), :on | :off}]
  def load_all(dir, opts \\ [])
  def load_all(nil, _opts), do: []
  def load_all("", _opts), do: []

  def load_all(dir, opts) when is_binary(dir) do
    mkdir = Keyword.get(opts, :mkdir, &File.mkdir_p/1)

    with :ok <- dir_step(mkdir.(dir), "create"),
         {:ok, entries} <- dir_step(File.ls(dir), "read") do
      entries
      |> Enum.filter(&File.dir?(Path.join(dir, &1)))
      |> Enum.reject(&String.starts_with?(&1, "."))
      |> Enum.sort()
      |> Enum.map(fn name ->
        case load(dir, name) do
          {:ok, _module} -> {name, :on}
          {:error, _reason, _text} -> {name, :off}
        end
      end)
    else
      {:error, verb, reason} ->
        # The reason only, never the directory's path.
        Logger.warning(
          "[Plugins] cannot #{verb} the plugins directory: " <>
            "#{:file.format_error(reason)} (#{inspect(reason)}); no plugins loaded"
        )

        []
    end
  end

  defp dir_step(:ok, _verb), do: :ok
  defp dir_step({:ok, _} = ok, _verb), do: ok
  defp dir_step({:error, reason}, verb), do: {:error, verb, reason}

  @doc """
  Loads plugin `name` from `dir`. A plugin that is already on is reloaded
  (see `reload/2`). Returns `{:ok, extension_module}` or
  `{:error, reason, error_text}`; never raises.
  """
  @spec load(String.t(), String.t()) :: {:ok, module()} | failure()
  def load(dir, name), do: reload(dir, name)

  @doc """
  Compiles plugin `name` from `dir` and switches it on, replacing the
  running version only if every step passes. Broadcasts
  `{:plugin_changed, name, :reloaded}` when a running plugin was replaced.
  """
  @spec reload(String.t() | nil, String.t()) :: {:ok, module()} | failure()
  def reload(nil, _name),
    do: {:error, "Runtime plugins are off", Config.off_reason()}

  def reload(dir, name) when is_binary(dir) and is_binary(name) do
    previous = Registry.active_module(name)
    plugin_dir = Path.join(dir, name)
    # Read before compiling: a write during the load makes the next peer
    # sync see a different fingerprint and load again, never the reverse.
    fingerprint = if valid_name?(name), do: safe_fingerprint(plugin_dir)

    result =
      try do
        attempt(name, plugin_dir, previous)
      rescue
        error ->
          {:error, "Failed to load", Exception.format(:error, error, __STACKTRACE__), :compiled}
      catch
        kind, reason -> {:error, "Failed to load", Exception.format(kind, reason), :compiled}
      end

    case result do
      {:ok, module, beams, children_pid} ->
        swap_in(name, module, beams, children_pid, previous)
        Registry.put_fingerprint(name, fingerprint)
        {:ok, module}

      {:error, reason, text, stage} ->
        text = relativize(text, dir, plugin_dir)
        fail(name, previous, reason, text, stage)
        {:error, reason, text}
    end
  end

  defp safe_fingerprint(plugin_dir) do
    fingerprint(plugin_dir)
  rescue
    _ -> nil
  end

  defp attempt(name, plugin_dir, previous) do
    with :ok <- check_name(name),
         namespace = namespace(name),
         :ok <- check_namespace_unique(name, namespace),
         {:ok, files} <- source_files(plugin_dir),
         :ok <- Namespace.check(files, plugin_dir, namespace),
         {:ok, modules, beams} <- compile(files),
         {:ok, module} <- extension_module(modules),
         :ok <- check_contract(module),
         :ok <- check_clashes(name, module),
         :ok <- upgrade_data(name, module),
         {:ok, children_pid} <- start_children(name, module, previous) do
      {:ok, module, beams, children_pid}
    end
  end

  @doc "Whether `name` is a valid plugin directory name."
  @spec valid_name?(term()) :: boolean()
  def valid_name?(name), do: is_binary(name) and Regex.match?(@name_pattern, name)

  @doc "The namespace every module of plugin `name` must sit in: `Plugins.<CamelName>`."
  @spec namespace(String.t()) :: module()
  def namespace(name), do: Module.concat(["Plugins", Macro.camelize(name)])

  defp check_name(name) do
    if valid_name?(name),
      do: :ok,
      else:
        {:error, "Invalid name",
         "#{inspect(name)} must be 1 to 32 characters: a lowercase letter, then lowercase " <>
           "letters, digits or underscores.", :none}
  end

  defp check_namespace_unique(name, namespace) do
    case Enum.find(Registry.active_entries(), fn {other, _} ->
           other != name and namespace(other) == namespace
         end) do
      nil ->
        :ok

      {other, _} ->
        {:error, "Name clashes with #{other}",
         "#{name} and #{other} share the module namespace #{inspect(namespace)}.", :none}
    end
  end

  defp source_files(plugin_dir) do
    case plugin_dir |> Path.join("lib/**/*.ex") |> Path.wildcard() |> Enum.sort() do
      [] -> {:error, "No source files", "lib/ has no .ex files.", :none}
      files -> {:ok, files}
    end
  end

  # ── Compile ──────────────────────────────────────────────────────────

  defp compile(files) do
    {:ok, collector} = Agent.start_link(fn -> [] end)

    try do
      each_module = fn _file, module, binary ->
        Agent.update(collector, &[{module, binary} | &1])
      end

      case compiler().compile(files,
             return_diagnostics: true,
             each_module: each_module
           ) do
        {:ok, modules, _warnings} ->
          beams = Agent.get(collector, & &1)
          {:ok, modules, Enum.filter(beams, fn {m, _} -> m in modules end)}

        {:error, errors, _warnings} ->
          {:error, "Failed to compile", Enum.map_join(errors, "\n", &format_diagnostic/1),
           :compiled}
      end
    rescue
      error ->
        {:error, "Failed to compile", Exception.format(:error, error, __STACKTRACE__), :compiled}
    catch
      kind, reason -> {:error, "Failed to compile", Exception.format(kind, reason), :compiled}
    after
      Agent.stop(collector)
    end
  end

  # `Kernel.ParallelCompiler` in production. A test injects a compiler that
  # raises to prove the failure rule holds for a crash, not only for a
  # reported error (`:plugins_compiler`, test seam only).
  defp compiler, do: Application.get_env(:platform, :plugins_compiler, Kernel.ParallelCompiler)

  defp format_diagnostic(%{file: file, position: position, message: message} = diag) do
    line =
      case position do
        {line, _col} -> line
        line when is_integer(line) -> line
        _ -> 0
      end

    "#{file || "nofile"}:#{line}: #{Map.get(diag, :severity, :error)}: #{message}"
  end

  defp format_diagnostic({file, position, message}),
    do: format_diagnostic(%{file: file, position: position, message: message})

  defp format_diagnostic(other), do: inspect(other)

  # ── Contract ─────────────────────────────────────────────────────────

  defp extension_module(modules) do
    case Enum.filter(modules, &extension?/1) do
      [module] ->
        {:ok, module}

      [] ->
        {:error, "No extension module",
         "No compiled module declares @behaviour Platform.Extension.", :compiled}

      many ->
        {:error, "More than one extension module",
         "Exactly one module may implement Platform.Extension: #{Enum.map_join(Enum.sort(many), ", ", &inspect/1)}.",
         :compiled}
    end
  end

  defp extension?(module) do
    behaviours =
      module.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

    Platform.Extension in behaviours
  end

  defp check_contract(module) do
    missing =
      for {fun, arity} <- Contract.required_callbacks(),
          not function_exported?(module, fun, arity),
          do: "#{fun}/#{arity}"

    build_time =
      for {fun, arity} <- Contract.build_time_only(),
          function_exported?(module, fun, arity),
          not (fun == :migrations_path and module.migrations_path() == nil),
          do: "#{fun}/#{arity}"

    cond do
      missing != [] ->
        {:error, "Missing callbacks",
         "#{inspect(module)} does not implement: #{Enum.join(missing, ", ")}.", :compiled}

      build_time != [] ->
        {:error, "Uses a build-time callback",
         "#{inspect(module)} implements #{Enum.join(build_time, ", ")}, which a runtime plugin may not " <>
           "(migrations_path/0 must return nil; assets/0 is read at image build time).",
         :compiled}

      true ->
        :ok
    end
  end

  defp check_clashes(name, module) do
    others = for {n, m} <- Registry.active_entries(), n != name, do: m

    case Platform.Extensions.validate(Platform.Extensions.builtins() ++ others ++ [module]) do
      :ok ->
        :ok

      {:error, messages} ->
        {:error, clash_reason(messages, module), Enum.join(messages, "\n"), :compiled}
    end
  end

  defp clash_reason(messages, module) do
    mine = inspect(module)

    Enum.find_value(messages, "Breaks the plugin contract", fn message ->
      case Regex.run(~r/is claimed by (\S+) and by (\S+)/, message) do
        [_, owner, ^mine] -> "Name clashes with #{owner_label(owner)}"
        _ -> normalised_owner(message)
      end
    end)
  end

  defp normalised_owner(message) do
    case Regex.run(~r/ of (\S+) once separators are normalised/, message) do
      [_, owner] -> "Name clashes with #{owner_label(owner)}"
      _ -> nil
    end
  end

  defp owner_label("core"), do: "core"

  defp owner_label(owner) do
    case Enum.find(Registry.active_entries(), fn {_n, m} -> inspect(m) == owner end) do
      {other, _} -> other
      nil -> owner
    end
  end

  # ── Data ─────────────────────────────────────────────────────────────

  # Upgrades the plugin's stored records to its collections' versions, one
  # transaction per collection, before the plugin is switched on (ADR 0065,
  # section 7). A failing step leaves that collection's records as they were
  # and switches the plugin off.
  defp upgrade_data(name, module) do
    case Platform.Plugins.Store.upgrade_collections(name, module) do
      :ok -> :ok
      {:error, reason, text} -> {:error, reason, text, :compiled}
    end
  end

  # ── Processes ────────────────────────────────────────────────────────

  defp start_children(name, module, previous) do
    if function_exported?(module, :children, 0) do
      try do
        case module.children() do
          [] ->
            {:ok, nil}

          children when is_list(children) and children != [] ->
            # A reload replaces the old version's processes only once the new
            # ones are about to start; a failed start puts the old ones back.
            old = if previous, do: Registry.children_pid(name)
            Platform.Plugins.Supervisor.stop_plugin(old)

            case Platform.Plugins.Supervisor.start_plugin(name, module) do
              {:ok, pid} -> {:ok, pid}
              {:error, reason} -> {:error, "Crashed while starting", inspect(reason), :started}
            end

          other ->
            {:error, "Crashed while starting",
             "children/0 returned #{inspect(other)}, not a list.", :compiled}
        end
      rescue
        error ->
          {:error, "Crashed while starting", Exception.format(:error, error, __STACKTRACE__),
           :compiled}
      catch
        kind, reason ->
          {:error, "Crashed while starting", Exception.format(kind, reason), :compiled}
      end
    else
      {:ok, nil}
    end
  end

  # ── Switching on and off ─────────────────────────────────────────────

  defp swap_in(name, module, beams, children_pid, previous) do
    if previous do
      old_pid = Registry.children_pid(name)
      if old_pid != children_pid, do: Platform.Plugins.Supervisor.stop_plugin(old_pid)
      # Modules the previous version had and this one does not.
      new_mods = Enum.map(beams, &elem(&1, 0))

      for {mod, _bin} <- Registry.beams(name), mod not in new_mods, do: purge_module(mod)
      # The previous version's code is now old; drop it once nothing runs it.
      for mod <- new_mods, do: :code.soft_purge(mod)
    end

    Registry.put_beams(name, beams)
    Registry.put_children_pid(name, children_pid)
    Registry.put_active(name, module)

    Registry.put_status(
      name,
      Map.merge(base_status(name), %{
        status: :on,
        module: module,
        reason: nil,
        error: nil,
        last_error: nil,
        version: version(module),
        loaded_at: DateTime.utc_now(),
        attempted_at: DateTime.utc_now(),
        core_commit: Platform.BuildInfo.commit()
      })
    )

    if previous, do: broadcast(name, :reloaded)
    Logger.info("[Plugins] #{name} is on (#{inspect(module)})")
    :ok
  end

  defp fail(name, previous, reason, text, stage) do
    Logger.warning("[Plugins] #{name}: #{reason}\n#{text}")

    cond do
      previous && stage == :none ->
        keep_previous(name, reason, text)

      previous ->
        # The attempt may have replaced the running version's modules: put
        # the last good bytecode back and keep its processes.
        purge_namespace(namespace(name))
        restore(Registry.beams(name))
        restart_previous(name)
        keep_previous(name, reason, text)

      true ->
        if stage != :none and valid_name?(name), do: purge_namespace(namespace(name))
        record_off(name, reason, text)
    end
  end

  # A failed start stopped the previous version's processes; start them again
  # from the restored code.
  defp restart_previous(name) do
    pid = Registry.children_pid(name)

    if pid && !Process.alive?(pid) do
      module = Registry.active_module(name)

      case start_children(name, module, nil) do
        {:ok, new_pid} -> Registry.put_children_pid(name, new_pid)
        _ -> Registry.put_children_pid(name, nil)
      end
    end

    :ok
  end

  defp keep_previous(name, reason, text) do
    status = Registry.status(name) || base_status(name)

    Registry.put_status(
      name,
      Map.merge(status, %{last_error: {reason, text}, attempted_at: DateTime.utc_now()})
    )
  end

  defp record_off(name, reason, text) do
    Registry.drop_active(name)
    Registry.put_children_pid(name, nil)

    Registry.put_status(
      name,
      Map.merge(base_status(name), %{
        status: :off,
        module: nil,
        reason: reason,
        error: text,
        last_error: nil,
        version: nil,
        attempted_at: DateTime.utc_now()
      })
    )
  end

  defp base_status(name) do
    Map.merge(
      %{
        name: name,
        status: :off,
        module: nil,
        reason: nil,
        error: nil,
        last_error: nil,
        version: nil,
        loaded_at: nil,
        attempted_at: nil,
        core_commit: nil,
        last_changed_by: nil
      },
      Registry.status(name) || %{}
    )
  end

  defp version(module) do
    if function_exported?(module, :version, 0) do
      case module.version() do
        v when is_binary(v) -> v
        _ -> nil
      end
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  @doc """
  Switches plugin `name` off: stops its processes, removes it from the
  active list, purges its modules and broadcasts `{:plugin_changed, name, :off}`.
  """
  @spec unload(String.t()) :: :ok
  def unload(name) when is_binary(name) do
    was_on = Registry.active_module(name) != nil
    Platform.Plugins.Supervisor.stop_plugin(Registry.children_pid(name))
    Registry.drop_active(name)
    Registry.put_children_pid(name, nil)
    if valid_name?(name), do: purge_namespace(namespace(name))
    Registry.put_beams(name, [])
    Registry.put_fingerprint(name, nil)

    if Registry.status(name) do
      Registry.put_status(
        name,
        Map.merge(base_status(name), %{
          status: :off,
          module: nil,
          reason: "Switched off",
          error: nil
        })
      )
    end

    if was_on, do: broadcast(name, :off)
    :ok
  end

  @doc """
  Sets `:last_changed_by` on plugin `name`'s status and keeps everything
  else. A plugin this boot's loader has not seen yet (its files were just
  written) is recorded off with the reason "Not loaded yet", keeping what an
  earlier boot stored about its last good load.
  """
  @spec mark_changed(String.t(), map()) :: :ok
  def mark_changed(name, by) when is_binary(name) and is_map(by) do
    seen? = Enum.any?(Registry.statuses(), &(&1.name == name))

    status =
      if seen?,
        do: base_status(name),
        else: Map.merge(base_status(name), %{status: :off, module: nil, reason: "Not loaded yet"})

    Registry.put_status(name, Map.put(status, :last_changed_by, by))
  end

  defp broadcast(name, change) do
    Phoenix.PubSub.broadcast(Platform.PubSub, @topic, {:plugin_changed, name, change})
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc false
  # Unloads every module in `namespace`. Never touches a module outside it.
  def purge_namespace(namespace) do
    prefix = Atom.to_string(namespace) <> "."

    for {mod, _file} <- :code.all_loaded(),
        mod == namespace or String.starts_with?(Atom.to_string(mod), prefix),
        do: purge_module(mod)

    :ok
  end

  # soft_purge first; only code still held by a process (the plugin's own:
  # its processes were stopped first, or it is a failed attempt's) is purged
  # hard, which ends that process.
  defp purge_module(mod) do
    purge_old(mod)
    _ = :code.delete(mod)
    purge_old(mod)
    :ok
  end

  defp purge_old(mod) do
    if :code.soft_purge(mod), do: :ok, else: _ = :code.purge(mod)
  end

  defp restore(beams) do
    for {mod, bin} <- beams, do: :code.load_binary(mod, ~c"plugin", bin)
    :ok
  end

  @doc false
  # Paths in error text are shown relative to the plugin folder, never as
  # the volume path the install mounts. A path is replaced only where it
  # STARTS a path: not when a path character precedes it, so a short
  # plugins directory such as `/plugins` leaves core's own frame paths
  # (`.../lib/platform/plugins/store.ex`) as they are.
  def relativize(text, dir, plugin_dir) when is_binary(text) do
    text
    |> strip(Path.expand(plugin_dir) <> "/", "")
    |> strip(plugin_dir <> "/", "")
    |> strip(Path.expand(plugin_dir), ".")
    |> strip(Path.expand(dir) <> "/", "")
    |> strip(dir <> "/", "")
  end

  def relativize(text, dir, plugin_dir), do: relativize(inspect(text), dir, plugin_dir)

  defp strip(text, path, replacement),
    do: Regex.replace(~r/(?<![\w.\/-])#{Regex.escape(path)}/u, text, replacement)
end
