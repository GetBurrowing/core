defmodule Platform.Plugins.Tools do
  @moduledoc """
  Behaviour of the `plugins` bundle (`0065-runtime-plugins.md § 8. Authoring path and authority (stage 4)`). Definitions are in
  `Platform.Federation.PluginTools`.

  ## Authority

  Every tool needs `plugins.manage`, a module-admin permission held only by
  an admin of the ROOT org (`Scope.grant_root_admin/3`) and capped at the
  runtime's owner. So an agent may author plugins only while it acts for an
  install admin, through the normal `Access.can?/2` check and nothing else.
  The tool surface checks the permission, and this module checks it again.

  This is a real grant of power: a loaded plugin runs with core's full
  authority (`0065-runtime-plugins.md § 5. What a plugin can reach`), so an agent that can call `plugin_write_file`
  and `plugin_load` can run any code inside core, including reading core's
  environment. Runtime plugins are on by default; an owner can turn them off
  with `PLATFORM_PLUGINS_DIR=off` (`Platform.Plugins.Config`); while they are off
  every tool but `plugin_list` refuses with `plugins_off`, naming the setting.

  ## One audit row per call

  `execute/3` writes ONE `Platform.Audit.record/1` row per call, success or
  failure, refusals included:

    * `event_type` `"platform.plugins.call"`, `action` the tool name,
      `resource_type` `"plugin_tool"`, `resource_id` the plugin name (the
      tool name when the call names no plugin);
    * `actor_type` `"agent"`, `actor_id` the calling agent's id;
    * `metadata`: `tool`, `owner_id` (the runtime's owner), `args`
      (redacted: a file's `content` is replaced by its byte size and
      SHA-256, then `Platform.Admin.Tools.redact_args/1` applies), `result`
      (`"ok"`, `"load_failed"`, `"error"` or `"forbidden"`), `detail` (a
      scrubbed reason, only on a non-ok result) and `at` (ISO 8601).

  ## Every node

  `plugin_load` and `plugin_unload` act on this node, then on every
  connected node (`Platform.Plugins.Cluster.sync/3`), and return
  `nodes: %{node => %{outcome, ..., local}}`. `plugin_write_file` writes on
  this node only and returns `peers: %{node => present | differs | absent |
  plugins_off | unreachable}`, so an agent learns when the plugins folder is
  node-local.

  ## Who changed it

  `plugin_write_file`, `plugin_delete_file`, `plugin_load` and
  `plugin_unload` record `last_changed_by` in the plugin's status:
  `%{"agent", "agent_id", "for", "owner_id", "at"}`, the shape the admin
  page's "Last changed by <agent>, for <admin>" line reads. The answering
  node records it before the call returns; every connected peer the call
  did not find unreachable gets it afterwards, from a supervised task that
  then broadcasts `{:plugin_changed, name, :changed_by}`.
  """

  require Logger

  alias Platform.Access
  alias Platform.Access.Scope
  alias Platform.Admin
  alias Platform.AgentHost.Redact
  alias Platform.Agents.Agent
  alias Platform.Federation
  alias Platform.Federation.ResultBound
  alias Platform.Plugins.{Cluster, Config, Files, Loader, Registry}
  alias Platform.Repo

  @permission "plugins.manage"
  @changing ~w(plugin_write_file plugin_delete_file plugin_load plugin_unload)
  @error_cap 16_000

  @type result :: {:ok, map()} | {:error, map()}

  @spec execute(String.t(), map(), map()) :: result()
  def execute(tool, args, context) when is_binary(tool) and is_map(args) and is_map(context) do
    runtime = Federation.get_runtime_by_runtime_id(context[:runtime_id])
    agent = runtime && Repo.get_by(Agent, runtime_id: runtime.id)
    actor = %{runtime: runtime, agent: agent}

    cond do
      is_nil(runtime) ->
        audit(tool, args, actor, {:error, :forbidden, "no runtime"})
        {:error, error("forbidden", "no runtime for this call", false)}

      not Access.can?(Scope.for_runtime(runtime), @permission) ->
        audit(tool, args, actor, {:error, :forbidden, "#{@permission} not held"})

        {:error,
         error(
           "forbidden",
           "tool '#{tool}' requires #{@permission} (root admin), capped at your owner",
           false
         )}

      true ->
        run(tool, args, actor)
    end
  end

  defp run(tool, args, actor) do
    outcome =
      try do
        dispatch(tool, args, actor)
      rescue
        e -> {:error, :failed, Exception.message(e)}
      catch
        kind, reason -> {:error, :failed, "#{kind}: #{inspect(reason)}"}
      end

    if tool in @changing and changed?(outcome),
      do: record_changed(args["name"], actor, unreachable_peers(outcome))

    audit(tool, args, actor, outcome)

    case outcome do
      {:ok, result} -> {:ok, result}
      {:load_failed, result, _detail} -> {:ok, result}
      {:error, code, detail} -> {:error, error(to_string(code), detail, recoverable?(code))}
    end
  end

  defp changed?({:ok, _}), do: true
  defp changed?({:load_failed, _, _}), do: true
  defp changed?(_), do: false

  # Every peer this call already found unreachable (`nodes` from a load or
  # unload, `peers` from a write): it is not asked again for the mark, so a
  # frozen node costs a call one per-node timeout, not two.
  defp unreachable_peers({:ok, result}), do: unreachable_in(result)
  defp unreachable_peers({:load_failed, result, _detail}), do: unreachable_in(result)

  defp unreachable_in(result) do
    from_nodes =
      for {node, %{outcome: "unreachable"}} <- Map.get(result, :nodes) || %{}, do: node

    from_peers = for {node, "unreachable"} <- Map.get(result, :peers) || %{}, do: node
    from_nodes ++ from_peers
  end

  defp recoverable?(code),
    do:
      code in [:invalid_name, :invalid_path, :invalid_content, :not_found, :too_large, :not_text]

  # ── Tools ───────────────────────────────────────────────────────────

  defp dispatch("plugin_list", _args, _actor) do
    case Config.plugins_dir() do
      nil ->
        {:ok, ResultBound.whole(:plugins, [], %{enabled: false, env_var: Config.env_var()})}

      # Every plugin folder, read whole: nothing between the read and the
      # response drops a row.
      dir ->
        plugins = Enum.map(plugin_names(dir), &describe(dir, &1))
        {:ok, ResultBound.whole(:plugins, plugins, %{enabled: true})}
    end
  end

  defp dispatch("plugin_read_file", args, _actor) do
    with {:ok, dir} <- plugins_dir(),
         {:ok, content} <- Files.read(dir, args["name"], args["path"]) do
      {:ok,
       %{name: args["name"], path: args["path"], content: content, bytes: byte_size(content)}}
    end
  end

  defp dispatch("plugin_write_file", args, _actor) do
    with {:ok, dir} <- plugins_dir(),
         {:ok, written} <- Files.write(dir, args["name"], args["path"], args["content"]) do
      peers =
        args["name"]
        |> Cluster.peer_file_presence(args["path"], args["content"])
        |> Map.new(fn {node, presence} -> {to_string(node), presence_label(presence)} end)

      {:ok, Map.merge(%{name: args["name"], path: args["path"], peers: peers}, written)}
    end
  end

  defp dispatch("plugin_delete_file", args, _actor) do
    with {:ok, dir} <- plugins_dir(),
         :ok <- Files.delete(dir, args["name"], args["path"]) do
      {:ok, %{name: args["name"], path: args["path"], deleted: true}}
    end
  end

  defp dispatch("plugin_load", args, _actor) do
    name = args["name"]

    with {:ok, dir} <- plugins_dir(),
         :ok <- Files.check_name(name),
         :ok <- plugin_exists(dir, name) do
      synced = Cluster.sync(name, :load)
      nodes = describe_nodes(synced)

      case synced.local do
        {:ok, module} ->
          {:ok,
           %{
             name: name,
             status: "on",
             reason: nil,
             errors: nil,
             previous_version_kept: false,
             version: (Registry.status(name) || %{})[:version],
             module: inspect(module),
             nodes: nodes
           }}

        {:error, reason, text} ->
          kept? = Registry.active_module(name) != nil

          {:load_failed,
           %{
             name: name,
             status: if(kept?, do: "on", else: "off"),
             reason: reason,
             errors: cap(text),
             previous_version_kept: kept?,
             version: if(kept?, do: (Registry.status(name) || %{})[:version]),
             module: if(kept?, do: inspect(Registry.active_module(name))),
             nodes: nodes
           }, reason}
      end
    end
  end

  defp dispatch("plugin_unload", args, _actor) do
    name = args["name"]

    with {:ok, _dir} <- plugins_dir(),
         :ok <- Files.check_name(name) do
      synced = Cluster.sync(name, :unload)

      case synced.local do
        :ok -> {:ok, %{name: name, status: "off", nodes: describe_nodes(synced)}}
        {:error, reason, text} -> {:error, :failed, "#{reason}: #{text}"}
      end
    end
  end

  defp dispatch(tool, _args, _actor), do: {:error, :unknown_tool, "unknown tool '#{tool}'"}

  defp describe_nodes(%{nodes: nodes, local_node: local}) do
    Map.new(nodes, fn {node, outcome} ->
      {to_string(node), Cluster.describe(outcome, node == local)}
    end)
  end

  defp presence_label({:unreachable, _reason}), do: "unreachable"
  defp presence_label(presence) when is_atom(presence), do: to_string(presence)
  defp presence_label(_other), do: "unreachable"

  defp plugins_dir do
    case Config.plugins_dir() do
      nil ->
        {:error, :plugins_off, "runtime plugins are off on this install: #{Config.off_reason()}"}

      dir ->
        {:ok, dir}
    end
  end

  defp plugin_exists(dir, name) do
    if Files.exists?(dir, name),
      do: :ok,
      else: {:error, :not_found, "plugin #{name} has no folder; write its files first"}
  end

  # The loader's own rule for which entries are plugins.
  defp plugin_names(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.reject(&String.starts_with?(&1, "."))
        |> Enum.filter(&Files.exists?(dir, &1))
        |> Enum.sort()

      {:error, _} ->
        []
    end
  end

  defp describe(dir, name) do
    status = Registry.status(name)
    seen? = status != nil and not Map.get(status, :stored?, false)

    %{
      name: name,
      status: if(seen? and status.status == :on, do: "on", else: "off"),
      reason: if(seen?, do: status.reason, else: "Not loaded yet"),
      error: if(seen? and status.status == :off, do: cap(status.error)),
      version: status && status.version,
      loaded_at: status && iso(status.loaded_at),
      last_error:
        case status && status.last_error do
          {reason, text} -> %{reason: reason, errors: cap(text)}
          _ -> nil
        end,
      last_changed_by: status && status.last_changed_by,
      files: Files.list(dir, name)
    }
  end

  defp record_changed(name, actor, skip) when is_binary(name) do
    if Loader.valid_name?(name) do
      owner = actor.runtime && actor.runtime.owner_user_id
      owner_user = owner && Platform.Accounts.get_user(owner)

      by = %{
        "agent" => (actor.agent && actor.agent.name) || "An agent",
        "agent_id" => actor.agent && actor.agent.id,
        "for" => owner_user && owner_user.name,
        "owner_id" => owner,
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      }

      case Loader.call_mark_changed(name, by) do
        :ok ->
          announce_changed(name, by, Cluster.peer_opts(skip))

        other ->
          Logger.warning("[Plugins] could not record who changed #{name}: #{inspect(other)}")
      end
    end
  rescue
    error -> Logger.warning("[Plugins] could not record who changed #{name}: #{inspect(error)}")
  catch
    kind, reason ->
      Logger.warning("[Plugins] could not record who changed #{name}: #{kind} #{inspect(reason)}")
  end

  defp record_changed(_name, _actor, _skip), do: :ok

  # The peers' marks and the broadcast run after the tool has replied, in a
  # supervised task: a peer that does not answer costs the call nothing. The
  # peers were resolved by the caller (`Cluster.peer_opts/1`), so the task
  # asks exactly the nodes this call saw, less the unreachable ones.
  defp announce_changed(name, by, peer_opts) do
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

  defp cap(nil), do: nil

  defp cap(text) when is_binary(text) do
    if byte_size(text) > @error_cap,
      do: binary_part(text, 0, @error_cap) <> "\n... (truncated)",
      else: text
  end

  defp cap(other), do: cap(inspect(other))

  defp iso(%DateTime{} = at), do: DateTime.to_iso8601(at)
  defp iso(_), do: nil

  # ── Audit ───────────────────────────────────────────────────────────

  defp audit(tool, args, actor, outcome) do
    {result, detail} =
      case outcome do
        {:ok, _} -> {"ok", nil}
        {:load_failed, _, d} -> {"load_failed", d}
        {:error, :forbidden, d} -> {"forbidden", d}
        {:error, _, d} -> {"error", d}
      end

    metadata =
      %{
        "tool" => tool,
        "owner_id" => actor.runtime && actor.runtime.owner_user_id,
        "args" => redact_args(args),
        "result" => result,
        "at" => DateTime.to_iso8601(DateTime.utc_now())
      }
      |> then(fn m ->
        if detail, do: Map.put(m, "detail", Redact.line(to_string(detail))), else: m
      end)

    attrs = %{
      event_type: "platform.plugins.call",
      actor_type: "agent",
      actor_id: actor.agent && actor.agent.id,
      resource_type: "plugin_tool",
      resource_id: resource_id(tool, args),
      action: tool,
      metadata: metadata
    }

    case Platform.Audit.record(attrs) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.warning("[Plugins] audit write failed: #{inspect(reason)}")
    end
  end

  defp resource_id(_tool, %{"name" => name}) when is_binary(name) and name != "",
    do: String.slice(name, 0, 64)

  defp resource_id(tool, _args), do: tool

  @doc """
  Args as they are written to an audit row: a file's `content` becomes its
  byte size and SHA-256, then `Platform.Admin.Tools.redact_args/1`. Public
  so a test can pin the rule.
  """
  @spec redact_args(map()) :: map()
  def redact_args(args) when is_map(args) do
    args =
      case Map.get(args, "content") do
        content when is_binary(content) ->
          Map.put(args, "content", %{
            "bytes" => byte_size(content),
            "sha256" => :crypto.hash(:sha256, content) |> Base.encode16(case: :lower)
          })

        _ ->
          args
      end

    Admin.Tools.redact_args(args)
  end

  defp error(code, message, recoverable),
    do: %{error: message, code: code, recoverable: recoverable, suggestion: message}
end
