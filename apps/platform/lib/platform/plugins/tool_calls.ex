defmodule Platform.Plugins.ToolCalls do
  @moduledoc """
  The ONE place a runtime plugin's declared tool runs (ADR 0065, task
  01a249a1). A plugin declares tools with `c:Platform.Extension.plugin_tools/0`;
  this module describes them, checks every call, runs the function under a
  timeout and size bounds, audits the call and announces its outcome.

  ## Functions

    * `describe(plugin, caller)` - `{:ok, %{plugin, tools: [%{name,
      description, input_schema, timeout_ms}]}}`;
    * `invoke(plugin, tool, args, caller)` - `{:ok, %{plugin, tool, result}}`
      or `{:error, %{code, error, recoverable}}` (`fields` too for
      `invalid_arguments`);
    * `subscribe(plugin)` - joins the plugin's outcome topic (see "Outcome
      events").

  Declarations are read on EVERY call from
  `Platform.Plugins.Registry.active_module/1`, never cached, so a reload or
  an unload takes effect on the very next call with no agent reconnect.

  ## Callers

    * `%{kind: :agent, agent_id, runtime_id, space_id, call_id}` - an agent.
      It may call only from a background space the plugin owns and only
      while it holds a seat there.
    * `%{kind: :person, user_id, owner_key}` (`owner_key` optional) - the
      plugin's own page calling the same function, so deterministic logic
      and validation live in one place. There is NO seat check: a person is
      never seated, and the page has already applied its own `live_pages`
      permission. This grants nothing a plugin cannot already do (a plugin
      runs with core's full authority, ADR 0065 section 5); the gate on
      agents decides WHO may call, not what the function may do.

  ## Checks, in order

  Each refusal is `{:error, %{code, error, recoverable}}`:

    1. runtime plugins are on, else `plugins_off`;
    2. the plugin name is valid, else `invalid_plugin`;
    3. (agents only) `space_id` names a background space this plugin owns
       and the agent holds a seat there, else `not_in_plugin_space`. The
       message is IDENTICAL whether the space is missing, another plugin's,
       not a background space, or the agent is not seated, so a refusal
       tells nothing about which spaces exist. An archived space passes, so
       after an unload the refusal is the next one;
    4. the plugin is on, else `plugin_off` ("Plugin <name> is off", plus
       the reason from its status);
    5. (invoke) the tool is declared, else `unknown_plugin_tool`;
    6. the arguments encode to at most #{div(256 * 1024, 1024)} KB of JSON,
       else `arguments_too_large`;
    7. the arguments satisfy the declared `input_schema`, else
       `invalid_arguments` with `fields`, every error as
       `"<path>: <message>"`. The function is NEVER called;
    8. the function runs under `Platform.TaskSupervisor` for its
       `timeout_ms` (default 10 s, 100 ms to 30 s): past it,
       `plugin_tool_timeout`; a raise or exit, `plugin_tool_failed`
       (scrubbed, capped at 2 KB); `{:error, message}`, `plugin_tool_error`
       (capped at 2 KB); `{:ok, data}` is made JSON-safe and must encode to
       at most 64 KB, else `result_too_large`. The function HAS run by
       then, and core rolls nothing back, so declared functions should be
       idempotent per item.

  ## The function's context

  `run.(args, ctx)` gets the validated arguments (string keys) and
  `%{plugin, tool, space, owner_key, caller, call_id}`: `space` is the
  background space of the call (or nil), `owner_key` its key (for a person
  caller, the key the page passed), `caller` is `%{kind: :agent, agent_id}`
  or `%{kind: :person, user_id}`. `owner_key` is how the function knows which
  item it serves.

  ## One audit row per call

  Every `describe/2` and `invoke/4`, ok or refused, writes exactly ONE
  `Platform.Audit.record/1` row: `event_type` `"platform.plugins.tool_call"`,
  `action` the tool name (`"describe"` for describe), `resource_type`
  `"plugin_tool"`, `resource_id` the plugin name, the agent or user as
  actor, and `metadata` `plugin`, `tool`, `space_id`, `owner_key`,
  `outcome` (`"ok"` or the refusal code), `duration_ms`, `args_bytes`,
  `args_sha256` and `result_bytes`. Argument and result VALUES are never
  stored.

  ## Outcome events

  After every `invoke/4` (not describe) this module broadcasts
  `{:plugin_tool_outcome, %{plugin, tool, space_id, owner_key, outcome,
  fields, caller_kind}}` on `Phoenix.PubSub` topic `"plugin_tools:<name>"`.
  When an agent's call is refused the function never runs, so a page
  waiting for a result learns of the refusal only from this event. It
  carries no values.
  """

  require Logger

  alias Platform.AgentHost.Redact
  alias Platform.Chat
  alias Platform.Chat.Space
  alias Platform.Federation.Jsonable
  alias Platform.Plugins.{Config, Loader, Registry, SchemaErrors, Spaces}
  alias Platform.Repo

  @args_max 256 * 1024
  @result_max 64 * 1024
  @message_cap 2048
  @default_timeout 10_000
  @timeout_range 100..30_000
  @background "background"

  @type caller ::
          %{
            required(:kind) => :agent,
            required(:agent_id) => String.t(),
            optional(:runtime_id) => String.t() | nil,
            optional(:space_id) => String.t() | nil,
            optional(:call_id) => String.t() | nil
          }
          | %{
              required(:kind) => :person,
              required(:user_id) => String.t(),
              optional(:owner_key) => String.t() | nil
            }

  @type refusal :: %{
          required(:code) => String.t(),
          required(:error) => String.t(),
          required(:recoverable) => boolean(),
          optional(:fields) => [String.t()]
        }

  @doc "The PubSub topic of plugin `plugin`'s outcome events."
  @spec topic(String.t()) :: String.t()
  def topic(plugin) when is_binary(plugin), do: "plugin_tools:" <> plugin

  @doc """
  Subscribes the calling process to plugin `plugin`'s outcome events
  (`{:plugin_tool_outcome, map}`; see the moduledoc).
  """
  @spec subscribe(String.t()) :: :ok | {:error, term()}
  def subscribe(plugin) when is_binary(plugin),
    do: Phoenix.PubSub.subscribe(Platform.PubSub, topic(plugin))

  @doc """
  The tools plugin `plugin` declares, for `caller`, after the same checks as
  a call (an agent outside the plugin's spaces learns no tool name).
  """
  @spec describe(String.t(), caller()) :: {:ok, map()} | {:error, refusal()}
  def describe(plugin, caller) do
    caller = check_caller!(caller)
    started = System.monotonic_time()

    {outcome, place} =
      with {:ok, place} <- gate(plugin, caller),
           {:ok, tools} <- declared(place) do
        {{:ok, %{plugin: plugin, tools: Enum.map(tools, &describe_tool/1)}}, place}
      else
        {:refused, refusal, place} -> {{:error, refusal}, place}
        {:error, refusal} -> {{:error, refusal}, nil}
      end

    audit(plugin, "describe", caller, place, outcome, started, nil)
    outcome
  end

  @doc """
  Calls declared tool `tool` of plugin `plugin` with `args` for `caller`.
  See the moduledoc for the checks, the bounds and the result shape.
  """
  @spec invoke(String.t(), String.t(), term(), caller()) ::
          {:ok, map()} | {:error, refusal()}
  def invoke(plugin, tool, args, caller) do
    caller = check_caller!(caller)
    started = System.monotonic_time()
    encoded = encode_args(args)

    {outcome, place} =
      with {:ok, place} <- gate(plugin, caller),
           {:ok, declaration} <- find_tool(place, tool),
           {:ok, json_args} <- check_size(place, encoded),
           :ok <- check_args(place, declaration, json_args) do
        {run(plugin, tool, declaration, json_args, place, caller), place}
      else
        {:refused, refusal, place} -> {{:error, refusal}, place}
        {:error, refusal} -> {{:error, refusal}, nil}
      end

    audit(plugin, tool, caller, place, outcome, started, encoded)
    broadcast(plugin, tool, caller, place, outcome)

    case outcome do
      {:ok, %{result: result}} -> {:ok, %{plugin: plugin, tool: tool, result: result}}
      {:error, refusal} -> {:error, Map.delete(refusal, :result_bytes)}
    end
  end

  # ── Checks ───────────────────────────────────────────────────────────

  defp check_caller!(%{kind: :agent, agent_id: id} = caller) when is_binary(id), do: caller
  defp check_caller!(%{kind: :person, user_id: id} = caller) when is_binary(id), do: caller

  defp check_caller!(other),
    do: raise(ArgumentError, "not a plugin tool caller: #{inspect(other, limit: 5)}")

  # Steps 1 to 4. `place` carries what later steps, the audit row and the
  # outcome event need: the space, its key and the plugin's module.
  defp gate(plugin, caller) do
    cond do
      not Config.enabled?() ->
        {:error,
         refusal(
           "plugins_off",
           "Runtime plugins are off on this install (#{Config.off_reason()}).",
           false
         )}

      not Loader.valid_name?(plugin) ->
        {:error,
         refusal(
           "invalid_plugin",
           "#{inspect(plugin, limit: 5)} is not a plugin name: a lowercase letter, then " <>
             "lowercase letters, digits or underscores, at most 32 characters.",
           false
         )}

      true ->
        with {:ok, place} <- place(plugin, caller) do
          case Registry.active_module(plugin) do
            nil -> {:refused, plugin_off(plugin), place}
            module -> {:ok, Map.put(place, :module, module)}
          end
        end
    end
  end

  defp place(plugin, %{kind: :agent} = caller) do
    space_id = Map.get(caller, :space_id)

    case plugin_space(plugin, space_id) do
      %Space{} = space ->
        if seated?(space.id, caller.agent_id),
          do: {:ok, %{space: space, owner_key: space.owner_key}},
          else: {:error, not_in_plugin_space(plugin)}

      nil ->
        {:error, not_in_plugin_space(plugin)}
    end
  end

  defp place(plugin, %{kind: :person} = caller) do
    case Map.get(caller, :owner_key) do
      key when is_binary(key) and key != "" ->
        {:ok, %{space: Spaces.get(plugin, key), owner_key: key}}

      _ ->
        {:ok, %{space: nil, owner_key: nil}}
    end
  end

  # A background space owned by `plugin`, archived or not, else nil.
  defp plugin_space(plugin, space_id) when is_binary(space_id) do
    if Platform.UUID.valid?(space_id) do
      case Repo.get(Space, space_id) do
        %Space{kind: @background} = space ->
          if space.owner == Spaces.owner(plugin), do: space

        _ ->
          nil
      end
    end
  end

  defp plugin_space(_plugin, _space_id), do: nil

  # Leaving a space deletes the participant row (ADR 0038 dropped
  # `left_at`), so a row present here is a seat held now.
  defp seated?(space_id, agent_id), do: Chat.get_agent_participant(space_id, agent_id) != nil

  defp not_in_plugin_space(plugin) do
    refusal(
      "not_in_plugin_space",
      "Plugin #{plugin}'s tools can be called only from a background space of #{plugin} " <>
        "where you are seated. Pass the space_id of that space.",
      false
    )
  end

  defp plugin_off(plugin) do
    reason =
      case Registry.status(plugin) do
        %{reason: reason} when is_binary(reason) and reason != "" -> ": " <> reason
        _ -> ""
      end

    refusal("plugin_off", "Plugin #{plugin} is off#{reason}.", false)
  end

  # Read on every call: never cached, so a reload or unload is seen at once.
  defp declared(%{module: module} = place) do
    if function_exported?(module, :plugin_tools, 0) do
      case module.plugin_tools() do
        tools when is_list(tools) -> {:ok, Enum.filter(tools, &is_map/1)}
        _ -> {:ok, []}
      end
    else
      {:ok, []}
    end
  rescue
    error -> {:refused, failed("plugin_tools/0 raised: " <> Exception.message(error)), place}
  catch
    kind, reason ->
      {:refused, failed("plugin_tools/0 #{kind}: #{inspect(reason, limit: 5)}"), place}
  end

  defp find_tool(place, tool) do
    case declared(place) do
      {:ok, tools} ->
        case Enum.find(tools, &(is_binary(tool) and Map.get(&1, :name) == tool)) do
          nil ->
            {:refused,
             refusal(
               "unknown_plugin_tool",
               "This plugin declares no such tool. Call without a tool to describe the " <>
                 "tools it declares.",
               true
             ), place}

          declaration ->
            {:ok, declaration}
        end

      refused ->
        refused
    end
  end

  defp encode_args(args) when is_map(args) do
    case Jason.encode(args) do
      {:ok, text} -> {:ok, text}
      {:error, error} -> {:error, Exception.message(error)}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp encode_args(_args), do: {:error, "arguments must be a JSON object"}

  defp check_size(place, {:ok, text}) when byte_size(text) > @args_max do
    {:refused,
     refusal(
       "arguments_too_large",
       "Arguments are #{byte_size(text)} bytes of JSON; the limit is #{@args_max}.",
       true
     ), place}
  end

  defp check_size(_place, {:ok, text}), do: {:ok, Jason.decode!(text)}

  defp check_size(place, {:error, message}),
    do: {:refused, invalid_arguments(["#: " <> message]), place}

  defp check_args(place, declaration, args) do
    schema = declaration.input_schema |> Jason.encode!() |> Jason.decode!()

    case SchemaErrors.validate(ExJsonSchema.Schema.resolve(schema), args) do
      :ok -> :ok
      {:error, fields} -> {:refused, invalid_arguments(fields), place}
    end
  rescue
    error ->
      {:refused, failed("input_schema could not be applied: " <> Exception.message(error)), place}
  end

  defp invalid_arguments(fields) do
    fields
    |> Enum.map(&ensure_path/1)
    |> then(fn fields ->
      "invalid_arguments"
      |> refusal(
        "The arguments do not match the tool's input schema: " <> Enum.join(fields, "; "),
        true
      )
      |> Map.put(:fields, fields)
    end)
  end

  defp ensure_path("#" <> _ = field), do: field
  defp ensure_path(field), do: "#: " <> field

  # ── Run ──────────────────────────────────────────────────────────────

  defp run(plugin, tool, declaration, args, place, caller) do
    ctx = %{
      plugin: plugin,
      tool: tool,
      space: place.space,
      owner_key: place.owner_key,
      caller: ctx_caller(caller),
      call_id: Map.get(caller, :call_id) || Ecto.UUID.generate()
    }

    timeout = timeout_ms(declaration)
    fun = declaration.run

    task =
      Task.Supervisor.async_nolink(Platform.TaskSupervisor, fn -> guarded(fun, args, ctx) end)

    case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
      {:ok, {:returned, value}} -> returned(value)
      {:ok, {:raised, message}} -> {:error, failed(message)}
      {:exit, reason} -> {:error, failed("exited: " <> Exception.format_exit(reason))}
      nil -> {:error, timeout_refusal(tool, timeout)}
    end
  end

  # The declared function may write records, so the spawned body can meet
  # a test sandbox it is not allowed into; that arrives as a failed call
  # like any other raise, never a crash of the supervisor's child.
  defp guarded(fun, args, ctx) do
    {:returned, fun.(args, ctx)}
  rescue
    error in DBConnection.OwnershipError -> {:raised, Exception.message(error)}
    error -> {:raised, Exception.message(error)}
  catch
    kind, reason -> {:raised, "#{kind}: #{inspect(reason, limit: 10)}"}
  end

  defp returned({:ok, data}) do
    data = Jsonable.encodable(data)

    case Jason.encode(data) do
      {:ok, text} when byte_size(text) > @result_max ->
        {:error,
         refusal(
           "result_too_large",
           "The tool ran, but its result is #{byte_size(text)} bytes of JSON; the limit is " <>
             "#{@result_max}. Nothing was rolled back.",
           false
         )
         |> Map.put(:result_bytes, byte_size(text))}

      {:ok, text} ->
        {:ok, %{result: Jason.decode!(text), result_bytes: byte_size(text)}}

      {:error, error} ->
        {:error, failed("result is not JSON: " <> Exception.message(error))}
    end
  end

  defp returned({:error, message}) do
    {:error, refusal("plugin_tool_error", cap(to_text(message)), true)}
  end

  defp returned(other) do
    {:error,
     failed(
       "returned #{inspect(other, limit: 5, printable_limit: 200)}, not {:ok, data} or " <>
         "{:error, message}"
     )}
  end

  defp timeout_refusal(tool, timeout) do
    refusal(
      "plugin_tool_timeout",
      "Tool #{tool} did not finish within #{timeout} ms and was stopped.",
      true
    )
  end

  defp failed(message),
    do: refusal("plugin_tool_failed", cap(Redact.line(to_text(message))), false)

  defp timeout_ms(%{timeout_ms: ms}) when is_integer(ms),
    do: ms |> max(@timeout_range.first) |> min(@timeout_range.last)

  defp timeout_ms(_declaration), do: @default_timeout

  defp ctx_caller(%{kind: :agent, agent_id: id}), do: %{kind: :agent, agent_id: id}
  defp ctx_caller(%{kind: :person, user_id: id}), do: %{kind: :person, user_id: id}

  defp describe_tool(declaration) do
    %{
      name: Map.get(declaration, :name),
      description: Map.get(declaration, :description),
      input_schema: Jsonable.encodable(Map.get(declaration, :input_schema)),
      timeout_ms: timeout_ms(declaration)
    }
  end

  defp to_text(text) when is_binary(text), do: text
  defp to_text(other), do: inspect(other, limit: 10, printable_limit: 500)

  defp cap(text) when byte_size(text) > @message_cap do
    text |> binary_part(0, @message_cap) |> trim_invalid()
  end

  defp cap(text), do: text

  # A cut can split a multi-byte character; drop the partial tail.
  defp trim_invalid(text) do
    if String.valid?(text),
      do: text,
      else: trim_invalid(binary_part(text, 0, byte_size(text) - 1))
  end

  defp refusal(code, message, recoverable),
    do: %{code: code, error: message, recoverable: recoverable}

  # ── Audit and outcome ────────────────────────────────────────────────

  defp audit(plugin, tool, caller, place, outcome, started, encoded) do
    {actor_type, actor_id} =
      case caller do
        %{kind: :agent, agent_id: id} -> {"agent", uuid_or_nil(id)}
        %{kind: :person, user_id: id} -> {"user", uuid_or_nil(id)}
      end

    {args_bytes, args_sha} =
      case encoded do
        {:ok, text} ->
          {byte_size(text), :crypto.hash(:sha256, text) |> Base.encode16(case: :lower)}

        _ ->
          {nil, nil}
      end

    metadata = %{
      "plugin" => plugin_label(plugin),
      "tool" => tool_label(tool),
      "caller_kind" => to_string(caller.kind),
      "space_id" => place && place.space && place.space.id,
      "owner_key" => place && place.owner_key,
      "outcome" => outcome_code(outcome),
      "duration_ms" =>
        System.convert_time_unit(System.monotonic_time() - started, :native, :millisecond),
      "args_bytes" => args_bytes,
      "args_sha256" => args_sha,
      "result_bytes" => result_bytes(outcome)
    }

    attrs = %{
      event_type: "platform.plugins.tool_call",
      actor_type: actor_type,
      actor_id: actor_id,
      resource_type: "plugin_tool",
      resource_id: plugin_label(plugin),
      action: tool_label(tool),
      metadata: metadata
    }

    case Platform.Audit.record(attrs) do
      {:ok, _} -> :ok
      {:error, reason} -> Logger.warning("[Plugins] tool call audit failed: #{inspect(reason)}")
    end
  rescue
    error -> Logger.warning("[Plugins] tool call audit failed: #{Exception.message(error)}")
  end

  defp broadcast(plugin, tool, caller, place, outcome) do
    if is_binary(plugin) do
      event =
        {:plugin_tool_outcome,
         %{
           plugin: plugin,
           tool: tool_label(tool),
           space_id: place && place.space && place.space.id,
           owner_key: place && place.owner_key,
           outcome: outcome_code(outcome),
           fields: outcome_fields(outcome),
           caller_kind: caller.kind
         }}

      Phoenix.PubSub.broadcast(Platform.PubSub, topic(plugin), event)
    end

    :ok
  end

  defp outcome_code({:ok, _}), do: "ok"
  defp outcome_code({:error, %{code: code}}), do: code

  defp outcome_fields({:error, %{fields: fields}}), do: fields
  defp outcome_fields(_outcome), do: []

  defp result_bytes({:ok, %{result_bytes: n}}), do: n
  defp result_bytes({:error, %{result_bytes: n}}), do: n
  defp result_bytes(_outcome), do: nil

  defp plugin_label(plugin) when is_binary(plugin), do: String.slice(plugin, 0, 64)
  defp plugin_label(other), do: inspect(other, limit: 3) |> String.slice(0, 64)

  defp tool_label(tool) when is_binary(tool), do: String.slice(tool, 0, 64)
  defp tool_label(other), do: inspect(other, limit: 3) |> String.slice(0, 64)

  defp uuid_or_nil(id), do: if(Platform.UUID.valid?(id), do: id, else: nil)
end
