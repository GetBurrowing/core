defmodule Platform.Federation.PluginCallTool do
  @moduledoc """
  `plugin_call` (task 01a249a1 stage 2, ADR 0065): the ONE generic tool
  through which an agent seated in a runtime plugin's background space
  describes and calls the tools that plugin declares
  (`c:Platform.Extension.plugin_tools/0`). The tool list grows by this one
  entry however many plugins exist; no plugin's declared tool names are ever
  listed.

  It sits in the `messaging` bundle under `agents.manage_own` (held by members
  and admins, never by a guest, and already translated by the default `space`
  and `federation` bundles), so any internal agent a plugin seats can call it
  with no grant change, and an external principal never sees it. The real gate is the seat:
  `Platform.Plugins.ToolCalls` refuses a call from anywhere but a background
  space the plugin owns where the agent holds a seat, and refuses a describe
  the same way. `space_id` is required and never inferred. Behaviour lives in
  `Platform.Plugins.ToolCalls`; `execute/2` only builds the agent caller.
  """

  alias Platform.Plugins.ToolCalls

  @name "plugin_call"

  @doc "The tool name."
  def name, do: @name

  @doc "The tool definition, in the `Platform.Federation.ToolSurface` rubric shape."
  def definition do
    %{
      name: @name,
      description:
        "Describe or call the tools a runtime plugin declares, from a background space of that plugin where you are seated. Omit `tool` to describe the plugin's tools and their input shapes; pass `tool` and `args` to call one. Core validates `args` against the tool's input schema before the plugin's function runs. In code mode the same calls are `burrow.plugin.<name>.<tool>(args)` with burrow_run `inputs.space_id`, or `burrow.plugin_call({space_id, plugin, tool, args})`.",
      parameters: %{
        space_id: %{
          type: "string",
          required: true,
          description:
            "UUID of the background space you are working in. It must be a space of this plugin where you are seated; it is never inferred."
        },
        plugin: %{
          type: "string",
          required: true,
          description:
            "The plugin's folder name: a lowercase letter, then up to 31 lowercase letters, digits or `_`."
        },
        tool: %{
          type: "string",
          required: false,
          description: "The declared tool to call. Omit it to describe the plugin's tools."
        },
        args: %{
          type: "object",
          required: false,
          description: "Arguments for the tool, matching its input schema. Defaults to {}."
        }
      },
      returns:
        "Describe (no `tool`): plugin, tools: [%{name, description, input_schema, timeout_ms}]. Call: plugin, tool, result (the plugin function's JSON result).",
      limitations:
        "Callable only from a background space the plugin owns where you are seated; anywhere else every call, describe included, is refused with not_in_plugin_space and the same message. Arguments at most 256 KB of JSON, results at most 64 KB; a tool runs for its declared timeout (default 10 s, at most 30 s). Refusal codes: plugins_off, invalid_plugin, not_in_plugin_space, plugin_off, unknown_plugin_tool, arguments_too_large, invalid_arguments (with `fields`, every failing \"<path>: <message>\"; the function did not run), plugin_tool_timeout, plugin_tool_failed, plugin_tool_error, result_too_large (the function ran). Every call is audited and ledgered; argument and result values are never stored.",
      when_to_use:
        "When a plugin seated you in one of its background spaces to work on an item: describe first, then call the tool its skill names to save your results. On invalid_arguments, fix the named fields and call again."
    }
  end

  @doc """
  Runs one `plugin_call` for the calling agent. `space_id`, `plugin`, `tool`
  and `args` are read under their declared keys only (no alias, no context
  fallback).
  """
  @spec execute(map(), map()) :: {:ok, map()} | {:error, map()}
  def execute(args, context) when is_map(args) and is_map(context) do
    case context[:agent_id] do
      agent_id when is_binary(agent_id) ->
        caller = %{
          kind: :agent,
          agent_id: agent_id,
          runtime_id: context[:runtime_id],
          space_id: string_or_nil(args["space_id"]),
          call_id: context[:tool_call_id]
        }

        plugin = args["plugin"]

        case args["tool"] do
          tool when tool in [nil, ""] -> ToolCalls.describe(plugin, caller)
          tool -> ToolCalls.invoke(plugin, tool, call_args(args["args"]), caller)
        end

      _ ->
        {:error,
         %{
           code: "forbidden",
           error: "plugin_call needs an agent: this runtime has no agent.",
           recoverable: false
         }}
    end
  end

  defp call_args(nil), do: %{}
  defp call_args(args), do: args

  defp string_or_nil(value) when is_binary(value), do: value
  defp string_or_nil(_value), do: nil
end
