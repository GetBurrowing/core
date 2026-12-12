defmodule PlatformWeb.AdminPluginsLive do
  @moduledoc """
  `/admin/plugins`: which runtime plugins are on, which are off, and why
  (ADR 0065, task 01a241aa stage 3; design canvas states A1 to A6).

  READ-ONLY. There is no upload, edit, install or on/off control: a plugin's
  code arrives through the plugins directory (and, from stage 4, the agent
  authoring path), never through this page.

  ## What a row shows

    * A1: runtime plugins off on this install (`PLATFORM_PLUGINS_DIR=off`,
      or unset in dev and test, which have no default directory; a prod
      release is on when it is unset). The page says "To turn them on,
      remove the off value from PLATFORM_PLUGINS_DIR (or set it to a folder
      path) and recreate core." The variable's NAME is shown, never a path.
    * A2: the directory is set and holds no plugin.
    * A3: on. A success dot and the word On, "Loaded from the plugins
      directory", the version or else the load time.
    * A4: off. An error dot and the word Off, the one-line reason, the first
      three lines of the error in mono and a "Show full error" expander,
      offered for every error however short. The loader writes every path
      relative to the plugin folder.
    * A5: as A4, plus "Worked on the previous version" when the last good
      load ran on a different core build from the running one.
    * A6: as A4 for a reason "Data upgrade failed: <collection> version N ->
      N+1", plus "Its records are unchanged at version N." The store rolls the
      whole collection back on a failed step 
      (`0065-runtime-plugins.md § 7. Store and versioning (stage 2)`).
    * "Last changed by <agent>, for <admin> · <time>" when the authoring
      path recorded it.

  ## Skills and background conversations (task 01a246e2 stage 3)

  Design canvas states S and B, derived at render time in ONE skills query
  (`Platform.Plugins.BundledSkills.overview/1`) and ONE grouped count
  (`Platform.Plugins.Spaces.count_by_plugin/0`) for the whole page:

    * S1: "Skills: <name>, <name>, <name>" then "and N more" past three;
      each name opens the skill in the skills viewer, read-only. Wide, the
      list truncates first; on a phone, one name per line, never cut.
    * S2, S3, S5: one warning line per skill that was not loaded.
    * S0, S4 (no skills, or the plugin is off): nothing.
    * B1, B2: "N background conversations" (non-archived only), as plain
      text, on On and Off rows alike; on an Off row it sits under the reason.

  The canvas names `warning` and `secondary` for these lines. This page is
  held to base-content and subtle text (`AdminReskinSourceGuardTest`), so a
  warning line is base-content words beside a `bg-warning` marker, like the
  On/Off dot, and the count is `text-subtle`, the page's quiet text.

  A plugin that is on but whose own processes have stopped (they crashed
  past their restart limit; ADR 0065 "Limits") adds one line saying so,
  because the status alone still reads On.

  ## Jobs, the plugin API version and version warnings (task 01a25b38 stage 4)

  Design canvas states J, V and N, read from `Platform.Plugins.Jobs.summary/2`
  per plugin that is on, and from the plugin's status:

    * The page header says `Plugin API <n>` (`Platform.Plugins.Api.current/0`)
      while runtime plugins are on. No per-plugin badge (V0).
    * Under a plugin's name, in this order: failed jobs, then version warnings,
      then the other jobs, then the existing quiet facts (version, skills,
      background count).
    * One line per job (J0: a plugin with no jobs shows nothing new):
      J1 `<Job> · <label> · first run <when>`, J2 `<Job> · ran <when> · next
      <when>`, J3 `<Job> · running since <time>`, J7 `<Job> · Ran at <time>,
      late, after a restart · next <when>`, J11 `<Job> · Missed N runs while
      <Plugin> was off · next <when>`, and J4 `<Job> failed at <time>:
      <reason>` with the run's stack lines behind "Show error", J5 `Failed N
      runs in a row, since <time>` when more than one, `Next try <when>` and
      the "Last changed by" line. Three jobs show, failed first; the rest sit
      behind "and N more".
    * J8: an Off plugin with recorded runs says `N jobs won't run while
      <Plugin> is off`, with no next-run times.
    * V3: one `Uses <thing>, which the next plugin API removes. Ask its author
      to update it.` line per `:api_warnings` entry. V2 is the existing reason
      line (`Off since the update to <version>: ...`).
    * A job that newly fails while the page is open is announced once in a
      polite live region (`<Job> failed`); focus never moves.

  The header's API line and the live region are written with no whitespace
  of their own inside a `phx-no-format` element (no HEEx comment there: one
  eats the whitespace before it), so a page with runtime plugins off renders
  byte for byte as before.

  Times and days are read in the jobs' timezone
  (`Platform.Plugins.Jobs.timezone/0`). A failure line is base-content words
  beside an error-coloured marker and a warning line beside a warning-coloured
  one, as the On/Off dot: this page may only paint base-content and subtle
  text (`AdminReskinSourceGuardTest`), so the canvas's `error`, `warning` and
  `secondary` lines are drawn that way, quiet facts in `text-subtle`.

  ## Authorization

  The route is in the `:admin` live_session (`LiveAuth :ensure_admin`).
  Nothing here writes, so there is no second check to make.
  """

  use PlatformWeb, :live_view

  alias Platform.Plugins
  alias Platform.Plugins.{Api, BundledSkills, Config, Jobs, Registry, Spaces}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) and Config.enabled?(), do: Plugins.subscribe()

    {:ok,
     socket
     |> assign(:page_title, "Plugins")
     # The shell's top bar otherwise names the surface from the module.
     |> assign(:active_module, "Plugins")
     |> load()}
  end

  @impl true
  def handle_info({:plugin_changed, _name, _change}, socket) do
    before = socket.assigns[:failed_jobs] || MapSet.new()
    socket = load(socket)
    # Canvas a11y: a NEW failure is announced once, politely; focus never moves.
    fresh = MapSet.difference(socket.assigns.failed_jobs, before)

    announce =
      if MapSet.size(fresh) > 0,
        do: fresh |> Enum.sort() |> Enum.map_join(". ", fn {_p, job} -> job <> " failed" end)

    {:noreply, assign(socket, :announce, announce)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp load(socket) do
    rows = if Config.enabled?(), do: rows(), else: []

    socket
    |> assign(:enabled?, Config.enabled?())
    |> assign(:env_var, Config.env_var())
    |> assign(:api_version, Api.current())
    |> assign(:rows, rows)
    |> assign(:failed_jobs, failed_jobs(rows))
    |> assign_new(:announce, fn -> nil end)
  end

  defp failed_jobs(rows) do
    for row <- rows,
        job <- row.jobs ++ row.jobs_more,
        job.state == "failed",
        into: MapSet.new() do
      {row.name, job.title}
    end
  end

  defp rows do
    statuses = Plugins.statuses()
    skills = BundledSkills.overview(statuses)
    counts = Spaces.count_by_plugin()
    now = DateTime.utc_now()
    Enum.map(statuses, &row(&1, skills, counts, jobs_of(&1, now), now))
  end

  defp jobs_of(%{status: :on, name: name}, now), do: Jobs.summary(name, now)
  defp jobs_of(%{name: name}, _now), do: Jobs.recorded_job_count(name)

  @doc false
  # The view model of one status (see the moduledoc for each line). `skills`
  # is `BundledSkills.overview/1`, `counts` is `Spaces.count_by_plugin/0`.
  def row(status, skills \\ %{}, counts \\ %{}, jobs \\ [], now \\ DateTime.utc_now()) do
    error = status[:error] || last_error_text(status)
    lines = if is_binary(error), do: String.split(String.trim_trailing(error), "\n"), else: []

    %{
      name: status.name,
      on?: status.status == :on,
      reason: status[:reason],
      version: status[:version],
      loaded_at: status[:loaded_at],
      error_head: Enum.take(lines, 3),
      # Canvas A4 always offers the expander, even when the head already
      # shows every line: a reader looks for it in one place.
      error_full: if(lines != [], do: String.trim_trailing(error)),
      previous_version?: previous_version?(status),
      unchanged_version: unchanged_version(status),
      last_error_reason: last_error_reason(status),
      processes_stopped?: processes_stopped?(status),
      changed_by: changed_by(status[:last_changed_by])
    }
    |> Map.merge(skills_view(Map.get(skills, status.name)))
    |> Map.put(:background_count, Map.get(counts, status.name))
    |> Map.merge(jobs_view(status, jobs, now))
    |> Map.put(:api_warnings, api_warnings(status))
  end

  # ── Jobs (canvas J) ──────────────────────────────────────────────────

  @shown_jobs 3

  # `jobs` is `Jobs.summary/2` (failed first) for a plugin that is on, or the
  # count of jobs with recorded runs for one that is off (J8).
  defp jobs_view(status, jobs, now) when is_list(jobs) do
    plugin = Plugins.display_name(status.name)
    views = Enum.map(jobs, &job_view(&1, plugin, now))
    {shown, more} = Enum.split(views, @shown_jobs)
    %{jobs: shown, jobs_more: more, jobs_off: nil}
  end

  defp jobs_view(status, count, _now) when is_integer(count) and count > 0 do
    plugin = Plugins.display_name(status.name)
    noun = if count == 1, do: "1 job", else: "#{count} jobs"
    %{jobs: [], jobs_more: [], jobs_off: "#{noun} won't run while #{plugin} is off"}
  end

  defp jobs_view(_status, _none, _now), do: %{jobs: [], jobs_more: [], jobs_off: nil}

  @doc false
  # The view of one `Jobs.summary/2` entry: `:state` (the `data-state`), the
  # main line, and for a failure the streak, next-try and stack lines.
  def job_view(job, plugin, now) do
    title = humanize(job.name)
    last = job.last_run || %{}
    next = if job.next_run, do: day_time(job.next_run, now)
    next_part = if next, do: " · next " <> next, else: ""

    base = %{
      name: job.name,
      title: title,
      state: nil,
      line: nil,
      streak: nil,
      next_try: nil,
      error_lines: []
    }

    cond do
      job.state == :failed ->
        %{
          base
          | state: "failed",
            line: "#{title} failed at #{at(last[:scheduled_for], now)}: #{job.error}",
            streak:
              if(job.failed_in_a_row > 1,
                do:
                  "Failed #{job.failed_in_a_row} runs in a row, since #{at(job.failing_since, now)}"
              ),
            next_try: if(next, do: "Next try " <> next),
            error_lines: job.error_lines
        }

      job.state == :running ->
        %{base | state: "running", line: "#{title} · running since #{at(last[:started_at], now)}"}

      job.missed_while_off not in [0, nil] ->
        %{
          base
          | state: "missed",
            line:
              "#{title} · #{missed(job.missed_while_off)} while #{plugin} was off" <> next_part
        }

      job.state == :ok and job.late? ->
        %{
          base
          | state: "late",
            line:
              "#{title} · Ran at #{clock(last[:started_at])}, late, after a restart" <> next_part
        }

      job.state == :ok ->
        %{
          base
          | state: "ok",
            line: "#{title} · ran #{day_time(last[:scheduled_for], now)}" <> next_part
        }

      true ->
        first = if next, do: " · first run " <> next, else: ""
        %{base | state: "scheduled", line: "#{title} · #{job.label}" <> first}
    end
  end

  defp missed(1), do: "Missed 1 run"
  defp missed(n), do: "Missed #{n} runs"

  defp humanize(name) do
    case String.replace(name, "_", " ") do
      <<first::utf8, rest::binary>> -> String.upcase(<<first::utf8>>) <> rest
      other -> other
    end
  end

  defp local(%DateTime{} = at), do: DateTime.shift_zone!(at, Jobs.timezone())

  defp clock(%DateTime{} = at), do: at |> local() |> Calendar.strftime("%H:%M")
  defp clock(_), do: ""

  defp days_from(at, now),
    do: Date.diff(DateTime.to_date(local(at)), DateTime.to_date(local(now)))

  # "02:00 today", "02:00 tomorrow", "02:00 yesterday", "Tue 02:00", "12 Dec 02:00".
  @doc false
  def day_time(%DateTime{} = at, now) do
    case days_from(at, now) do
      0 -> clock(at) <> " today"
      1 -> clock(at) <> " tomorrow"
      -1 -> clock(at) <> " yesterday"
      _ -> dated(at, now)
    end
  end

  def day_time(_at, _now), do: ""

  # "02:00" today; otherwise as `day_time/2`.
  @doc false
  def at(%DateTime{} = at, now) do
    if days_from(at, now) == 0, do: clock(at), else: day_time(at, now)
  end

  def at(_at, _now), do: ""

  defp dated(at, now) do
    format = if abs(days_from(at, now)) < 7, do: "%a %H:%M", else: "%-d %b %H:%M"
    at |> local() |> Calendar.strftime(format)
  end

  defp api_warnings(status) do
    for warning <- List.wrap(status[:api_warnings]),
        is_binary(warning),
        do: warning <> " Ask its author to update it."
  end

  @shown_skills 3

  defp skills_view(%{skills: skills, warnings: warnings}) do
    %{
      skills: Enum.take(skills, @shown_skills),
      skills_more: max(length(skills) - @shown_skills, 0),
      skill_warnings: Enum.map(warnings, &warning/1)
    }
  end

  defp skills_view(_none), do: %{skills: [], skills_more: 0, skill_warnings: []}

  defp warning({:install, name}),
    do: %{
      file: nil,
      text:
        "Skill \"#{name}\" wasn't loaded: this install already has its own skill with that name. " <>
          "The install's skill was kept."
    }

  defp warning({{:plugin, other}, name}),
    do: %{
      file: nil,
      text:
        "Skill \"#{name}\" wasn't loaded: #{Plugins.display_name(other)} already provides a skill with that name."
    }

  defp warning({:invalid, file, reason}), do: %{file: file, text: reason}

  defp conversations(1), do: "background conversation"
  defp conversations(_n), do: "background conversations"

  # A plugin that kept its previous version on after a failed reload is on,
  # with the failure as its last error.
  defp last_error_text(%{status: :on, last_error: {_reason, text}}), do: text
  defp last_error_text(_status), do: nil

  defp last_error_reason(%{status: :on, last_error: {reason, _text}}), do: reason
  defp last_error_reason(_status), do: nil

  defp previous_version?(%{status: :off} = status) do
    match?(%DateTime{}, status[:loaded_at]) and is_binary(status[:core_commit]) and
      status[:core_commit] != Platform.BuildInfo.commit()
  end

  defp previous_version?(_status), do: false

  @upgrade ~r/\AData upgrade failed: .+ version (\d+) -> \d+\z/

  defp unchanged_version(status) do
    with reason when is_binary(reason) <- status[:reason] || last_error_reason(status),
         [_, from] <- Regex.run(@upgrade, reason) do
      from
    else
      _ -> nil
    end
  end

  defp processes_stopped?(%{status: :on, name: name}) do
    case Registry.children_pid(name) do
      pid when is_pid(pid) -> node(pid) == node() and not Process.alive?(pid)
      _ -> false
    end
  end

  defp processes_stopped?(_status), do: false

  # Who last changed the plugin's files, when the authoring path recorded it:
  # `%{agent, for, at}` with atom or string keys, or a plain line.
  defp changed_by(%{} = by) do
    agent = by[:agent] || by["agent"]
    admin = by[:for] || by["for"]
    at = by[:at] || by["at"]

    if is_binary(agent) do
      %{agent: agent, admin: if(is_binary(admin), do: admin), at: parse_time(at)}
    end
  end

  defp changed_by(line) when is_binary(line) and line != "",
    do: %{agent: line, admin: nil, at: nil}

  defp changed_by(_), do: nil

  defp parse_time(%DateTime{} = at), do: at

  defp parse_time(text) when is_binary(text) do
    case DateTime.from_iso8601(text) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp parse_time(_), do: nil

  defp time(%DateTime{} = at), do: Calendar.strftime(at, "%Y-%m-%d %H:%M UTC")

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex h-full min-h-0 flex-col" data-role="admin-plugins">
      <.breadcrumb segments={[
        %{label: "Admin", navigate: ~p"/admin"},
        %{label: "Plugins", navigate: nil}
      ]} />
      <div class="flex items-center justify-between border-b border-edge px-4 py-3" phx-no-format>
        <h1 class="text-sm font-semibold uppercase tracking-widest text-base-content">
          Admin · Plugins
        </h1><span
          :if={@enabled?}
          class="shrink-0 whitespace-nowrap text-xs text-subtle"
          data-role="plugin-api-version"
        >Plugin API {@api_version}</span><p
          :if={@enabled?}
          id="plugin-jobs-live"
          class="sr-only"
          aria-live="polite"
          aria-atomic="true"
        >{@announce}</p>
      </div>

      <div class="flex-1 min-h-0 overflow-y-auto p-4 clears-tab-bar">
        <div class="mx-auto max-w-2xl space-y-4">
          <div
            :if={!@enabled?}
            class="rounded-xl border border-edge bg-base-100 p-4"
            data-state="plugins-off"
          >
            <p class="text-sm text-base-content">Runtime plugins are off on this install.</p>
            <p class="mt-1 text-sm text-subtle">
              To turn them on, remove the off value from
              <code class="font-mono text-xs text-base-content">{@env_var}</code>
              (or set it to a folder path) and recreate core.
            </p>
          </div>

          <p
            :if={@enabled? and @rows == []}
            class="rounded-xl border border-edge bg-base-100 p-4 text-sm text-base-content"
            data-state="plugins-empty"
          >
            No plugins in the plugins directory.
          </p>

          <ul
            :if={@rows != []}
            class="divide-y divide-edge rounded-xl border border-edge bg-base-100"
            data-role="plugin-rows"
          >
            <li
              :for={row <- @rows}
              id={"plugin-" <> row.name}
              class="min-w-0 p-4"
              data-plugin={row.name}
              data-state={if row.on?, do: "on", else: "off"}
            >
              <div class="flex min-w-0 flex-wrap items-baseline gap-x-3 gap-y-1">
                <span class="flex shrink-0 items-center gap-1.5 whitespace-nowrap text-sm text-base-content">
                  <span
                    class={[
                      "inline-block size-2 rounded-full",
                      if(row.on?, do: "bg-success", else: "bg-error")
                    ]}
                    data-role="plugin-dot"
                    aria-hidden="true"
                  >
                  </span>
                  <span data-role="plugin-status">{if row.on?, do: "On", else: "Off"}</span>
                </span>
                <span
                  class="shrink-0 whitespace-nowrap text-sm font-semibold text-base-content"
                  data-role="plugin-name"
                >
                  {row.name}
                </span>
                <span :if={row.on?} class="text-sm text-subtle" data-role="plugin-source">
                  Loaded from the plugins directory
                </span>
                <span :if={!row.on?} class="text-sm text-base-content" data-role="plugin-reason">
                  {row.reason}
                </span>
              </div>

              <.plugin_jobs row={row} />

              <p
                :if={row.on? and (row.version || row.loaded_at)}
                class="mt-1 text-xs text-subtle"
                data-role="plugin-version"
              >
                {if row.version, do: "Version " <> row.version, else: "Loaded " <> time(row.loaded_at)}
              </p>

              <div
                :if={row.skills != []}
                class="mt-1 flex min-w-0 flex-col text-sm text-base-content sm:flex-row sm:items-baseline sm:gap-1"
                data-role="plugin-skills"
              >
                <%!-- phx-no-format below: the ", " separators are whitespace-exact. --%>
                <span class="shrink-0">{"Skills: "}</span>
                <span class="flex min-w-0 flex-col sm:block sm:truncate" phx-no-format><span
                  :for={{skill, i} <- Enum.with_index(row.skills)}
                  class="min-w-0 sm:inline"
                ><span :if={i > 0} class="hidden sm:inline">, </span><.link
                  navigate={~p"/skills/#{skill.slug}"}
                  class="link link-hover break-words max-sm:inline-flex max-sm:min-h-11 max-sm:items-center"
                  data-role="plugin-skill"
                >{skill.name}</.link></span></span>
                <span :if={row.skills_more > 0} class="shrink-0 whitespace-nowrap">
                  and {row.skills_more} more
                </span>
              </div>

              <%!-- The admin re-skin allows only base-content and subtle text
                   (AdminReskinSourceGuardTest), so "warning" is a warning-
                   coloured marker beside words that say it, as the On/Off dot. --%>
              <p
                :for={warning <- row.skill_warnings}
                class="mt-1 flex min-w-0 items-baseline gap-1.5 text-sm text-base-content"
                data-role="plugin-skill-warning"
              >
                <span
                  class="inline-block size-2 shrink-0 rounded-full bg-warning"
                  data-role="plugin-skill-warning-mark"
                  aria-hidden="true"
                >
                </span>
                <span class="min-w-0 break-words">
                  <%= if warning.file do %>
                    Skill "<span class="font-mono">{warning.file}</span>" wasn't loaded: {warning.text}.
                  <% else %>
                    {warning.text}
                  <% end %>
                </span>
              </p>

              <p
                :if={row.background_count}
                class="mt-1 text-sm text-subtle"
                data-role="plugin-background-count"
              >
                <span class="shrink-0 whitespace-nowrap">
                  {BundledSkills.delimit(row.background_count)}
                </span>
                {conversations(row.background_count)}
              </p>

              <p
                :if={row.last_error_reason}
                class="mt-1 text-sm text-base-content"
                data-role="plugin-last-error"
              >
                The last change didn't load ({row.last_error_reason}); the previous version is still on.
              </p>

              <p
                :if={row.processes_stopped?}
                class="mt-1 text-sm text-base-content"
                data-role="plugin-stopped"
              >
                Its background processes have stopped.
              </p>

              <p
                :if={row.previous_version?}
                class="mt-1 text-sm text-subtle"
                data-role="plugin-previous"
              >
                Worked on the previous version
              </p>

              <p
                :if={row.unchanged_version}
                class="mt-1 text-sm text-base-content"
                data-role="plugin-unchanged"
              >
                Its records are unchanged at version {row.unchanged_version}.
              </p>

              <div
                :if={row.error_head != []}
                class="mt-2 min-w-0 rounded-lg border border-edge bg-base-200"
                data-role="plugin-error"
              >
                <pre
                  class="overflow-x-auto whitespace-pre p-3 font-mono text-xs text-base-content"
                  data-role="plugin-error-head"
                >{Enum.join(row.error_head, "\n")}</pre>
                <details
                  :if={row.error_full}
                  class="border-t border-edge"
                  data-role="plugin-error-more"
                >
                  <summary class="cursor-pointer px-3 py-2 text-xs text-subtle focus-visible-ring">
                    Show full error
                  </summary>
                  <pre
                    class="overflow-x-auto whitespace-pre p-3 font-mono text-xs text-base-content"
                    data-role="plugin-error-full"
                  >{row.error_full}</pre>
                </details>
              </div>

              <p :if={row.changed_by} class="mt-2 text-xs text-subtle" data-role="plugin-changed-by">
                Last changed by {row.changed_by.agent}<span :if={row.changed_by.admin}>, for {row.changed_by.admin}</span>
                <span :if={row.changed_by.at}>
                  · {time(row.changed_by.at)}
                </span>
              </p>
            </li>
          </ul>
        </div>
      </div>
    </div>
    """
  end

  # Canvas J/V lines under a plugin's name: failed jobs, then version
  # warnings, then the other jobs, then (outside this component) the quiet
  # facts. Renders nothing for a plugin with no jobs and no warnings (J0).
  attr(:row, :map, required: true)

  defp plugin_jobs(assigns) do
    assigns =
      assigns
      |> assign(:failed, Enum.filter(assigns.row.jobs, &(&1.state == "failed")))
      |> assign(:others, Enum.reject(assigns.row.jobs, &(&1.state == "failed")))

    ~H"""
    <div
      :if={@row.jobs != [] or @row.api_warnings != [] or @row.jobs_off}
      class="mt-1 min-w-0 space-y-1"
      data-role="plugin-jobs"
    >
      <div :for={job <- @failed} class="min-w-0" data-role="plugin-job" data-state="failed">
        <.job_failure job={job} changed_by={@row.changed_by} />
      </div>
      <p
        :for={warning <- @row.api_warnings}
        class="flex min-w-0 items-baseline gap-1.5 text-sm text-base-content"
        data-role="plugin-api-warning"
      >
        <span class="inline-block size-2 shrink-0 rounded-full bg-warning" aria-hidden="true"></span>
        <span class="min-w-0 break-words">{warning}</span>
      </p>
      <p
        :for={job <- @others}
        class="min-w-0 break-words text-sm text-subtle"
        data-role="plugin-job"
        data-state={job.state}
      >
        {job.line}
      </p>
      <p
        :if={@row.jobs_off}
        class="min-w-0 break-words text-sm text-subtle"
        data-role="plugin-jobs-off"
      >
        {@row.jobs_off}
      </p>
      <details :if={@row.jobs_more != []} class="min-w-0" data-role="plugin-job-more">
        <summary class="inline-flex cursor-pointer items-center text-sm text-subtle focus-visible-ring max-sm:min-h-11">
          and {length(@row.jobs_more)} more
        </summary>
        <div class="mt-1 space-y-1">
          <div
            :for={job <- @row.jobs_more}
            class="min-w-0"
            data-role="plugin-job"
            data-state={job.state}
          >
            <%= if job.state == "failed" do %>
              <.job_failure job={job} changed_by={@row.changed_by} />
            <% else %>
              <p class="min-w-0 break-words text-sm text-subtle">{job.line}</p>
            <% end %>
          </div>
        </div>
      </details>
    </div>
    """
  end

  attr(:job, :map, required: true)
  attr(:changed_by, :map, default: nil)

  defp job_failure(assigns) do
    ~H"""
    <div class="min-w-0" data-role="plugin-job-error">
      <p class="flex min-w-0 items-baseline gap-1.5 text-sm text-base-content">
        <span class="inline-block size-2 shrink-0 rounded-full bg-error" aria-hidden="true"></span>
        <span class="min-w-0 break-words">{@job.line}</span>
      </p>
      <details
        :if={@job.error_lines != []}
        class="mt-1 min-w-0 rounded-lg border border-edge bg-base-200"
      >
        <summary class="cursor-pointer px-3 py-2 text-xs text-subtle focus-visible-ring max-sm:min-h-11">
          Show error
        </summary>
        <pre class="overflow-x-auto whitespace-pre p-3 font-mono text-xs text-base-content">{Enum.join(@job.error_lines, "\n")}</pre>
      </details>
      <p :if={@job.streak} class="mt-1 break-words text-sm text-base-content">{@job.streak}</p>
      <p :if={@job.next_try} class="break-words text-sm text-subtle">{@job.next_try}</p>
      <p :if={@changed_by} class="break-words text-xs text-subtle">
        Last changed by {@changed_by.agent}<span :if={@changed_by.admin}>, for {@changed_by.admin}</span>
        <span :if={@changed_by.at}>
          · {time(@changed_by.at)}
        </span>
      </p>
    </div>
    """
  end
end
