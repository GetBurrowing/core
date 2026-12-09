defmodule Platform.Federation.PluginTools do
  @moduledoc """
  Definitions for the `plugins` bundle (`0065-runtime-plugins.md § 8. Authoring path and authority (stage 4)`): the tools an agent
  acting for an install admin uses to write, load and switch off runtime
  plugins. Behaviour and the one audit wrapper live in
  `Platform.Plugins.Tools`.

  Agents cannot reach the plugins directory on disk (it sits on core's data
  volume, which the agent host does not mount), so these tools are the only
  authoring path. There is no upload page.

  A runtime plugin runs with core's FULL authority: whoever can call these
  tools can run code inside core, including reading core's environment.
  That is why the bundle needs `plugins.manage`, held only through a
  root-org admin owner. Runtime plugins are on by default; an owner can turn
  them off with `PLATFORM_PLUGINS_DIR=off`.
  """

  @names ~w(plugin_list plugin_read_file plugin_write_file plugin_delete_file plugin_load plugin_unload)

  @doc "Every tool name in the bundle."
  def names, do: @names

  @path_rule "A path relative to the plugin folder, e.g. `lib/extension.ex` or `assets/plugin.js`: no leading `/`, no `.` or `..` segments, no backslashes, and no symbolic link anywhere on the way. Allowed extensions: .ex .exs .js .mjs .css .svg .md .json."

  def definitions do
    [
      definition(
        "plugin_list",
        "Every plugin folder in the install's plugins directory, with its status: on or off, the one-line reason when off, its version, a failed reload's error when the previous version was kept, who last changed it, and its files with their sizes.",
        %{},
        "enabled (whether runtime plugins are on for this install), plugins: [%{name, status, reason, version, loaded_at, last_error, last_changed_by, files: [%{path, bytes}]}], total, has_more",
        "First, to see what exists before writing or loading a plugin, and after a load to read every plugin's state."
      ),
      definition(
        "plugin_read_file",
        "Read one file of a plugin.",
        %{name: req("string", name_rule()), path: req("string", @path_rule)},
        "name, path, content, bytes",
        "Before editing a file you did not just write."
      ),
      definition(
        "plugin_write_file",
        "Create or replace one file of a plugin. Creates the plugin folder on its first write. Writing does NOT load the plugin: call plugin_load afterwards. The write lands on the core node that answers the call; `peers` says, for every other node of a clustered install, whether that node sees the same file (present), another version of it (differs), no file (absent: its plugins folder is node-local, so a load will skip it), runtime plugins off, or could not be asked (unreachable).",
        %{
          name: req("string", name_rule()),
          path: req("string", @path_rule),
          content: req("string", "The whole file, as UTF-8 text.")
        },
        "name, path, bytes, plugin_bytes (the plugin's total size after the write), peers (%{node => present | differs | absent | plugins_off | unreachable}; empty on a single-node install; connected nodes only, a node that left the cluster is not listed)",
        "To author or change a plugin's source, assets or tests."
      ),
      definition(
        "plugin_delete_file",
        "Delete one file of a plugin. Does NOT reload the plugin: call plugin_load afterwards.",
        %{name: req("string", name_rule()), path: req("string", @path_rule)},
        "name, path, deleted",
        "To remove a file a plugin no longer needs."
      ),
      definition(
        "plugin_load",
        "Compile plugin `name` from its folder and switch it on. Every step must pass: name, namespace (every module inside `Plugins.<CamelName>`), compile, the extension contract, name clashes with core and other plugins, data upgrades, and starting its processes. A failing load of a plugin that is ALREADY ON keeps the previous version running (the swap happens only on success); the result then says status on with previous_version_kept true and carries the new version's errors. A failing load of a plugin that is not on leaves it off. The load runs on the core node that answers the call, then on every other node of a clustered install; a node acts only when it has the plugin's files and they changed since its last successful load there, and a node without the files keeps its state.",
        %{name: req("string", name_rule())},
        "name, status (on | off), reason (one line, nil on success), errors (the full compile, validation or upgrade error text, paths relative to the plugin folder; nil on success), previous_version_kept, version, module (all of these for the answering node), nodes (%{node => %{outcome: on | off | unchanged | skipped | unreachable, version, reason, previous_version_kept, local}}, the answering node included with local true; connected nodes only, a node that left the cluster is not listed)",
        "After writing a plugin's files. Read `errors`, fix the files with plugin_write_file and load again."
      ),
      definition(
        "plugin_unload",
        "Switch plugin `name` off on every core node: stop its processes and remove it from the app. Its background spaces are archived (kept, not deleted; the plugin's next get-or-create for a key revives that space). Its files and stored records stay.",
        %{name: req("string", name_rule())},
        "name, status (off), archived_spaces (how many of its live background spaces this call archived), nodes (%{node => %{outcome: off | unchanged | skipped | unreachable, reason, local}}; connected nodes only, a node that left the cluster is not listed)",
        "When an admin asks to switch a plugin off, or before deleting its files."
      )
    ]
  end

  defp name_rule,
    do:
      "Plugin folder name: a lowercase letter, then up to 31 lowercase letters, digits or `_` (regex ^[a-z][a-z0-9_]{0,31}$)."

  defp req(type, description), do: %{type: type, required: true, description: description}

  defp definition(name, description, parameters, returns, usage),
    do: %{
      name: name,
      description: description,
      parameters: parameters,
      returns: returns,
      limitations:
        "Requires plugins.manage, held through a root-org admin owner (capped at your owner). Every call writes an audit row. Refused while runtime plugins are off on this install: they are on by default, and an owner can turn them off with PLATFORM_PLUGINS_DIR=off. A plugin runs with core's full authority, so only write code the install admin asked for. Each file is at most 256 KB and a plugin at most 2 MB. Load and unload reach every connected core node and report each one; a node that does not answer within the timeout is reported unreachable. Only nodes connected at the time of the call are listed. A node that has left the cluster (for example a stopped node) is not listed at all, so a node missing from `nodes` or `peers` has NOT acted. It loads whatever is in its own plugins folder at its next boot, which includes a plugin unloaded while it was away whose files are still there. A write lands only on the answering node's plugins folder, so on a node-local folder the other nodes need the files copied.",
      when_to_use: usage
    }
end
