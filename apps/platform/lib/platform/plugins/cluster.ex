defmodule Platform.Plugins.Cluster do
  @moduledoc """
  Runtime plugin loads and unloads across every node of a cluster (ADR 0065,
  "Limits").

  Two web nodes can share one plugins folder. A load or unload used to act
  only on the node that answered the call, so the other node had the files
  but not the code until it restarted, and a plugin's pages differed by
  which node a socket reached. `sync/3` runs the action on this node
  through the running loader (`Loader.call_reload/1` / `call_unload/1`),
  then asks every connected node to act (`Loader.call_peer_sync/4`) and
  reports one outcome per node.

  ## Transport

  `:erpc.call/5`, replaceable with `config :platform, :plugins_peer_rpc`
  (same arity; the same seam as `Platform.Role.Peer`). Every peer is asked
  concurrently with a per-node timeout (`config :platform,
  :plugins_peer_timeout_ms`, default 30 000 ms), so a dead or slow node
  cannot hang the call: a timeout or an `:erpc` error is
  `{:unreachable, reason}` for that node alone.

  Why not only the `"plugins"` PubSub topic: the caller must REPORT each
  node's outcome within a bound, and a broadcast is fire-and-forget. The
  loader's `{:plugin_changed, name, :reloaded | :off}` broadcast stays, for
  open pages; `{:plugin_changed, name, :changed_by}` follows once a tool
  call has recorded who changed the plugin, on this node and on every peer
  the call did not find unreachable (`mark_changed_on_peers/3`, in a
  supervised task after the tool has replied). Phoenix.PubSub already delivers it to every node, so an open
  page on a peer hears this node's broadcast BEFORE its own loader has
  acted: a plugin page there shows "<Title> was updated. Reload to keep
  editing." (or "unavailable") while that node still serves the previous
  version, and the admin plugins page there re-reads its own node's, still
  old, statuses. The peer's own load broadcasts again when it replaces a
  running version, which refreshes them; a FIRST load on a peer broadcasts
  nothing, as on the node that answered.

  ## Which nodes

  `Node.list/0`, or `config :platform, :plugins_peer_nodes` (a list; test
  seam), or `opts[:nodes]`. `opts[:rpc]` replaces the transport for one call.
  """

  require Logger

  alias Platform.Plugins.{Config, Files, Loader, Registry}

  @default_timeout_ms 30_000

  @type outcome ::
          {:on, String.t() | nil}
          | {:off, map()}
          | {:unchanged, :same_fingerprint | :not_on}
          | {:skipped, :no_files | :plugins_off}
          | {:unreachable, term()}

  @type result :: %{
          local: {:ok, module()} | :ok | Loader.failure(),
          local_node: node(),
          nodes: %{node() => outcome()}
        }

  @doc """
  Loads (`:load`) or switches off (`:unload`) plugin `name` on this node,
  then on every peer. Returns `%{local, local_node, nodes}`: `local` is the
  loader's own result on this node (`{:ok, module}`, `:ok`, or
  `{:error, reason, text}`), `nodes` maps every node, this one included
  (`local_node`), to its outcome. Peers are asked whatever the local result
  was: a peer's own files and state decide what it does.

  `opts`: `:nodes` (peers to ask), `:timeout_ms`.
  """
  @spec sync(String.t(), :load | :unload, keyword()) :: result()
  def sync(name, action, opts \\ []) when action in [:load, :unload] do
    {local, local_outcome} = local(name, action)

    fingerprint =
      case Config.plugins_dir() do
        dir when is_binary(dir) and dir != "" ->
          if Loader.valid_name?(name),
            do: safe(fn -> Loader.fingerprint(Path.join(dir, name)) end)

        _ ->
          nil
      end

    peers = ask_peers(opts, Loader, :call_peer_sync, [name, action, fingerprint])

    %{local: local, local_node: node(), nodes: Map.put(peers, node(), local_outcome)}
  end

  defp local(name, :load) do
    result = Loader.call_reload(name)

    outcome =
      case result do
        {:ok, _module} -> {:on, (Registry.status(name) || %{})[:version]}
        {:error, reason, _text} -> {:off, off_detail(name, reason)}
      end

    {result, outcome}
  end

  defp local(name, :unload) do
    was_on? = Registry.active_module(name) != nil
    result = Loader.call_unload(name)

    outcome =
      case result do
        :ok when was_on? ->
          {:off, %{reason: "Switched off", previous_version_kept: false, version: nil}}

        :ok ->
          {:unchanged, :not_on}

        {:error, reason, _text} ->
          {:off, off_detail(name, reason)}
      end

    {result, outcome}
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
  Whether each peer can see file `path` of plugin `name` in its own plugins
  folder, as written on this node: `%{node => :present | :differs | :absent
  | :plugins_off | {:unreachable, reason}}`. `:differs` means the file exists
  there with other contents. Empty with no peers.
  """
  @spec peer_file_presence(String.t(), String.t(), binary(), keyword()) :: %{node() => term()}
  def peer_file_presence(name, path, content, opts \\ []) do
    sha = :crypto.hash(:sha256, content)
    ask_peers(opts, __MODULE__, :local_file_presence, [name, path, sha])
  end

  @doc """
  This node's answer to `peer_file_presence/4`. `dir` defaults to this
  node's plugins directory (a test passes a second directory to stand in
  for another node). Never raises.
  """
  @spec local_file_presence(String.t(), String.t(), binary(), String.t() | nil) ::
          :present | :differs | :absent | :plugins_off
  def local_file_presence(name, path, sha, dir \\ Config.plugins_dir())

  def local_file_presence(_name, _path, _sha, dir) when dir in [nil, ""], do: :plugins_off

  def local_file_presence(name, path, sha, dir) do
    with :ok <- Files.check_name(name),
         {:ok, content} <- Files.read(dir, name, path) do
      if :crypto.hash(:sha256, content) == sha, do: :present, else: :differs
    else
      _ -> :absent
    end
  rescue
    _ -> :absent
  end

  @doc """
  Gives every peer this node's record of who last changed plugin `name`
  (`Loader.peer_mark_changed/3`), so a peer's admin page shows the same
  "Last changed" as this node's. Returns `%{node => :ok | :not_seen |
  {:error, reason, text} | {:unreachable, reason}}`; empty with no peers.
  Never raises. A peer that left the cluster is not asked.

  `opts`: `:nodes` (peers to ask), `:timeout_ms`, `:rpc`; `peer_opts/1`
  resolves all three at once.
  """
  @spec mark_changed_on_peers(String.t(), map(), keyword()) :: %{node() => term()}
  def mark_changed_on_peers(name, by, opts \\ []) do
    ask_peers(opts, Loader, :peer_mark_changed, [name, by])
  end

  @doc """
  The peers, per-node timeout and transport a call made now would use, as
  `[nodes:, timeout_ms:, rpc:]` options, without every node named in `skip`
  (atoms or strings). A caller that asks the peers from another process
  resolves them first, so that process asks exactly the nodes this call
  saw, and can leave out a node this call already found unreachable.
  """
  @spec peer_opts([node() | String.t()]) :: keyword()
  def peer_opts(skip \\ []) do
    skip = MapSet.new(skip, &to_string/1)

    [
      nodes: Enum.reject(peers([]), &MapSet.member?(skip, to_string(&1))),
      timeout_ms: timeout_ms([]),
      rpc: rpc()
    ]
  end

  # ── Transport ────────────────────────────────────────────────────────

  defp ask_peers(opts, module, fun, args) do
    nodes = peers(opts)
    timeout = timeout_ms(opts)
    rpc = Keyword.get_lazy(opts, :rpc, &rpc/0)

    nodes
    |> Task.async_stream(
      fn peer -> {peer, call(rpc, peer, module, fun, args, timeout)} end,
      # The rpc's own timeout fires first; this bound only catches an rpc
      # stand-in that ignores it.
      timeout: timeout + 1_000,
      on_timeout: :kill_task,
      ordered: true,
      max_concurrency: max(length(nodes), 1)
    )
    |> Enum.zip(nodes)
    |> Map.new(fn
      {{:ok, {peer, outcome}}, _} -> {peer, outcome}
      {{:exit, reason}, peer} -> {peer, {:unreachable, unreachable_reason(reason)}}
    end)
  end

  defp call(rpc, peer, module, fun, args, timeout) do
    rpc.(peer, module, fun, args, timeout)
  catch
    kind, reason ->
      Logger.warning(
        "[Plugins] #{inspect(module)}.#{fun} on #{peer} failed " <>
          "(#{kind}: #{inspect(reason, limit: 5)})"
      )

      {:unreachable, unreachable_reason(reason)}
  end

  defp unreachable_reason({:erpc, reason}), do: reason
  defp unreachable_reason(reason), do: reason

  defp peers(opts) do
    case Keyword.fetch(opts, :nodes) do
      {:ok, nodes} -> nodes
      :error -> Application.get_env(:platform, :plugins_peer_nodes) || Node.list()
    end
  end

  defp timeout_ms(opts) do
    Keyword.get_lazy(opts, :timeout_ms, fn ->
      Application.get_env(:platform, :plugins_peer_timeout_ms, @default_timeout_ms)
    end)
  end

  defp rpc, do: Application.get_env(:platform, :plugins_peer_rpc, &:erpc.call/5)

  defp safe(fun) do
    fun.()
  rescue
    _ -> nil
  end

  @doc """
  An outcome as a tool returns it: `%{outcome, ...}` with string values and
  `local: true` for this node.
  """
  @spec describe(outcome(), boolean()) :: map()
  def describe(outcome, local?) do
    outcome
    |> describe_outcome()
    |> Map.put(:local, local?)
  end

  defp describe_outcome({:on, version}), do: %{outcome: "on", version: version}

  defp describe_outcome({:off, %{} = detail}),
    do: %{
      outcome: "off",
      reason: detail[:reason],
      previous_version_kept: detail[:previous_version_kept] || false,
      version: detail[:version]
    }

  defp describe_outcome({:unchanged, why}), do: %{outcome: "unchanged", reason: to_string(why)}
  defp describe_outcome({:skipped, why}), do: %{outcome: "skipped", reason: to_string(why)}

  defp describe_outcome({:unreachable, why}) when is_atom(why),
    do: %{outcome: "unreachable", reason: to_string(why)}

  defp describe_outcome({:unreachable, why}),
    do: %{outcome: "unreachable", reason: inspect(why, limit: 5)}

  defp describe_outcome(other), do: %{outcome: "unknown", reason: inspect(other, limit: 5)}
end
