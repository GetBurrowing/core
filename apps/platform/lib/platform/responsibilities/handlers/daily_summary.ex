defmodule Platform.Responsibilities.Handlers.DailySummary do
  @moduledoc """
  `memory.daily_summary` responsibility provider (ADR-0041 M8 stage 2).

  Implements the M1 `Platform.Responsibilities.Provider` behaviour for
  the nightly org journal write that historically lived in
  `Platform.Agents.SystemEventScheduler`'s legacy `daily_summary` event
  (collapsed into the unified `historian` event by T6, but still owed a
  dedicated responsibility row so an operator can assign a specific
  agent to "write the daily summary" rather than the broader historian
  bundle).

  ## Spec

    * `key` — `"memory.daily_summary"`
    * `feature` — `"memory"`
    * `trigger_kind` — `cron` with `expression: "0 23 * * *"` (23:00 UTC daily)
    * `scope` — `per_org`
    * `context_provided` — `["recent_journal", "org_identity"]`

  ## Output handling

  `handle_output/3` accepts the parsed LLM response and appends it to
  the org journal via `Platform.Org.Context.append_memory_entry/2`.
  Accepted payload shapes:

      %{"summary" => "Today we shipped X..."}
      %{summary: "Today we shipped X..."}

  Or a bare string. The handler validates the shape and converts it
  into a `%{content: ..., date: ..., metadata: ...}` map for the
  context module. Trigger metadata flows through `metadata.source =
  "responsibility:memory_daily_summary"` and `metadata.responsibility_key`
  so a cutover monitor can diff router-fired vs legacy entries on
  `metadata.source` alone.

  ## Cutover status

  Router-owned dispatch is the sole fire path for this responsibility
  (task 019f4447). The `SystemEventScheduler` dual-write shim +
  `:responsibility_router_enabled` gate have been removed;
  `Handlers.DailySummary.register/0` owns the `"0 23 * * *"` cron
  anchor directly. The `Platform.Responsibilities.CutoverMonitor` +
  `mix responsibilities.cutover_report` are retained as a historical
  divergence report.
  """
  @behaviour Platform.Responsibilities.Provider

  require Logger

  alias Platform.LogShape
  alias Platform.Org.Context, as: OrgContext
  alias Platform.Responsibilities.ContextProviders
  alias Platform.Responsibilities.Responsibility

  @key "memory.daily_summary"

  @doc "Canonical key for this responsibility."
  @spec key() :: String.t()
  def key, do: @key

  # ── Provider callbacks ─────────────────────────────────────────────────────

  @impl true
  def register do
    [
      %{
        key: @key,
        feature: "memory",
        trigger_kind: "cron",
        # 23:00 UTC daily — preserves the legacy SystemEventScheduler
        # `daily_summary` event timing (per the M8 task description) even
        # though T6's historian rollup runs at [0, 6, 12, 18] UTC instead.
        # When the router-fired path proves stable the cutover follow-up
        # deletes the historian rollup; this row owns the 23:00 anchor
        # going forward.
        trigger_config: %{"expression" => "0 23 * * *"},
        scope: "per_org",
        context_provided: ["recent_journal", "org_identity"],
        output_contract: %{"summary" => "string"},
        default_prompt_template: "memory.daily_summary.v1",
        cost_profile: "low_freq_capable",
        metadata: %{
          "owner" => "platform.memory",
          "legacy_event" => "daily_summary"
        }
      }
    ]
  end

  @impl true
  def gather_context(%Responsibility{} = _responsibility, ctx) when is_map(ctx) do
    opts =
      case Map.get(ctx, :workspace_id) || Map.get(ctx, "workspace_id") do
        nil -> []
        ws_id -> [workspace_id: ws_id]
      end

    with {:ok, %{recent_journal: journal}} <-
           ContextProviders.gather_context(:recent_journal, opts),
         {:ok, %{org_identity: identity}} <-
           ContextProviders.gather_context(:org_identity, opts) do
      # `date` and `workspace_id` are returned as CONTEXT, not only read as
      # options, because the context map is what
      # `Router.template_assigns/1` hands to
      # `PromptTemplates.render_template/2`. `interpolate/2` substitutes ""
      # for an assign nobody supplied, so a `{{date}}` declared in the
      # `memory.daily_summary.v1` descriptor while the context omitted it
      # would render as a hole that reads like content — the same
      # empty-prompt class of defect that template was seeded to close
      # (task 01a0a74d stage 2). They are derived here exactly as
      # `append/3` below derives them from the same `trigger_meta`, so the
      # day named in the prompt is the day the entry is filed under.
      # Both are normalised to BINARIES here rather than passed through as
      # a `%Date{}` and a possibly-nil id. `Router.template_assigns/1`
      # falls through to `inspect/1` for anything that is not a binary,
      # number or atom, so a `%Date{}` would interpolate as `~D[2026-09-16]`
      # into prose; and `to_string(nil)` is "", which would put an empty
      # string where the prompt says "Workspace:". A per_org fire legitimately
      # has no workspace, so say that in words instead of leaving a blank.
      date =
        case Map.get(ctx, :date) || Map.get(ctx, "date") || Date.utc_today() do
          %Date{} = d -> Date.to_iso8601(d)
          other -> to_string(other)
        end

      workspace_id =
        case Keyword.get(opts, :workspace_id) do
          nil -> "(none — this is an org-wide fire)"
          id -> to_string(id)
        end

      {:ok,
       %{
         recent_journal: journal,
         org_identity: identity,
         date: date,
         workspace_id: workspace_id
       }}
    end
  end

  def gather_context(_responsibility, _ctx), do: {:ok, %{}}

  @impl true
  def handle_output(%Responsibility{} = responsibility, parsed) do
    # Behaviour-required arity-2. We have no trigger_meta here — date
    # defaults to today, workspace_id to nil. The 3-arity version is the
    # preferred call site (Router probes for it first).
    handle_output(responsibility, parsed, %{kind: :unknown})
  end

  @impl true
  def handle_output(%Responsibility{} = responsibility, parsed, trigger_meta)
      when is_map(trigger_meta) do
    with {:ok, content} <- extract_summary(parsed) do
      append(responsibility, content, trigger_meta)
    end
  end

  # ── internals ──────────────────────────────────────────────────────────────

  defp extract_summary(%{"summary" => text}) when is_binary(text) and text != "", do: {:ok, text}
  defp extract_summary(%{summary: text}) when is_binary(text) and text != "", do: {:ok, text}
  defp extract_summary(text) when is_binary(text) and text != "", do: {:ok, text}

  defp extract_summary(other) do
    Logger.warning(
      "[memory.daily_summary] handler rejected output — expected %{summary: string}; got " <>
        LogShape.of(other)
    )

    {:error, :invalid_output_shape}
  end

  defp append(%Responsibility{} = responsibility, content, trigger_meta) do
    workspace_id = Map.get(trigger_meta, :workspace_id) || Map.get(trigger_meta, "workspace_id")
    date = Map.get(trigger_meta, :date) || Map.get(trigger_meta, "date") || Date.utc_today()

    attrs = %{
      content: content,
      date: date,
      workspace_id: workspace_id,
      metadata: %{
        "source" => "responsibility:#{responsibility.key}",
        "responsibility_key" => responsibility.key,
        "trigger_kind" => to_string(Map.get(trigger_meta, :kind) || "unknown")
      }
    }

    case OrgContext.append_memory_entry(attrs) do
      {:ok, entry} ->
        Logger.info(
          "[memory.daily_summary] appended entry id=#{entry.id} date=#{entry.date} " <>
            "workspace=#{inspect(workspace_id)}"
        )

        :ok

      {:error, changeset} ->
        Logger.warning(
          "[memory.daily_summary] append failed: #{inspect(changeset.errors)} " <>
            "workspace=#{inspect(workspace_id)}"
        )

        {:error, {:append_failed, changeset.errors}}
    end
  end
end
