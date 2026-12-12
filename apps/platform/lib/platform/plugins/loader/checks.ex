defmodule Platform.Plugins.Loader.Checks do
  @moduledoc """
  The pure steps of a plugin load (ADR 0065): name and namespace checks,
  source discovery, compile, the extension contract and name clashes. Each
  returns `:ok` / `{:ok, ...}` or `{:error, reason, text, stage}` for the
  pipeline in `Platform.Plugins.Loader` to act on; none switches a plugin on
  or off itself.
  """

  alias Platform.Plugins.Api
  alias Platform.Plugins.Contract
  alias Platform.Plugins.Loader
  alias Platform.Plugins.Registry

  @doc false
  def check_name(name) do
    if Loader.valid_name?(name),
      do: :ok,
      else:
        {:error, "Invalid name",
         "#{inspect(name)} must be 1 to 32 characters: a lowercase letter, then lowercase " <>
           "letters, digits or underscores.", :none}
  end

  @doc false
  def check_namespace_unique(name, namespace) do
    case Enum.find(Registry.active_entries(), fn {other, _} ->
           other != name and Loader.namespace(other) == namespace
         end) do
      nil ->
        :ok

      {other, _} ->
        {:error, "Name clashes with #{other}",
         "#{name} and #{other} share the module namespace #{inspect(namespace)}.", :none}
    end
  end

  @doc false
  def source_files(plugin_dir) do
    case plugin_dir |> Path.join("lib/**/*.ex") |> Path.wildcard() |> Enum.sort() do
      [] -> {:error, "No source files", "lib/ has no .ex files.", :none}
      files -> {:ok, files}
    end
  end

  # ── Compile ──────────────────────────────────────────────────────────

  @doc false
  # `opts`: `:since_update` — the core version this build is, when the
  # plugin's last good load ran on a different core build (`since_update/1`);
  # a missing core call then reads `Off since the update to <version>: ...`.
  def compile(files, opts \\ []) do
    {:ok, collector} = Agent.start_link(fn -> [] end)

    try do
      each_module = fn _file, module, binary ->
        Agent.update(collector, &[{module, binary} | &1])
      end

      case compiler().compile(files,
             return_diagnostics: true,
             each_module: each_module
           ) do
        {:ok, modules, warnings} ->
          beams = Agent.get(collector, & &1)

          warnings = warning_list(warnings)

          kit_change(warnings) || core_change(warnings, Keyword.get(opts, :since_update)) ||
            {:ok, modules, Enum.filter(beams, fn {m, _} -> m in modules end)}

        {:error, errors, warnings} ->
          diagnostics = errors ++ warning_list(warnings)

          kit_change(diagnostics) ||
            {:error, "Failed to compile", failed_text(errors, diagnostics), :compiled}
      end
    rescue
      error ->
        {:error, "Failed to compile", Exception.format(:error, error, __STACKTRACE__), :compiled}
    catch
      kind, reason -> {:error, "Failed to compile", Exception.format(kind, reason), :compiled}
    after
      Agent.stop(collector)
    end
  end

  # A kit component that changed shape does not stop its caller compiling:
  # an undefined function or an unknown or missing attribute on a kit
  # component is only a WARNING, so without this the plugin would load On
  # and crash at render (task 01a24f2c stage 3). Any diagnostic, error or
  # warning, that names `Platform.Plugins.Kit` switches the plugin off with
  # the component in words. Warnings that do not name the kit change
  # nothing: the plugin loads On, as before. An unused import of the kit
  # (`unused import Platform.Plugins.Kit`) names it too but is not a kit
  # change: nothing the plugin calls has changed shape, so it must not
  # switch the plugin off. Only that exact prefix is skipped; an undefined
  # kit function or attribute is also only a warning and must still match.
  @kit_module ~r/\bPlatform\.Plugins\.Kit\b/
  @kit_component ~r/\bPlatform\.Plugins\.Kit\.([a-z_][A-Za-z0-9_]*[?!]?)/

  @doc false
  def kit_change(diagnostics) do
    case Enum.filter(diagnostics, &kit_diagnostic?/1) do
      [] ->
        nil

      matching ->
        {:error, kit_reason(matching), Enum.map_join(matching, "\n", &format_diagnostic/1),
         :compiled}
    end
  end

  # A call to a core function or component that this version of core does
  # not have does not stop its caller compiling either: an undefined remote
  # function is a runtime (verification) WARNING, so without this check the
  # plugin would load On and crash the first time the call runs (task
  # 01a25096).
  #
  # MATCH RULE: only an "is undefined or private" or "is undefined (module
  # ... is not available ...)" diagnostic whose called module is a core
  # module (`Platform.*` or `PlatformWeb.*`), matched at the START of the
  # message. Not the plugin's own modules (`Plugins.*`; the namespace check
  # keeps a plugin's modules out of `Platform`), not stdlib or dependencies
  # (`Enum.*`, `Phoenix.*`), not deprecations, not unused variable, import or
  # alias warnings, not behaviour-callback warnings that merely mention
  # `Platform.Extension` mid-sentence. The `\A` anchor is what keeps that last
  # group out; a substring match would not. `Platform.Plugins.Kit` and its
  # submodules are left to `kit_change/1`, which runs first and names the
  # component in words.
  #
  # DECISION: the plugin is switched OFF, not loaded On with a flag. Its page
  # would crash when opened; Off is how the kit check already reports the
  # same class of failure, so Admin > Plugins and `plugin_list` /
  # `plugin_load` already carry the reason and the error text with no new
  # status, UI or tool change. It goes through the loader's existing failure
  # path: a first load is purged and recorded Off; a failed RELOAD over a
  # running version keeps that version running with `last_error` set, so an
  # agent iterating on a plugin never takes a working one down.
  #
  # The reason names the call (Module.fun/arity, never a file path): there
  # are no words for an arbitrary core function, and whoever maintains the
  # plugin needs the exact call to replace.
  @core_call ~r/\A((?:Platform|PlatformWeb)(?:\.[A-Z][A-Za-z0-9_]*)*)\.([a-z_][A-Za-z0-9_]*[?!]?)\/(\d+) is undefined/

  #
  # When the plugin's last good load ran on a different core build (canvas
  # V2, task 01a25b38), the reason is prefixed with the update that broke
  # it: `Off since the update to <version>: Calls ...`. `since` is that
  # version (`since_update/1`), or nil for no prefix.
  @doc false
  def core_change(diagnostics, since \\ nil) do
    case diagnostics |> Enum.filter(&core_call/1) |> Enum.sort_by(&diagnostic_position/1) do
      [] ->
        nil

      matching ->
        {:error, since_prefix(since, core_reason(matching)),
         Enum.map_join(matching, "\n", &format_diagnostic/1), :compiled}
    end
  end

  @doc """
  The core version this build is (`core_version/0`) when plugin `name`'s
  last good load (this boot's status, else the stored one) ran on a
  different core build, else nil (`:unknown` when this build does not know
  its commit). That is when an Off reason can say which update broke the
  plugin (canvas V2).
  """
  @spec since_update(String.t()) :: String.t() | :unknown | nil
  def since_update(name) do
    status = Registry.status(name)
    commit = Platform.BuildInfo.commit()

    if is_map(status) and match?(%DateTime{}, status[:loaded_at]) and
         is_binary(status[:core_commit]) and status[:core_commit] != commit,
       do: core_version(commit) || :unknown
  end

  @doc """
  This core build's version as an owner reads it: the first seven characters
  of the build commit (`Platform.BuildInfo.commit/0`), as Admin > Updates
  shows it, or nil when the build does not know its commit.
  """
  @spec core_version() :: String.t() | nil
  def core_version, do: core_version(Platform.BuildInfo.commit())

  defp core_version("unknown"), do: nil
  defp core_version(commit) when is_binary(commit), do: String.slice(commit, 0, 7)
  defp core_version(_commit), do: nil

  @doc false
  # `Off since the update to <version>: <reason>`, ending in a full stop.
  # A build that does not know its commit says "the last core update".
  def since_prefix(nil, reason), do: reason

  def since_prefix(:unknown, reason), do: "Off since the last core update: " <> sentence(reason)

  def since_prefix(version, reason) when is_binary(version),
    do: "Off since the update to #{version}: " <> sentence(reason)

  defp sentence(text) do
    text = String.trim(text)
    if String.ends_with?(text, [".", "!", "?"]), do: text, else: text <> "."
  end

  # A compile error is the first thing to fix: it keeps the "Failed to
  # compile" reason and leads the text; any missing core calls follow it.
  defp failed_text(errors, diagnostics) do
    missing = diagnostics |> Enum.filter(&core_call/1) |> Enum.sort_by(&diagnostic_position/1)
    Enum.map_join(errors ++ (missing -- errors), "\n", &format_diagnostic/1)
  end

  defp core_call(diag) do
    case Regex.run(@core_call, diagnostic_message(diag)) do
      [_, module, fun, arity] ->
        if module == "Platform.Plugins.Kit" or
             String.starts_with?(module, "Platform.Plugins.Kit."),
           do: nil,
           else: "#{module}.#{fun}/#{arity}"

      _ ->
        nil
    end
  end

  defp core_reason(diagnostics) do
    [first | rest] = diagnostics |> Enum.map(&core_call/1) |> Enum.uniq()

    case rest do
      [] ->
        "Calls #{first}, which this version of core does not have."

      more ->
        "Calls #{first} and #{length(more)} more core functions this version of core does not have."
    end
  end

  defp diagnostic_position(%{file: file, position: position}),
    do: {to_string(file || ""), position_line(position)}

  defp diagnostic_position({file, position, _message}),
    do: {to_string(file || ""), position_line(position)}

  defp diagnostic_position(_other), do: {"", 0}

  defp position_line({line, _col}) when is_integer(line), do: line
  defp position_line(line) when is_integer(line), do: line
  defp position_line(_position), do: 0

  # `return_diagnostics: true` hands warnings back as a map of compile-time
  # and runtime (verification) warnings; an undefined remote function is a
  # runtime one.
  defp warning_list(%{} = warnings),
    do: Map.get(warnings, :compile_warnings, []) ++ Map.get(warnings, :runtime_warnings, [])

  defp warning_list(warnings) when is_list(warnings), do: warnings
  defp warning_list(_warnings), do: []

  defp kit_diagnostic?(diag) do
    message = diagnostic_message(diag)
    not String.starts_with?(message, "unused import") and Regex.match?(@kit_module, message)
  end

  defp kit_reason(diagnostics) do
    label =
      Enum.find_value(diagnostics, fn diag ->
        case Regex.run(@kit_component, diagnostic_message(diag)) do
          [_, name] -> name |> component_atom() |> Platform.Plugins.Kit.component_label()
          _ -> nil
        end
      end)

    if label,
      do: "Uses #{label}, which changed in this update.",
      else: "Uses a kit component that changed in this update."
  end

  # Only names the kit defines become atoms: a plugin's diagnostic text
  # never mints one.
  defp component_atom(name) do
    Enum.find(Map.keys(Platform.Plugins.Kit.__components__()), &(Atom.to_string(&1) == name))
  end

  defp diagnostic_message(%{message: message}) when is_binary(message), do: message
  defp diagnostic_message({_file, _position, message}) when is_binary(message), do: message
  defp diagnostic_message(_other), do: ""

  @doc false
  # `Kernel.ParallelCompiler` in production. A test injects a compiler that
  # raises to prove the failure rule holds for a crash, not only for a
  # reported error (`:plugins_compiler`, test seam only).
  def compiler, do: Application.get_env(:platform, :plugins_compiler, Kernel.ParallelCompiler)

  @doc false
  def format_diagnostic(%{file: file, position: position, message: message} = diag) do
    line =
      case position do
        {line, _col} -> line
        line when is_integer(line) -> line
        _ -> 0
      end

    "#{file || "nofile"}:#{line}: #{Map.get(diag, :severity, :error)}: #{message}"
  end

  def format_diagnostic({file, position, message}),
    do: format_diagnostic(%{file: file, position: position, message: message})

  def format_diagnostic(other), do: inspect(other)

  # ── Contract ─────────────────────────────────────────────────────────

  @doc false
  def extension_module(modules) do
    case Enum.filter(modules, &extension?/1) do
      [module] ->
        {:ok, module}

      [] ->
        {:error, "No extension module",
         "No compiled module declares @behaviour Platform.Extension.", :compiled}

      many ->
        {:error, "More than one extension module",
         "Exactly one module may implement Platform.Extension: #{Enum.map_join(Enum.sort(many), ", ", &inspect/1)}.",
         :compiled}
    end
  end

  @doc false
  def extension?(module) do
    behaviours =
      module.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

    Platform.Extension in behaviours
  end

  @doc false
  def check_contract(module) do
    missing =
      for {fun, arity} <- Contract.required_callbacks(),
          not function_exported?(module, fun, arity),
          do: "#{fun}/#{arity}"

    build_time =
      for {fun, arity} <- Contract.build_time_only(),
          function_exported?(module, fun, arity),
          not (fun == :migrations_path and module.migrations_path() == nil),
          do: "#{fun}/#{arity}"

    cond do
      missing != [] ->
        {:error, "Missing callbacks",
         "#{inspect(module)} does not implement: #{Enum.join(missing, ", ")}.", :compiled}

      build_time != [] ->
        {:error, "Uses a build-time callback",
         "#{inspect(module)} implements #{Enum.join(build_time, ", ")}, which a runtime plugin may not " <>
           "(migrations_path/0 must return nil; assets/0 is read at image build time).",
         :compiled}

      true ->
        :ok
    end
  end

  # ── Plugin API version ───────────────────────────────────────────────

  # A core function named in a version note: "Module.fun/arity".
  @remote_ref ~r/\A((?:[A-Z][A-Za-z0-9_]*)(?:\.[A-Z][A-Za-z0-9_]*)*)\.([a-z_][A-Za-z0-9_]*[?!]?)\/(\d+)\z/

  @doc """
  Checks the plugin API version `module` declares (`plugin_api/0`, 1 when it
  does not implement it) against `Platform.Plugins.Api.current/0` and the
  version notes (`Platform.Plugins.Api.notes/0`). `beams` are the plugin's
  compiled modules, read for the core functions it calls.

    * declared above current: `Needs plugin API N; this install has M.`
      (canvas V4), Off;
    * declared below current, and a note with a version in
      (declared, current] removes a callback the module implements or a core
      function the plugin calls: `Off since the update to <version>:
      <what breaks>` (canvas V2);
    * otherwise on, with `Uses <thing>, which the next plugin API removes.`
      for each deprecated thing it uses in any note up to current (canvas
      V3).

  A note at or below the declared version never switches a plugin off: the
  plugin was written knowing about it. Returns
  `{:ok, %{plugin_api: declared, api_warnings: [String.t()]}}` or a failure.
  """
  @spec check_api(module(), [{module(), binary()}]) ::
          {:ok, %{plugin_api: pos_integer(), api_warnings: [String.t()]}}
          | {:error, String.t(), String.t(), :compiled}
  def check_api(module, beams \\ []) do
    current = Api.current()

    case Api.declared(module) do
      {:error, text} ->
        {:error, "Invalid plugin API version", text, :compiled}

      {:ok, declared} when declared > current ->
        {:error, "Needs plugin API #{declared}; this install has #{current}.",
         "#{inspect(module)} declares plugin_api/0 = #{declared}; this install implements " <>
           "plugin API #{current}. It stays off until core implements plugin API #{declared}.",
         :compiled}

      {:ok, declared} ->
        calls = remote_calls(beams)
        notes = Enum.sort_by(Api.notes(), & &1.version)

        removals =
          for note <- notes,
              note.version > declared and note.version <= current,
              thing <- List.wrap(note[:removed]),
              uses?(module, calls, thing),
              do: {note, thing}

        case removals do
          [] ->
            {:ok,
             %{plugin_api: declared, api_warnings: api_warnings(module, calls, notes, current)}}

          [{first, _} | _] ->
            {:error, since_prefix(core_version() || :unknown, first.what_breaks),
             removal_text(module, declared, current, removals), :compiled}
        end
    end
  end

  defp api_warnings(module, calls, notes, current) do
    for note <- notes,
        note.version <= current,
        thing <- List.wrap(note[:deprecated]),
        uses?(module, calls, thing),
        uniq: true,
        do: "Uses #{Api.label(thing)}, which the next plugin API removes."
  end

  defp removal_text(module, declared, current, removals) do
    lines =
      for {note, thing} <- removals,
          do: "Plugin API #{note.version} removed #{Api.label(thing)}, which the plugin uses."

    Enum.join(
      [
        "#{inspect(module)} was written for plugin API #{declared}; this install has #{current}."
        | lines
      ],
      "\n"
    )
  end

  # A callback the extension module implements.
  defp uses?(module, _calls, {fun, arity}) when is_atom(fun) and is_integer(arity),
    do: function_exported?(module, fun, arity)

  # A core function any of the plugin's modules calls, as "Module.fun/arity".
  defp uses?(_module, calls, text) when is_binary(text) do
    case Regex.run(@remote_ref, text) do
      [_, mod, fun, arity] -> MapSet.member?(calls, {mod, fun, String.to_integer(arity)})
      _ -> false
    end
  end

  defp uses?(_module, _calls, _thing), do: false

  # Every remote call in the plugin's bytecode, as {"Module", "fun", arity}
  # strings, so a note never mints an atom.
  defp remote_calls(beams) do
    for {_mod, bin} <- beams,
        {:ok, {_, [imports: imports]}} <- [:beam_lib.chunks(bin, [:imports])],
        {m, f, a} <- imports,
        into: MapSet.new(),
        do: {inspect(m), Atom.to_string(f), a}
  end

  # ── Declared tools ───────────────────────────────────────────────────

  @tool_name ~r/^[a-z][a-z0-9_]{0,47}$/
  @description_max 2000
  @timeout_range 100..30_000

  @doc """
  Checks `module.plugin_tools/0` when the module implements it: a list of
  declarations, each with a valid unique name (`describe` is reserved), a
  non-blank description of at most #{@description_max} characters, a JSON
  Schema `input_schema` whose root type is `"object"` and that resolves, a
  `run` fun of arity 2 and, when given, a `timeout_ms` in
  #{inspect(@timeout_range)}. A module without the callback passes.
  """
  @spec check_tools(module()) :: :ok | {:error, String.t(), String.t(), :compiled}
  def check_tools(module) do
    if function_exported?(module, :plugin_tools, 0) do
      case declared_tool_problems(module) do
        [] ->
          :ok

        problems ->
          {:error, "Invalid tool declaration",
           "#{inspect(module)}.plugin_tools/0: " <> Enum.join(problems, "; ") <> ".", :compiled}
      end
    else
      :ok
    end
  end

  defp declared_tool_problems(module) do
    tool_problems(module.plugin_tools())
  rescue
    error -> ["raised " <> Exception.message(error)]
  catch
    kind, reason -> ["#{kind} #{inspect(reason, limit: 5)}"]
  end

  defp tool_problems(tools) when is_list(tools) do
    {problems, _seen} =
      tools
      |> Enum.with_index()
      |> Enum.reduce({[], MapSet.new()}, fn {tool, index}, {acc, seen} ->
        label = tool_label(tool, index)
        name = is_map(tool) && Map.get(tool, :name)
        dup = if is_binary(name) and MapSet.member?(seen, name), do: ["#{label}: duplicate name"]
        seen = if is_binary(name), do: MapSet.put(seen, name), else: seen
        {acc ++ (dup || []) ++ Enum.map(tool_problem(tool), &"#{label}: #{&1}"), seen}
      end)

    problems
  end

  defp tool_problems(other),
    do: ["must return a list of tool declarations, got #{inspect(other, limit: 5)}"]

  defp tool_label(%{name: name}, _index) when is_binary(name), do: "tool #{inspect(name)}"
  defp tool_label(_tool, index), do: "tool at position #{index + 1}"

  defp tool_problem(tool) when is_map(tool) do
    Enum.flat_map(
      [
        &tool_name_problem/1,
        &tool_description_problem/1,
        &tool_schema_problem/1,
        &tool_run_problem/1,
        &tool_timeout_problem/1
      ],
      fn check -> List.wrap(check.(tool)) end
    )
  end

  defp tool_problem(other), do: ["is not a map: #{inspect(other, limit: 5)}"]

  defp tool_name_problem(%{name: "describe"}), do: "the name describe is reserved"

  defp tool_name_problem(%{name: name}) when is_binary(name) do
    unless Regex.match?(@tool_name, name),
      do: "name must match #{Regex.source(@tool_name)}"
  end

  defp tool_name_problem(_tool), do: "name must be a string matching #{Regex.source(@tool_name)}"

  defp tool_description_problem(%{description: d}) when is_binary(d) do
    cond do
      String.trim(d) == "" -> "description is blank"
      String.length(d) > @description_max -> "description is over #{@description_max} characters"
      true -> nil
    end
  end

  defp tool_description_problem(_tool), do: "description must be a string"

  defp tool_schema_problem(%{input_schema: schema}) when is_map(schema) do
    with {:ok, text} <- Jason.encode(schema),
         {:ok, json} <- Jason.decode(text) do
      if Map.get(json, "type") == "object" do
        try do
          ExJsonSchema.Schema.resolve(json)
          nil
        rescue
          error -> "input_schema is not a valid JSON Schema: " <> Exception.message(error)
        end
      else
        "input_schema must have root \"type\" \"object\""
      end
    else
      _ -> "input_schema is not JSON"
    end
  rescue
    error -> "input_schema is not JSON: " <> Exception.message(error)
  end

  defp tool_schema_problem(_tool), do: "input_schema must be a map"

  defp tool_run_problem(%{run: run}) when is_function(run, 2), do: nil
  defp tool_run_problem(_tool), do: "run must be a function of arity 2"

  defp tool_timeout_problem(%{timeout_ms: ms}) when is_integer(ms) do
    unless ms in @timeout_range,
      do: "timeout_ms must be #{@timeout_range.first} to #{@timeout_range.last}"
  end

  defp tool_timeout_problem(%{timeout_ms: _}),
    do: "timeout_ms must be an integer, #{@timeout_range.first} to #{@timeout_range.last}"

  defp tool_timeout_problem(_tool), do: nil

  # ── Declared jobs ────────────────────────────────────────────────────

  @job_name ~r/^[a-z][a-z0-9_]{0,47}$/
  @label_max 120
  @job_timeout_range 1_000..1_800_000

  @doc """
  Checks `module.jobs/0` when the module implements it: a list of
  declarations, each with a valid unique name, a 5-field cron `schedule`
  (`Platform.Responsibilities.Cron.parse/1`), a non-blank `label` of at most
  #{@label_max} characters, a `run` fun of arity 1 and, when given, a
  `timeout_ms` in #{inspect(@job_timeout_range)}. A module without the
  callback passes. The reason names the first bad job:
  `Invalid job declaration: <job>: <why>`.
  """
  @spec check_jobs(module()) :: :ok | {:error, String.t(), String.t(), :compiled}
  def check_jobs(module) do
    if function_exported?(module, :jobs, 0) do
      case declared_job_problems(module) do
        [] ->
          :ok

        [{label, why} | _] = problems ->
          {:error, "Invalid job declaration: #{label}: #{why}",
           "#{inspect(module)}.jobs/0: " <>
             Enum.map_join(problems, "; ", fn {l, w} -> "#{l}: #{w}" end) <> ".", :compiled}
      end
    else
      :ok
    end
  end

  defp declared_job_problems(module) do
    job_problems(module.jobs())
  rescue
    error -> [{"jobs/0", "raised " <> Exception.message(error)}]
  catch
    kind, reason -> [{"jobs/0", "#{kind} #{inspect(reason, limit: 5)}"}]
  end

  defp job_problems(jobs) when is_list(jobs) do
    {problems, _seen} =
      jobs
      |> Enum.with_index()
      |> Enum.reduce({[], MapSet.new()}, fn {job, index}, {acc, seen} ->
        label = job_label(job, index)
        name = is_map(job) && Map.get(job, :name)
        dup = if is_binary(name) and MapSet.member?(seen, name), do: [{label, "duplicate name"}]
        seen = if is_binary(name), do: MapSet.put(seen, name), else: seen
        {acc ++ (dup || []) ++ Enum.map(job_problem(job), &{label, &1}), seen}
      end)

    problems
  end

  defp job_problems(other),
    do: [{"jobs/0", "must return a list of job declarations, got #{inspect(other, limit: 5)}"}]

  defp job_label(%{name: name}, _index) when is_binary(name), do: name
  defp job_label(_job, index), do: "job at position #{index + 1}"

  defp job_problem(job) when is_map(job) do
    Enum.flat_map(
      [
        &job_name_problem/1,
        &job_schedule_problem/1,
        &job_label_problem/1,
        &job_run_problem/1,
        &job_timeout_problem/1
      ],
      fn check -> List.wrap(check.(job)) end
    )
  end

  defp job_problem(other), do: ["is not a map: #{inspect(other, limit: 5)}"]

  defp job_name_problem(%{name: name}) when is_binary(name) do
    unless Regex.match?(@job_name, name), do: "name must match #{Regex.source(@job_name)}"
  end

  defp job_name_problem(_job), do: "name must be a string matching #{Regex.source(@job_name)}"

  defp job_schedule_problem(%{schedule: schedule}) when is_binary(schedule) do
    case Platform.Responsibilities.Cron.parse(schedule) do
      {:ok, _spec} -> nil
      {:error, _reason} -> "schedule is not a 5-field cron expression"
    end
  end

  defp job_schedule_problem(_job), do: "schedule must be a 5-field cron expression string"

  defp job_label_problem(%{label: label}) when is_binary(label) do
    cond do
      String.trim(label) == "" -> "label is blank"
      String.length(label) > @label_max -> "label is over #{@label_max} characters"
      true -> nil
    end
  end

  defp job_label_problem(_job), do: "label must be a string"

  defp job_run_problem(%{run: run}) when is_function(run, 1), do: nil
  defp job_run_problem(_job), do: "run must be a function of arity 1"

  defp job_timeout_problem(%{timeout_ms: ms}) when is_integer(ms) do
    unless ms in @job_timeout_range,
      do: "timeout_ms must be #{@job_timeout_range.first} to #{@job_timeout_range.last}"
  end

  defp job_timeout_problem(%{timeout_ms: _}),
    do: "timeout_ms must be an integer, #{@job_timeout_range.first} to #{@job_timeout_range.last}"

  defp job_timeout_problem(_job), do: nil

  @doc false
  def check_clashes(name, module) do
    others = for {n, m} <- Registry.active_entries(), n != name, do: m

    case Platform.Extensions.validate(Platform.Extensions.builtins() ++ others ++ [module]) do
      :ok ->
        :ok

      {:error, messages} ->
        {:error, clash_reason(messages, module), Enum.join(messages, "\n"), :compiled}
    end
  end

  @doc false
  def clash_reason(messages, module) do
    mine = inspect(module)

    Enum.find_value(messages, "Breaks the plugin contract", fn message ->
      case Regex.run(~r/is claimed by (\S+) and by (\S+)/, message) do
        [_, owner, ^mine] -> "Name clashes with #{owner_label(owner)}"
        _ -> normalised_owner(message)
      end
    end)
  end

  @doc false
  def normalised_owner(message) do
    case Regex.run(~r/ of (\S+) once separators are normalised/, message) do
      [_, owner] -> "Name clashes with #{owner_label(owner)}"
      _ -> nil
    end
  end

  @doc false
  def owner_label("core"), do: "core"

  def owner_label(owner) do
    case Enum.find(Registry.active_entries(), fn {_n, m} -> inspect(m) == owner end) do
      {other, _} -> other
      nil -> owner
    end
  end
end
