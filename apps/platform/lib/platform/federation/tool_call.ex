defmodule Platform.Federation.ToolCall do
  @moduledoc """
  THE path a federated tool call takes from an authenticated runtime to a
  handler (task 01a114a8 stage 1).

      invoke(name, args, runtime, opts)
        = ToolAliases.resolve/1
          -> ToolAuthorization.authorize/2
          -> build_context/2
          -> ToolArguments.dispatch/3
          -> ToolCallLedger.record/1

  Both federation transports call it: `PlatformWeb.MCPController`
  (`tools/call`) and `PlatformWeb.RuntimeChannel` (`tool_call`). Stage 2's
  `burrow_run` inner calls call it too, with `parent_run_id:` set. One path
  means authorization is structural for every caller, not a copy each
  caller has to remember.

  ## What this module does NOT do

  It does not frame a refusal. `{:error, :forbidden}` is returned as a value
  and each transport keeps its own wire shape for it: JSON-RPC `-32001` on
  `/mcp`, a `tool_result` frame with `status: "error"` on the socket. The
  `ToolArguments` moduledoc calls those shapes load-bearing.
  `{:error, :forbidden}` comes ONLY from the authorization step. A handler
  that itself returns the bare atom `:forbidden` gets it wrapped as a
  `%{error, code: "forbidden"}` map, so a transport cannot mistake it for a
  capability denial.

  It does not log. The transports keep their existing log lines.

  ## Legacy names

  `ToolAliases.resolve/1` runs first. A legacy dotted name (`skill.list`) is
  authorized and dispatched as its underscore name (`skill_list`), so it
  needs exactly that name's grant. The ledger row records the name the
  caller SENT, and `[:platform, :federation, :legacy_tool_name]` fires; see
  `Platform.Federation.ToolAliases` for the removal gate. A denied call is
  returned as `{:error, :forbidden}` like any other, and each transport
  words it from the sent name, unchanged.

  ## The ledger

  Every call, whether ok, error or denied, writes one `dispatch_tool_calls`
  row through `Platform.Federation.ToolCallLedger.record/1`. The row holds the
  tool NAME, status, duration, a size figure and the attribution. It never
  holds argument values, result values or secrets. A `burrow_run` whose run
  failed is ledgered as `"error"` with an enumerated `error_kind` (see
  `classify/2`); its wire result is unchanged. The write never raises
  into the call and never changes its result (ADR-0048 posture). See
  `ToolCallLedger`.
  """

  alias Platform.Agents.AgentRuntime
  alias Platform.Chat
  alias Platform.CodeMode.Run
  alias Platform.Federation.ToolAliases
  alias Platform.Federation.ToolArguments
  alias Platform.Federation.ToolAuthorization
  alias Platform.Federation.ToolCallLedger

  @type result :: {:ok, term()} | {:error, :forbidden} | {:error, term()}

  @doc """
  Authorize, execute and record one tool call.

  Options:

    * `:parent_run_id` — the `burrow_run` run this call is an inner call of
      (stage 2). Absent for a model-issued call.
    * `:attribution_hints` — ids to attribute the call by when its own args
      carry no `task_id`, `stage_id` or `plan_id` (task 01a114a8 stage 4).
      `burrow_run` passes the ids from its `inputs` for every inner call. A
      `burrow_run` call itself is attributed by its `inputs` the same way.

  Every call gets a fresh UUIDv7 that is both its ledger row's id and
  `context.tool_call_id` for the handler. `burrow_run` uses it as its
  `run_id`, so the run's own row and its inner calls' `parent_run_id` are
  the same value.
  """
  @spec invoke(String.t(), map(), AgentRuntime.t(), keyword()) :: result()
  def invoke(name, args, %AgentRuntime{} = runtime, opts \\ [])
      when is_binary(name) and is_map(args) do
    started = System.monotonic_time(:millisecond)
    call_id = Platform.Types.UUIDv7.generate()
    canonical = canonical_name(name, runtime)

    case authorize(canonical, runtime) do
      {:error, %{code: :feedback_disabled}} = disabled ->
        record(call_id, name, args, runtime, opts, started, disabled)
        support_audit(runtime, canonical, args, disabled)
        disabled

      :ok ->
        context = args |> build_context(runtime) |> Map.put(:tool_call_id, call_id)
        result = canonical |> ToolArguments.dispatch(args, context) |> normalize()
        record(call_id, name, args, runtime, opts, started, result)
        support_audit(runtime, canonical, args, result)
        # The designer's super agent loop watches a handful of tool calls
        # (a prototype published, a design job finished). A cheap name check;
        # the rest runs off this process.
        _ = Platform.Designer.Loop.observe(canonical, args, context, result)
        result

      {:error, :forbidden} ->
        record(call_id, name, args, runtime, opts, started, :denied)
        support_audit(runtime, canonical, args, :denied)
        {:error, :forbidden}
    end
  end

  # A vendor support agent's call (task 01a232d8 stage 3, ADR 0064) is
  # audited as `support.tool_call` in the hash-chained support trail BEFORE
  # the call returns: name, argument sha256 and outcome, never values.
  defp support_audit(runtime, name, args, result) do
    outcome =
      case result do
        :denied -> "denied"
        {:ok, _} -> "ok"
        _ -> "error"
      end

    Platform.SupportAccess.record_tool_call(runtime, name, args, outcome)
  end

  # `feedback_submit` while feedback is off (task 01a1a6a5 stage 6): the tool
  # stays ABSENT from tools/list, but a direct call answers the bounded
  # `feedback_disabled` refusal instead of the generic unknown-tool deny, so a
  # caller learns the install has the capability switched off. Scoped to
  # exactly this one name; every other unlisted name keeps the unknown-tool
  # path.
  @feedback_tool "feedback_submit"

  defp authorize(@feedback_tool, runtime) do
    if Platform.Feedback.Policy.enabled?(),
      do: ToolAuthorization.authorize(@feedback_tool, runtime),
      else: {:error, Platform.Federation.ToolSurface.feedback_disabled_error()}
  end

  defp authorize(name, runtime), do: ToolAuthorization.authorize(name, runtime)

  # A legacy dotted name (task 01a14a7f stage 3) resolves to its underscore
  # name BEFORE authorization, so it needs exactly its canonical name's grant.
  # The ledger keeps the name the caller SENT (`record/7` is passed `name`), so
  # legacy calls stay countable per runtime; the telemetry event counts them
  # without a query.
  defp canonical_name(name, runtime) do
    case ToolAliases.resolve(name) do
      {:alias, canonical} ->
        ToolAliases.emit_legacy(name, canonical, runtime.runtime_id)
        canonical

      :canonical ->
        name
    end
  end

  @doc """
  The handler context for `args` from `runtime`. Moved here from
  `MCPController` so both transports build it the same way.
  """
  @spec build_context(map(), AgentRuntime.t()) :: map()
  def build_context(args, %AgentRuntime{} = runtime) do
    space_id = Map.get(args, "space_id")

    %{
      space_id: space_id,
      agent_id: runtime.agent_id,
      agent_participant_id: lookup_participant(space_id, runtime.agent_id),
      runtime_id: runtime.runtime_id
    }
  end

  defp lookup_participant(nil, _agent_id), do: nil
  defp lookup_participant(_space_id, nil), do: nil

  defp lookup_participant(space_id, agent_id) do
    case Chat.get_agent_participant(space_id, agent_id) do
      %Chat.Participant{id: id} -> id
      _ -> nil
    end
  end

  defp normalize({:ok, _data} = ok), do: ok

  defp normalize({:error, :forbidden}),
    do: {:error, %{error: "forbidden", code: "forbidden", recoverable: false}}

  defp normalize({:error, _reason} = error), do: error
  defp normalize(other), do: {:error, other}

  defp record(call_id, name, args, runtime, opts, started, outcome) do
    {status, error_kind} = classify(name, outcome)

    result_bytes =
      case outcome do
        :denied -> nil
        {:ok, data} -> term_size(data)
        {:error, reason} -> term_size(reason)
      end

    entry = %{
      id: call_id,
      tool: name,
      status: status,
      error_kind: error_kind,
      duration_ms: System.monotonic_time(:millisecond) - started,
      result_bytes: result_bytes,
      runtime_id: runtime.runtime_id,
      agent_id: runtime.agent_id,
      parent_run_id: Keyword.get(opts, :parent_run_id),
      # Only the attribution keys travel to the ledger; the rest of `args`
      # never leaves this function.
      hints: hints(name, args, opts)
    }

    entry |> Map.merge(script_fingerprint(name, args)) |> ToolCallLedger.record()
  end

  @doc """
  The ledger `{status, error_kind}` for a call's outcome (task 01a115b5
  stage 1).

  A failed `burrow_run` run returns `{:ok, %{ok: false, error: %{kind: kind}}}`:
  a successful CALL on the wire (MCP `isError: false`, a shape this module
  never changes) whose RUN failed. The ledger reads it as `"error"`, with
  `error_kind` set to `kind` when it is one of `Platform.CodeMode.Run.error_kinds/0`
  and nil otherwise, so the column never holds a free-text value. Only
  `burrow_run` (sent under either name) is read this way; every other tool keeps `{:ok, _}` as `"ok"`.
  Every other outcome has a nil `error_kind`. The error message is never
  part of the result.
  """
  @spec classify(String.t(), :denied | result()) :: {String.t(), String.t() | nil}
  def classify(name, outcome), do: do_classify(canonical(name), outcome)

  defp do_classify("burrow_run", {:ok, %{ok: false, error: %{kind: kind}}}),
    do: {"error", if(kind in Run.error_kinds(), do: kind)}

  defp do_classify(_name, :denied), do: {"denied", nil}
  defp do_classify(_name, {:ok, _data}), do: {"ok", nil}
  defp do_classify(_name, {:error, _reason}), do: {"error", nil}

  # The name a ledger branch keys on: the canonical name, so a call that SENT
  # the legacy `suite_run` (task 01a14b9e-50a4 stage 1) is classified,
  # attributed and fingerprinted exactly as `burrow_run` is. The ledger's
  # `tool` column still records the sent name (`record/7`). No telemetry
  # here: `canonical_name/2` already emitted it for this call.
  defp canonical(name) do
    case ToolAliases.resolve(name) do
      {:alias, canonical} -> canonical
      :canonical -> name
    end
  end

  # The call's own ids win. Only when it names no task, stage or plan do the
  # fallback ids apply: for `burrow_run`, the ids in its `inputs`; for an
  # inner call, the ids its run passed as `:attribution_hints`. A call that
  # names its own task is never re-attributed to the run's.
  @task_keys ~w(task_id stage_id plan_id)

  defp hints(name, args, opts) do
    own = ToolCallLedger.attribution_hints(args)

    if Enum.any?(@task_keys, &Map.has_key?(own, &1)) do
      own
    else
      fallback =
        case {canonical(name), Map.get(args, "inputs")} do
          {"burrow_run", %{} = inputs} -> ToolCallLedger.attribution_hints(inputs)
          _ -> Keyword.get(opts, :attribution_hints, %{})
        end

      Map.merge(own, Map.take(fallback || %{}, @task_keys))
    end
  end

  # `burrow_run` (stage 2): the sha256 and byte length of the script, never
  # the script itself. Every other tool records neither.
  defp script_fingerprint(name, args), do: do_script_fingerprint(canonical(name), args)

  defp do_script_fingerprint("burrow_run", %{"script" => script}) when is_binary(script) do
    %{
      script_sha256: :crypto.hash(:sha256, script) |> Base.encode16(case: :lower),
      script_bytes: byte_size(script)
    }
  end

  defp do_script_fingerprint(_name, _args), do: %{}

  # BEAM external term size: a cheap, allocation-free proxy for the result's
  # size. It is NOT the JSON byte count on the wire.
  defp term_size(term) do
    :erlang.external_size(term)
  rescue
    _ -> nil
  end
end
