defmodule Platform.Plugins.ClusterTest do
  @moduledoc """
  Plugin loads and unloads across cluster nodes (`Platform.Plugins.Cluster`,
  ADR 0065 "Limits").

  ## How the second node is stood in for

  There is no second VM. The rpc seam (`:plugins_peer_rpc`, the same seam
  as `Platform.Role.Peer`) is replaced by a function that runs the REAL
  `Loader.call_peer_sync/4` against a SECOND, unnamed loader process,
  started with its own plugins directory (`peer_dir`) and its own registry
  scope (`:cluster_test_peer`). Every Registry read and write that loader
  makes (active list, statuses, bytecode, fingerprint) goes to keys that
  carry the scope, and a scoped registry neither writes nor reads the
  stored status row. So the peer's view is "on" only if the peer's own
  loader loaded the plugin from its own directory: the local node's load,
  which goes through the application's named loader into the default scope,
  is invisible to it (asserted in "peer without files is skipped and keeps
  its state").

  What is NOT separate: module code is one per VM, so assertions read each
  node's Registry state (version strings, active entries), never call the
  plugin's modules to tell the nodes apart.

  Mutation probes this file is built to kill:

    1. `Loader.call_peer_sync/4` made a no-op (replying without acting):
       "two-node load propagates to the peer" fails (the peer's scope has
       no active entry);
    2. the no-files guard in `Loader.peer_sync/4` removed: "peer without
       files is skipped and keeps its state" fails (the peer records the
       plugin off, or keeps it with a `last_error`, and reports off);
    3. (task 01a2445a stage 3) `Cluster.mark_changed_on_peers/3` made a
       no-op, or `Loader.peer_mark_changed/3` replying without acting:
       "who changed a plugin reaches the peer's status" fails (the peer's
       status has no `last_changed_by`).
  """

  use ExUnit.Case, async: false

  alias Platform.Plugins.{Cluster, Loader, Registry}

  @scope :cluster_test_peer
  @peer :"peer@stand-in"
  @name "cluster_probe"
  @module Plugins.ClusterProbe.Extension

  setup do
    base = Path.join(System.tmp_dir!(), "plugins-cluster-#{System.unique_integer([:positive])}")
    local_dir = Path.join(base, "local")
    peer_dir = Path.join(base, "peer")
    File.mkdir_p!(local_dir)
    File.mkdir_p!(peer_dir)

    previous_dir = Application.get_env(:platform, :plugins_dir)
    Application.put_env(:platform, :plugins_dir, local_dir)

    peer_loader =
      start_supervised!(
        {Loader, [name: nil, dir: peer_dir, registry_scope: @scope]},
        id: :cluster_test_peer_loader
      )

    Application.put_env(:platform, :plugins_peer_rpc, stand_in(peer_loader, peer_dir))

    on_exit(fn ->
      Loader.unload(@name)
      Registry.forget(@name)

      Registry.with_scope(@scope, fn ->
        Registry.forget(@name)
      end)

      Application.delete_env(:platform, :plugins_peer_rpc)

      if previous_dir,
        do: Application.put_env(:platform, :plugins_dir, previous_dir),
        else: Application.delete_env(:platform, :plugins_dir)

      File.rm_rf!(base)
    end)

    %{local_dir: local_dir, peer_dir: peer_dir, peer_loader: peer_loader}
  end

  # Stands in for `:erpc.call/5` to `@peer`: the real peer-side functions,
  # pointed at the peer's own loader process and directory.
  defp stand_in(peer_loader, peer_dir) do
    fn
      @peer, Loader, :call_peer_sync, args, _timeout ->
        apply(Loader, :call_peer_sync, args ++ [[server: peer_loader]])

      @peer, Loader, :peer_mark_changed, args, _timeout ->
        apply(Loader, :peer_mark_changed, args ++ [[server: peer_loader]])

      @peer, Cluster, :local_file_presence, args, _timeout ->
        apply(Cluster, :local_file_presence, args ++ [peer_dir])
    end
  end

  defp write_plugin(dir, version, opts \\ []) do
    path = Path.join([dir, @name, "lib/cluster_probe/extension.ex"])
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, extension_source(version, opts))
  end

  defp extension_source(version, opts) do
    broken = if opts[:broken], do: "  def broken(, do: 1\n", else: ""

    """
    defmodule Plugins.ClusterProbe.Extension do
      @moduledoc false
      @behaviour Platform.Extension
      @impl true
      def version, do: "#{version}"
    #{broken}  @impl true
      def canvas_kinds, do: []
      @impl true
      def mcp_tool_bundles, do: []
      @impl true
      def runtime_channel_events, do: []
      @impl true
      def handle_runtime_event(_e, _r, _p), do: :ok
      @impl true
      def runtime_disconnected(_r), do: :ok
      @impl true
      def live_hooks, do: []
      @impl true
      def experiment_surfaces, do: []
      @impl true
      def experiment_metrics, do: %{}
      @impl true
      def migrations_path, do: nil
    end
    """
  end

  # The peer node's own view, read through its registry scope.
  defp peer_view do
    Registry.with_scope(@scope, fn ->
      %{
        active: Registry.active_module(@name),
        status: Enum.find(Registry.statuses(), &(&1.name == @name)),
        fingerprint: Registry.fingerprint(@name)
      }
    end)
  end

  defp sync(action, opts \\ []),
    do: Cluster.sync(@name, action, Keyword.put_new(opts, :nodes, [@peer]))

  test "two-node load propagates to the peer", %{local_dir: local_dir, peer_dir: peer_dir} do
    write_plugin(local_dir, "1.0.0")
    write_plugin(peer_dir, "1.0.0")
    assert %{active: nil, status: nil} = peer_view()

    result = sync(:load)

    assert {:ok, @module} = result.local
    assert result.local_node == node()
    assert result.nodes[node()] == {:on, "1.0.0"}
    assert result.nodes[@peer] == {:on, "1.0.0"}
    assert map_size(result.nodes) == 2

    view = peer_view()
    assert view.active == @module
    assert view.status.status == :on
    assert view.status.version == "1.0.0"
    assert view.fingerprint == Loader.fingerprint(Path.join(peer_dir, @name))
    assert Registry.active_module(@name) == @module
  end

  test "peer without files is skipped and keeps its state", %{
    local_dir: local_dir,
    peer_dir: peer_dir
  } do
    # Never had it: the local load does not leak into the peer's view, and
    # the peer records nothing.
    write_plugin(local_dir, "1.0.0")
    result = sync(:load)

    assert result.nodes[node()] == {:on, "1.0.0"}
    assert result.nodes[@peer] == {:skipped, :no_files}
    assert Registry.active_module(@name) == @module
    assert %{active: nil, status: nil, fingerprint: nil} = peer_view()

    # Had it on, then its folder went away: still on at the old version,
    # with no error recorded.
    write_plugin(peer_dir, "1.0.0")
    assert sync(:load).nodes[@peer] == {:on, "1.0.0"}
    File.rm_rf!(Path.join(peer_dir, @name))
    write_plugin(local_dir, "2.0.0")

    result = sync(:load)
    assert result.nodes[node()] == {:on, "2.0.0"}
    assert result.nodes[@peer] == {:skipped, :no_files}

    view = peer_view()
    assert view.active == @module
    assert view.status.status == :on
    assert view.status.version == "1.0.0"
    assert view.status.last_error == nil
    assert view.status.reason == nil
  end

  test "same fingerprint is unchanged", %{local_dir: local_dir, peer_dir: peer_dir} do
    write_plugin(local_dir, "1.0.0")
    write_plugin(peer_dir, "1.0.0")
    assert sync(:load).nodes[@peer] == {:on, "1.0.0"}
    loaded_at = peer_view().status.loaded_at

    result = sync(:load)
    assert result.nodes[node()] == {:on, "1.0.0"}
    assert result.nodes[@peer] == {:unchanged, :same_fingerprint}
    assert peer_view().status.loaded_at == loaded_at

    write_plugin(local_dir, "2.0.0")
    write_plugin(peer_dir, "2.0.0")
    assert sync(:load).nodes[@peer] == {:on, "2.0.0"}
    assert peer_view().status.version == "2.0.0"
  end

  test "peer timeout is reported unreachable and the call returns within the timeout", %{
    local_dir: local_dir,
    peer_dir: peer_dir,
    peer_loader: peer_loader
  } do
    write_plugin(local_dir, "1.0.0")
    write_plugin(peer_dir, "1.0.0")
    live = stand_in(peer_loader, peer_dir)

    Application.put_env(:platform, :plugins_peer_rpc, fn
      :"dead@stand-in", _m, _f, _a, _timeout -> Process.sleep(:infinity)
      :"gone@stand-in", _m, _f, _a, _timeout -> :erlang.error({:erpc, :noconnection})
      node, m, f, a, timeout -> live.(node, m, f, a, timeout)
    end)

    started = System.monotonic_time(:millisecond)

    result =
      sync(:load, nodes: [:"dead@stand-in", :"gone@stand-in", @peer], timeout_ms: 300)

    elapsed = System.monotonic_time(:millisecond) - started

    assert result.nodes[:"dead@stand-in"] == {:unreachable, :timeout}
    assert result.nodes[:"gone@stand-in"] == {:unreachable, :noconnection}
    assert result.nodes[@peer] == {:on, "1.0.0"}
    assert result.nodes[node()] == {:on, "1.0.0"}
    # The rpc bound (300 ms) plus the stream's 1 s margin, plus slack for the
    # local compile; a hang would be :infinity.
    assert elapsed < 5_000
  end

  test "peer load failure keeps previous version and reports off", %{
    local_dir: local_dir,
    peer_dir: peer_dir
  } do
    write_plugin(local_dir, "1.0.0")
    write_plugin(peer_dir, "1.0.0")
    assert sync(:load).nodes[@peer] == {:on, "1.0.0"}

    write_plugin(local_dir, "2.0.0")
    write_plugin(peer_dir, "2.0.0", broken: true)
    result = sync(:load)

    assert result.nodes[node()] == {:on, "2.0.0"}

    assert {:off, %{reason: "Failed to compile", previous_version_kept: true, version: "1.0.0"}} =
             result.nodes[@peer]

    view = peer_view()
    assert view.active == @module
    assert view.status.status == :on
    assert view.status.version == "1.0.0"
    assert {"Failed to compile", _text} = view.status.last_error
  end

  test "a raise in the peer handler is off for that node and its loader survives", %{
    peer_loader: peer_loader
  } do
    assert {:off, %{reason: "Crashed while loading", previous_version_kept: false}} =
             GenServer.call(peer_loader, {:peer_sync, @name, :not_an_action, nil})

    assert Process.alive?(peer_loader)
  end

  test "unload propagates", %{local_dir: local_dir, peer_dir: peer_dir} do
    write_plugin(local_dir, "1.0.0")
    write_plugin(peer_dir, "1.0.0")
    assert sync(:load).nodes[@peer] == {:on, "1.0.0"}

    result = sync(:unload)
    assert :ok = result.local
    assert {:off, %{reason: "Switched off"}} = result.nodes[node()]
    assert {:off, %{reason: "Switched off"}} = result.nodes[@peer]
    assert Registry.active_module(@name) == nil
    assert %{active: nil, fingerprint: nil} = peer_view()
    assert peer_view().status.reason == "Switched off"

    again = sync(:unload)
    assert again.nodes[node()] == {:unchanged, :not_on}
    assert again.nodes[@peer] == {:unchanged, :not_on}
  end

  test "a peer with plugins off is skipped", %{local_dir: local_dir} do
    write_plugin(local_dir, "1.0.0")

    off_loader =
      start_supervised!(
        {Loader, [name: nil, dir: nil, registry_scope: :cluster_test_off]},
        id: :cluster_test_off_loader
      )

    Application.put_env(:platform, :plugins_peer_rpc, fn
      :"off@stand-in", Loader, :call_peer_sync, args, _timeout ->
        apply(Loader, :call_peer_sync, args ++ [[server: off_loader]])
    end)

    result = sync(:load, nodes: [:"off@stand-in"])
    assert result.nodes[:"off@stand-in"] == {:skipped, :plugins_off}
    assert result.nodes[node()] == {:on, "1.0.0"}
  end

  # Task 01a2445a stage 3: only the nodes asked are listed. A node that
  # left the cluster is not in `Node.list/0`, so it is not in `nodes` at
  # all, rather than reported unreachable.
  test "a peer absent from the node list is not in the result", %{
    local_dir: local_dir,
    peer_dir: peer_dir
  } do
    write_plugin(local_dir, "1.0.0")
    write_plugin(peer_dir, "1.0.0")

    result = sync(:load, nodes: [])

    assert result.nodes == %{node() => {:on, "1.0.0"}}
    refute Map.has_key?(result.nodes, @peer)
    # It was not asked: its own loader never loaded the plugin.
    assert %{active: nil, status: nil} = peer_view()

    assert Map.keys(sync(:unload, nodes: []).nodes) == [node()]
  end

  test "who changed a plugin reaches the peer's status", %{
    local_dir: local_dir,
    peer_dir: peer_dir
  } do
    write_plugin(local_dir, "1.0.0")
    write_plugin(peer_dir, "1.0.0")
    assert sync(:load).nodes[@peer] == {:on, "1.0.0"}
    assert peer_view().status.last_changed_by == nil

    by = %{"agent" => "An agent", "at" => "2026-12-04T10:00:00Z"}

    assert Cluster.mark_changed_on_peers(@name, by, nodes: [@peer]) == %{@peer => :ok}

    view = peer_view()
    assert view.status.last_changed_by == by
    # Only the mark moved: the rest of the peer's status is as it loaded.
    assert view.status.status == :on
    assert view.status.version == "1.0.0"

    # A peer that has not seen the plugin keeps no status for it.
    assert Cluster.mark_changed_on_peers("cluster_unseen", by, nodes: [@peer]) == %{
             @peer => :not_seen
           }

    assert Registry.with_scope(@scope, fn ->
             Enum.find(Registry.statuses(), &(&1.name == "cluster_unseen"))
           end) == nil

    assert Cluster.mark_changed_on_peers(@name, by, nodes: []) == %{}
  end

  test "peer file presence: present, differs, absent", %{local_dir: local_dir, peer_dir: peer_dir} do
    write_plugin(local_dir, "1.0.0")
    content = File.read!(Path.join([local_dir, @name, "lib/cluster_probe/extension.ex"]))
    path = "lib/cluster_probe/extension.ex"

    assert Cluster.peer_file_presence(@name, path, content, nodes: [@peer]) == %{@peer => :absent}

    write_plugin(peer_dir, "0.9.0")

    assert Cluster.peer_file_presence(@name, path, content, nodes: [@peer]) == %{
             @peer => :differs
           }

    write_plugin(peer_dir, "1.0.0")

    assert Cluster.peer_file_presence(@name, path, content, nodes: [@peer]) == %{
             @peer => :present
           }

    assert Cluster.peer_file_presence(@name, path, content, nodes: []) == %{}
  end

  test "the fingerprint covers paths and contents, and is nil for an empty folder", %{
    peer_dir: peer_dir
  } do
    folder = Path.join(peer_dir, @name)
    File.mkdir_p!(folder)
    assert Loader.fingerprint(folder) == nil

    write_plugin(peer_dir, "1.0.0")
    one = Loader.fingerprint(folder)
    assert one =~ ~r/^[0-9a-f]{64}$/
    assert Loader.fingerprint(folder) == one

    File.write!(Path.join(folder, "README.md"), "x")
    two = Loader.fingerprint(folder)
    refute two == one

    File.rename!(Path.join(folder, "README.md"), Path.join(folder, "NOTES.md"))
    refute Loader.fingerprint(folder) == two
  end
end
