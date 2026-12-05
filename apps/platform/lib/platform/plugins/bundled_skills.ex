defmodule Platform.Plugins.BundledSkills do
  @moduledoc """
  Skills a runtime plugin ships in its folder (task 01a246e2 stage 3,
  ADR 0065). Distinct from `Platform.Plugins.Skill`, which is the body of the
  skill that teaches agents to write plugins.

  ## The files

  A plugin ships `skills/*.md`. Each file starts with a front-matter block:

      ---
      name: Summarising documents
      description: How to summarise a document for the Summaries plugin.
      ---
      # Summarising documents
      ...

  `name` is required, `description` optional, and the text after the block
  is the skill's content. Files rather than a callback: a file needs no
  compile to read, and a bad one is reported on the plugin's admin row
  (canvas S3) without failing the plugin's load.

  ## Lifecycle

    * `Platform.Plugins.Loader.reload/2`, after a successful swap-in, calls
      `on_load/2`: `parse/1` the files, then `sync/2` them in one
      transaction. A reload with changed files updates the rows, and a file
      that is gone removes its row.
    * `Platform.Plugins.Loader.unload/1`, and a load that ends a plugin Off,
      call `remove/1`: an Off plugin has no skills.

  ## Precedence

  A skill row's `owner` says who keeps it (`Platform.Skills`). `sync/2`
  writes only rows owned by `plugin:<name>`. A name already held by the
  org's own skill (owner nil, or core's `"core"`) is skipped and the org's
  row is kept byte-for-byte (canvas S2); a name another plugin already holds
  is skipped too, so the first plugin loaded wins (S5). An org write onto a
  plugin's skill makes that row the org's (`Platform.Skills.create_skill/1`,
  `update_skill/2`; S6), and the plugin's next sync reports S2 for it.

  Plugins run with core's full authority; skill ownership is bookkeeping
  for precedence and display, not a security boundary. `skills`, like
  `plugin_records`, has no org scoping.
  """

  require Logger

  import Ecto.Query

  alias Platform.Plugins.{Files, Loader, Registry}
  alias Platform.Repo
  alias Platform.Skills
  alias Platform.Skills.Skill

  @dir "skills"
  @prefix "plugin:"
  @max_name 200

  @typedoc "One parsed skill file: `file` is relative to the plugin folder."
  @type skill :: %{
          name: String.t(),
          slug: String.t(),
          description: String.t() | nil,
          content: String.t(),
          file: String.t()
        }

  @typedoc "A file that was not loaded and why, in plain words."
  @type invalid :: {file :: String.t(), reason :: String.t()}

  @typedoc "Why a declared skill was not loaded: the install's own, or another plugin's."
  @type skip :: :install | {:plugin, String.t()}

  @doc "The owner a skill row bundled by plugin `name` carries."
  @spec owner(String.t()) :: String.t()
  def owner(name), do: @prefix <> name

  # ── Parsing ──────────────────────────────────────────────────────────

  @doc """
  Reads `<plugin_dir>/skills/*.md`, in name order. Returns `{skills,
  invalid}`; a missing `skills` folder is `{[], []}`. Never raises for a bad
  file: each one becomes an `invalid` entry with a plain-words reason.
  """
  @spec parse(String.t()) :: {[skill()], [invalid()]}
  def parse(plugin_dir) when is_binary(plugin_dir) do
    skills_dir = Path.join(plugin_dir, @dir)

    with {:ok, %File.Stat{type: :directory}} <- File.lstat(skills_dir),
         {:ok, entries} <- File.ls(skills_dir) do
      entries
      |> Enum.filter(&(Path.extname(&1) == ".md" and not String.starts_with?(&1, ".")))
      |> Enum.sort()
      |> Enum.reduce({[], [], MapSet.new()}, fn file, {ok, bad, seen} ->
        rel = @dir <> "/" <> file

        case read(Path.join(skills_dir, file)) |> parse_text() do
          {:ok, skill} ->
            if MapSet.member?(seen, skill.slug) do
              reason =
                "another file in this plugin already provides a skill named \"#{skill.name}\""

              {ok, [{rel, reason} | bad], seen}
            else
              {[Map.put(skill, :file, rel) | ok], bad, MapSet.put(seen, skill.slug)}
            end

          {:error, reason} ->
            {ok, [{rel, reason} | bad], seen}
        end
      end)
      |> then(fn {ok, bad, _seen} -> {Enum.reverse(ok), Enum.reverse(bad)} end)
    else
      _ -> {[], []}
    end
  end

  defp read(path) do
    max = Files.max_file_bytes()

    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size > max ->
        {:error, "it is larger than #{delimit(max)} bytes"}

      {:ok, %File.Stat{type: :regular}} ->
        case File.read(path) do
          {:ok, text} ->
            if String.valid?(text), do: {:ok, text}, else: {:error, "it isn't UTF-8 text"}

          {:error, _} ->
            {:error, "it couldn't be read"}
        end

      _ ->
        {:error, "it isn't a regular file"}
    end
  end

  @doc false
  # The front matter and body of one file's text.
  def parse_text({:error, _} = error), do: error

  def parse_text({:ok, text}) do
    lines = text |> String.trim_leading("﻿") |> String.split(~r/\r?\n/)

    with [first | rest] <- lines,
         true <- String.trim(first) == "---",
         {front, [_close | body]} <- Enum.split_while(rest, &(String.trim(&1) != "---")) do
      fields = front_matter(front)
      name = fields["name"]
      body = body |> Enum.join("\n") |> String.trim()

      cond do
        name in [nil, ""] ->
          {:error, "its front matter has no name"}

        String.length(name) > @max_name ->
          {:error, "its name is longer than #{@max_name} characters"}

        Skills.slug_for(name) == "" ->
          {:error, "its name has no letters or digits"}

        body == "" ->
          {:error, "it has no text after the front matter"}

        true ->
          {:ok, skill(name, fields["description"], body)}
      end
    else
      {_front, []} -> {:error, "its front matter is never closed with a line of three dashes"}
      _ -> {:error, "it doesn't start with a front-matter block (a line of three dashes)"}
    end
  end

  defp skill(name, description, body) do
    %{
      name: name,
      slug: Skills.slug_for(name),
      description: if(description in [nil, ""], do: nil, else: description),
      content: body
    }
  end

  defp front_matter(lines) do
    for line <- lines,
        [_, key, value] <- [Regex.run(~r/^\s*([A-Za-z_]+)\s*:\s*(.*?)\s*$/, line)],
        into: %{},
        do: {String.downcase(key), unquote_value(value)}
  end

  defp unquote_value(<<q, rest::binary>> = value) when q in [?", ?'] do
    if String.ends_with?(rest, <<q>>) and rest != "",
      do: String.slice(rest, 0..-2//1),
      else: value
  end

  defp unquote_value(value), do: value

  # ── Sync ─────────────────────────────────────────────────────────────

  @doc """
  Makes plugin `name`'s skill rows match `skills`, in one transaction:
  inserts or updates the rows it owns, deletes its rows no longer shipped,
  and skips a name the install (`:install`) or another plugin
  (`{:plugin, other}`) already holds, leaving that row untouched.

  Returns `{:ok, %{loaded: [name], skipped: [{skip, name}]}}`.
  """
  @spec sync(String.t(), [skill()]) ::
          {:ok, %{loaded: [String.t()], skipped: [{skip(), String.t()}]}} | {:error, term()}
  def sync(name, skills) when is_binary(name) and is_list(skills) do
    owner = owner(name)

    Repo.transaction(fn ->
      slugs = Enum.map(skills, & &1.slug)
      names = Enum.map(skills, & &1.name)

      held =
        from(s in Skill,
          where: s.slug in ^slugs or s.name in ^names,
          select: %{id: s.id, slug: s.slug, name: s.name, owner: s.owner}
        )
        |> Repo.all()

      now = DateTime.utc_now()

      results =
        Enum.map(skills, fn skill ->
          rows = held |> Enum.filter(&(&1.slug == skill.slug or &1.name == skill.name))

          case Enum.reject(rows, &(&1.owner == owner)) do
            [] -> write(rows, skill, owner, now)
            [%{owner: @prefix <> other} | _] -> {:skipped, {:plugin, other}, skill}
            [_ | _] -> {:skipped, :install, skill}
          end
        end)

      kept = for {:loaded, skill} <- results, do: skill.slug

      from(s in Skill, where: s.owner == ^owner and s.slug not in ^kept)
      |> Repo.delete_all()

      %{
        loaded: for({:loaded, skill} <- results, do: skill.name),
        skipped: for({:skipped, why, skill} <- results, do: {why, skill.name})
      }
    end)
  end

  # The plugin's own row (or none yet): written in place, never through the
  # org's `Platform.Skills.update_skill/2`, which would make it the org's.
  defp write([], skill, owner, now) do
    row =
      skill
      |> Map.take([:name, :slug, :description, :content])
      |> Map.merge(%{
        id: Platform.Types.UUIDv7.generate(),
        owner: owner,
        inserted_at: now,
        updated_at: now
      })

    case Repo.insert_all(Skill, [row], on_conflict: :nothing) do
      {1, _} -> {:loaded, skill}
      # Another writer took the name between the read and the insert.
      {0, _} -> {:skipped, :install, skill}
    end
  end

  defp write([%{id: id} | _], skill, owner, now) do
    from(s in Skill,
      where:
        s.id == ^id and s.owner == ^owner and
          (s.name != ^skill.name or s.content != ^skill.content or
             fragment("? IS DISTINCT FROM ?", s.description, ^skill.description))
    )
    |> Repo.update_all(
      set: [
        name: skill.name,
        description: skill.description,
        content: skill.content,
        updated_at: now
      ]
    )

    {:loaded, skill}
  end

  # ── Loader hooks ─────────────────────────────────────────────────────

  @doc """
  What the loader calls after plugin `name` was switched on from
  `plugin_dir`: parses and syncs its skill files and records, in this
  node's status, the names it declared (`:skills_declared`) and the files
  that were not loaded (`:skills_invalid`). A failure is logged and never
  reaches the loader: a bad skill file never fails the plugin's load.
  """
  @spec on_load(String.t(), String.t()) :: :ok
  def on_load(name, plugin_dir) do
    {skills, invalid} = parse(plugin_dir)
    {:ok, _} = sync(name, skills)
    record(name, Enum.map(skills, & &1.name), invalid)
  rescue
    error ->
      Logger.warning(
        "[Plugins.BundledSkills] syncing #{name}'s skills failed: #{first_line(error)}"
      )

      :ok
  end

  @doc """
  Deletes every skill row plugin `name` owns and returns how many. Called
  when the plugin is switched off or a load ends it Off. A database failure
  is logged and returns 0: stopping the plugin matters more, and the next
  load or switch-off syncs again. A name that is not a valid plugin folder
  name owns no rows.
  """
  @spec remove(term()) :: non_neg_integer()
  def remove(name) do
    if Loader.valid_name?(name) do
      {n, _} = from(s in Skill, where: s.owner == ^owner(name)) |> Repo.delete_all()
      record(name, [], [])
      n
    else
      0
    end
  rescue
    error ->
      Logger.warning(
        "[Plugins.BundledSkills] removing #{name}'s skills failed: #{first_line(error)}"
      )

      0
  end

  defp record(name, declared, invalid) do
    case Registry.status(name) do
      nil ->
        :ok

      status ->
        Registry.put_status_local(
          name,
          Map.merge(status, %{skills_declared: declared, skills_invalid: invalid})
        )
    end
  end

  defp first_line(error),
    do: error |> Exception.message() |> String.split("\n", parts: 2) |> hd()

  # ── Admin view ───────────────────────────────────────────────────────

  @doc """
  What the admin Plugins page shows about each plugin's skills, derived at
  render time from the skill rows and the statuses (so an org write made
  since the last sync shows at once), in ONE query for the whole page:

      %{"summaries" => %{
          skills: [%{name: "Summarising documents", slug: "summarising-documents"}],
          warnings: [{:install, "Notes"} | {{:plugin, "other"}, name} | {:invalid, file, reason}]
        }}

  Only plugins that are on are listed (canvas S4: an Off plugin has none).
  """
  @spec overview([map()]) :: %{String.t() => map()}
  def overview(statuses) when is_list(statuses) do
    on = Enum.filter(statuses, &(&1[:status] == :on))

    if on == [] do
      %{}
    else
      declared = Enum.flat_map(on, &(&1[:skills_declared] || []))
      slugs = Enum.map(declared, &Skills.slug_for/1)
      pattern = @prefix <> "%"

      rows =
        from(s in Skill,
          where: s.slug in ^slugs or like(s.owner, ^pattern),
          order_by: [asc: s.name],
          select: %{name: s.name, slug: s.slug, owner: s.owner}
        )
        |> Repo.all()

      by_slug = Map.new(rows, &{&1.slug, &1})
      Map.new(on, &{&1.name, plugin_overview(&1, rows, by_slug)})
    end
  end

  defp plugin_overview(status, rows, by_slug) do
    owner = owner(status.name)

    skipped =
      for name <- status[:skills_declared] || [],
          row <- [Map.get(by_slug, Skills.slug_for(name))],
          row != nil and row.owner != owner do
        case row.owner do
          @prefix <> other -> {{:plugin, other}, name}
          _ -> {:install, name}
        end
      end

    invalid = for {file, reason} <- status[:skills_invalid] || [], do: {:invalid, file, reason}

    %{
      skills: for(row <- rows, row.owner == owner, do: Map.take(row, [:name, :slug])),
      warnings: skipped ++ invalid
    }
  end

  @doc false
  # `1204` -> `"1,204"`.
  def delimit(n) when is_integer(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
