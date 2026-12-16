defmodule Platform.CodeMode.ReplyPath do
  @moduledoc """
  Who owns a runtime's reply path, and which tools post (task 01a23500
  stage 3). The predicate and the posting set live here and nowhere else.

  ## The problem

  Some agent harnesses post the turn's reply themselves. The
  `openai_compatible` harness (`Platform.Agents.Harness.OpenaiCompatible`)
  runs its engine behind a bridge that guarantees one reply per turn by
  filtering posting tools out of the engine's MCP traffic BY TOOL NAME. A
  `burrow_run` script calls tools from inside one MCP call named
  `burrow_run`, so the bridge never sees the inner name: a script calling
  `burrow.send_media(...)` would post a second reply.

  ## The rule

  `refuse?/2` is true for a posting tool called from inside a `burrow_run`
  script on a runtime whose harness owns the reply path.
  `Platform.CodeMode.Bindings` checks it before the inner call and refuses
  with kind `forbidden` and `message/1`. Nothing else changes:

    * a direct `tools/call` of a posting tool is not checked here (the
      bridge filters it by name, as it always has);
    * a runtime whose harness does not own the reply path (a federated
      runtime, or a managed `claude_code` / `codex` runtime answering
      through its channel client) posts from a script as before;
    * which tools a runtime may call, list or describe is unchanged;
    * `plugin_call` (and its code-mode forms `burrow.plugin.<name>.<tool>`
      and `burrow.plugin_call`, task 01a249a1 stage 3) is NOT a posting
      tool, so a runtime whose harness owns the reply path can make plugin
      calls from a script. A plugin's declared function that posts does so
      with `Platform.Plugins.Spaces.post/3`, as the plugin's own per-space
      system participant, never as the agent, so it cannot become a second
      agent reply.

  ## The predicate

  `harness_owns_reply?/1`: the runtime is install-managed
  (`AgentRuntime.install_managed?/1`) and runs a harness in
  `@harnesses_owning_reply`, today only `openai_compatible`.

  ## The posting set

  `posting_tools/0`: the core tools that post into a space or a room,
  `send_media` and `meeting_say`, plus the legacy name of either if
  `Platform.Federation.ToolAliases` has one. The bridge's other posting
  names (the `burrow_reply*`, `suite_reply*` and typing aliases) are frames
  of the runtime channel, not core tools, so a script cannot call them;
  `reply_path_test.exs` fails if one of them ever becomes a core tool and
  this set does not name it.
  """

  alias Platform.Agents.AgentRuntime
  alias Platform.Federation.ToolAliases

  @harnesses_owning_reply ~w(openai_compatible)
  @posting ~w(send_media meeting_say)

  @doc "The harnesses whose runtime posts its replies itself."
  @spec harnesses_owning_reply() :: [String.t()]
  def harnesses_owning_reply, do: @harnesses_owning_reply

  @doc "Core tools that post, canonical names first, then any legacy alias of one."
  @spec posting_tools() :: [String.t()]
  def posting_tools do
    legacy =
      for {legacy, canonical} <- Enum.sort(ToolAliases.aliases()),
          canonical in @posting,
          do: legacy

    @posting ++ legacy
  end

  @doc "True when `runtime`'s harness posts the turn's reply itself."
  @spec harness_owns_reply?(struct() | nil) :: boolean()
  def harness_owns_reply?(%AgentRuntime{harness: harness} = runtime),
    do: AgentRuntime.install_managed?(runtime) and harness in @harnesses_owning_reply

  def harness_owns_reply?(_runtime), do: false

  @doc "Refuse `tool` inside a `burrow_run` script on `runtime`?"
  @spec refuse?(struct() | nil, String.t()) :: boolean()
  def refuse?(runtime, tool) when is_binary(tool),
    do: tool in posting_tools() and harness_owns_reply?(runtime)

  @doc "The refusal message for `tool`."
  @spec message(String.t()) :: String.t()
  def message(tool) do
    "#{tool} cannot be called from inside burrow_run on this runtime: the reply path is owned by the harness. Post your reply through the harness instead."
  end
end
