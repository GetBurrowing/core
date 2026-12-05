defmodule Platform.Plugins.ChangeAnnouncer do
  @moduledoc """
  Tells the cluster's peers who changed a plugin, then broadcasts
  `{:plugin_changed, name, :changed_by}` on the loader's topic, from a
  supervised task so the calling tool never waits on a peer.

  Called by `Platform.Plugins.Tools` once this node has recorded the change.
  The spawned body makes peer rpc calls and one PubSub broadcast and never
  touches the database, and it must stay that way: the supervised-task audit
  lists this file as safe on that ground (see
  `test/platform/plugins/change_announcer_source_test.exs`).
  """

  require Logger

  alias Platform.Plugins.{Cluster, Loader}

  # The peers' marks and the broadcast run after the tool has replied, in a
  # supervised task: a peer that does not answer costs the call nothing. The
  # peers were resolved by the caller (`Cluster.peer_opts/1`), so the task
  # asks exactly the nodes this call saw, less the unreachable ones.
  @spec announce(String.t(), map(), keyword()) :: :ok
  def announce(name, by, peer_opts) do
    case Task.Supervisor.start_child(Platform.TaskSupervisor, fn ->
           mark_peers_then_broadcast(name, by, peer_opts)
         end) do
      {:ok, _pid} ->
        :ok

      other ->
        Logger.warning(
          "[Plugins] could not record who changed #{name} on peers: #{inspect(other)}"
        )
    end
  end

  # Mark first, then broadcast: an open page on a peer re-reads on the
  # broadcast and must find the new mark there.
  defp mark_peers_then_broadcast(name, by, peer_opts) do
    mark_changed_on_peers(name, by, peer_opts)
    broadcast_changed_by(name)
  end

  # A peer that cannot take the mark keeps its older "Last changed"; that
  # must never fail anything, so every failure is logged and dropped.
  defp mark_changed_on_peers(name, by, peer_opts) do
    name
    |> Cluster.mark_changed_on_peers(by, peer_opts)
    |> Enum.reject(fn {_node, outcome} -> outcome in [:ok, :not_seen] end)
    |> Enum.each(fn {node, outcome} ->
      Logger.warning(
        "[Plugins] could not record who changed #{name} on #{node}: #{inspect(outcome)}"
      )
    end)
  rescue
    error ->
      Logger.warning("[Plugins] could not record who changed #{name} on peers: #{inspect(error)}")
  catch
    kind, reason ->
      Logger.warning(
        "[Plugins] could not record who changed #{name} on peers: #{kind} #{inspect(reason)}"
      )
  end

  # Once, after every node has the mark: the loader's own broadcast for the
  # load came before it, so a page that re-read then showed the old value.
  defp broadcast_changed_by(name),
    do:
      Phoenix.PubSub.broadcast(
        Platform.PubSub,
        Loader.topic(),
        {:plugin_changed, name, :changed_by}
      )
end
