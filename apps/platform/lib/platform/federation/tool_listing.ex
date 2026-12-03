defmodule Platform.Federation.ToolListing do
  @moduledoc """
  What a runtime is ADVERTISED, as opposed to what it may CALL (task 01a23500).

  A runtime's `tool_listing` setting (`Platform.Access.RuntimeProfiles.tool_listing/1`)
  is `:full` or `:compact`. Under `:full` the listing is the runtime's
  effective tools, exactly as before. Under `:compact` it is the intersection
  of those tools with `compact_names/0`: `burrow_run`, `burrow_run_describe`
  and `send_media`. Every other held tool is still reached through
  `burrow_run` (its `burrow.<name>` bindings) and discovered through
  `burrow_run_describe`, which keeps a model's first-step context small.

  ## Decision: listing is advertising, authorization is separate

  A direct `tools/call` of an unlisted but held tool still SUCCEEDS. The
  decision whether a runtime may call a tool is
  `Platform.Access.Tools.authorize/2`, over the UNFILTERED
  `Platform.Access.Tools.effective_tools/1`; this module never feeds it. Code
  mode's bindings (`Platform.CodeMode.Bindings.tool_names/1`) and its docs
  (`Platform.CodeMode.Docs`) read the unfiltered set too, which is what makes
  compact work at all: the listing shrinks, the script surface does not. It
  also means flipping the setting mid-session breaks nothing, since a client
  holding a cached full list keeps calling what it already knew.

  Only the two advertisement points use this module: `MCPController`'s
  `tools/list` and `RuntimeChannel`'s `capabilities` push, both through
  `Platform.Federation.ToolAuthorization.listed_tools/1`, so the two
  transports still list the same names.

  ## Replying

  Core's `/mcp` surface has no reply or typing TOOL. `reply`,
  `reply_with_media`, `reply_chunk` and `typing` are RuntimeChannel frames,
  surfaced to the model by the client's channel plugin as its own tools, so
  this filter cannot hide them. A managed harness (for example
  `Platform.Agents.Harness.OpenaiCompatible`) replies through its bridge on
  that channel, not through a core tool. The only core-side posting tool is
  `send_media` (messaging bundle); it stays listed so a runtime without
  channel reply frames can still answer. `react` and everything else move
  behind `burrow_run`.

  ## Properties

  CRITICAL PROPERTY, as for `ToolSurface.scope_for_external/2`: compact is an
  INTERSECTION applied AFTER the effective set is computed, so it can only
  ever REMOVE tools from the listing, never add one. A runtime without the
  messaging bundle is not listed `send_media` by compact.

  Fallback: a runtime that does not hold `burrow_run` (no `code_mode` bundle)
  would be left with a listing it cannot work through, so compact returns its
  tools unchanged and logs a warning naming the runtime.
  """

  # `apply/2,3` is this module's verb, as the stage specifies it.
  import Kernel, except: [apply: 2, apply: 3]

  require Logger

  @compact ~w(burrow_run burrow_run_describe send_media)

  @doc "The names a compact listing keeps, when the runtime holds them."
  @spec compact_names() :: [String.t()]
  def compact_names, do: @compact

  @doc """
  Narrow `tools` (definition maps with a `:name`) to the listing `listing`.

  `:full` is the identity. `:compact` intersects with `compact_names/0`, or
  returns `tools` unchanged (with a warning) when `burrow_run` is absent.
  `runtime_id` only labels the warning.
  """
  @spec apply([map()], :full | :compact, String.t() | nil) :: [map()]
  def apply(tools, listing, runtime_id \\ nil)

  def apply(tools, :full, _runtime_id), do: tools

  def apply(tools, :compact, runtime_id) do
    if Enum.any?(tools, &(&1.name == "burrow_run")) do
      Enum.filter(tools, &(&1.name in @compact))
    else
      Logger.warning(
        "[ToolListing] compact listing requested for runtime_id=#{inspect(runtime_id)} " <>
          "but it does not hold burrow_run (no code_mode bundle); listing its full tool set"
      )

      tools
    end
  end
end
