defmodule Platform.Extensions do
  @moduledoc """
  The registry of build-time modules (ADR 0055, task 01a0ee08). Every core
  seam a module plugs into reads it through here, so core never names a
  module.

  ## Read per call, never captured

  The list is the build-time modules, `Application.get_env(:platform,
  :extensions, [])`, followed by the runtime plugins that are on,
  `Platform.Plugins.Registry.active/0` (ADR 0065), both read on EVERY call. No caller may capture any function here into a module
  attribute: an attribute is evaluated at compile time, so it would ignore a
  release host's config and a test's `Application.put_env/3` alike (the same
  rule `Platform.Chat.Canvas.Kinds` states for its gated list).

  ## Nothing here trusts a module to be running

  `runtime_disconnected/1` rescues and returns `:ok` whatever a module does:
  it runs from a runtime channel's `terminate/2`, which can run after the
  module's own processes have stopped
  (`0055-extension-contract-and-build-time-modules.md § 3. Supervision is the module's own`).
  """

  require Logger

  @doc """
  Every extension: the build-time modules in configuration order, then the
  runtime plugins that are on, in load order (ADR 0065). Never
  `Application.put_env/3` the plugin list: the registry is its only source.
  """
  @spec list() :: [module()]
  def list, do: builtins() ++ Platform.Plugins.Registry.active()

  @doc "The build-time modules only, `config :platform, :extensions`, read per call."
  @spec builtins() :: [module()]
  def builtins, do: Application.get_env(:platform, :extensions, [])

  @doc "Canvas kind modules every extension contributes."
  @spec canvas_kinds() :: [module()]
  def canvas_kinds, do: Enum.flat_map(list(), & &1.canvas_kinds())

  @doc "Every extension's MCP tool bundles (see `t:Platform.Extension.tool_bundle/0`)."
  @spec tool_bundles() :: [Platform.Extension.tool_bundle()]
  def tool_bundles, do: Enum.flat_map(list(), & &1.mcp_tool_bundles())

  @doc "The names of every extension tool bundle, in order."
  @spec tool_bundle_names() :: [String.t()]
  def tool_bundle_names, do: Enum.map(tool_bundles(), & &1.name)

  @doc "The extension bundle named `name`, or nil."
  @spec tool_bundle(String.t()) :: Platform.Extension.tool_bundle() | nil
  def tool_bundle(name), do: Enum.find(tool_bundles(), &(&1.name == name))

  @doc """
  The extension bundle that owns tool `name`, or nil.

  Looked up first by exact name, in a map built from every bundle's
  `:tool_names` and `:definitions`; core matches no prefix. `:tool_names` is
  what lets a module answer a call to a tool it owns but does not list right
  now (a switched-off module's refusal). Only then is a bundle's own optional
  `:owns_tool?` claim asked, for a name space a module reserves beyond its
  listed names (Play answers an unknown `play_session_*` name with its own
  `unknown_tool` refusal, as on main). A name no bundle claims falls through
  to core's unknown-tool error. `validate/0` refuses a claim that covers a
  core tool name.
  """
  @spec tool_owner(String.t()) :: Platform.Extension.tool_bundle() | nil
  def tool_owner(name) when is_binary(name) do
    Map.get(tool_index(), name) || Enum.find(tool_bundles(), &claims_tool?(&1, name))
  end

  def tool_owner(_name), do: nil

  defp claims_tool?(%{owns_tool?: claim}, name) when is_function(claim, 1),
    do: claim.(name) == true

  defp claims_tool?(_bundle, _name), do: false

  defp tool_index do
    for bundle <- tool_bundles(), name <- owned_tool_names(bundle), reduce: %{} do
      index -> Map.put_new(index, name, bundle)
    end
  end

  defp owned_tool_names(bundle) do
    Enum.uniq(Map.get(bundle, :tool_names, []) ++ Enum.map(bundle.definitions, & &1.name))
  end

  @doc "The extension that owns runtime-channel `event`, or nil."
  @spec runtime_event_owner(String.t()) :: module() | nil
  def runtime_event_owner(event) when is_binary(event),
    do: Enum.find(list(), &(event in &1.runtime_channel_events()))

  def runtime_event_owner(_event), do: nil

  @doc """
  Tells every extension that `runtime_id`'s socket went away. Always `:ok`:
  a callback that raises or exits is logged and skipped.
  """
  @spec runtime_disconnected(String.t()) :: :ok
  def runtime_disconnected(runtime_id) do
    for ext <- list() do
      try do
        ext.runtime_disconnected(runtime_id)
      rescue
        error ->
          Logger.warning(
            "[Extensions] #{inspect(ext)}.runtime_disconnected(#{runtime_id}) raised: " <>
              Exception.message(error)
          )
      catch
        kind, reason ->
          Logger.warning(
            "[Extensions] #{inspect(ext)}.runtime_disconnected(#{runtime_id}) #{kind}: " <>
              inspect(reason)
          )
      end
    end

    :ok
  end

  @doc "LiveView lifecycle hooks every extension contributes, as `{module, function}`."
  @spec live_hooks() :: [{module(), atom()}]
  def live_hooks, do: Enum.flat_map(list(), & &1.live_hooks())

  @doc "Experiment surface modules every extension contributes."
  @spec experiment_surfaces() :: [module()]
  def experiment_surfaces, do: Enum.flat_map(list(), & &1.experiment_surfaces())

  @doc "Experiment metric registry entries every extension contributes, merged."
  @spec experiment_metrics() :: %{String.t() => map()}
  def experiment_metrics,
    do: Enum.reduce(list(), %{}, &Map.merge(&2, &1.experiment_metrics()))

  @doc """
  Rail destinations every extension contributes (`rail_items/0` is optional).

  A runtime plugin's items (ADR 0065) also carry `:plugin`, the plugin's
  name, and, when the item names an `icon_path` (an `.svg` under the
  plugin's `assets/`) that exists, `:icon_url`. A plugin's `hero_icon` class
  may not exist in core's compiled CSS (Tailwind only emits the icons it
  scanned), so the rail renders `:icon_url` as a mask, or falls back to a
  core icon (`PlatformWeb.Components.IconRail.dest_hero_icon/1`). `:key`,
  `:path` and `:label` are passed through unchanged.
  """
  @spec rail_items() :: [map()]
  def rail_items do
    builtin_items =
      Enum.flat_map(builtins(), fn ext ->
        if implements?(ext, :rail_items, 0), do: ext.rail_items(), else: []
      end)

    plugin_items =
      Enum.flat_map(Platform.Plugins.Registry.active_entries(), fn {name, ext} ->
        ext |> plugin_rail_items() |> Enum.map(&plugin_rail_item(&1, name))
      end)

    builtin_items ++ plugin_items
  end

  # A plugin's callback is the plugin's code: a raise contributes nothing
  # rather than taking every page's rail down.
  defp plugin_rail_items(ext) do
    if implements?(ext, :rail_items, 0) do
      case ext.rail_items() do
        items when is_list(items) -> Enum.filter(items, &rail_item?/1)
        _ -> []
      end
    else
      []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp rail_item?(%{key: key, label: label, path: path})
       when is_atom(key) and is_binary(label) and is_binary(path),
       do: true

  defp rail_item?(_item), do: false

  defp plugin_rail_item(item, name) do
    item = item |> Map.put(:plugin, name) |> Map.put_new(:root_only?, false)

    case Platform.Plugins.Assets.icon_url(name, Map.get(item, :icon_path)) do
      nil -> item
      url -> Map.put(item, :icon_url, url)
    end
  end

  @doc """
  Permission declarations every extension contributes (`permissions/0` is
  optional; an extension without it contributes nothing). Read by
  `Platform.Access.Registry`, per call.
  """
  @spec permissions() :: [Platform.Extension.permission_declaration()]
  def permissions do
    Enum.flat_map(list(), fn ext ->
      if implements?(ext, :permissions, 0), do: ext.permissions(), else: []
    end)
  end

  @doc """
  Every extension's HTTP routes (`routes/0` is optional), in configuration
  order, each `%{prefix: String.t(), plug: module(), opts: term()}`.
  Read by `PlatformWeb.Plugs.ExtensionRoutes` under `/api/ext/<prefix>`.
  """
  @spec routes() :: [Platform.Extension.route()]
  def routes do
    Enum.flat_map(list(), fn ext ->
      if implements?(ext, :routes, 0), do: ext.routes(), else: []
    end)
  end

  @doc """
  Every extension's inbox kinds (`inbox_kinds/0` is optional), in
  configuration order (see `t:Platform.Extension.inbox_kind/0`).

  A RUNTIME plugin's kinds (task 01a25b38 stage 3) have their
  `:source_type` set to `"plugin:<name>"`, whatever the plugin declared, and
  carry `:plugin`, the plugin's name, as rail items do. A row then names its
  plugin even after the plugin goes off and its kind is no longer
  registered. Build-time modules' kinds are passed through unchanged.
  """
  @spec inbox_kinds() :: [Platform.Extension.inbox_kind()]
  def inbox_kinds do
    builtin_kinds = Enum.flat_map(builtins(), &ext_inbox_kinds/1)

    plugin_kinds =
      Enum.flat_map(Platform.Plugins.Registry.active_entries(), fn {name, ext} ->
        for kind <- plugin_inbox_kinds(ext),
            do: Map.merge(kind, %{source_type: "plugin:" <> name, plugin: name})
      end)

    builtin_kinds ++ plugin_kinds
  end

  # A plugin's callback is the plugin's code: a raise contributes nothing.
  defp plugin_inbox_kinds(ext) do
    case ext_inbox_kinds(ext) do
      kinds when is_list(kinds) ->
        Enum.filter(kinds, &match?(%{kind: kind} when is_binary(kind), &1))

      _ ->
        []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  @doc """
  Every extension's contributed roles (`roles/0` is optional), in
  configuration order (see `t:Platform.Extension.role/0`). Read per call:
  never capture the result in a module attribute, or an extension removed
  from config would keep its role.
  """
  @spec roles() :: [Platform.Extension.role()]
  def roles, do: Enum.flat_map(list(), &ext_roles/1)

  @doc "The keys of `roles/0`, read per call."
  @spec role_keys() :: [String.t()]
  def role_keys, do: Enum.map(roles(), & &1.key)

  @doc """
  Every extension's contributed roles, each paired with its extension:
  `[{extension, role}]`. Read per call.
  """
  @spec roles_by_extension() :: [{module(), Platform.Extension.role()}]
  def roles_by_extension do
    for ext <- list(), role <- ext_roles(ext), do: {ext, role}
  end

  @doc """
  Every extension's contributed responsibility features
  (`responsibility_providers/0` is optional), in configuration order (see
  `t:Platform.Extension.responsibility_provider/0`). Read per call.
  """
  @spec responsibility_providers() :: [Platform.Extension.responsibility_provider()]
  def responsibility_providers, do: Enum.flat_map(list(), &ext_responsibility_providers/1)

  @doc """
  Every extension's responsibility handler modules, each paired with its
  extension: `[{extension, handler}]`, deduplicated, in configuration
  order. The Responsibilities Registry registers these after core's
  configured providers. Read per call.
  """
  @spec responsibility_handlers() :: [{module(), module()}]
  def responsibility_handlers do
    for ext <- list(),
        spec <- ext_responsibility_providers(ext),
        handler <- Map.get(spec, :handlers, []),
        uniq: true,
        do: {ext, handler}
  end

  @doc """
  The extension feature provider for `feature`, or nil. First claim wins;
  `validate/0` refuses a second claim. Read per call.
  """
  @spec feature_provider(String.t()) :: module() | nil
  def feature_provider(feature) when is_binary(feature) do
    Enum.find_value(responsibility_providers(), fn spec ->
      if spec.feature == feature, do: spec.provider
    end)
  end

  def feature_provider(_feature), do: nil

  @doc """
  Every extension's prompt template descriptors (`prompt_templates/0` is
  optional), in configuration order. Read per call.
  """
  @spec prompt_templates() :: [map()]
  def prompt_templates, do: Enum.flat_map(list(), &ext_prompt_templates/1)

  @doc """
  Whether `contributed_by` (a `metadata["contributed_by"]` value, the
  `inspect/1` of an extension module) names a registered extension. Read
  per call.
  """
  @spec contributor_registered?(String.t()) :: boolean()
  def contributor_registered?(contributed_by) when is_binary(contributed_by),
    do: Enum.any?(list(), &(inspect(&1) == contributed_by))

  def contributor_registered?(_contributed_by), do: false

  defp ext_roles(ext), do: if(implements?(ext, :roles, 0), do: ext.roles(), else: [])

  defp ext_responsibility_providers(ext) do
    if implements?(ext, :responsibility_providers, 0),
      do: ext.responsibility_providers(),
      else: []
  end

  defp ext_prompt_templates(ext) do
    if implements?(ext, :prompt_templates, 0), do: ext.prompt_templates(), else: []
  end

  @doc "Every extension's optional daily briefing sections, read per call."
  def briefing_sections do
    Enum.flat_map(list(), &ext_briefing_sections/1)
  end

  defp ext_briefing_sections(ext) do
    if implements?(ext, :briefing_sections, 0), do: ext.briefing_sections(), else: []
  end

  @doc "Optional extension contributions used only by the human calendar page."
  def calendar_day_entries(user_id, from, to, zone) do
    Enum.flat_map(list(), fn ext ->
      if implements?(ext, :calendar_day_entries, 4),
        do: ext.calendar_day_entries(user_id, from, to, zone),
        else: []
    end)
  end

  @doc """
  Whether any extension claims the goal of the chat space `space_id`
  (`claims_space_goal?/1` is optional), read per call.

  Only an exact `true` counts. A non-binary id is `false`. An extension that
  raises or exits is logged at warning and counts as `false`, so a broken
  module fails towards core's behaviour with no module at all.
  """
  @spec space_goal_claimed?(term()) :: boolean()
  def space_goal_claimed?(space_id) when is_binary(space_id) do
    Enum.any?(list(), &ext_claims_space_goal?(&1, space_id))
  end

  def space_goal_claimed?(_space_id), do: false

  @doc """
  The name of the module that drives the goal of the space `space_id`, for a
  line that tells people so: the label of its first rail item, which is what
  they know it by. Nil when no module claims the space, and when the one that
  does has no such item; the caller then says "a module".
  """
  @spec space_goal_claimed_by(term()) :: String.t() | nil
  def space_goal_claimed_by(space_id) when is_binary(space_id) do
    with ext when not is_nil(ext) <- Enum.find(list(), &ext_claims_space_goal?(&1, space_id)),
         true <- implements?(ext, :rail_items, 0),
         [%{label: label} | _] when is_binary(label) <- ext.rail_items() do
      label
    else
      _ -> nil
    end
  end

  def space_goal_claimed_by(_space_id), do: nil

  defp ext_claims_space_goal?(ext, space_id) do
    implements?(ext, :claims_space_goal?, 1) and ext.claims_space_goal?(space_id) == true
  rescue
    error ->
      Logger.warning(
        "[Extensions] #{inspect(ext)}.claims_space_goal?(#{space_id}) raised: " <>
          Exception.message(error)
      )

      false
  catch
    kind, reason ->
      Logger.warning(
        "[Extensions] #{inspect(ext)}.claims_space_goal?(#{space_id}) #{kind}: " <>
          inspect(reason)
      )

      false
  end

  @doc "The registered extension's inbox kind spec for `kind`, or nil."
  @spec inbox_kind(term()) :: Platform.Extension.inbox_kind() | nil
  def inbox_kind(kind) when is_binary(kind), do: Enum.find(inbox_kinds(), &(&1.kind == kind))
  def inbox_kind(_kind), do: nil

  defp ext_inbox_kinds(ext) do
    if implements?(ext, :inbox_kinds, 0), do: ext.inbox_kinds(), else: []
  end

  @doc "The route claiming `prefix` (one path segment), or nil. First claim wins."
  @spec route_for(String.t()) :: Platform.Extension.route() | nil
  def route_for(prefix) when is_binary(prefix), do: Enum.find(routes(), &(&1.prefix == prefix))
  def route_for(_prefix), do: nil

  @doc """
  Every extension's LiveView pages (`live_pages/0` is optional), in
  configuration order, each `%{prefix: String.t(), live_view: module()}`.
  Read by `PlatformWeb.ExtensionPageLive` under `/m/<prefix>`.
  """
  @spec live_pages() :: [Platform.Extension.live_page()]
  def live_pages do
    Enum.flat_map(list(), fn ext ->
      if implements?(ext, :live_pages, 0), do: ext.live_pages(), else: []
    end)
  end

  @doc "The live page claiming `prefix` (one path segment), or nil. First claim wins."
  @spec live_page_for(String.t()) :: Platform.Extension.live_page() | nil
  def live_page_for(prefix) when is_binary(prefix),
    do: Enum.find(live_pages(), &(&1.prefix == prefix))

  def live_page_for(_prefix), do: nil

  @doc """
  Every build-time module's migrations path, in configuration order, without
  core's. Callers put core's path first: `[core_path | migrations_paths()]`.
  A runtime plugin ships no migrations (ADR 0065), so only `builtins/0` is read.
  """
  @spec migrations_paths() :: [String.t()]
  def migrations_paths do
    builtins()
    |> Enum.map(& &1.migrations_path())
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Every extension's `assets/0`, in configuration order, as
  `{extension, %{js_hooks:, css:, tailwind_sources:}}` with absent keys
  filled (`nil`, `nil`, `[]`). An extension without `assets/0` is skipped.
  Read at build time by `mix platform.extensions.assets`.

  Core starts no extension process: a module's supervision tree is its own
  `Application.start/2`'s
  (`0055-extension-contract-and-build-time-modules.md § 3. Supervision is the module's own`).
  """
  @spec assets() :: [{module(), map()}]
  def assets do
    for ext <- builtins(), implements?(ext, :assets, 0) do
      {ext, Map.merge(%{js_hooks: nil, css: nil, tailwind_sources: []}, ext.assets())}
    end
  end

  @doc """
  Checks that no extension reuses a name core already owns, and that no two
  extensions share one, across every registry the extensions merge into:
  tool bundle names, tool names, runtime-channel event names, canvas kind
  names, experiment surface keys, experiment metric slugs, HTTP route
  prefixes, live page prefixes, inbox kinds, inbox source types, briefing section keys, role
  keys, responsibility features and prompt template slugs. A route
  prefix and a live page prefix must also each be one lowercase path segment.
  `claims_space_goal?/1` contributes no name, so it has nothing to clash on
  and is not checked.

  Core's tool names include its hidden legacy aliases
  (`Platform.Federation.ToolAliases`), and tool names are also compared
  after `normalise_tool_name/1`, so an extension cannot declare `skill_list`,
  `skill.list` or `skill-list`, nor two extensions `a.b` and `a_b`.

  Returns `:ok` or `{:error, messages}`, one message per clash, each naming
  both owners. Checks what each callback answers NOW: a kind a module lists
  only while its flag is on is checked while it is on.

  `validate/0` checks the build-time modules only (`builtins/0`): runtime
  plugins are checked one at a time by the plugin loader with `validate/1`,
  so a plugin that clashes is switched off instead of stopping the boot.
  """
  @spec validate() :: :ok | {:error, [String.t()]}
  def validate, do: validate(builtins())

  @doc """
  `validate/0` over an explicit list of extension modules, in order. When a
  name clashes, the EARLIER module is named as its owner, so a list ending in
  the module under test reports that module second.
  """
  @spec validate([module()]) :: :ok | {:error, [String.t()]}
  def validate(extensions) when is_list(extensions) do
    checks = [
      {"tool bundle name", Platform.Federation.ToolSurface.core_bundles(),
       fn ext -> Enum.map(ext.mcp_tool_bundles(), & &1.name) end},
      {"tool name", core_tool_names(),
       fn ext -> Enum.flat_map(ext.mcp_tool_bundles(), &owned_tool_names/1) end},
      {"tool name claim", core_tool_names(),
       fn ext ->
         for bundle <- ext.mcp_tool_bundles(),
             name <- core_tool_names(),
             claims_tool?(bundle, name),
             do: name
       end},
      {"runtime event name", PlatformWeb.RuntimeChannel.core_events(),
       & &1.runtime_channel_events()},
      {"canvas kind name", Enum.map(Platform.Chat.Canvas.Kinds.core_modules(), & &1.name()),
       fn ext -> Enum.map(ext.canvas_kinds(), & &1.name()) end},
      {"experiment surface key",
       Enum.map(Platform.Experiments.Surfaces.core_surfaces(), & &1.key()),
       fn ext -> Enum.map(ext.experiment_surfaces(), & &1.key()) end},
      {"experiment metric slug", Platform.Experiments.Metrics.core_metric_slugs(),
       fn ext -> Map.keys(ext.experiment_metrics()) end},
      {"briefing section key", [], fn ext -> Enum.map(ext_briefing_sections(ext), & &1.key) end},
      {"route prefix", [], &route_prefixes/1},
      {"live page prefix", [], &live_page_prefixes/1},
      {"inbox kind", Platform.Inbox.Item.core_kinds(),
       fn ext -> Enum.map(ext_inbox_kinds(ext), & &1.kind) end},
      {"inbox source type", Platform.Inbox.Item.core_source_types(),
       fn ext -> Enum.map(ext_inbox_kinds(ext), & &1.source_type) end},
      {"role key", Platform.Roles.Role.core_keys(),
       fn ext -> Enum.map(ext_roles(ext), & &1.key) end},
      {"responsibility feature", core_features(),
       fn ext -> Enum.map(ext_responsibility_providers(ext), & &1.feature) end},
      {"prompt template slug", core_prompt_slugs(),
       fn ext -> Enum.map(ext_prompt_templates(ext), & &1.slug) end}
    ]

    case Enum.flat_map(checks, &clashes(&1, extensions)) ++
           normalised_tool_name_clashes(extensions) ++
           bad_route_prefixes(extensions) ++
           bad_live_page_prefixes(extensions) ++
           bad_briefing_section_keys(extensions) do
      [] -> :ok
      messages -> {:error, messages}
    end
  end

  @doc "`validate/0`, raising `ArgumentError` listing every clash. Called at boot."
  @spec validate!() :: :ok
  def validate! do
    case validate() do
      :ok ->
        :ok

      {:error, messages} ->
        raise ArgumentError,
              "config :platform, :extensions has name clashes:\n  " <>
                Enum.join(messages, "\n  ")
    end
  end

  defp clashes({kind, core_names, names_of}, extensions) do
    owners = Map.new(core_names, &{&1, "core"})

    {_owners, messages} =
      for ext <- extensions, name <- Enum.uniq(names_of.(ext)), reduce: {owners, []} do
        {owners, messages} ->
          case Map.fetch(owners, name) do
            {:ok, owner} ->
              message = "#{kind} #{inspect(name)} is claimed by #{owner} and by #{inspect(ext)}"
              {owners, [message | messages]}

            :error ->
              {Map.put(owners, name, inspect(ext)), messages}
          end
      end

    Enum.reverse(messages)
  end

  # Core's compiled features only. A RETIRED feature is deliberately
  # claimable: `Providers.feature_provider/1` resolves extension features
  # before `@retired`, so a module can bring back a feature core moved out
  # (and adopt the rows an install kept) under its old name.
  defp core_features, do: Map.keys(Platform.Responsibilities.Providers.all())

  defp core_prompt_slugs,
    do: Enum.map(Platform.Orchestration.PromptTemplates.default_templates(), & &1.slug)

  defp route_prefixes(ext) do
    if implements?(ext, :routes, 0), do: Enum.map(ext.routes(), & &1.prefix), else: []
  end

  defp bad_route_prefixes(extensions) do
    for ext <- extensions,
        prefix <- route_prefixes(ext),
        not (is_binary(prefix) and Regex.match?(~r/\A[a-z0-9][a-z0-9_-]*\z/, prefix)),
        do: "route prefix #{inspect(prefix)} of #{inspect(ext)} is not one lowercase path segment"
  end

  defp live_page_prefixes(ext) do
    if implements?(ext, :live_pages, 0), do: Enum.map(ext.live_pages(), & &1.prefix), else: []
  end

  defp bad_live_page_prefixes(extensions) do
    for ext <- extensions,
        prefix <- live_page_prefixes(ext),
        not one_segment?(prefix),
        do:
          "live page prefix #{inspect(prefix)} of #{inspect(ext)} is not one lowercase path segment"
  end

  defp bad_briefing_section_keys(extensions) do
    for ext <- extensions,
        section <- ext_briefing_sections(ext),
        not one_segment?(section.key),
        do:
          "briefing section key #{inspect(section.key)} of #{inspect(ext)} is not one lowercase path segment"
  end

  defp one_segment?(prefix),
    do: is_binary(prefix) and Regex.match?(~r/\A[a-z0-9][a-z0-9_-]*\z/, prefix)

  # Core's listed names AND its hidden legacy aliases (task 01a14a7f stage 3):
  # an extension declaring `skill.list` would otherwise be shadowed by the
  # alias at `ToolCall.invoke/4` on every call, never reaching its handler.
  defp core_tool_names,
    do: core_listed_tool_names() ++ Platform.Federation.ToolAliases.legacy_names()

  # Not `list_tools(core_bundles())`: that applies the capability gates, and
  # the feedback gate reads the database, which `validate!/0` runs before.
  defp core_listed_tool_names, do: Platform.Federation.ToolSurface.reserved_tool_names()

  @doc """
  A tool name with its separators read as one (task 01a14a7f stage 3):
  downcased, with `.` and `-` read as `_`. `skill.list`, `skill-list` and
  `skill_list` are one name under it. Hyphens are included because OpenClaw
  rewrites a dot to a hyphen, so `skill-list` is the realistic collision.
  """
  @spec normalise_tool_name(String.t()) :: String.t()
  def normalise_tool_name(name) when is_binary(name),
    do: name |> String.downcase() |> String.replace([".", "-"], "_")

  # Two DIFFERENT names that are one name once separators are normalised: an
  # extension name against core's listed names and legacy aliases, or against
  # another extension's. An identical name is the "tool name" check's to
  # report, so it is skipped here. Core's canonical name is preferred as the
  # owner of a key it shares with its own alias.
  defp normalised_tool_name_clashes(extensions) do
    owners =
      Map.new(
        Platform.Federation.ToolAliases.legacy_names() ++ core_listed_tool_names(),
        &{normalise_tool_name(&1), {&1, "core"}}
      )

    {_owners, messages} =
      for ext <- extensions,
          name <- Enum.uniq(Enum.flat_map(ext.mcp_tool_bundles(), &owned_tool_names/1)),
          reduce: {owners, []} do
        {owners, messages} ->
          key = normalise_tool_name(name)

          case Map.fetch(owners, key) do
            {:ok, {^name, _owner}} ->
              {owners, messages}

            {:ok, {other, owner}} ->
              message =
                "tool name #{inspect(name)} of #{inspect(ext)} is #{inspect(other)} of #{owner} " <>
                  "once separators are normalised (#{inspect(key)})"

              {owners, [message | messages]}

            :error ->
              {Map.put(owners, key, {name, inspect(ext)}), messages}
          end
      end

    Enum.reverse(messages)
  end

  defp implements?(module, fun, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, fun, arity)
  end
end
