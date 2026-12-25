defmodule PlatformWeb.ControlCenter.AgentData do
  @moduledoc """
  Pure data functions for the Control Center LiveView.

  Handles agent directory listing, runtime snapshots, memory/session queries,
  form builders, config attribute parsing, and agent deletion. No socket or
  assign access — all functions take and return plain data.
  """

  import Ecto.Query
  import Phoenix.Component, only: [to_form: 2]
  import PlatformWeb.ControlCenter.Helpers

  alias Ecto.Multi

  alias Platform.Agents.{
    Agent,
    AgentServer,
    Config,
    ContextShare,
    Memory,
    MemoryContext,
    Session,
    WorkspaceBootstrap,
    WorkspaceFile
  }

  alias Platform.AgentHost
  alias Platform.AgentHost.DeletedAgents
  alias Platform.Agents.NativeAgents
  alias Platform.Agents.AgentRuntime
  alias Platform.Chat
  alias Platform.Chat.{ActiveAgentStore, Participant, Space}
  alias Platform.Feedback.ClassifierRoute
  alias Platform.Federation
  alias Platform.Federation.{NodeContext, RuntimePresence}
  alias Platform.Repo
  alias Platform.Roles
  alias Platform.Roles.ResponsibilityOverride
  alias Platform.Roles.RoleAssignment

  @session_limit 8
  @memory_limit 12
  @workspace_defaults [
    "SOUL.md",
    "IDENTITY.md",
    "USER.md",
    "AGENTS.md",
    "MEMORY.md",
    "TOOLS.md",
    "HEARTBEAT.md"
  ]

  # ── Agent directory ───────────────────────────────────────────────

  def list_agents do
    persisted_agents = list_persisted_agents()
    persisted_by_slug = Map.new(persisted_agents, &{&1.slug, &1})

    configured_agents =
      case WorkspaceBootstrap.list_configured_agents() do
        {:ok, agents} -> agents
        {:error, _reason} -> []
      end

    configured_items =
      Enum.map(configured_agents, fn configured_agent ->
        case Map.get(persisted_by_slug, configured_agent.id) do
          %Agent{} = agent ->
            build_agent_directory_entry(agent, :workspace)

          nil ->
            build_configured_agent_directory_entry(configured_agent)
        end
      end)

    configured_slugs = MapSet.new(configured_items, & &1.slug)

    persisted_items =
      persisted_agents
      |> Enum.reject(&MapSet.member?(configured_slugs, &1.slug))
      |> Enum.map(&build_agent_directory_entry(&1, :database))

    (configured_items ++ persisted_items)
    |> Enum.map(&attach_runtime_status/1)
    |> Enum.map(&attach_start_state/1)
    |> attach_channel_counts()
    |> Enum.sort_by(&{&1.name, &1.slug})
  end

  defp list_persisted_agents do
    from(a in Agent, order_by: [asc: a.slug])
    |> Repo.all()
  end

  def build_agent_directory_entry(%Agent{} = agent, source) do
    %{
      slug: agent.slug,
      name: agent.name,
      status: agent.status,
      max_concurrent: agent.max_concurrent || 1,
      primary_model: primary_model_label(agent),
      source: source,
      source_label: source_label(source),
      workspace_managed?: source == :workspace,
      persisted?: true,
      agent: agent,
      runtime_type: agent.runtime_type || "built_in",
      runtime_status: runtime_status(agent),
      running?: runtime_running?(agent)
    }
  end

  def build_configured_agent_directory_entry(configured_agent) do
    attrs = normalize_map(configured_agent.attrs || %{})
    model_config = normalize_map(Map.get(attrs, "model_config", %{}))

    %{
      slug: configured_agent.id,
      name: configured_agent.name,
      status: Map.get(attrs, "status", "active"),
      max_concurrent: Map.get(attrs, "max_concurrent", 1),
      primary_model: Map.get(model_config, "primary", "no primary model"),
      source: :workspace,
      source_label: source_label(:workspace),
      workspace_managed?: true,
      persisted?: false,
      agent: nil,
      runtime_type: "built_in",
      runtime_status: :unknown,
      running?: false
    }
  end

  # Federated and native (install-managed, task 01a10322 stage 4) agents are
  # both `runtime_type: "external"`; a native one's runtime is
  # `managed_by: "install"`, and its row reads what the agent host last
  # observed (`Platform.AgentHost.status/1`) instead of socket presence.
  defp attach_runtime_status(%{agent: %Agent{runtime_type: "external"} = agent} = entry) do
    runtime = Federation.get_runtime_for_agent(agent)
    online? = runtime != nil && RuntimePresence.online?(runtime.runtime_id)

    case runtime do
      %AgentRuntime{managed_by: "install"} ->
        observed = AgentHost.status(agent)
        running? = match?(%{state: :running}, observed)

        entry
        |> Map.put(:runtime_status, if(running?, do: :running, else: :idle))
        |> Map.put(:running?, running?)
        |> Map.put(:managed?, true)
        |> Map.put(:harness, runtime.harness)
        |> Map.put(:desired_state, runtime.desired_state)
        |> Map.put(:observed, observed)
        |> Map.put(
          :restart_to_apply?,
          NativeAgents.restart_to_apply?(NativeAgents.list_files(agent), observed)
        )
        |> Map.put(:host_connected?, AgentHost.connected?())
        |> Map.put(:owner_user_id, runtime.owner_user_id)

      _ ->
        entry
        |> Map.put(:runtime_status, if(online?, do: :running, else: :idle))
        |> Map.put(:running?, online?)
        |> Map.put(:managed?, false)
        |> Map.put(:runtime_label, runtime && (runtime.display_name || runtime.runtime_id))
    end
  end

  defp attach_runtime_status(%{agent: %Agent{} = agent} = entry) do
    entry
    |> Map.put(:runtime_status, runtime_status(agent))
    |> Map.put(:running?, runtime_running?(agent))
  end

  defp attach_runtime_status(entry), do: entry

  # Task 01a285ef stage 3: a character agent that has not answered yet
  # (`Platform.Agents.StartState.of/2`): :unconnected, :starting,
  # :startfail, :ready, or nil.
  defp attach_start_state(%{agent: %Agent{} = agent} = entry),
    do: Map.put(entry, :start_state, Platform.Agents.StartState.of(agent))

  defp attach_start_state(entry), do: entry

  # Task 01a23366 stage 5: how many channels each persisted agent is in, so
  # the row can say "In no channels" for an agent connected with "No
  # channels". One query for the whole list; a configured-only entry with no
  # agent row gets no count and no label.
  defp attach_channel_counts(entries) do
    counts =
      entries
      |> Enum.flat_map(fn
        %{agent: %Agent{id: id}} when is_binary(id) -> [id]
        _ -> []
      end)
      |> Chat.agent_channel_counts()

    Enum.map(entries, fn
      %{agent: %Agent{id: id}} = entry when is_binary(id) ->
        Map.put(entry, :channel_count, Map.get(counts, id))

      entry ->
        entry
    end)
  end

  defp source_label(:workspace), do: "mounted workspace"
  defp source_label(:database), do: "control center"

  defp runtime_running?(%Agent{} = agent), do: is_pid(AgentServer.whereis(agent.id))

  defp runtime_status(%Agent{} = agent), do: runtime_snapshot(agent).status

  # ── Agent selection ───────────────────────────────────────────────

  def resolve_selected_agent_slug(nil, _agents), do: nil

  def resolve_selected_agent_slug(slug, agents) do
    if Enum.any?(agents, &(&1.slug == slug)),
      do: slug,
      else: nil
  end

  def ensure_selected_agent(slug, agents) when is_binary(slug) do
    case find_agent_directory_entry(agents, slug) do
      %{agent: %Agent{} = agent} ->
        agent

      %{workspace_managed?: true} ->
        case WorkspaceBootstrap.ensure_agent(slug: slug) do
          {:ok, agent} -> agent
          {:error, _reason} -> agent_by_slug(slug)
        end

      _ ->
        agent_by_slug(slug)
    end
  end

  def ensure_selected_agent(_slug, _agents), do: nil

  # A slug shared across workspaces is treated as not found (nil) rather than
  # raising Ecto.MultipleResultsError into the LiveView (task 01a0e77c);
  # SlugLookup logs the ambiguity.
  defp agent_by_slug(slug) do
    case Platform.Agents.SlugLookup.resolve(slug) do
      {:ok, agent} -> agent
      {:error, _} -> nil
    end
  end

  def find_agent_directory_entry(agents, slug) when is_binary(slug) do
    Enum.find(agents, &(&1.slug == slug))
  end

  def find_agent_directory_entry(_agents, _slug), do: nil

  # ── Runtime / counts / queries ────────────────────────────────────

  def runtime_snapshot(%Agent{} = agent) do
    pid = AgentServer.whereis(agent.id)

    case AgentServer.state(agent.id) do
      {:ok, state} ->
        %{
          running?: is_pid(pid),
          pid: pid,
          status: state.status,
          active_session_ids: Map.keys(state.active_sessions),
          workspace_keys: Map.keys(state.workspace || %{})
        }

      {:error, _reason} ->
        %{
          running?: false,
          pid: nil,
          status: if(agent.status in ["paused", "archived"], do: :paused, else: :idle),
          active_session_ids: [],
          workspace_keys: []
        }
    end
  end

  def count_memories(agent_id) do
    from(m in Memory, where: m.agent_id == ^agent_id)
    |> Repo.aggregate(:count, :id)
  end

  def count_sessions(agent_id) do
    from(s in Session, where: s.agent_id == ^agent_id)
    |> Repo.aggregate(:count, :id)
  end

  def list_recent_sessions(agent_id) do
    from(s in Session,
      where: s.agent_id == ^agent_id,
      order_by: [desc: s.started_at, desc: s.id],
      limit: ^@session_limit
    )
    |> Repo.all()
  end

  def list_filtered_memories(agent_id, filters) do
    opts = [limit: @memory_limit]

    opts =
      case filters["type"] do
        "all" -> opts
        type -> Keyword.put(opts, :memory_type, type)
      end

    opts =
      case String.trim(filters["query"] || "") do
        "" -> opts
        query -> Keyword.put(opts, :query, query)
      end

    MemoryContext.list_memories(agent_id, opts)
  end

  def relevant_platform_credentials(%Agent{} = agent) do
    providers = providers_for_agent(agent)

    Platform.Vault.list(scope: {:platform, nil})
    |> Enum.filter(fn credential ->
      providers == [] || is_nil(credential.provider) || credential.provider in providers
    end)
  end

  defp providers_for_agent(%Agent{} = agent) do
    case Config.model_chain(agent) do
      {:ok, chain} -> chain
      _ -> []
    end
    |> Enum.map(&provider_for_model/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  defp provider_for_model(model) when is_binary(model) do
    case String.split(model, "/", parts: 2) do
      ["openai-codex", _rest] -> "openai"
      [provider, _rest] -> provider
      _ -> nil
    end
  end

  # ── Form builders ─────────────────────────────────────────────────

  def build_config_form(%Agent{} = agent, overrides) do
    model_config = normalize_map(agent.model_config || %{})
    voice_config = normalize_map(agent.voice_config || %{})

    base = %{
      "name" => agent.name,
      "status" => agent.status,
      "primary_model" => Map.get(model_config, "primary", ""),
      "fallback_models" => Enum.join(List.wrap(Map.get(model_config, "fallbacks", [])), ", "),
      "thinking_default" => agent.thinking_default || "",
      "max_concurrent" => agent.max_concurrent || 1,
      "sandbox_mode" => agent.sandbox_mode || "off",
      "color" => agent.color || "",
      "voice_provider" => Map.get(voice_config, "provider", ""),
      "voice_id" => Map.get(voice_config, "voice_id", ""),
      "voice_model" => Map.get(voice_config, "model", "")
    }

    to_form(Map.merge(base, normalize_map(overrides)), as: :config)
  end

  def build_create_agent_form(overrides) do
    to_form(Map.merge(default_create_agent_params(), normalize_map(overrides)), as: :create_agent)
  end

  def build_workspace_form(
        _workspace_files,
        %WorkspaceFile{} = selected_workspace_file,
        overrides
      ) do
    base = %{
      "file_key" => selected_workspace_file.file_key,
      "content" => selected_workspace_file.content
    }

    to_form(Map.merge(base, normalize_map(overrides)), as: :workspace_file)
  end

  def build_workspace_form(workspace_files, nil, overrides) do
    base = %{
      "file_key" => next_workspace_file_key(workspace_files),
      "content" => ""
    }

    to_form(Map.merge(base, normalize_map(overrides)), as: :workspace_file)
  end

  def build_memory_form(overrides \\ nil) do
    to_form(Map.merge(default_memory_entry(), normalize_map(overrides || %{})), as: :memory_entry)
  end

  # ── Defaults ──────────────────────────────────────────────────────

  def default_memory_filters do
    %{"type" => "all", "query" => ""}
  end

  def default_create_agent_params do
    %{
      "name" => "",
      "slug" => "",
      "primary_model" => "",
      "status" => "active",
      "max_concurrent" => 1,
      "sandbox_mode" => "off",
      "color" => ""
    }
  end

  @doc """
  Default values seeded into the External Agent form on first open.

  Vault + role fields are scaffolded here but only wired up in later
  stages (vault in stage 3, role select in stage 6). The default
  `endpoint_kind` is OpenAI-compatible to match the mock; `vault_mode`
  defaults to `"paste"` so a fresh user can drop a key in immediately.
  """
  def default_external_agent_params do
    %{
      "name" => "",
      "slug" => "",
      "endpoint_kind" => "openai_compat",
      "base_url" => "",
      "model" => "",
      "default_behavior" => "chat",
      "accepts_chat" => true,
      "vault_mode" => "paste",
      "vault_key" => "",
      "secret" => "",
      "save_to_vault" => true,
      "role_key" => ""
    }
  end

  @doc """
  Builds a Phoenix form scoped to `:external_agent` from the given
  param map, merging over `default_external_agent_params/0` so callers
  can pass partial overrides (e.g. when round-tripping a tab change).
  """
  def build_external_agent_form(overrides \\ %{}) do
    to_form(Map.merge(default_external_agent_params(), normalize_map(overrides)),
      as: :external_agent
    )
  end

  def default_memory_entry do
    %{
      "memory_type" => "long_term",
      "date" => Date.utc_today() |> Date.to_iso8601(),
      "content" => ""
    }
  end

  # ── Parse / normalize ─────────────────────────────────────────────

  def normalize_memory_filters(params) do
    params = normalize_map(params)

    %{
      "type" => Map.get(params, "type", "all"),
      "query" => Map.get(params, "query", "")
    }
  end

  def select_workspace_file([], _selected_file_key), do: nil

  def select_workspace_file(workspace_files, selected_file_key)
      when is_binary(selected_file_key) do
    Enum.find(workspace_files, &(&1.file_key == selected_file_key)) || List.first(workspace_files)
  end

  def select_workspace_file(workspace_files, _selected_file_key), do: List.first(workspace_files)

  def next_workspace_file_key(workspace_files) do
    used = MapSet.new(workspace_files, & &1.file_key)

    Enum.find(@workspace_defaults, &(not MapSet.member?(used, &1))) || "NOTES.md"
  end

  # Two different forms submit `save_config`: `AgentDetail.config_form/1` for
  # built-in agents, and `federated-identity-form` for external ones. They mean
  # OPPOSITE things by an absent param — the built-in form renders every field,
  # so a missing value is a human clearing a box; the external form renders
  # only name, colour, avatar and voice, so a missing value is a field that
  # screen does not edit at all.
  #
  # `name`, `status`, `max_concurrent` and `sandbox_mode` already fell back to
  # the stored agent. Model routing and `thinking_default` did not, so every
  # external save wiped them (01a06e25) — silent data loss on fields the
  # operator could not even see from that panel.
  #
  # The discriminator is key PRESENCE, not the surface. An enabled named input
  # always submits its key, blank or not, so a submitted `""` still means "the
  # human cleared this box" and a real clear stays a real clear; only a wholly
  # absent key means "this form does not own that field". Branching on
  # `agent.runtime_type` instead would duplicate the render branch in
  # `control_center_live.ex` and need the two kept in step by hand, and it
  # would keep ignoring the inputs if the external form ever grew them.
  def config_attrs_from_params(%Agent{} = agent, params) do
    params = normalize_map(params)
    model_config = normalize_map(agent.model_config || %{})

    updated_model_config =
      model_config
      |> put_submitted(params, "primary_model", "primary", &String.trim(to_string(&1)))
      |> put_submitted(params, "fallback_models", "fallbacks", &parse_fallbacks/1)

    %{
      name: String.trim(Map.get(params, "name", agent.name || "")),
      status: Map.get(params, "status", agent.status),
      thinking_default: submitted_or_stored(params, "thinking_default", agent.thinking_default),
      max_concurrent:
        parse_positive_integer(Map.get(params, "max_concurrent")) || agent.max_concurrent || 1,
      sandbox_mode: blank_fallback(Map.get(params, "sandbox_mode"), agent.sandbox_mode || "off"),
      color: blank_to_nil(Map.get(params, "color")),
      model_config: updated_model_config,
      voice_config: voice_config_from_params(params)
    }
  end

  # Leaves the key untouched when the param is absent — including leaving it
  # ABSENT if it was never there, rather than writing a phantom `""`. Every
  # reader of `model_config` goes through `Map.get/3` with a default.
  defp put_submitted(model_config, params, param_key, config_key, cast) do
    case Map.fetch(params, param_key) do
      {:ok, raw} -> Map.put(model_config, config_key, cast.(raw))
      :error -> model_config
    end
  end

  defp submitted_or_stored(params, param_key, stored) do
    case Map.fetch(params, param_key) do
      {:ok, raw} -> blank_to_nil(raw)
      :error -> stored
    end
  end

  # Voice selection round-trips through the SAME form that already edits
  # model routing, so a per-agent voice is settable today rather than being
  # a field only a migration or an iex session can reach.
  #
  # Clearing the voice id clears the whole selection: a provider with no
  # voice is exactly the half-set state `Platform.Agents.Voice.validate_config/1`
  # rejects, and silently persisting one so the changeset can refuse it would
  # make an empty text box an unsaveable form.
  def voice_config_from_params(params) do
    params = normalize_map(params)
    provider = blank_to_nil(String.trim(Map.get(params, "voice_provider", "") || ""))
    voice_id = blank_to_nil(String.trim(Map.get(params, "voice_id", "") || ""))
    model = blank_to_nil(String.trim(Map.get(params, "voice_model", "") || ""))

    if is_nil(provider) or is_nil(voice_id) do
      %{}
    else
      base = %{"provider" => provider, "voice_id" => voice_id}
      if model, do: Map.put(base, "model", model), else: base
    end
  end

  def create_agent_attrs_from_params(params) do
    params = normalize_map(params)
    name = String.trim(Map.get(params, "name", ""))
    slug = params |> Map.get("slug", "") |> to_string() |> slugify()
    primary_model = String.trim(Map.get(params, "primary_model", ""))

    %{
      slug: slug,
      name: name,
      status: blank_fallback(Map.get(params, "status"), "active"),
      max_concurrent: parse_positive_integer(Map.get(params, "max_concurrent")) || 1,
      sandbox_mode: blank_fallback(Map.get(params, "sandbox_mode"), "off"),
      color: blank_to_nil(Map.get(params, "color")),
      model_config:
        if(primary_model == "", do: %{}, else: %{"primary" => primary_model, "fallbacks" => []})
    }
  end

  def parse_fallbacks(raw) when is_binary(raw) do
    raw
    |> String.split([",", "\n"], trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  def parse_fallbacks(_raw), do: []

  def parse_positive_integer(value) when is_integer(value) and value > 0, do: value

  def parse_positive_integer(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> nil
    end
  end

  def parse_positive_integer(_value), do: nil

  def parse_memory_date("daily", value) when is_binary(value) do
    case Date.from_iso8601(String.trim(value)) do
      {:ok, date} -> date
      _ -> Date.utc_today()
    end
  end

  def parse_memory_date("daily", _value), do: Date.utc_today()
  def parse_memory_date(_memory_type, _value), do: nil

  def normalize_memory_type(nil), do: "long_term"

  def normalize_memory_type(value),
    do: value |> to_string() |> String.trim() |> blank_fallback("long_term")

  # ── Roles panel ───────────────────────────────────────────────────

  @doc """
  Returns the canonical role roster, ordered by `:key`. Thin wrapper
  over `Platform.Roles.list_roles/0` so the LV stays free of the
  Roles context alias.
  """
  def list_roles, do: Roles.list_roles()

  @doc """
  Returns a map of `role_key => [responsibility_key, ...]` for every
  role in the platform-fixed roster. The Roles panel uses this to
  render the bundle chip row under each role without making N
  context-module roundtrips.
  """
  def role_bundles do
    Map.new(Roles.list_roles(), fn role ->
      {role.key, Roles.bundle_for(role.key)}
    end)
  end

  @doc """
  Returns a map of `role_key => %Platform.Agents.Agent{}` for roles
  that currently have an assignment. Agents are preloaded so the
  caller can render name + kind pill without a follow-up query.
  Roles without an assignment are simply absent from the map.
  """
  def role_assignments_by_key do
    from(ra in RoleAssignment, preload: [:agent])
    |> Repo.all()
    |> Map.new(fn ra -> {ra.role_key, ra.agent} end)
  end

  @doc """
  Returns the three-letter "kind" pill for an agent — `"EXT"` for
  external-kind agents, `"FED"` for federated runtimes (kind=native
  + runtime_type=external), else `"LOC"` for local/built-in agents.
  """
  def agent_kind_pill(%Agent{kind: "external"}), do: "EXT"
  def agent_kind_pill(%Agent{runtime_type: "external"}), do: "FED"
  def agent_kind_pill(%Agent{}), do: "LOC"
  def agent_kind_pill(_), do: "LOC"

  @doc """
  Returns a map of `responsibility_key => %Platform.Agents.Agent{}` for
  every responsibility that currently has an override row. Agents are
  preloaded so the caller can render name + kind pill in the advanced
  view without N follow-up queries.
  """
  def responsibility_overrides_by_key do
    from(o in ResponsibilityOverride, preload: [:agent])
    |> Repo.all()
    |> Map.new(fn o -> {o.responsibility_key, o.agent} end)
  end

  @doc """
  Returns a flat, ordered list of rows describing every (role,
  responsibility_key) pair from the platform-fixed bundles. Each row
  carries the resolved assignee — either the override agent or the
  role-assigned agent or `nil` — plus a boolean flag indicating
  whether an override is currently in effect.

  This is the data the Show-advanced surface renders.
  """
  def responsibility_rows do
    overrides = responsibility_overrides_by_key()
    role_assigned = role_assignments_by_key()
    health = role_bundle_health()

    Roles.list_roles()
    |> Enum.flat_map(fn role ->
      Enum.map(Roles.bundle_for(role.key), fn responsibility_key ->
        override_agent = Map.get(overrides, responsibility_key)
        role_agent = Map.get(role_assigned, role.key)

        %{
          responsibility_key: responsibility_key,
          role_key: role.key,
          role_name: role.name,
          assignee: override_agent || role_agent,
          role_holder: role_agent,
          overridden?: not is_nil(override_agent),
          health: Map.get(health, responsibility_key)
        }
      end)
    end)
  end

  # Responsibilities whose work can be silently stuck, and the bounded health
  # map each one reports (task 01a1e670 stage 3). The maps carry a status, a
  # reason, the agent's display name and counts, never an endpoint, model or
  # credential.
  @health_providers %{"feedback.intake" => &ClassifierRoute.health/0}

  @doc """
  `%{responsibility_key => health}` for every responsibility with a health
  provider. `health.status` is `"ok"` or `"off"`; the role card's chips and
  the advanced rows both read it.
  """
  @spec role_bundle_health() :: %{String.t() => map()}
  def role_bundle_health do
    Map.new(@health_providers, fn {key, provider} -> {key, provider.()} end)
  end

  @doc """
  Returns the list of agents that are eligible to be selected as a
  per-responsibility override target. Today this is every persisted
  agent in `:active` status, ordered by name for stable display.
  """
  def list_selectable_agents do
    from(a in Agent,
      where: a.status == "active",
      order_by: [asc: a.name, asc: a.slug]
    )
    |> Repo.all()
  end

  @doc """
  Returns `%{role_key => %Platform.Agents.Agent{}}` for roles that are
  already taken — used by the External Agent flow's role select to
  render `disabled` options with the conflicting agent's name so the
  user sees the clash before submit.
  """
  def taken_role_assignments do
    role_assignments_by_key()
  end

  # ── Agent deletion ────────────────────────────────────────────────

  @doc """
  Delete `agent` with its participants, DMs and sessions, revoke its runtimes
  and, if this install runs it, have its host stop it
  (`Platform.AgentHost.DeletedAgents.delete/2`).

  `:ok` too when the agent was already deleted, for example from another
  window. `{:error, :not_found}` when its row is gone without a record.
  """
  @spec delete_agent(Agent.t()) :: :ok | {:error, term()}
  def delete_agent(%Agent{} = agent) do
    :ok = AgentServer.stop_agent(agent)

    now = DateTime.utc_now()

    # Collect participant space_ids before the transaction (needed for
    # in-memory cleanup after commit). Runtime ids come from the
    # :revoke_runtimes step's result instead.
    participant_space_ids =
      Repo.all(
        from(p in Participant,
          where: p.participant_type == "agent" and p.participant_id == ^agent.id,
          select: p.space_id
        )
      )

    # Pre-compute DM space IDs before the transaction — the subquery approach
    # won't work because step 1 hard-deletes participants before step 3 runs.
    dm_space_ids =
      Repo.all(
        from(p in Participant,
          join: s in Space,
          on: s.id == p.space_id,
          where:
            p.participant_type == "agent" and
              p.participant_id == ^agent.id and
              s.kind == "dm" and
              is_nil(s.archived_at),
          select: s.id
        )
      )

    session_ids_query =
      from(s in Session,
        where: s.agent_id == ^agent.id,
        select: s.id
      )

    result =
      Multi.new()
      # 1. Hard-delete all chat_participants for this agent (ADR 0038).
      #    Message/pin/canvas attribution survives via author_* snapshots.
      |> Multi.delete_all(
        :remove_participants,
        from(p in Participant,
          where: p.participant_type == "agent" and p.participant_id == ^agent.id
        )
      )
      # Step 1 already hard-deleted every chat_participants row for this
      # agent. Post-ADR-0038 that row *is* the roster entry, so there's
      # nothing extra to remove. Keep the no-op step for ordering.
      |> Multi.run(:remove_roster_entries, fn _repo, _changes -> {:ok, 0} end)
      # 3. Archive DM spaces where this agent was an active participant
      |> Multi.update_all(
        :archive_dm_spaces,
        from(s in Space, where: s.id in ^dm_space_ids),
        set: [archived_at: now]
      )
      # 4. Clean up context shares (existing)
      |> Multi.delete_all(
        :context_shares,
        from(cs in ContextShare,
          where:
            cs.from_session_id in subquery(session_ids_query) or
              cs.to_session_id in subquery(session_ids_query)
        )
      )
      # 5. Clean up sessions (existing)
      |> Multi.delete_all(:sessions, from(s in Session, where: s.agent_id == ^agent.id))
      # 5b. Revoke every runtime bound to the agent (task 01a1b34b). The FK
      #     is on_delete: :nilify_all, so without this the runtime stays
      #     active with a live token and no agent. Must run before step 6.
      |> Federation.revoke_runtimes_for_agent_multi(agent)
      # 6. Record the delete, delete the agent row, commit, then tell the
      #    host to stop the agent (task 01a29e24).
      |> DeletedAgents.delete(agent)

    case result do
      {:ok, %{revoke_runtimes: revoked_runtimes}} ->
        # Post-commit, best-effort: drop live sockets and abandon queued
        # dead letters for the revoked runtimes, then clean up in-memory
        # runtime/presence state.
        Federation.finalize_revoked_runtimes(revoked_runtimes)
        runtime_ids = Enum.map(revoked_runtimes, & &1.runtime_id)
        cleanup_in_memory_state(agent.id, runtime_ids, participant_space_ids)
        :ok

      {:error, :already_gone} ->
        if DeletedAgents.recorded?(agent.id), do: :ok, else: {:error, :not_found}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Clean up ETS/Agent-backed in-memory state after successful deletion.
  # All operations are idempotent — safe even if the process has already
  # cleaned itself up or the entry doesn't exist.
  defp cleanup_in_memory_state(agent_id, runtime_ids, participant_space_ids) do
    # 1. Clear NodeContext ETS entry for this agent
    NodeContext.clear_space(agent_id)

    # 2. Untrack all associated runtimes from RuntimePresence
    Enum.each(runtime_ids, &RuntimePresence.untrack/1)

    # 3. Clear ActiveAgentStore entries where this agent holds the mutex
    Enum.each(participant_space_ids, fn space_id ->
      ActiveAgentStore.clear_if_match(space_id, agent_id)
    end)
  end
end
