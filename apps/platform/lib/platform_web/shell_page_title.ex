defmodule PlatformWeb.ShellPageTitle do
  @moduledoc """
  The title the shell's phone top bar shows for a page (task 01a2a064).

  `for_view/1` takes the page's LiveView module and returns the title, written
  out here for each page. A page that is not listed gets the empty string, so
  the bar shows nothing: a title is never worked out from the module's name.

  Every routed page needs a clause here.
  `PlatformWeb.ShellPageTitleTest` reads the router and fails for a route
  whose page has no title, unless the page is on that test's short list of
  pages that have none on purpose (a plugin's page sets its own; two pages
  render without the top bar).

  Kept out of `PlatformWeb.ShellLive` so that adding a page's title does not
  touch that file.
  """

  @doc "The phone top bar title for the LiveView module `view`, or `\"\"`."
  @spec for_view(module() | nil) :: String.t()
  def for_view(view)

  def for_view(PlatformWeb.GameStudioLive), do: "Studio"
  def for_view(PlatformWeb.ChatLive), do: "Chat"
  def for_view(PlatformWeb.TasksLive), do: "Tasks"
  def for_view(PlatformWeb.PipelineLive), do: "Pipeline"
  def for_view(PlatformWeb.MeetingLive), do: "Meetings"
  def for_view(PlatformWeb.SkillsLive), do: "Skills"
  def for_view(PlatformWeb.ChangelogLive), do: "Changelog"
  def for_view(PlatformWeb.BookingSettingsLive), do: "Booking links"
  def for_view(PlatformWeb.SettingsLive), do: "Settings"
  def for_view(PlatformWeb.UsageLive), do: "Usage"
  def for_view(PlatformWeb.InboxLive), do: "Inbox"
  def for_view(PlatformWeb.FilesLive), do: "Files"
  def for_view(PlatformWeb.VoiceLive), do: "Voice"
  def for_view(PlatformWeb.EmailLive), do: "Email"
  def for_view(PlatformWeb.CalendarLive), do: "Calendar"
  def for_view(PlatformWeb.MoreLive), do: "More"
  def for_view(PlatformWeb.ExperimentsLive), do: "Experiments"
  def for_view(PlatformWeb.TerminalLive), do: "Terminal"
  def for_view(PlatformWeb.CanvasLive), do: "Canvas"
  def for_view(PlatformWeb.RecoveryLive), do: "Recovery"

  # The agent pages share the section's name. Task 01a29f4c added the ChatGPT
  # sign-in page; task 01a2a064 the Claude one, which showed
  # "AgentClaudeLogin".
  def for_view(view)
      when view in [
             PlatformWeb.ControlCenterLive,
             PlatformWeb.AgentConfigLive,
             PlatformWeb.AgentChatgptLoginLive,
             PlatformWeb.AgentClaudeLoginLive
           ],
      do: "Agents"

  # The label the navigation uses for this page.
  def for_view(PlatformWeb.OrgMemoryLive), do: "Org memory"

  # "View as" is part of Access and shows the same title.
  def for_view(view) when view in [PlatformWeb.AccessLive, PlatformWeb.AccessViewAsLive],
    do: "Access"

  # Task 01a1a2e4-9265 stage 4.
  def for_view(PlatformWeb.AccessRolesLive), do: "Custom roles"

  def for_view(view)
      when view in [
             PlatformWeb.AdminLive,
             PlatformWeb.AdminPromptsLive,
             PlatformWeb.AdminFederationLive,
             PlatformWeb.AdminOrgsLive,
             PlatformWeb.AdminSignInUsersLive,
             PlatformWeb.AdminVaultLive,
             PlatformWeb.UserAccessLive,
             PlatformWeb.ExternalRecoveryLive,
             PlatformWeb.AdminReportsLive,
             PlatformWeb.AdminGamesLive,
             PlatformWeb.AdminBrandingLive,
             PlatformWeb.AdminMeetingCohostLive,
             PlatformWeb.AdminThemesLive,
             PlatformWeb.AdminPrototypesLive,
             PlatformWeb.AdminInsightsLive,
             PlatformWeb.AdminLinkUnfurlsLive,
             PlatformWeb.AdminAgentsSettingsLive
           ],
      do: "Admin"

  # The page assigns the same title in its own mount.
  def for_view(PlatformWeb.AdminPluginsLive), do: "Plugins"

  # Task 01a10315 stage 5.
  def for_view(PlatformWeb.ConnectAiLive), do: "Connect your AI"
  def for_view(PlatformWeb.GettingStartedLive), do: "Getting started"

  # Task 01a19554-fd07 stage 2: the first-run goal box at /start.
  def for_view(PlatformWeb.FirstRunLive), do: "Get started"

  # Task 01a1b7b6 stage 3.
  def for_view(PlatformWeb.AdminUpdatesLive), do: "Updates"

  # Task 01a23366 stage 4.
  def for_view(PlatformWeb.AdminAgentsAcrossOrgsLive), do: "Agents across organisations"

  # Task 01a23287 stage 5. Both views exist only on a linked install.
  def for_view(PlatformWeb.RollupLive), do: "Locations"
  def for_view(PlatformWeb.AdminHeadquartersLive), do: "Headquarters"

  # The same words as the page's browser-tab title.
  def for_view(PlatformWeb.SwitcherConnectedLive), do: "Adding an install"

  # A page without a clause shows no title.
  def for_view(_view), do: ""
end
