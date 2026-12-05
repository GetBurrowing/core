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

  ## Authorization

  The route is in the `:admin` live_session (`LiveAuth :ensure_admin`).
  Nothing here writes, so there is no second check to make.
  """

  use PlatformWeb, :live_view

  alias Platform.Plugins
  alias Platform.Plugins.{BundledSkills, Config, Registry, Spaces}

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
  def handle_info({:plugin_changed, _name, _change}, socket), do: {:noreply, load(socket)}
  def handle_info(_message, socket), do: {:noreply, socket}

  defp load(socket) do
    socket
    |> assign(:enabled?, Config.enabled?())
    |> assign(:env_var, Config.env_var())
    |> assign(:rows, if(Config.enabled?(), do: rows(), else: []))
  end

  defp rows do
    statuses = Plugins.statuses()
    skills = BundledSkills.overview(statuses)
    counts = Spaces.count_by_plugin()
    Enum.map(statuses, &row(&1, skills, counts))
  end

  @doc false
  # The view model of one status (see the moduledoc for each line). `skills`
  # is `BundledSkills.overview/1`, `counts` is `Spaces.count_by_plugin/0`.
  def row(status, skills \\ %{}, counts \\ %{}) do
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
      <div class="flex items-center justify-between border-b border-edge px-4 py-3">
        <h1 class="text-sm font-semibold uppercase tracking-widest text-base-content">
          Admin · Plugins
        </h1>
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
end
