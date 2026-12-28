defmodule PlatformWeb.ModuleGate do
  @moduledoc """
  Checks a LiveView's module on every mount, including live navigation within
  one `live_session`. An unlisted view is denied so new routes need an explicit
  module decision before they become reachable.
  """

  import Phoenix.LiveView, only: [redirect: 2]

  alias Platform.Access

  @view_modules %{
    PlatformWeb.ChatLive => {:chat, nil},
    PlatformWeb.GameStudioLive => {:chat, nil},
    # The first-run goal box (task 01a19554-fd07 stage 2) hands off into a
    # chat DM, so a member without chat could not use it either.
    PlatformWeb.FirstRunLive => {:chat, nil},
    PlatformWeb.ChangelogLive => {:activity, nil},
    PlatformWeb.InboxLive => {:inbox, nil},
    PlatformWeb.TasksLive => {:tasks, nil},
    PlatformWeb.FilesLive => {:files, nil},
    PlatformWeb.MeetingLive => {:meetings, nil},
    PlatformWeb.CalendarLive => {:calendar, nil},
    PlatformWeb.BookingSettingsLive => {:calendar, nil},
    PlatformWeb.VoiceLive => {:voice, nil},
    PlatformWeb.EmailLive => {:email, nil},
    PlatformWeb.SkillsLive => {:skills, nil},
    PlatformWeb.ControlCenterLive => {:agents, "agents.manage_own"},
    # The remote terminal (task 01a17b17): the owner's own agent, so the same
    # module and permission as the agent page that links to it.
    PlatformWeb.TerminalLive => {:agents, "agents.manage_own"},
    # The configuration screen (task 01a17b1c stage 5): same module and
    # permission as the agent page; `ConfigFiles.Access` is the real gate.
    PlatformWeb.AgentConfigLive => {:agents, "agents.manage_own"},
    # Claude plan sign-in for one agent (issue #405): same module and
    # permission as the agent page; the view and `AgentHost` re-check
    # `NativeAgents.can_manage?/2`.
    PlatformWeb.AgentClaudeLoginLive => {:agents, "agents.manage_own"},
    PlatformWeb.ExtensionPageLive => {:extension, nil},
    PlatformWeb.UsageLive => {:admin, "agents.manage_own"},
    PlatformWeb.ExperimentsLive => {:experiments, nil},
    PlatformWeb.OrgMemoryLive => {:context, nil},
    PlatformWeb.CanvasLive => {:chat, "canvas.read"},
    PlatformWeb.AdminLive => {:admin, nil},
    PlatformWeb.RecoveryLive => {:admin, nil},
    PlatformWeb.ExternalRecoveryLive => {:admin, nil},
    PlatformWeb.UserAccessLive => {:admin, nil},
    PlatformWeb.AdminReportsLive => {:admin, nil},
    PlatformWeb.AccessLive => {:admin, "access.manage"},
    PlatformWeb.AccessViewAsLive => {:admin, "access.manage"},
    # Custom roles (task 01a1a2e4-9265 stage 4). access.manage held anywhere
    # admits the page; every write re-checks manages_org? in RoleAdmin.
    PlatformWeb.AccessRolesLive => {:admin, "access.manage"},
    PlatformWeb.AdminGamesLive => {:admin, nil},
    PlatformWeb.AdminOrgsLive => {:admin, nil},
    PlatformWeb.AdminBrandingLive => {:admin, nil},
    PlatformWeb.AdminMeetingCohostLive => {:admin, nil},
    PlatformWeb.AdminThemesLive => {:admin, nil},
    PlatformWeb.AdminPrototypesLive => {:admin, nil},
    PlatformWeb.AdminPluginsLive => {:admin, nil},
    PlatformWeb.AdminInsightsLive => {:admin, nil},
    PlatformWeb.AdminLinkUnfurlsLive => {:admin, nil},
    # Task 01a2b8da stage 3. The :admin rail permission is install.admin,
    # held only by root admins; the view still re-checks
    # `authorize_install/1` on mount as defence in depth.
    PlatformWeb.AdminModelsLive => {:admin, nil},
    PlatformWeb.AdminAgentsSettingsLive => {:admin, nil},
    PlatformWeb.AdminUpdatesLive => {:admin, nil},
    # Task 01a23366 stage 4; the view re-checks root admin on mount.
    PlatformWeb.AdminAgentsAcrossOrgsLive => {:admin, nil},
    PlatformWeb.AdminVaultLive => {:admin, nil},
    PlatformWeb.ConnectAiLive => {:admin, nil},
    PlatformWeb.GettingStartedLive => {:admin, nil},
    PlatformWeb.AdminPromptsLive => {:prompts, "prompts.manage"},
    PlatformWeb.AdminFederationLive => {:admin, nil},
    PlatformWeb.PipelineLive => {:tasks, "tasks.manage"},
    PlatformWeb.AdminSignInUsersLive => {:admin, nil},
    # Franchise rollup (task 01a23287 stage 5). Headquarters' rolled-up
    # knowledge reads like org memory, so members holding memory.read may
    # open it; the location's Headquarters page is an admin screen and
    # re-checks root admin on mount and on every event. Both routes exist
    # only on an install of their role (`RollupRoleGate`).
    PlatformWeb.RollupLive => {:locations, nil},
    PlatformWeb.AdminHeadquartersLive => {:admin, nil}
  }

  # Every current gated-session view has a module. Keep an explicit list so
  # any future exception must be deliberate and documented here.
  # View-as keeps its existing target-scoped authorization on the chat host.
  # The mapping above inventories its module; this narrow compatibility
  # exemption admits guest project managers whose ViewAs.compute authorizes
  # the target. The new AccessLive panel has no exemption.
  #
  # Settings (task 01a1557a-807f stage 1) is the viewer's own account: every
  # signed-in user has one, so no module permission can sensibly gate it.
  # Each row on the page checks its own destination through `mounts?/2`
  # instead, so the page reveals nothing its viewer could not already open.
  #
  # `/switcher/connected` (task 01a1ccd4 stage 3) only finishes adding an
  # install to THIS browser's switcher list: it reads and writes nothing on
  # the server, so it is every signed-in user's, like Settings.
  #
  # `/more` (task 01a1fc7f stage 2) is the More sheet's rows as a page; the
  # rows builder already filters every row through the actor's access, so
  # the page shows nothing its viewer could not open, like Settings.
  @ungated [
    PlatformWeb.AccessViewAsLive,
    PlatformWeb.MoreLive,
    PlatformWeb.SettingsLive,
    PlatformWeb.SwitcherConnectedLive
  ]

  @doc "The explicit module mapping used by the mount gate and its route sweep."
  def view_modules, do: @view_modules

  @doc "Views intentionally available without a module permission."
  def ungated_views, do: @ungated

  @doc """
  Would `view` pass this gate's module check for `scope`?

  The one answer to "may this actor open that page", read from the same
  `view_modules/0` mapping and `Platform.Access.module_access?/3` call the
  mount gate uses (the mount gate calls this). A listed view needs its
  module; an unlisted view passes only when it is deliberately ungated.
  Fails closed for an unknown view or a nil scope. Pages that link to other
  pages (Settings' rows) ask this rather than restating the rules.
  """
  @spec mounts?(Platform.Access.Scope.t() | nil, module()) :: boolean()
  def mounts?(scope, view) do
    case Map.fetch(@view_modules, view) do
      {:ok, {key, permission}} -> Access.module_access?(scope, key, permission)
      :error -> Enum.member?(@ungated, view)
    end
  end

  def on_mount(:default, _params, _session, %{view: PlatformWeb.AccessViewAsLive} = socket),
    do: {:cont, socket}

  # Build-time modules declare the core module key and permission for each
  # page. The generic host must not become an exception to authorization.
  def on_mount(
        :default,
        %{"prefix" => prefix},
        _session,
        %{view: PlatformWeb.ExtensionPageLive} = socket
      ) do
    case Platform.Extensions.live_page_for(prefix) do
      %{module: key, permission: permission} when is_atom(key) and is_binary(permission) ->
        if Access.module_access?(socket.assigns[:access_scope], key, permission),
          do: {:cont, socket},
          else: {:halt, redirect(socket, to: "/access-denied?module=#{key}")}

      nil ->
        # The host supplies its existing 404 for an unclaimed prefix.
        {:cont, socket}

      _ ->
        {:halt, redirect(socket, to: "/access-denied")}
    end
  end

  def on_mount(:default, _params, _session, socket) do
    if mounts?(socket.assigns[:access_scope], socket.view) do
      {:cont, socket}
    else
      case Map.fetch(@view_modules, socket.view) do
        {:ok, {key, _permission}} ->
          {:halt, redirect(socket, to: "/access-denied?module=#{key}")}

        :error ->
          {:halt, redirect(socket, to: "/access-denied")}
      end
    end
  end
end
